// A test-only stand-in that speaks the three client protocols. It contacts nothing.
// Behaviour comes from a `scenario` file in the working directory, because clients get a stripped environment.
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
let scenario = ((try? String(contentsOfFile: "scenario", encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
let program = URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent

func log(_ s: String) {
    let line = Data((s + "\n").utf8)
    if let h = FileHandle(forWritingAtPath: "log") { h.seekToEndOfFile(); h.write(line); try? h.close() }
    else { try? line.write(to: URL(fileURLWithPath: "log")) }
}
func emit(_ o: [String: Any]) {
    print(String(decoding: try! JSONSerialization.data(withJSONObject: o), as: UTF8.self))
}
func readObject() -> [String: Any]? {
    while let l = readLine() { if let o = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any] { return o } }
    return nil
}

log("args " + args.joined(separator: "\u{1f}"))
log("env " + ProcessInfo.processInfo.environment.keys.sorted().joined(separator: ","))

if args == ["--version"] { print("9.9.9 (fake \(program))"); exit(0) }

// MARK: sign-in
if args == ["auth", "login"] || args == ["login"] {
    print("https://example.invalid/one-time-address")
    if scenario == "loginfails" { FileHandle.standardError.write(Data("sign-in was declined\n".utf8)); exit(1) }
    if scenario != "loginquiet" { print("Login successful.") }
    exit(0)
}

// MARK: claude
if args == ["auth", "status"] {
    switch scenario {
    case "apikey": print(#"{"loggedIn":true,"authMethod":"api_key"}"#)
    case "signedout": print(#"{"loggedIn":false,"authMethod":"none"}"#); exit(1)
    default: print(#"{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"pro"}"#)
    }
    exit(0)
}
if args.first == "-p" {
    let prompt = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    log("prompt \(prompt.count)")
    emit(["type": "system", "subtype": "init", "session_id": "s-1", "model": "fake-model", "apiKeySource": scenario == "lateapikey" ? "ANTHROPIC_API_KEY" : "none"])
    if scenario == "hang" { sleep(60) }
    if scenario == "revoked" {
        emit(["type": "assistant", "error": "authentication_failed", "message": [:] as [String: Any]])
        emit(["type": "result", "subtype": "success", "is_error": true, "result": "401 access token has been revoked"])
        exit(1)
    }
    if scenario == "limit" {
        emit(["type": "rate_limit_event", "rate_limit_info": ["status": "rejected", "resetsAt": 1_900_000_000]])
        emit(["type": "assistant", "error": "rate_limit", "message": [:] as [String: Any]])
        emit(["type": "result", "subtype": "success", "is_error": true, "result": "limit"])
        exit(1)
    }
    if scenario == "helpers" {
        emit(["type": "system", "subtype": "task_started", "task_id": "t1", "task_type": "local_agent", "description": "Read the notes"])
        emit(["type": "system", "subtype": "task_started", "task_id": "t2", "task_type": "local_agent", "description": "Check the plan"])
        emit(["type": "system", "subtype": "task_started", "task_id": "b1", "task_type": "local_bash", "description": "not a sub-agent"])
        emit(["type": "system", "subtype": "task_notification", "task_id": "t1", "status": "completed"])
        emit(["type": "system", "subtype": "task_notification", "task_id": "t2", "status": "failed"])
    }
    for t in ["Hello ", "from ", "fake"] { emit(["type": "stream_event", "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": t]]]) }
    emit(["type": "result", "subtype": "success", "is_error": false, "result": "Hello from fake",
          "modelUsage": ["m": ["inputTokens": 10, "outputTokens": 3, "cacheReadInputTokens": 5, "cacheCreationInputTokens": 2]],
          "permission_denials": scenario == "denied" ? [["tool_name": "Bash", "tool_use_id": "t", "tool_input": ["command": "make deploy"]]] : []])
    exit(0)
}

// MARK: codex app-server (no version header on the wire)
if args == ["app-server"] {
    let limitUsed = scenario == "limit" ? 100 : 25
    while let m = readObject() {
        guard let method = m["method"] as? String else { log("reply \(m["result"] ?? "")")
            // The answer to the approval request below.
            let ok = ((m["result"] as? [String: Any])?["decision"] as? String) ?? "none"
            emit(["method": "serverRequest/resolved", "params": ["threadId": "th", "requestId": 900]])
            emit(["method": "item/completed", "params": ["threadId": "th", "turnId": "tu", "item": ["type": "agentMessage", "id": "a", "text": "decision: \(ok)"]]])
            emit(["method": "turn/completed", "params": ["threadId": "th", "turn": ["id": "tu", "status": "completed"]]])
            continue
        }
        let id = m["id"] ?? 0
        let p = m["params"] as? [String: Any] ?? [:]
        log("call \(method)")
        switch method {
        case "initialize": emit(["id": id, "result": ["userAgent": "fake"]])
        case "initialized": break
        case "account/read":
            let account: Any = scenario == "apikey" ? ["type": "apiKey"] as Any : scenario == "signedout" ? NSNull() as Any : ["type": "chatgpt", "planType": "plus"] as Any
            emit(["id": id, "result": ["account": account, "requiresOpenaiAuth": true]])
        case "model/list":
            emit(["id": id, "result": ["data": [["id": "fake-1", "model": "fake-1", "displayName": "Fake One", "hidden": false, "isDefault": true, "defaultReasoningEffort": "medium", "description": "", "supportedReasoningEfforts": [["reasoningEffort": "low", "description": ""], ["reasoningEffort": "high", "description": ""]]]]]])
        case "account/rateLimits/read":
            log("limits thread=\(p["threadId"] ?? "none")")
            emit(["id": id, "result": ["rateLimits": ["limitId": "codex", "planType": "plus", "primary": ["usedPercent": limitUsed, "windowDurationMins": 300, "resetsAt": 1_900_000_000], "secondary": ["usedPercent": 40, "windowDurationMins": 10080, "resetsAt": 1_900_500_000]]]])
        case "thread/start", "thread/resume":
            log("agents=\((p["config"] as? [String: Any])?["agents.enabled"] ?? "none")")
            log("thread sandbox=\(p["sandbox"] ?? "") approval=\(p["approvalPolicy"] ?? "") reviewer=\(p["approvalsReviewer"] ?? "")")
            emit(["id": id, "result": ["thread": ["id": "th"], "model": "fake-1", "modelProvider": scenario == "otherprovider" ? "elsewhere" : "openai"]])
        case "turn/start":
            log("turn sandbox=\((p["sandboxPolicy"] as? [String: Any])?["type"] ?? "")")
            emit(["id": id, "result": ["turn": ["id": "tu", "status": "inProgress"]]])
            if scenario == "helpers" {
                for h in ["h1", "h2"] {
                    emit(["method": "item/started", "params": ["threadId": "th", "turnId": "tu", "item": ["type": "subAgentActivity", "id": h, "kind": "started", "agentThreadId": h, "agentPath": "/root/part_\(h)"]]])
                    emit(["method": "turn/started", "params": ["threadId": h, "turn": ["id": "turn-\(h)", "status": "inProgress"]]])
                    emit(["method": "item/agentMessage/delta", "params": ["threadId": h, "turnId": "x", "itemId": "x", "delta": "SECRET HELPER TALK"]])
                    emit(["method": "thread/tokenUsage/updated", "params": ["threadId": h, "turnId": "x", "tokenUsage": ["last": ["inputTokens": 10, "cachedInputTokens": 0, "outputTokens": 1]]]])
                }
                emit(["method": "turn/completed", "params": ["threadId": "h1", "turn": ["id": "turn-h1", "status": "completed"]]])
                emit(["method": "item/started", "params": ["threadId": "th", "turnId": "tu", "item": ["type": "subAgentActivity", "id": "d", "kind": "completed", "agentThreadId": "h1"]]])
            }
            if scenario == "hang" { continue }
            if scenario == "approval" {
                emit(["id": 900, "method": "item/commandExecution/requestApproval", "params": ["threadId": "th", "turnId": "tu", "itemId": "i", "command": "touch demo.txt", "cwd": "/demo", "reason": "write"]])
                continue
            }
            emit(["id": 901, "method": "account/chatgptAuthTokens/refresh", "params": [:] as [String: Any]])
            _ = readObject().map { log("refusal \($0["error"] ?? "")") }
            emit(["method": "item/agentMessage/delta", "params": ["threadId": "th", "turnId": "tu", "itemId": "a", "delta": "Hi"]])
            emit(["method": "item/completed", "params": ["threadId": "th", "turnId": "tu", "item": ["type": "agentMessage", "id": "c", "phase": "commentary", "text": "thinking aloud"]]])
            emit(["method": "item/completed", "params": ["threadId": "th", "turnId": "tu", "item": ["type": "agentMessage", "id": "a", "phase": "final_answer", "text": "Hi from fake codex"]]])
            emit(["method": "thread/tokenUsage/updated", "params": ["threadId": "th", "turnId": "tu", "tokenUsage": ["last": ["inputTokens": 100, "cachedInputTokens": 60, "outputTokens": 7]]]])
            if scenario == "turnlimit" {
                emit(["method": "turn/completed", "params": ["threadId": "th", "turn": ["id": "tu", "status": "failed", "error": ["message": "limit", "codexErrorInfo": "usageLimitExceeded"]]]])
            } else {
                emit(["method": "turn/completed", "params": ["threadId": "th", "turn": ["id": "tu", "status": "completed"]]])
            }
        case "turn/interrupt":
            log("interrupt \(p["threadId"] ?? "")")
            emit(["id": id, "result": [:] as [String: Any]])
            if p["threadId"] as? String == "th" { emit(["method": "turn/completed", "params": ["threadId": "th", "turn": ["id": "tu", "status": "interrupted"]]]) }
        default: emit(["id": id, "error": ["code": -32601, "message": "unknown"]])
        }
    }
    exit(0)
}

// MARK: ACP agent (`agent stdio` like Grok, or `acp`)
if args == ["agent", "stdio"] || args == ["acp"] {
    func send(_ o: [String: Any]) { emit(o.merging(["jsonrpc": "2.0"]) { $1 }) }
    func say(_ t: String) { send(["method": "session/update", "params": ["sessionId": "acp-1", "update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": t]]]]) }
    var prompt: Any = 0
    while let m = readObject() {
        if m["jsonrpc"] as? String != "2.0" { log("missing version"); exit(3) }
        let id = m["id"] ?? 0
        guard let method = m["method"] as? String else {
            log("permission \(m["result"] ?? "")")
            let outcome = (m["result"] as? [String: Any])?["outcome"] as? [String: Any]
            say("chosen: \(outcome?["optionId"] ?? outcome?["outcome"] ?? "?")")
            send(["id": prompt, "result": ["stopReason": "end_turn"]])
            continue
        }
        log("call \(method)")
        switch method {
        case "initialize":
            let methods: [[String: Any]] = args == ["acp"] ? [] : scenario == "apikey" ? [["id": "xai.api_key"]] : [["id": "xai.api_key"], ["id": "cached_token"]]
            send(["id": id, "result": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true], "authMethods": methods]])
        case "authenticate": log("auth \((m["params"] as? [String: Any])?["methodId"] ?? "")"); send(["id": id, "result": [:] as [String: Any]])
        case "session/new":
            if scenario == "signedout" { send(["id": id, "error": ["code": -32000, "message": "Authentication required"]]) }
            else { send(["id": id, "result": ["sessionId": "acp-1"]]) }
        case "session/load": say("OLD HISTORY"); send(["id": id, "result": [:] as [String: Any]])
        case "session/prompt":
            prompt = id
            if scenario == "approval" {
                send(["id": 77, "method": "session/request_permission", "params": ["sessionId": "acp-1", "toolCall": ["toolCallId": "c", "title": "Write demo.txt"],
                      "options": [["optionId": "yes-always", "name": "Always", "kind": "allow_always"], ["optionId": "yes", "name": "Once", "kind": "allow_once"], ["optionId": "no", "name": "No", "kind": "reject_once"]]]])
            } else { say("Hello "); say("over ACP"); send(["id": id, "result": ["stopReason": "end_turn"]]) }
        case "session/cancel": send(["id": prompt, "result": ["stopReason": "cancelled"]])
        default: send(["id": id, "error": ["code": -32601, "message": "unknown"]])
        }
    }
    exit(0)
}

// MARK: agy
if args == ["login", "--status"] { exit(scenario == "signedout" ? 1 : 0) }
if args == ["usage"] {
    if scenario == "apikey" { exit(1) }
    print("Gemini models  5-hour limit  80% left  resets in 2h"); exit(0)
}
if args.contains("--output-format") {
    if scenario == "signedout" { FileHandle.standardError.write(Data("authentication required\n".utf8)); exit(1) }
    emit(["conversation_id": "agy-1", "status": "SUCCESS", "response": "Hello from fake agy", "usage": [:] as [String: Any]])
    exit(0)
}
FileHandle.standardError.write(Data("unexpected arguments\n".utf8))
exit(2)
