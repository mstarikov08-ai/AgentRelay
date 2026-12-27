import Foundation

/// Google's Antigravity CLI in its documented headless mode. Google's terms name this as permitted use
/// of the unmodified client; they do not permit third-party use of the older Gemini CLI sign-in.
public actor AntigravityAdapter: ParticipantAdapter {
    private let programPath: String?
    private var child: ChildProcess?
    private var cancelled = false
    public init(programPath: String? = nil) { self.programPath = programPath }

    public func probe(folder: String) async -> Probe {
        guard let path = ClientLocator.find(.antigravity, chosen: programPath) else { return Probe(.unavailable(.notInstalled)) }
        async let version = ClientLocator.version(path)
        let availability: Availability
        do { _ = try await confirm(path, folder: folder); availability = .ready(plan: nil) }
        catch { availability = .unavailable(error as? RelayError ?? .clientFailed(error.localizedDescription)) }
        return Probe(availability, version: await version, programPath: path)
    }

    /// `agy login --status` exits 0 when signed in. `agy usage` exists only for Google sign-ins,
    /// not for Gemini API keys, so its success rules out paid API use.
    private func confirm(_ path: String, folder: String) async throws -> String {
        guard try await ChildProcess.capture(path, ["login", "--status"], directory: folder).status == 0 else { throw RelayError.signedOut }
        let usage = try await ChildProcess.capture(path, ["usage"], directory: folder)
        let text = usage.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard usage.status == 0, !text.isEmpty else { throw RelayError.notSubscription("API key?") }
        return text
    }

    /// The JSON fields are not documented, so the client's own text is shown unchanged.
    public func limits(folder: String) async -> LimitReport? {
        guard let path = ClientLocator.find(.antigravity, chosen: programPath), let text = try? await confirm(path, folder: folder) else { return nil }
        return LimitReport(windows: [], source: "Antigravity · agy usage", clientText: String(text.prefix(4_000)))
    }

    static func arguments(for p: Participant, prompt: String) -> [String] {
        var args = ["--output-format", "json"]
        if let s = p.sessionRef { args += ["--conversation", s] }
        if let m = p.model { args += ["--model", m] }
        return args + ["-p", prompt]
    }

    public func run(_ request: TurnRequest, emit: @escaping @Sendable (TurnEvent) -> Void) async throws -> TurnResult {
        cancelled = false
        guard let path = ClientLocator.find(.antigravity, chosen: programPath) else { throw RelayError.notInstalled }
        _ = try await confirm(path, folder: request.folder)
        if cancelled { throw RelayError.cancelled }
        let child = ChildProcess(executable: path, arguments: Self.arguments(for: request.participant, prompt: request.prompt), directory: request.folder)
        self.child = child
        defer { self.child = nil }
        try child.start()
        child.closeInput()
        var out = ""
        for await line in child.lines { out += line + "\n" }
        _ = await child.waitForExit()
        if cancelled { throw RelayError.cancelled }
        guard let json = try? JSON(parsing: Data(out.utf8)), let status = json["status"].string else {
            if child.errorText.lowercased().contains("authentication required") { throw RelayError.signedOut }
            throw RelayError.clientFailed(child.errorText.isEmpty ? "agy returned no result." : child.errorText)
        }
        if let id = json["conversation_id"].string { emit(.session(id)) }
        guard status == "SUCCESS" else { throw RelayError.clientFailed("agy: \(status) \(json["error"].string ?? "")") }
        return TurnResult(text: json["response"].string ?? "")
    }

    public func cancel() { cancelled = true; child?.stop() }
}

/// The owner carries the message to another app and brings the answer back. Nothing is automated.
public actor ManualAdapter: ParticipantAdapter {
    private var waiting: CheckedContinuation<String, Error>?
    public init() {}
    public func probe(folder: String) async -> Probe { Probe(.manual) }
    public func run(_ request: TurnRequest, emit: @escaping @Sendable (TurnEvent) -> Void) async throws -> TurnResult {
        emit(.manualPrompt(request.prompt))
        return TurnResult(text: try await withCheckedThrowingContinuation { waiting = $0 })
    }
    public func submitManualReply(_ text: String) { waiting?.resume(returning: text); waiting = nil }
    public func cancel() { waiting?.resume(throwing: RelayError.cancelled); waiting = nil }
}

public enum AdapterFactory {
    public static func make(_ p: Participant) -> any ParticipantAdapter {
        switch p.kind {
        case .claudeCode: ClaudeAdapter(programPath: p.programPath)
        case .codex: CodexAdapter(programPath: p.programPath)
        case .antigravity: AntigravityAdapter(programPath: p.programPath)
        case .grok, .acp: ACPAdapter(kind: p.kind, programPath: p.programPath, arguments: p.arguments)
        case .manual: ManualAdapter()
        }
    }
}
