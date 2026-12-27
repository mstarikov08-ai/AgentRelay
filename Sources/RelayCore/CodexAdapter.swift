import Foundation

/// Speaks the documented `codex app-server` protocol over stdio with the installed Codex client.
public actor CodexAdapter: ParticipantAdapter {
    private let programPath: String?
    private var rpc: RPCConnection?
    private var folder: String?
    private var loadedThread: String?
    private var turnID: String?
    private var emit: (@Sendable (TurnEvent) -> Void)?
    private var turnEnd: CheckedContinuation<JSON, Error>?
    private var earlyEnd: Result<JSON, Error>?
    private var running = false
    private var cancelled = false
    private var approvals: [String: (rpcID: JSON, method: String, params: JSON)] = [:]
    private var fileChanges: [String: String] = [:]
    private var answers: [(phase: String?, text: String)] = []
    private var usage: RunUsage?
    /// Sub-agent threads of the current turn, with the turn each one is on.
    private var helpers: [String: String?] = [:]
    static let source = "Codex · account/rateLimits/read"

    public init(programPath: String? = nil) { self.programPath = programPath }

    private func connect(folder: String) async throws -> RPCConnection {
        if let rpc, await rpc.isOpen, self.folder == folder { return rpc }
        rpc?.stop()
        guard let path = ClientLocator.find(.codex, chosen: programPath) else { throw RelayError.notInstalled }
        let child = ChildProcess(executable: path, arguments: ["app-server"], directory: folder)
        let rpc = RPCConnection(child: child, versioned: false) { [weak self] in await self?.receive($0) }
        try await rpc.start()
        self.rpc = rpc; self.folder = folder; loadedThread = nil
        _ = try await call(rpc, "initialize", ["clientInfo": ["name": "agentrelay_local", "title": "AgentRelay", "version": "1.0.0"]])
        try await rpc.notify("initialized")
        return rpc
    }

    private func call(_ rpc: RPCConnection, _ method: String, _ params: JSON) async throws -> JSON {
        do { return try await rpc.request(method, params) }
        catch let e as RPCError { throw RelayError.clientFailed("\(method): \(e.message)") }
    }

    private func signIn(_ rpc: RPCConnection) async throws -> String? {
        let account = try await call(rpc, "account/read", ["refreshToken": false])["account"]
        switch account["type"].string {
        case "chatgpt": return account["planType"].string
        case nil: throw RelayError.signedOut
        case let other?: throw RelayError.notSubscription(other)
        }
    }

    public func probe(folder: String) async -> Probe {
        guard let path = ClientLocator.find(.codex, chosen: programPath) else { return Probe(.unavailable(.notInstalled)) }
        async let version = ClientLocator.version(path)
        do {
            let rpc = try await connect(folder: folder)
            let plan = try await signIn(rpc)
            let list = try await call(rpc, "model/list", ["limit": 50, "includeHidden": false])
            let models = list["data"].array.compactMap { m -> ModelOption? in
                guard let id = m["model"].string ?? m["id"].string, m["hidden"].bool != true else { return nil }
                return ModelOption(id: id, name: m["displayName"].string ?? id,
                                   efforts: m["supportedReasoningEfforts"].array.compactMap { $0["reasoningEffort"].string },
                                   isDefault: m["isDefault"].bool ?? false)
            }
            return Probe(.ready(plan: plan), version: await version, programPath: path, models: models)
        } catch {
            return Probe(.unavailable(error as? RelayError ?? .clientFailed(error.localizedDescription)), version: await version, programPath: path)
        }
    }

    static func report(_ json: JSON) -> LimitReport {
        let r = json["rateLimits"]
        // Only the windows that apply to ordinary use; other buckets keep their own names.
        var buckets: [(String?, JSON)] = [(r["limitName"].string, r)]
        for (id, b) in json["rateLimitsByLimitId"].object.sorted(by: { $0.key < $1.key }) where id != r["limitId"].string {
            buckets.append((b["limitName"].string ?? id, b))
        }
        let windows = buckets.flatMap { name, b in
            [b["primary"], b["secondary"]].filter { !$0.isNull }.map {
                LimitWindow(name: name, minutes: $0["windowDurationMins"].int, usedPercent: $0["usedPercent"].int,
                            resetsAt: $0["resetsAt"].double.map(Date.init(timeIntervalSince1970:)))
            }
        }
        let main = [r["primary"], r["secondary"]]
        let reached = json["ordinaryUsageAllowed"].bool == false || !r["rateLimitReachedType"].isNull
            || main.contains { ($0["usedPercent"].int ?? 0) >= 100 }
        return LimitReport(windows: windows, status: r["rateLimitReachedType"].string, plan: r["planType"].string, source: source, reached: reached)
    }

    public func limits(folder: String) async -> LimitReport? {
        guard let rpc = try? await connect(folder: folder), (try? await signIn(rpc)) != nil,
              let json = try? await call(rpc, "account/rateLimits/read", loadedThread.map { ["threadId": .string($0)] } ?? .null) else { return nil }
        return Self.report(json)
    }

    static func threadParams(_ p: Participant, folder: String) -> [String: JSON] {
        var params: [String: JSON] = [
            "cwd": .string(folder),
            "sandbox": p.access == .work ? "workspace-write" : "read-only",
            "approvalPolicy": "on-request",
            // Approvals always come to the person, never to an automatic reviewer.
            "approvalsReviewer": "user",
        ]
        if let m = p.model { params["model"] = .string(m) }
        // Sub-agents inherit this sandbox and these approvals; Codex documents both.
        params["config"] = p.usesHelpers ? ["agents.enabled": true, "agents.max_concurrent_threads_per_session": .number(Double(Bounds.helpers))] : ["agents.enabled": false]
        return params
    }

    static func turnParams(_ p: Participant, thread: String, folder: String, prompt: String) -> JSON {
        var params: [String: JSON] = [
            "threadId": .string(thread),
            "input": [["type": "text", "text": .string(prompt)]],
            "cwd": .string(folder),
            "approvalPolicy": "on-request",
            "approvalsReviewer": "user",
            "sandboxPolicy": p.access == .work
                ? ["type": "workspaceWrite", "writableRoots": [.string(folder)], "networkAccess": false]
                : ["type": "readOnly", "networkAccess": false],
        ]
        if let m = p.model { params["model"] = .string(m) }
        if let e = p.effort { params["effort"] = .string(e) }
        return .object(params)
    }

    public func run(_ request: TurnRequest, emit: @escaping @Sendable (TurnEvent) -> Void) async throws -> TurnResult {
        cancelled = false
        let p = request.participant
        let rpc = try await connect(folder: request.folder)
        _ = try await signIn(rpc)
        var thread = p.sessionRef
        if thread == nil || loadedThread != thread {
            var params = Self.threadParams(p, folder: request.folder)
            if let thread { params["threadId"] = .string(thread) }
            let r = try await call(rpc, thread == nil ? "thread/start" : "thread/resume", .object(params))
            if let provider = r["modelProvider"].string ?? r["thread"]["modelProvider"].string, provider != "openai" {
                throw RelayError.notSubscription(provider)
            }
            guard let id = r["thread"]["id"].string else { throw RelayError.protocolMismatch("thread/start") }
            thread = id; loadedThread = id
            emit(.session(id))
            if let m = r["model"].string { emit(.model(m)) }
        }
        if let m = p.model { emit(.model(m)) }

        // Asked on this participant's own connection, for this thread, just before sending.
        // Stops before the plan's included use runs out, so credits are never spent silently.
        if let json = try? await call(rpc, "account/rateLimits/read", ["threadId": .string(thread!)]) {
            let report = Self.report(json)
            emit(.limits(report))
            if report.reached { throw RelayError.limitReached(resetsAt: report.windows.filter { ($0.usedPercent ?? 0) >= 100 }.compactMap(\.resetsAt).max()) }
        }
        if cancelled { throw RelayError.cancelled }

        self.emit = emit
        answers = []; usage = nil; helpers = [:]; earlyEnd = nil; fileChanges = [:]; running = true
        defer { self.emit = nil; running = false; turnID = nil; approvals = [:] }
        let started = try await call(rpc, "turn/start", Self.turnParams(p, thread: thread!, folder: request.folder, prompt: request.prompt))
        turnID = started["turn"]["id"].string
        if cancelled { await interrupt() }

        let turn: JSON = try await withCheckedThrowingContinuation { c in
            if let earlyEnd { c.resume(with: earlyEnd) } else { turnEnd = c }
        }
        await stopHelpers()
        switch turn["status"].string {
        case "completed":
            let final = answers.filter { $0.phase != "commentary" }
            return TurnResult(text: (final.isEmpty ? answers : final).map(\.text).joined(separator: "\n\n"), usage: usage)
        case "interrupted": throw RelayError.cancelled
        default: throw Self.failure(turn["error"])
        }
    }

    static func failure(_ error: JSON) -> RelayError {
        let limits: Set<String> = ["usageLimitExceeded", "rateLimitExceeded", "sessionBudgetExceeded", "apiKeySpendLimitExceeded",
                                   "projectSpendLimitExceeded", "organizationSpendLimitExceeded", "gatewaySpendLimitExceeded"]
        let info = error["codexErrorInfo"].string
        if let info, limits.contains(info) { return .limitReached(resetsAt: nil) }
        if info == "unauthorized" { return .signInRefused(error["message"].string ?? "unauthorized") }
        return .clientFailed(error["message"].string ?? info ?? "unknown")
    }

    private func addUsage(_ p: JSON) {
        let u = p["tokenUsage"]["last"]
        let cached = u["cachedInputTokens"].int ?? 0
        usage = (usage ?? RunUsage(turns: 1)) + RunUsage(input: max(0, (u["inputTokens"].int ?? 0) - cached), cached: cached, output: u["outputTokens"].int ?? 0)
    }

    /// Nothing may keep running unseen once the turn is over or stopped.
    private func stopHelpers() async {
        guard let rpc else { return }
        for case (let thread, let turn?) in helpers { _ = try? await rpc.request("turn/interrupt", ["threadId": .string(thread), "turnId": .string(turn)], timeout: 5) }
        helpers = [:]
    }

    private func finish(_ result: Result<JSON, Error>) {
        guard running else { return }
        if let c = turnEnd { turnEnd = nil; c.resume(with: result) } else { earlyEnd = result }
    }

    private func receive(_ message: RPCConnection.Inbound) async {
        switch message {
        case .closed(let text):
            loadedThread = nil
            finish(.failure(cancelled ? RelayError.cancelled : RelayError.clientFailed(text.isEmpty ? "Codex closed the connection." : text)))
        case .notification(let method, let p):
            if let t = p["threadId"].string, let loadedThread, t != loadedThread {
                // A sub-agent's words stay between it and its parent. Its turn and its tokens are noted.
                guard helpers.keys.contains(t) else { return }
                if method == "turn/started" { helpers[t] = p["turn"]["id"].string }
                if method == "turn/completed" { helpers[t] = .some(nil) }
                if method == "thread/tokenUsage/updated" { addUsage(p) }
                return
            }
            switch method {
            case "turn/started": turnID = p["turn"]["id"].string
            case "item/agentMessage/delta": if let d = p["delta"].string { emit?(.text(d)) }
            case "item/started":
                let item = p["item"]
                switch item["type"].string {
                case "subAgentActivity":
                    guard let id = item["agentThreadId"].string else { break }
                    switch item["kind"].string {
                    case "started":
                        if !helpers.keys.contains(id) { helpers[id] = .some(nil) }
                        emit?(.helper(id: id, label: item["agentPath"].string?.split(separator: "/").last.map(String.init), state: .working))
                    case "completed": emit?(.helper(id: id, label: nil, state: .done))
                    case "interrupted": emit?(.helper(id: id, label: nil, state: .failed))
                    default: break
                    }
                case "commandExecution": emit?(.activity(item["command"].string ?? "command"))
                case "fileChange":
                    let paths = item["changes"].array.compactMap { $0["path"].string }.joined(separator: "\n")
                    if let id = item["id"].string { fileChanges[id] = paths }
                    emit?(.activity(paths))
                default: break
                }
            case "item/completed":
                if p["item"]["type"].string == "agentMessage", let t = p["item"]["text"].string {
                    answers.append((p["item"]["phase"].string, t))
                }
            case "thread/tokenUsage/updated":
                addUsage(p)
            case "account/rateLimits/updated":
                emit?(.limits(Self.report(p)))
            case "serverRequest/resolved":
                let id = String(decoding: p["requestId"].encoded(), as: UTF8.self)
                if approvals.removeValue(forKey: id) != nil { emit?(.approvalClosed(id)) }
            case "turn/completed": finish(.success(p["turn"]))
            default: break
            }
        case .request(let id, let method, let p):
            let key = String(decoding: id.encoded(), as: UTF8.self)
            let ask: ApprovalRequest?
            switch method {
            case "item/commandExecution/requestApproval":
                var detail = p["command"].string ?? ""
                if let host = p["networkApprovalContext"]["host"].string { detail += (detail.isEmpty ? "" : "\n") + "→ \(host)" }
                ask = ApprovalRequest(id: key, subject: .command, detail: detail, reason: p["reason"].string, folder: p["cwd"].string)
            case "item/fileChange/requestApproval":
                let paths = p["itemId"].string.flatMap { fileChanges[$0] } ?? ""
                ask = ApprovalRequest(id: key, subject: .files, detail: [paths, p["grantRoot"].string].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"), reason: p["reason"].string)
            case "item/permissions/requestApproval":
                ask = ApprovalRequest(id: key, subject: .permissions, detail: String(decoding: p["permissions"].encoded(), as: UTF8.self), reason: p["reason"].string, folder: p["cwd"].string)
            default: ask = nil
            }
            if let ask, emit != nil {
                approvals[key] = (id, method, p)
                emit?(.approval(ask))
            } else if method == "mcpServer/elicitation/request" {
                try? await rpc?.reply(id, ["action": "decline", "content": .null])
            } else {
                // Includes token refresh and attestation, which this app must never answer.
                try? await rpc?.refuse(id, "AgentRelay does not handle \(method)")
            }
        }
    }

    public func resolve(approval id: String, _ decision: ApprovalDecision) async {
        guard let a = approvals.removeValue(forKey: id) else { return }
        let allow = decision == .allowOnce
        let result: JSON = a.method == "item/permissions/requestApproval"
            ? ["permissions": allow ? .object(a.params["permissions"].object.filter { !$0.value.isNull }) : [:], "scope": "turn"]
            : ["decision": allow ? "accept" : "decline"]
        try? await rpc?.reply(a.rpcID, result)
        emit?(.approvalClosed(id))
    }

    private func interrupt() async {
        guard let rpc, let loadedThread, let turnID else { return }
        _ = try? await rpc.request("turn/interrupt", ["threadId": .string(loadedThread), "turnId": .string(turnID)], timeout: 5)
    }

    public func cancel() async {
        cancelled = true
        guard running else { return }
        for a in approvals.values where a.method != "item/permissions/requestApproval" { try? await rpc?.reply(a.rpcID, ["decision": "cancel"]) }
        approvals = [:]
        await stopHelpers()
        await interrupt()
        // If the client does not confirm, close it rather than leave a turn running unseen.
        try? await Task.sleep(for: .seconds(3))
        if running, cancelled { rpc?.stop() }
    }

    public func shutdown() async { cancelled = true; rpc?.stop(); rpc = nil }
}
