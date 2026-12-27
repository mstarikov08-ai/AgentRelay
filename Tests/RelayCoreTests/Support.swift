import Foundation
import Testing
@testable import RelayCore

struct TempDir {
    let url: URL
    init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("relay-test-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    var path: String { url.path }
    func scenario(_ s: String) { try! Data(s.utf8).write(to: url.appendingPathComponent("scenario")) }
    var log: String { (try? String(contentsOf: url.appendingPathComponent("log"), encoding: .utf8)) ?? "" }
}

/// The FakeClient binary built beside the test bundle.
let fakeClient: String = {
    var dir = Bundle(for: Marker.self).bundleURL
    while dir.path != "/" {
        let f = dir.appendingPathComponent("FakeClient")
        if FileManager.default.isExecutableFile(atPath: f.path) { return f.path }
        dir.deleteLastPathComponent()
    }
    fatalError("FakeClient was not built")
}()
private final class Marker {}

/// Replies from a script and records exactly what it was given.
actor ScriptedAdapter: ParticipantAdapter {
    enum Step: Sendable { case say(String), fail(RelayError), hang, approve(String), limits(LimitReport) }
    private var steps: [Step]
    private(set) var prompts: [String] = []
    private(set) var access: [AccessLevel] = []
    private(set) var decisions: [ApprovalDecision] = []
    private(set) var cancels = 0
    private var hanging: CheckedContinuation<Void, Never>?
    let availability: Availability
    init(_ steps: [Step], availability: Availability = .ready(plan: "test")) { self.steps = steps; self.availability = availability }
    func probe(folder: String) async -> Probe { Probe(availability) }
    func run(_ r: TurnRequest, emit: @escaping @Sendable (TurnEvent) -> Void) async throws -> TurnResult {
        prompts.append(r.prompt); access.append(r.participant.access)
        guard !steps.isEmpty else { return TurnResult(text: "nothing scripted \(UUID())") }
        switch steps.removeFirst() {
        case .say(let t): emit(.text(t)); return TurnResult(text: t, usage: RunUsage(input: 1, output: 1, turns: 1))
        case .fail(let e): throw e
        case .limits(let l): emit(.limits(l)); return TurnResult(text: "ok")
        case .hang: await withCheckedContinuation { hanging = $0 }; throw RelayError.cancelled
        case .approve(let what):
            emit(.approval(ApprovalRequest(id: "q", subject: .command, detail: what)))
            await withCheckedContinuation { hanging = $0 }
            return TurnResult(text: "after approval")
        }
    }
    func resolve(approval id: String, _ d: ApprovalDecision) { decisions.append(d); hanging?.resume(); hanging = nil }
    func cancel() { cancels += 1; hanging?.resume(); hanging = nil }
}

@MainActor
struct Bench {
    let dir = TempDir()
    let engine: RelayEngine
    let id: UUID
    let people: [Participant]
    let adapters: [UUID: any ParticipantAdapter]

    init(_ scripts: [(String, any ParticipantAdapter)], timeout: TimeInterval = 60, kind: ProviderKind = .claudeCode) {
        var w = Workspace(name: "Test", folder: dir.path)
        var map: [UUID: any ParticipantAdapter] = [:]
        for (i, s) in scripts.enumerated() {
            var p = Participant(kind: s.1 is ManualAdapter ? .manual : kind, name: s.0, colorIndex: i)
            if kind == .claudeCode, p.kind != .manual { p.access = .work }
            w.participants.append(p); map[p.id] = s.1
        }
        people = w.participants; adapters = map; id = w.id
        engine = RelayEngine(store: Store(root: dir.url), turnTimeout: timeout) { [map] in map[$0.id] ?? AdapterFactory.make($0) }
        engine.add(w)
    }
    func scripted(_ i: Int) -> ScriptedAdapter { adapters[people[i].id] as! ScriptedAdapter }
    var messages: [Message] { engine.workspace(id)!.messages }
    var replies: [String] { messages.filter { if case .participant = $0.author { $0.phrase == nil } else { false } }.map(\.text) }
    func finish() async throws { try await eventually { engine.round == nil } }
}

@MainActor
func eventually(_ seconds: Double = 15, _ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let end = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > end { Issue.record("Condition not met in \(seconds)s", sourceLocation: sourceLocation); throw CancellationError() }
        try await Task.sleep(for: .milliseconds(10))
    }
}
