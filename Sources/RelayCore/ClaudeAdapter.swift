import Foundation

/// Runs the installed, unmodified Claude Code in its documented print mode.
/// The client signs in by itself; this code never sees a credential.
public actor ClaudeAdapter: ParticipantAdapter {
    private let programPath: String?
    private var child: ChildProcess?
    private var cancelled = false
    private var lastCheck: (date: Date, folder: String, probe: Probe)?

    public init(programPath: String? = nil) { self.programPath = programPath }

    /// Aliases and effort levels from the Claude Code CLI reference and `claude --help`.
    static let models: [ModelOption] = [("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku"), ("fable", "Fable")]
        .map { ModelOption(id: $0.0, name: $0.1, efforts: ["low", "medium", "high", "xhigh", "max"]) }

    public func probe(folder: String) async -> Probe {
        guard let path = ClientLocator.find(.claudeCode, chosen: programPath) else { return Probe(.unavailable(.notInstalled)) }
        async let version = ClientLocator.version(path)
        let availability: Availability
        do {
            // Run in the project folder: its settings could select another billing method.
            let r = try await ChildProcess.capture(path, ["auth", "status"], directory: folder)
            let status = try? JSON(parsing: Data(r.output.utf8))
            switch status?["authMethod"].string {
            case "claude.ai" where status?["loggedIn"].bool != false: availability = .ready(plan: status?["subscriptionType"].string)
            case "none": availability = .unavailable(.signedOut)
            case let other?: availability = .unavailable(status?["loggedIn"].bool == false ? .signedOut : .notSubscription(other))
            case nil: availability = .unavailable(r.status == 1 ? .signedOut : .protocolMismatch("claude auth status"))
            }
        } catch { availability = .unavailable(error as? RelayError ?? .clientFailed(error.localizedDescription)) }
        let probe = Probe(availability, version: await version, programPath: path, models: Self.models)
        lastCheck = (Date(), folder, probe)
        return probe
    }

    /// Documented ceilings: a few sub-agents at once, and none that start their own.
    static func environment() -> [String: String] {
        ClientEnvironment.make().merging(["CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS": "\(Bounds.helpers)", "CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH": "1"]) { $1 }
    }

    static func arguments(for p: Participant, newSession: String) -> [String] {
        var args = ["-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                    // Never looser than the client's normal prompting, whatever its saved default is.
                    "--permission-mode", "default"]
        args += p.sessionRef.map { ["--resume", $0] } ?? ["--session-id", newSession]
        if let m = p.model { args += ["--model", m] }
        if let e = p.effort { args += ["--effort", e] }
        switch p.access {
        case .talk: args += ["--strict-mcp-config", "--setting-sources", "user", "--tools", ""]
        case .read:
            args += ["--strict-mcp-config", "--setting-sources", "user", "--tools", p.usesHelpers ? "Read,Grep,Glob,Task" : "Read,Grep,Glob",
                     // Said twice on purpose: this also binds every sub-agent.
                     "--disallowedTools", "Bash,Edit,Write,NotebookEdit,WebFetch,WebSearch"]
        default: if !p.usesHelpers { args += ["--disallowedTools", "Task,Agent"] }
        }
        return args
    }

    public func run(_ request: TurnRequest, emit: @escaping @Sendable (TurnEvent) -> Void) async throws -> TurnResult {
        cancelled = false
        var probe = lastCheck.flatMap { $0.folder == request.folder && Date().timeIntervalSince($0.date) < 60 ? $0.probe : nil }
        if probe == nil { probe = await self.probe(folder: request.folder) }
        if case .unavailable(let e) = probe!.availability { throw e }
        guard let path = probe!.programPath else { throw RelayError.notInstalled }
        if cancelled { throw RelayError.cancelled }

        let session = UUID().uuidString.lowercased()
        let child = ChildProcess(executable: path, arguments: Self.arguments(for: request.participant, newSession: session), directory: request.folder, environment: Self.environment())
        self.child = child
        defer { self.child = nil }
        try child.start()
        try child.write(Data(request.prompt.utf8))
        child.closeInput()

        var parser = ClaudeStreamParser()
        for await line in child.lines {
            guard let json = try? JSON(parsing: Data(line.utf8)) else { continue }
            do { try parser.consume(json, emit: emit) } catch { child.stop(); lastCheck = nil; throw error }
        }
        let status = await child.waitForExit()
        if cancelled { throw RelayError.cancelled }
        do { return try parser.finish(exitStatus: status, errorText: child.errorText) }
        catch { lastCheck = nil; throw error }
    }

    public func cancel() { cancelled = true; child?.stop() }
}

/// Interprets the documented stream-json messages.
struct ClaudeStreamParser {
    private var result: JSON?
    private var apiError: String?
    private var limitReset: Date?
    private var limitReached = false
    static let source = "Claude Code · rate_limit_event"

    /// The reset unit is not stated in the docs, so only a plausible Unix time is shown.
    static func plausibleDate(_ json: JSON) -> Date? {
        guard let t = json.double, t > 1_700_000_000, t < 4_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: t)
    }

    mutating func consume(_ json: JSON, emit: (TurnEvent) -> Void) throws {
        switch json["type"].string {
        case "system":
            switch json["subtype"].string {
            case "init":
                // "none" means no API key is in use: the claude.ai sign-in applies.
                if let source = json["apiKeySource"].string, source != "none" { throw RelayError.notSubscription(source) }
                if let id = json["session_id"].string { emit(.session(id)) }
                if let m = json["model"].string { emit(.model(m)) }
            case "task_started" where json["task_type"].string == "local_agent" || !json["subagent_type"].isNull:
                if let id = json["task_id"].string { emit(.helper(id: id, label: json["description"].string ?? json["subagent_type"].string, state: .working)) }
            case "task_notification":
                if let id = json["task_id"].string { emit(.helper(id: id, label: nil, state: json["status"].string == "completed" ? .done : .failed)) }
            case "api_retry":
                emit(.activity("\(json["error"].string ?? "retry") · \(json["attempt"].int ?? 1)/\(json["max_retries"].int ?? 1)"))
            default: break
            }
        case "stream_event":
            let e = json["event"]
            if e["delta"]["type"].string == "text_delta", json["parent_tool_use_id"].isNull, let t = e["delta"]["text"].string { emit(.text(t)) }
            if e["type"].string == "content_block_start", e["content_block"]["type"].string == "tool_use", let n = e["content_block"]["name"].string { emit(.activity(n)) }
        case "assistant":
            if let e = json["error"].string { apiError = e }
        case "rate_limit_event":
            let info = json["rate_limit_info"]
            let status = info["status"].string
            let reset = Self.plausibleDate(info["resetsAt"])
            limitReached = status == "rejected" || info["errorCode"].string == "credits_required"
            limitReset = reset
            // `utilization` is not shown: its unit is not documented.
            emit(.limits(LimitReport(windows: reset == nil ? [] : [LimitWindow(name: info["rateLimitType"].string, resetsAt: reset)],
                                     status: status, source: Self.source, reached: limitReached)))
        case "result": result = json
        default: break
        }
    }

    func finish(exitStatus: Int32, errorText: String) throws -> TurnResult {
        guard let result else {
            throw RelayError.clientFailed(errorText.isEmpty ? "Claude Code exited with status \(exitStatus) and no result." : errorText)
        }
        if result["is_error"].bool == true || result["subtype"].string != "success" {
            let message = result["result"].string ?? result["errors"].array.compactMap(\.string).joined(separator: "\n")
            if limitReached || apiError == "rate_limit" || apiError == "billing_error" { throw RelayError.limitReached(resetsAt: limitReset) }
            if apiError == "authentication_failed" { throw RelayError.signInRefused(message) }
            throw RelayError.clientFailed(message.isEmpty ? (apiError ?? "unknown") : message)
        }
        var usage = RunUsage(turns: 1)
        let perModel = result["modelUsage"].object.values
        if perModel.isEmpty {
            let u = result["usage"]
            usage.input = (u["input_tokens"].int ?? 0) + (u["cache_creation_input_tokens"].int ?? 0)
            usage.cached = u["cache_read_input_tokens"].int ?? 0
            usage.output = u["output_tokens"].int ?? 0
        }
        for m in perModel {
            usage.input += (m["inputTokens"].int ?? 0) + (m["cacheCreationInputTokens"].int ?? 0)
            usage.cached += m["cacheReadInputTokens"].int ?? 0
            usage.output += m["outputTokens"].int ?? 0
        }
        let blocked = result["permission_denials"].array.map { d in
            let input = d["tool_input"]
            let detail = input["command"].string ?? input["file_path"].string ?? input["url"].string
            return [d["tool_name"].string ?? "?", detail].compactMap { $0 }.joined(separator: ": ")
        }
        return TurnResult(text: result["result"].string ?? "", usage: usage, blockedActions: blocked)
    }
}
