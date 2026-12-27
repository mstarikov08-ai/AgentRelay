import Foundation

public enum ClientEnvironment {
    /// Clients get a short allowlist. API keys, auth tokens and provider switches in the
    /// parent environment are dropped, so a client can only use its own stored sign-in.
    static let allowed: Set<String> = [
        "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "__CF_USER_TEXT_ENCODING",
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "all_proxy", "no_proxy",
        "CLAUDE_CONFIG_DIR", "CODEX_HOME",
    ]

    public static func make(from parent: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = parent.filter { allowed.contains($0.key) }
        env["PATH"] = searchPath.joined(separator: ":")
        env["HOME"] = env["HOME"] ?? NSHomeDirectory()
        return env
    }

    public static var searchPath: [String] {
        let home = NSHomeDirectory()
        return ["\(home)/.local/bin", "\(home)/.grok/bin", "/opt/homebrew/bin", "/usr/local/bin",
                "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    }
}

/// One child process with line-oriented output. Programs run directly, never through a shell.
final class ChildProcess: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var errorTail = Data()
    private var exit: Int32?
    private var exitWaiters: [CheckedContinuation<Int32, Never>] = []
    private let continuation: AsyncStream<String>.Continuation
    let lines: AsyncStream<String>
    static let maxLine = 16 * 1024 * 1024

    init(executable: String, arguments: [String], directory: String, environment: [String: String] = ClientEnvironment.make()) {
        (lines, continuation) = AsyncStream.makeStream(of: String.self)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
    }

    func start() throws {
        signal(SIGPIPE, SIG_IGN)
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty { handle.readabilityHandler = nil; self.finishOutput() } else { self.receive(data) }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            guard let self else { return }
            self.lock.withLock { self.errorTail = (self.errorTail + data).suffix(8_192) }
        }
        process.terminationHandler = { [weak self] p in
            guard let self else { return }
            let waiters = self.lock.withLock {
                self.exit = p.terminationStatus
                defer { self.exitWaiters = [] }
                return self.exitWaiters
            }
            waiters.forEach { $0.resume(returning: p.terminationStatus) }
        }
        do { try process.run() } catch { continuation.finish(); throw RelayError.clientFailed(error.localizedDescription) }
    }

    private func receive(_ data: Data) {
        let complete: [String] = lock.withLock {
            buffer.append(data)
            var result: [String] = []
            while let i = buffer.firstIndex(of: 0x0A) {
                result.append(String(decoding: buffer[buffer.startIndex..<i], as: UTF8.self))
                buffer = Data(buffer[buffer.index(after: i)...])
            }
            if buffer.count > Self.maxLine { buffer.removeAll() }
            return result
        }
        complete.forEach { continuation.yield($0) }
    }

    private func finishOutput() {
        let rest = lock.withLock { let r = buffer; buffer = Data(); return r }
        if !rest.isEmpty { continuation.yield(String(decoding: rest, as: UTF8.self)) }
        continuation.finish()
    }

    func write(_ data: Data) throws {
        do { try input.fileHandleForWriting.write(contentsOf: data) }
        catch { throw RelayError.clientFailed("The client closed its input.") }
    }
    func closeInput() { try? input.fileHandleForWriting.close() }

    var isRunning: Bool { process.isRunning }
    var errorText: String { lock.withLock { Redactor.redact(String(decoding: errorTail, as: UTF8.self)).trimmingCharacters(in: .whitespacesAndNewlines) } }

    func waitForExit() async -> Int32 {
        await withCheckedContinuation { c in
            let done: Int32? = lock.withLock {
                if let exit { return exit }
                exitWaiters.append(c)
                return nil
            }
            if let done { c.resume(returning: done) }
        }
    }

    /// Ask politely, then insist. Only ever signals the process started here.
    func stop() {
        guard process.isRunning else { return }
        process.interrupt()
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    }

    /// Run a short command and collect its output.
    static func capture(_ executable: String, _ arguments: [String], directory: String = NSHomeDirectory(), timeout: TimeInterval = 20) async throws -> (status: Int32, output: String, errors: String) {
        let child = ChildProcess(executable: executable, arguments: arguments, directory: directory)
        try child.start()
        child.closeInput()
        let watchdog = Task { try await Task.sleep(for: .seconds(timeout)); child.stop() }
        defer { watchdog.cancel() }
        var out = ""
        for await line in child.lines where out.count < 1_000_000 { out += line + "\n" }
        return (await child.waitForExit(), out, child.errorText)
    }
}
