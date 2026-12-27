import Foundation

/// A client for the open Agent Client Protocol, version 1, over stdio.
/// Used for Grok (`grok agent stdio`) and for any ACP program the owner picks.
public actor ACPAdapter: ParticipantAdapter {
    private let kind: ProviderKind
    private let programPath: String?
    private let arguments: [String]
    private var rpc: RPCConnection?
    private var folder: String?
    private var capabilities: JSON = .null
    private var signInMethods: [String] = []
    private var session: String?
    private var emit: (@Sendable (TurnEvent) -> Void)?
    private var text = ""
    private var replaying = false
    private var running = false
    private var cancelled = false
    private var approvals: [String: (id: JSON, options: [JSON])] = [:]

    public init(kind: ProviderKind, programPath: String?, arguments: [String]) {
        self.kind = kind; self.programPath = programPath
        self.arguments = kind == .grok ? ["agent", "stdio"] : arguments
    }

    private func connect(folder: String) async throws -> RPCConnection {
        if let rpc, await rpc.isOpen, self.folder == folder { return rpc }
        rpc?.stop()
        guard let path = ClientLocator.find(kind, chosen: programPath) else { throw RelayError.notInstalled }
        if ClientLocator.isDisallowedACPProgram(path) { throw RelayError.clientFailed("Google does not allow third-party apps to use the Gemini CLI sign-in.") }
        let child = ChildProcess(executable: path, arguments: arguments, directory: folder)
        let rpc = RPCConnection(child: child, versioned: true) { [weak self] in await self?.receive($0) }
        try await rpc.start()
        self.rpc = rpc; self.folder = folder; session = nil
        // No file or terminal service is offered: the program only gets what it already has.
        let hello = try await call(rpc, "initialize", [
            "protocolVersion": 1,
            "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false],
            "clientInfo": ["name": "agentrelay_local", "title": "AgentRelay", "version": "1.0.0"],
        ])
        guard hello["protocolVersion"].int == 1 else { rpc.stop(); throw RelayError.protocolMismatch("ACP \(hello["protocolVersion"].int ?? 0)") }
        capabilities = hello["agentCapabilities"]
        signInMethods = hello["authMethods"].array.compactMap { $0["id"].string }
        if kind == .grok {
            // The stored sign-in only. `xai.api_key` would mean paid API use.
            guard signInMethods.contains("cached_token") else { throw RelayError.signedOut }
            _ = try await call(rpc, "authenticate", ["methodId": "cached_token", "_meta": ["headless": true]])
        }
        return rpc
    }

    private func call(_ rpc: RPCConnection, _ method: String, _ params: JSON, timeout: TimeInterval? = 30) async throws -> JSON {
        do { return try await rpc.request(method, params, timeout: timeout) }
        catch let e as RPCError { throw e.code == -32000 ? RelayError.signedOut : RelayError.clientFailed("\(method): \(e.message)") }
    }

    public func probe(folder: String) async -> Probe {
        guard let path = ClientLocator.find(kind, chosen: programPath) else { return Probe(.unavailable(.notInstalled)) }
        do {
            let rpc = try await connect(folder: folder)
            if !capabilities["auth"]["status"].isNull,
               try await call(rpc, "auth/status", [:])["state"].string == "unauthenticated" { throw RelayError.signedOut }
            return Probe(.unverified, programPath: path)
        } catch {
            return Probe(.unavailable(error as? RelayError ?? .clientFailed(error.localizedDescription)), programPath: path)
        }
    }

    public func run(_ request: TurnRequest, emit: @escaping @Sendable (TurnEvent) -> Void) async throws -> TurnResult {
        cancelled = false
        let rpc = try await connect(folder: request.folder)
        self.emit = emit; text = ""; running = true
        defer { self.emit = nil; running = false; approvals = [:] }

        let place: [String: JSON] = ["cwd": .string(request.folder), "mcpServers": []]
        if session == nil, let saved = request.participant.sessionRef, capabilities["loadSession"].bool == true {
            replaying = true
            defer { replaying = false }
            if (try? await call(rpc, "session/load", .object(place.merging(["sessionId": .string(saved)]) { $1 }))) != nil { session = saved }
        }
        if session == nil {
            guard let id = try await call(rpc, "session/new", .object(place))["sessionId"].string else { throw RelayError.protocolMismatch("session/new") }
            session = id
        }
        emit(.session(session!))
        if cancelled { throw RelayError.cancelled }

        let r = try await call(rpc, "session/prompt", ["sessionId": .string(session!), "prompt": [["type": "text", "text": .string(request.prompt)]]], timeout: nil)
        switch r["stopReason"].string {
        case "end_turn", "max_tokens", "max_turn_requests": return TurnResult(text: text)
        case "cancelled": throw RelayError.cancelled
        case let other: throw RelayError.clientFailed(other ?? "no stop reason")
        }
    }

    private func receive(_ message: RPCConnection.Inbound) async {
        switch message {
        case .closed: session = nil
        case .notification("session/update", let p):
            guard !replaying else { return }
            let u = p["update"]
            switch u["sessionUpdate"].string {
            case "agent_message_chunk": if let t = u["content"]["text"].string { text += t; emit?(.text(t)) }
            case "tool_call": if let t = u["title"].string { emit?(.activity(t)) }
            default: break
            }
        case .notification: break
        case .request(let id, "session/request_permission", let p):
            let key = String(decoding: id.encoded(), as: UTF8.self)
            guard let emit, !cancelled else { try? await rpc?.reply(id, ["outcome": ["outcome": "cancelled"]]); return }
            approvals[key] = (id, p["options"].array)
            let call = p["toolCall"]
            let input = call["rawInput"].isNull ? nil : String(decoding: call["rawInput"].encoded(), as: UTF8.self)
            let paths = call["locations"].array.compactMap { $0["path"].string }.joined(separator: "\n")
            emit(.approval(ApprovalRequest(id: key, subject: .tool, detail: [call["title"].string, input, paths].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))))
        case .request(let id, let method, _): try? await rpc?.refuse(id, "AgentRelay does not provide \(method)")
        }
    }

    public func resolve(approval id: String, _ decision: ApprovalDecision) async {
        guard let a = approvals.removeValue(forKey: id) else { return }
        // Only single-use choices are ever sent. "Always" rules stay in the client's own app.
        let wanted = decision == .allowOnce ? "allow_once" : "reject_once"
        let option = a.options.first { $0["kind"].string == wanted }?["optionId"].string
        try? await rpc?.reply(a.id, option.map { ["outcome": ["outcome": "selected", "optionId": .string($0)]] } ?? ["outcome": ["outcome": "cancelled"]])
        emit?(.approvalClosed(id))
    }

    public func cancel() async {
        cancelled = true
        guard running, let rpc else { return }
        if let session { try? await rpc.notify("session/cancel", ["sessionId": .string(session)]) }
        for a in approvals.values { try? await rpc.reply(a.id, ["outcome": ["outcome": "cancelled"]]) }
        approvals = [:]
        try? await Task.sleep(for: .seconds(3))
        if running, cancelled { rpc.stop() }
    }

    public func shutdown() async { cancelled = true; rpc?.stop(); rpc = nil }
}
