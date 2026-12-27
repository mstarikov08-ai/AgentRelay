import Foundation

struct RPCError: Error { var code: Int; var message: String; var data: JSON }

/// Line-delimited JSON-RPC with a child process. Codex omits the version header; ACP requires it.
actor RPCConnection {
    enum Inbound: Sendable {
        case notification(String, JSON)
        case request(id: JSON, method: String, params: JSON)
        case closed(String)
    }

    private let child: ChildProcess
    private let versioned: Bool
    private var nextID = 0
    private var waiting: [Int: CheckedContinuation<JSON, Error>] = [:]
    private var closed: RelayError?
    private let onInbound: @Sendable (Inbound) async -> Void

    init(child: ChildProcess, versioned: Bool, onInbound: @escaping @Sendable (Inbound) async -> Void) {
        self.child = child; self.versioned = versioned; self.onInbound = onInbound
    }

    func start() throws {
        try child.start()
        Task { await self.read() }
    }

    private func read() async {
        for await line in child.lines {
            guard let m = try? JSON(parsing: Data(line.utf8)) else { continue }
            if let method = m["method"].string {
                if m["id"].isNull { await onInbound(.notification(method, m["params"])) }
                else { await onInbound(.request(id: m["id"], method: method, params: m["params"])) }
            } else if let id = m["id"].int, let c = waiting.removeValue(forKey: id) {
                let e = m["error"]
                if e.isNull { c.resume(returning: m["result"]) }
                else { c.resume(throwing: RPCError(code: e["code"].int ?? 0, message: e["message"].string ?? "", data: e["data"])) }
            }
        }
        _ = await child.waitForExit()
        let text = child.errorText
        let error = RelayError.clientFailed(text.isEmpty ? "The client closed the connection." : String(text.suffix(600)))
        closed = error
        waiting.values.forEach { $0.resume(throwing: error) }
        waiting = [:]
        await onInbound(.closed(text))
    }

    private func send(_ message: [String: JSON]) throws {
        if let closed { throw closed }
        var m = message
        if versioned { m["jsonrpc"] = "2.0" }
        try child.write(JSON.object(m).encoded() + Data("\n".utf8))
    }

    /// `timeout: nil` is for calls that last a whole turn; the coordinator times those.
    func request(_ method: String, _ params: JSON, timeout: TimeInterval? = 30) async throws -> JSON {
        nextID += 1
        let id = nextID
        try send(["id": .number(Double(id)), "method": .string(method), "params": params])
        let timer = timeout.map { t in Task { try await Task.sleep(for: .seconds(t)); self.expire(id) } }
        defer { timer?.cancel() }
        return try await withCheckedThrowingContinuation { waiting[id] = $0 }
    }

    private func expire(_ id: Int) { waiting.removeValue(forKey: id)?.resume(throwing: RelayError.timedOut) }

    func notify(_ method: String, _ params: JSON = [:]) throws { try send(["method": .string(method), "params": params]) }
    func reply(_ id: JSON, _ result: JSON) throws { try send(["id": id, "result": result]) }
    func refuse(_ id: JSON, _ message: String) throws {
        try send(["id": id, "error": ["code": -32601, "message": .string(message)]])
    }
    var isOpen: Bool { closed == nil && child.isRunning }
    nonisolated func stop() { child.closeInput(); child.stop() }
}
