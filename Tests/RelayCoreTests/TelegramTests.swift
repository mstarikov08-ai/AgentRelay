import Foundation
import Testing
@testable import RelayCore

/// Stands in for api.telegram.org. No test in this file opens a network connection.
actor MockTelegram: HTTPTransport {
    private var batches: [[JSON]] = []
    private(set) var sent: [JSON] = []
    private(set) var methods: [String] = []
    var status = 200
    private var next = 100
    func fail(_ s: Int) { status = s }
    func push(_ text: String, from: Int = 7, chat: Int? = nil, type: String = "private", age: Double = -1, extra: [String: JSON] = [:], id: Int? = nil) {
        next += 1
        var m: [String: JSON] = ["from": ["id": .number(Double(from)), "is_bot": false, "first_name": "Owner"], "chat": ["id": .number(Double(chat ?? from)), "type": .string(type)],
                                 "date": .number(Date().timeIntervalSince1970 - age), "text": .string(text)]
        m.merge(extra) { $1 }
        batches.append([["update_id": .number(Double(id ?? next)), "message": .object(m)]])
    }
    func post(_ url: URL, body: Data, timeout: TimeInterval) async throws -> (Data, Int) {
        let method = url.lastPathComponent
        methods.append(method)
        guard status == 200 else { return (JSON.object(["ok": false]).encoded(), status) }
        var result: JSON = true
        switch method {
        case "getMe": result = ["id": 42, "username": "test_bot"]
        case "getUpdates":
            if batches.isEmpty { try await Task.sleep(for: .milliseconds(15)); result = [] } else { result = .array(batches.removeFirst()) }
        case "sendMessage": sent.append(try JSON(parsing: body))
        default: break
        }
        return (JSON.object(["ok": true, "result": result]).encoded(), 200)
    }
    var texts: [String] { sent.compactMap { $0["text"].string } }
}

final class MemoryVault: TokenVault, @unchecked Sendable {
    private let lock = NSLock(); private var token: String?
    func read() -> String? { lock.withLock { token } }
    func write(_ t: String) { lock.withLock { token = t } }
    func erase() { lock.withLock { token = nil } }
}

@MainActor struct TelegramTests {
    static let token = "123456789:" + String(repeating: "TESTtoken", count: 4)
    struct Rig { let b: Bench; let http: MockTelegram; let vault: MemoryVault; let inbox: TelegramInbox }

    func rig(_ scripts: [(String, any ParticipantAdapter)], paired: Bool = true) async throws -> Rig {
        let b = Bench(scripts), http = MockTelegram(), vault = MemoryVault()
        let inbox = TelegramInbox(engine: b.engine, store: Store(root: b.dir.url), vault: vault, http: http) { ([$0.key] + $0.args).joined(separator: "|") }
        #expect(inbox.saveToken(Self.token) == nil)
        inbox.configure { $0.workspaceID = b.id; $0.participantIDs = Set(b.people.map(\.id)) }
        let r = Rig(b: b, http: http, vault: vault, inbox: inbox)
        if paired { try await pair(r) }
        return r
    }
    func pair(_ r: Rig) async throws {
        r.inbox.beginPairing()
        try await eventually { if case .pairing = r.inbox.state { true } else { false } }
        guard case .pairing(let code, _) = r.inbox.state else { return }
        await r.http.push("/pair \(code)")
        try await eventually { if case .confirm = r.inbox.state { true } else { false } }
        r.inbox.confirmPairing(true)
        try await eventually { r.inbox.state == .listening }
    }
    func sent(_ r: Rig, _ match: String) async throws {
        for _ in 0..<800 { if await r.http.texts.contains(where: { $0.contains(match) }) { return }; try await Task.sleep(for: .milliseconds(10)) }
        Issue.record("never sent \(match); sent \(await r.http.texts)")
    }

    @Test func offUntilTheOwnerSetsItUp() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([]))], paired: false)
        r.inbox.enable(); r.inbox.resumeIfEnabled()
        try await Task.sleep(for: .milliseconds(100))
        #expect(r.inbox.state == .off)
        #expect(await r.http.methods.isEmpty)
        #expect(r.inbox.saveToken("not a token") != nil)
    }

    @Test func pairedOwnerReachesOneOrAll() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([.say("one"), .say("three")])), ("Codex", ScriptedAdapter([.say("two")]))])
        await r.http.push("/claude only you")
        try await sent(r, "telegram.answered|Claude Code")
        #expect(await r.b.scripted(1).prompts.isEmpty)
        await r.http.push("everyone please")
        try await sent(r, "telegram.answered|Codex")
        #expect(r.b.messages.filter { $0.author == .telegram }.count == 2)
        #expect(await r.http.texts.allSatisfy { !$0.contains("three") && !$0.contains("two") }, "contents stay on the Mac by default")
        #expect(await r.http.sent.allSatisfy { $0["chat_id"].int == 7 })
        #expect(await Set(r.http.methods).isSubset(of: ["getMe", "getUpdates", "sendMessage"]), "the bot's own setup is never changed")
        r.inbox.disable()
    }

    @Test func strangersGroupsForwardsAndReplaysAreIgnored() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([]))])
        await r.http.push("hi", from: 8)
        await r.http.push("hi", from: 7, chat: -100, type: "supergroup")
        await r.http.push("hi", extra: ["forward_origin": ["type": "user"]])
        await r.http.push("hi", id: 1)
        await r.http.push("old", age: 600)
        try await sent(r, "telegram.stale")
        #expect(r.b.messages.isEmpty)
        #expect(await r.http.texts.filter { $0 != "telegram.paired" } == ["telegram.stale"])
        r.inbox.disable()
    }

    /// Telegram holds undelivered messages, so a restart is when an old one could slip in.
    @Test func messagesSentWhileStoppedAreRejectedAfterRestart() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([.say("live answer")]))])
        await r.http.push("before stopping", id: 500)
        try await eventually { r.b.messages.count >= 2 }
        let before = r.b.messages.count
        r.inbox.disable()
        // The relay is off. These carry fresh, same-second and slightly future dates.
        await r.http.push("sent while off 1", age: 1, id: 501)
        await r.http.push("sent while off 2", age: 0, id: 502)
        await r.http.push("sent while off 3", age: -5, id: 503)
        r.inbox.enable()
        try await sent(r, "telegram.stale")
        try await eventually { r.inbox.state == .listening }
        #expect(r.b.messages.count == before && r.inbox.settings.lastUpdateID == 503)
        // Duplicate and stranger are still ignored; a new message from the owner works.
        await r.http.push("duplicate", id: 502)
        await r.http.push("stranger", from: 8, id: 504)
        await r.http.push("current", id: 505)
        try await eventually { r.b.messages.contains { $0.text == "current" } }
        #expect(!r.b.messages.contains { ["duplicate", "stranger"].contains($0.text) || $0.text.hasPrefix("sent while off") })
        r.inbox.disable()
    }

    @Test func sameSecondAsStartIsRefused() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([]))])
        r.inbox.moveBoundary()
        r.inbox.receive(["update_id": 900, "message": ["from": ["id": 7, "is_bot": false], "chat": ["id": 7, "type": "private"], "text": "same second", "date": .number(Date().timeIntervalSince1970.rounded(.down))]])
        #expect(!r.b.messages.contains { $0.text == "same second" })
        r.inbox.disable()
    }

    @Test func backlogIsDroppedAfterLostConnection() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([.say("x")]))])
        await r.http.fail(500)
        try await eventually { r.inbox.state == .problem(Phrase("telegram.offline")) }
        await r.http.push("during outage", age: -3)
        await r.http.fail(200)
        try await eventually { r.inbox.state == .listening }
        #expect(!r.b.messages.contains { $0.text == "during outage" })
        await r.http.push("after outage")
        try await eventually { r.b.messages.contains { $0.text == "after outage" } }
        r.inbox.disable()
    }

    @Test func wrongCodesUseUpThePairing() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([]))], paired: false)
        r.inbox.beginPairing()
        try await eventually { if case .pairing = r.inbox.state { true } else { false } }
        for _ in 0..<5 { await r.http.push("/pair AAAA-AAAA-AAAA", from: 9) }
        try await eventually { r.inbox.state == .off }
        #expect(r.inbox.settings.pairing == nil)
        #expect(await r.http.sent.isEmpty)
    }

    @Test func ownerCanRejectTheMatchedAccount() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([]))], paired: false)
        r.inbox.beginPairing()
        try await eventually { if case .pairing = r.inbox.state { true } else { false } }
        guard case .pairing(let code, _) = r.inbox.state else { return }
        await r.http.push(code, from: 9)
        try await eventually { if case .confirm = r.inbox.state { true } else { false } }
        r.inbox.confirmPairing(false)
        #expect(r.inbox.state == .off && r.inbox.settings.pairing == nil)
    }

    @Test func remoteWorkIsReadOnlyUnlessAllowed() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([.say("a"), .say("b")]))])
        await r.http.push("first"); try await sent(r, "telegram.answered")
        r.inbox.configure { $0.allowWork = true }
        await r.http.push("second"); try await eventually { r.b.replies.count == 2 }
        #expect(await r.b.scripted(0).access == [.read, .work])
        r.inbox.disable()
    }

    @Test func approvalsCannotBeAnsweredRemotely() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([.approve("rm x")]))])
        await r.http.push("do it"); try await sent(r, "telegram.approval|Claude Code")
        for t in ["yes", "/approve", "/allow", "/status"] { await r.http.push(t) }
        try await sent(r, "telegram.status")
        #expect(await r.b.scripted(0).decisions.isEmpty && r.b.engine.approvals.count == 1)
        await r.http.push("/stop"); try await r.b.finish()
        r.inbox.disable()
    }

    @Test func secretsNeedReleaseOnTheMac() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([.say("key sk-" + "abcdefghijklmnopqrstuvwx"), .say(String(repeating: "long ", count: 400))]))])
        r.inbox.configure { $0.sendExcerpts = true }
        await r.http.push("one"); try await sent(r, "telegram.withheld")
        #expect(r.inbox.withheld.count == 1 && !r.inbox.withheld[0].text.contains("sk-abc"))
        #expect(await r.http.texts.allSatisfy { !$0.contains("sk-abc") })
        r.inbox.release(r.inbox.withheld[0].id, send: false)
        await r.http.push("two"); try await sent(r, "long long")
        #expect(await r.http.texts.allSatisfy { $0.count < 800 })
        r.inbox.disable()
    }

    @Test func queueAndRateAreBounded() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([.hang]))])
        for i in 0..<14 { await r.http.push("message \(i)") }
        try await sent(r, "telegram.queueFull")
        try await Task.sleep(for: .milliseconds(400))
        #expect(r.inbox.queued.count == TelegramInbox.maxQueue)
        #expect(await r.http.texts.filter { $0 != "telegram.paired" }.count <= TelegramInbox.perMinute)
        await r.http.push("/stop")
        r.b.engine.stopRound(); r.inbox.disable(); try await r.b.finish()
        #expect(r.inbox.queued.isEmpty)
    }

    @Test func tokenStaysInTheVaultAndRevokeErasesIt() async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([]))])
        let file = try String(contentsOf: r.b.dir.url.appendingPathComponent("telegram.json"), encoding: .utf8)
        #expect(!file.contains("TESTtoken"))
        r.inbox.revoke()
        #expect(r.vault.read() == nil && r.inbox.settings.pairing == nil && r.inbox.state == .off)
    }

    @Test(arguments: [(409, "telegram.conflict"), (401, "telegram.badToken")]) func problemsAreReportedNotFixed(_ status: Int, _ key: String) async throws {
        let r = try await rig([("Claude Code", ScriptedAdapter([]))], paired: false)
        await r.http.fail(status)
        r.inbox.beginPairing()
        try await eventually { r.inbox.state == .problem(Phrase(key)) }
        #expect(await r.http.methods == ["getMe"])
    }
}
