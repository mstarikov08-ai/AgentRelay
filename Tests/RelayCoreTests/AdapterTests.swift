import Foundation
import Testing
@testable import RelayCore

/// These start a real child process that speaks each protocol, so framing, flags and exits are covered.
struct AdapterTests {
    final class Events: @unchecked Sendable {
        private let lock = NSLock(); private var items: [TurnEvent] = []
        func add(_ e: TurnEvent) { lock.withLock { items.append(e) } }
        var all: [TurnEvent] { lock.withLock { items } }
        var text: String { all.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined() }
        var approval: ApprovalRequest? { all.compactMap { if case .approval(let a) = $0 { a } else { nil } }.first }
        var helpers: [String] { all.compactMap { if case .helper(let i, let l, let s) = $0 { "\(i) \(l ?? "-") \(s)" } else { nil } } }
        var limits: LimitReport? { all.compactMap { if case .limits(let l) = $0 { l } else { nil } }.last }
    }
    func participant(_ k: ProviderKind, _ access: AccessLevel? = nil) -> Participant {
        var p = Participant(kind: k); if let access { p.access = access }; return p
    }
    func request(_ d: TempDir, _ p: Participant) -> TurnRequest { TurnRequest(prompt: "hello", folder: d.path, participant: p) }
    func waitForApproval(_ e: Events) async throws -> ApprovalRequest {
        for _ in 0..<1000 { if let a = e.approval { return a }; try await Task.sleep(for: .milliseconds(10)) }
        throw RelayError.timedOut
    }

    // MARK: Claude Code

    @Test func claudeTurn() async throws {
        let d = TempDir(), a = ClaudeAdapter(programPath: fakeClient), e = Events()
        #expect(await a.probe(folder: d.path).availability == .ready(plan: "pro"))
        let r = try await a.run(request(d, participant(.claudeCode, .talk)), emit: e.add)
        #expect(r.text == "Hello from fake" && e.text == "Hello from fake")
        #expect(r.usage == RunUsage(input: 12, cached: 5, output: 3, turns: 1))
        #expect(d.log.contains("--permission-mode\u{1f}default") && d.log.contains("--tools\u{1f}\n"))
        #expect(!d.log.contains("bypass") && !d.log.contains("skip-permissions"))
    }
    @Test(arguments: ["apikey", "lateapikey"]) func claudeRefusesAPIBilling(_ s: String) async throws {
        let d = TempDir(); d.scenario(s)
        let e = await #expect(throws: RelayError.self) { try await ClaudeAdapter(programPath: fakeClient).run(request(d, participant(.claudeCode)), emit: { _ in }) }
        if case .notSubscription = e {} else { Issue.record("got \(String(describing: e))") }
    }
    @Test func claudeLimitAndSignOut() async throws {
        let d = TempDir(); d.scenario("limit")
        await #expect(throws: RelayError.limitReached(resetsAt: Date(timeIntervalSince1970: 1_900_000_000))) { try await ClaudeAdapter(programPath: fakeClient).run(request(d, participant(.claudeCode)), emit: { _ in }) }
        d.scenario("signedout")
        #expect(await ClaudeAdapter(programPath: fakeClient).probe(folder: d.path).availability == .unavailable(.signedOut))
    }
    /// Seen for real: `auth status` still says signed in after the login was revoked.
    @Test func claudeRevokedSignInIsNotReportedAsConnected() async throws {
        let d = TempDir(); d.scenario("revoked")
        let a = ClaudeAdapter(programPath: fakeClient)
        #expect(await a.probe(folder: d.path).availability == .ready(plan: "pro"))
        await #expect(throws: RelayError.signInRefused("401 access token has been revoked")) { try await a.run(request(d, participant(.claudeCode)), emit: { _ in }) }
    }
    @Test func claudeReportsBlockedActions() async throws {
        let d = TempDir(); d.scenario("denied")
        let r = try await ClaudeAdapter(programPath: fakeClient).run(request(d, participant(.claudeCode, .work)), emit: { _ in })
        #expect(r.blockedActions == ["Bash: make deploy"])
    }
    @Test func claudeCancel() async throws {
        let d = TempDir(); d.scenario("hang")
        let a = ClaudeAdapter(programPath: fakeClient)
        let t = Task { try await a.run(request(d, participant(.claudeCode)), emit: { _ in }) }
        try await Task.sleep(for: .seconds(1))
        await a.cancel()
        await #expect(throws: RelayError.cancelled) { try await t.value }
    }

    // MARK: Codex

    @Test func codexTurnUsesReportedLimitsAndModels() async throws {
        let d = TempDir(), a = CodexAdapter(programPath: fakeClient), e = Events()
        let probe = await a.probe(folder: d.path)
        #expect(probe.availability == .ready(plan: "plus") && probe.models.first?.efforts == ["low", "high"])
        let r = try await a.run(request(d, participant(.codex)), emit: e.add)
        #expect(r.text == "Hi from fake codex" && r.usage == RunUsage(input: 40, cached: 60, output: 7, turns: 1))
        #expect(e.limits?.windows.map(\.usedPercent) == [25, 40] && e.limits?.reached == false)
        #expect(d.log.contains("sandbox=read-only approval=on-request reviewer=user") && d.log.contains("turn sandbox=readOnly"))
        #expect(d.log.contains("limits thread=th"), "limits are read for the exact thread")
        #expect(d.log.contains("refusal"), "a token refresh request must be refused")
        await a.shutdown()
    }
    @Test func codexApprovalIsShownThenAnswered() async throws {
        for (decision, word) in [(ApprovalDecision.allowOnce, "accept"), (.decline, "decline")] {
            let d = TempDir(); d.scenario("approval")
            let a = CodexAdapter(programPath: fakeClient), e = Events()
            let t = Task { try await a.run(request(d, participant(.codex, .work)), emit: e.add) }
            let q = try await waitForApproval(e)
            #expect(q.detail == "touch demo.txt" && q.reason == "write")
            await a.resolve(approval: q.id, decision)
            #expect(try await t.value.text == "decision: \(word)")
            await a.shutdown()
        }
    }
    @Test func codexStopsAtLimitBeforeSending() async throws {
        let d = TempDir(); d.scenario("limit")
        let a = CodexAdapter(programPath: fakeClient)
        await #expect(throws: RelayError.limitReached(resetsAt: Date(timeIntervalSince1970: 1_900_000_000))) { try await a.run(request(d, participant(.codex)), emit: { _ in }) }
        #expect(!d.log.contains("call turn/start"))
        await a.shutdown()
    }
    @Test func codexRefusesOtherBilling() async throws {
        for s in ["apikey", "otherprovider"] {
            let d = TempDir(); d.scenario(s)
            let a = CodexAdapter(programPath: fakeClient)
            let e = await #expect(throws: RelayError.self) { try await a.run(request(d, participant(.codex)), emit: { _ in }) }
            if case .notSubscription = e {} else { Issue.record("got \(String(describing: e))") }
            #expect(!d.log.contains("call turn/start"))
            await a.shutdown()
        }
    }
    @Test func codexCancelInterruptsTheTurn() async throws {
        let d = TempDir(); d.scenario("hang")
        let a = CodexAdapter(programPath: fakeClient)
        let t = Task { try await a.run(request(d, participant(.codex)), emit: { _ in }) }
        for _ in 0..<500 where !d.log.contains("call turn/start") { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(200))
        await a.cancel()
        await #expect(throws: RelayError.cancelled) { try await t.value }
        #expect(d.log.contains("call turn/interrupt"))
        await a.shutdown()
    }

    // MARK: Sub-agents

    @Test func claudeSubAgentsAreShownAndBoundByTheSameLimits() async throws {
        let d = TempDir(); d.scenario("helpers"); let e = Events()
        _ = try await ClaudeAdapter(programPath: fakeClient).run(request(d, participant(.claudeCode, .read)), emit: e.add)
        #expect(e.helpers == ["t1 Read the notes working", "t2 Check the plan working", "t1 - done", "t2 - failed"])
        #expect(d.log.contains("Read,Grep,Glob,Task") && d.log.contains("--disallowedTools\u{1f}Bash,Edit,Write"))
        #expect(d.log.contains("CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH"))
        // "Talk only" stays without any tool, so without sub-agents too.
        #expect(!participant(.claudeCode, .talk).usesHelpers && !ClaudeAdapter.arguments(for: participant(.claudeCode, .talk), newSession: "x").contains { $0.contains("Task") })
        var off = participant(.claudeCode, .read); off.helpers = false
        #expect(!ClaudeAdapter.arguments(for: off, newSession: "x").contains { $0.contains("Task") })
    }
    @Test func codexSubAgentsAreShownStoppedAndKeptOutOfTheReply() async throws {
        let d = TempDir(); d.scenario("helpers")
        let a = CodexAdapter(programPath: fakeClient), e = Events()
        let r = try await a.run(request(d, participant(.codex)), emit: e.add)
        #expect(e.helpers == ["h1 part_h1 working", "h2 part_h2 working", "h1 - done"])
        #expect(r.text == "Hi from fake codex" && !e.text.contains("SECRET"))
        #expect(r.usage?.input == 60, "what sub-agents use is counted too")
        #expect(d.log.contains("interrupt h2") && !d.log.contains("interrupt h1"), "one still running is stopped")
        #expect(d.log.contains("agents=1"))
        await a.shutdown()
        let d2 = TempDir(), b = CodexAdapter(programPath: fakeClient)
        var off = participant(.codex); off.helpers = false
        _ = try await b.run(request(d2, off), emit: { _ in })
        #expect(d2.log.contains("agents=0"))
        await b.shutdown()
    }

    // MARK: Grok, ACP, Antigravity

    @Test func grokUsesOnlyTheStoredSignIn() async throws {
        let d = TempDir(), a = ACPAdapter(kind: .grok, programPath: fakeClient, arguments: []), e = Events()
        let r = try await a.run(request(d, participant(.grok)), emit: e.add)
        #expect(r.text == "Hello over ACP" && d.log.contains("auth cached_token"))
        await a.shutdown()
        d.scenario("apikey")
        let b = ACPAdapter(kind: .grok, programPath: fakeClient, arguments: [])
        #expect(await b.probe(folder: d.path).availability == .unavailable(.signedOut))
        #expect(!d.log.contains("auth xai.api_key"))
        await b.shutdown()
    }
    @Test func acpPermissionNeverPicksAlways() async throws {
        let d = TempDir(); d.scenario("approval")
        let a = ACPAdapter(kind: .acp, programPath: fakeClient, arguments: ["acp"]), e = Events()
        let t = Task { try await a.run(request(d, participant(.acp)), emit: e.add) }
        let q = try await waitForApproval(e)
        #expect(q.detail == "Write demo.txt")
        await a.resolve(approval: q.id, .allowOnce)
        #expect(try await t.value.text == "chosen: yes")
        await a.shutdown()
    }
    @Test func acpResumeHidesReplayedHistory() async throws {
        let d = TempDir(), a = ACPAdapter(kind: .acp, programPath: fakeClient, arguments: ["acp"])
        var p = participant(.acp); p.sessionRef = "acp-1"
        #expect(try await a.run(request(d, p), emit: { _ in }).text == "Hello over ACP")
        await a.shutdown()
    }
    @Test func geminiCLIIsRefusedAsACustomProgram() {
        #expect(ClientLocator.isDisallowedACPProgram("/opt/homebrew/bin/gemini") && !ClientLocator.isDisallowedACPProgram("/opt/homebrew/bin/opencode"))
    }
    @Test func antigravityTurnAndMissingSignIn() async throws {
        let d = TempDir(), a = AntigravityAdapter(programPath: fakeClient)
        #expect(await a.probe(folder: d.path).availability == .ready(plan: nil))
        #expect(await a.limits(folder: d.path)?.clientText?.contains("80% left") == true)
        #expect(try await a.run(request(d, participant(.antigravity)), emit: { _ in }).text == "Hello from fake agy")
        d.scenario("apikey")
        await #expect(throws: RelayError.notSubscription("API key?")) { try await a.run(request(d, participant(.antigravity)), emit: { _ in }) }
        d.scenario("signedout")
        await #expect(throws: RelayError.signedOut) { try await a.run(request(d, participant(.antigravity)), emit: { _ in }) }
    }
    @Test func missingProgramIsNeverConnected() async {
        for a in [ClaudeAdapter(programPath: "/nope"), CodexAdapter(programPath: "/nope"), AntigravityAdapter(programPath: "/nope"), ACPAdapter(kind: .grok, programPath: "/nope", arguments: [])] as [any ParticipantAdapter] {
            #expect(await a.probe(folder: "/tmp").availability == .unavailable(.notInstalled))
        }
    }
}
