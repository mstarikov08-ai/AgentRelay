import Foundation
import Observation

public enum ParticipantState: Equatable, Sendable {
    case idle, queued
    case working(since: Date)
    case waitingApproval
    case waitingForPaste
    case limited(until: Date?)
    case failed(Phrase)
}

public struct ParticipantRuntime: Equatable, Sendable {
    public var probe = Probe(.unchecked)
    public var state: ParticipantState = .idle
    public var liveText = ""
    public var activity: String?
    /// Sub-agents of the current turn.
    public var helpers: [Helper] = []
    public var helpersAtWork: Int { helpers.count { $0.state == .working } }
    /// The model the client itself reported, which may differ from the one requested.
    public var reportedModel: String?
    public var limits: LimitReport?
    public var usage = RunUsage()
    public var manualPrompt: String?
    /// Set when the provider refused the sign-in; only a real reply clears it.
    public var signInRefused = false
    public init() {}
}

public struct Draft: Sendable {
    public enum Mode: Equatable, Sendable { case ask, discuss(passes: Int) }
    public var text: String
    public var kind: MessageKind
    public var recipients: [UUID]
    public var mode: Mode
    /// Hold every agent-to-agent message until the owner passes it on.
    public var reviewHandoffs = true
    public var allowSecrets = false
    public var quote: Quote?
    public var skills: [SkillUse] = []
    public init(text: String, kind: MessageKind = .note, recipients: [UUID], mode: Mode = .ask, reviewHandoffs: Bool = true, allowSecrets: Bool = false, quote: Quote? = nil) {
        self.text = text; self.kind = kind; self.recipients = recipients; self.mode = mode
        self.reviewHandoffs = reviewHandoffs; self.allowSecrets = allowSecrets; self.quote = quote
    }
}

public enum SendProblem: String, Error, Sendable {
    case empty, tooLong, noRecipients, busy, duplicate, looksSecret, needsTwo, unknownProject
    public var phrase: Phrase { Phrase("send.\(rawValue)") }
}

public struct ActiveRound: Identifiable, Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case running, pausing, stopping
        case paused(Phrase, participant: UUID?)
    }
    public var id: UUID
    public var workspaceID: UUID
    public var plan: [UUID]
    public var turn = 0
    public var totalTurns: Int
    public var isDiscussion: Bool
    public var fromTelegram: Bool
    public var phase: Phase = .running
}

public struct HeldHandoff: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var workspaceID: UUID
    public var from: UUID
    public var to: [UUID]
    public var text: String
    public var looksSecret: Bool
}

public struct PendingApproval: Identifiable, Equatable, Sendable {
    public var id: String { "\(participantID)-\(request.id)" }
    public var workspaceID: UUID
    public var participantID: UUID
    public var request: ApprovalRequest
}

public enum HandoffDecision: Sendable { case pass(String), withhold, stop }
public enum PauseChoice: Sendable { case proceed, skip, stop }

public struct TurnReport: Sendable { public var name: String; public var text: String?; public var problem: Phrase? }

public enum EngineEvent: Sendable {
    case roundEnded(UUID, RoundOutcome, [TurnReport])
    case approvalNeeded(UUID, String)
    case paused(UUID, Phrase)
}

/// The local message bus. One round at a time, always started by the owner, always finite.
@MainActor @Observable
public final class RelayEngine {
    public private(set) var workspaces: [Workspace] = []
    public private(set) var runtime: [UUID: ParticipantRuntime] = [:]
    public private(set) var round: ActiveRound?
    public private(set) var held: [HeldHandoff] = []
    public private(set) var approvals: [PendingApproval] = []
    public private(set) var saveProblem: String?

    @ObservationIgnored public var onEvent: ((EngineEvent) -> Void)?
    /// Files a link an agent asked to save. Returns its name when it was new and valid.
    @ObservationIgnored public var saveSkill: ((_ url: String, _ name: String?, _ agent: String) -> String?)?
    @ObservationIgnored private let store: Store
    @ObservationIgnored private let projectsHome: URL
    @ObservationIgnored private let makeAdapter: @Sendable (Participant) -> any ParticipantAdapter
    @ObservationIgnored private let turnTimeout: TimeInterval
    @ObservationIgnored private var adapters: [UUID: any ParticipantAdapter] = [:]
    @ObservationIgnored private var activeTurns: Set<UUID> = []
    @ObservationIgnored private var handoffWaiters: [UUID: CheckedContinuation<HandoffDecision, Never>] = [:]
    @ObservationIgnored private var pauseWaiter: CheckedContinuation<PauseChoice, Never>?
    @ObservationIgnored private var reports: [TurnReport] = []
    /// The lead's latest reply ended with a question for the owner.
    @ObservationIgnored private var asksOwner = false
    /// The round is ending because a newer message takes its place.
    @ObservationIgnored private var superseded = false
    @ObservationIgnored private var lastDraft: (text: String, to: [UUID], at: Date)?
    @ObservationIgnored private var saves: [UUID: Task<Void, Never>] = [:]

    public init(store: Store, projectsHome: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("AgentRelay", isDirectory: true), turnTimeout: TimeInterval = Bounds.turnTimeout,
                makeAdapter: @escaping @Sendable (Participant) -> any ParticipantAdapter = AdapterFactory.make) {
        self.projectsHome = projectsHome; self.store = store; self.turnTimeout = turnTimeout; self.makeAdapter = makeAdapter
        workspaces = store.loadWorkspaces()
        for i in workspaces.indices {
            workspaces[i].applyDefaultLead()
            // Anything that was in flight when the app closed did not go through.
            for j in workspaces[i].messages.indices where workspaces[i].messages[j].delivery == .held { workspaces[i].messages[j].delivery = .withheld }
            for p in workspaces[i].participants where p.signInRefused == true { runtime[p.id, default: .init()].signInRefused = true }
            for j in workspaces[i].rounds.indices where workspaces[i].rounds[j].outcome == nil {
                workspaces[i].rounds[j].outcome = .stopped
                workspaces[i].rounds[j].endedAt = workspaces[i].rounds[j].endedAt ?? workspaces[i].rounds[j].startedAt
            }
        }
    }

    // MARK: Projects and participants

    public func workspace(_ id: UUID?) -> Workspace? { workspaces.first { $0.id == id } }
    public func participant(_ id: UUID) -> Participant? { workspaces.lazy.flatMap(\.participants).first { $0.id == id } }
    public func state(of id: UUID) -> ParticipantRuntime { runtime[id] ?? ParticipantRuntime() }

    /// A project must be a specific folder, never the whole home folder or disk.
    public static func isAcceptable(folder: String) -> Bool {
        let path = URL(fileURLWithPath: folder).resolvingSymlinksInPath().standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return false }
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        return !["/", "/Users", "/Applications", "/System", "/Library", home, "\(home)/Library", "\(home)/.ssh"].contains(path)
    }

    public func add(_ w: Workspace) { var w = w; w.applyDefaultLead(); workspaces.append(w); save(w.id) }
    public func chooseLead(_ pid: UUID?, in id: UUID) {
        guard round?.workspaceID != id else { return }
        update(id) { $0.chooseLead(pid) }
    }

    /// One click: a fresh folder, every agent found on this Mac, and a name taken from the first message.
    /// An untouched new project is reused, so pressing twice does not leave empty ones behind.
    public func newProject(agents: [ProviderKind]) throws -> UUID {
        if let blank = workspaces.first(where: { $0.awaitsName == true && $0.messages.isEmpty && $0.tasks.isEmpty }) { return blank.id }
        let files = FileManager.default
        var n = 1
        while files.fileExists(atPath: projectsHome.appendingPathComponent("Project \(n)").path) { n += 1 }
        let folder = projectsHome.appendingPathComponent("Project \(n)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        return start(name: "", folder: folder.path, agents: agents, awaitsName: true)
    }

    /// Uses a folder the owner already has, named after it. Returns nil when the folder is unsuitable.
    public func openFolder(_ folder: URL, agents: [ProviderKind]) -> UUID? {
        guard Self.isAcceptable(folder: folder.path) else { return nil }
        return start(name: folder.lastPathComponent, folder: folder.path, agents: agents, awaitsName: false)
    }

    private func start(name: String, folder: String, agents: [ProviderKind], awaitsName: Bool) -> UUID {
        var w = Workspace(name: name, folder: folder)
        w.awaitsName = awaitsName ? true : nil
        w.participants = agents.enumerated().map {
            var p = Participant(kind: $1, colorIndex: $1 == .claudeCode ? 0 : $1 == .codex ? 1 : $0 + 2)
            // Reading the project's own folder lets Claude Code check work and use sub-agents. It still cannot change anything.
            if $1 == .claudeCode { p.access = .read }
            return p
        }
        add(w)
        refresh(w.id)
        return w.id
    }

    public func rename(_ id: UUID, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        update(id) { $0.name = String(n.prefix(80)); $0.awaitsName = nil }
    }

    /// The first line of a message, cut at a word.
    static func title(from text: String) -> String? {
        guard let line = text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }), !Redactor.containsSecret(line) else { return nil }
        guard line.count > 42 else { return line }
        let cut = line.prefix(42), word = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return word.trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:-")) + "…"
    }

    public func removeWorkspace(_ id: UUID) {
        guard round?.workspaceID != id else { return }
        workspace(id)?.participants.forEach { dropAdapter($0.id) }
        workspaces.removeAll { $0.id == id }
        saves.removeValue(forKey: id)?.cancel()
        store.delete(id)
    }

    /// Changes a project. Conversation history only changes through the engine.
    public func update(_ id: UUID, _ change: (inout Workspace) -> Void) {
        guard let i = workspaces.firstIndex(where: { $0.id == id }) else { return }
        change(&workspaces[i])
        if workspaces[i].messages.count > Bounds.maxMessagesKept { workspaces[i].messages.removeFirst(workspaces[i].messages.count - Bounds.maxMessagesKept) }
        save(id)
    }

    public func addParticipant(_ p: Participant, to id: UUID) {
        guard let w = workspace(id), w.participants.count < Bounds.maxParticipants else { return }
        update(id) { $0.participants.append(p); $0.applyDefaultLead() }
        refresh(id, only: p.id)
    }

    public func removeParticipant(_ pid: UUID, from id: UUID) {
        guard round?.plan.contains(pid) != true else { return }
        dropAdapter(pid)
        update(id) { $0.participants.removeAll { $0.id == pid }; $0.applyDefaultLead() }
        runtime[pid] = nil
    }

    public func updateParticipant(_ pid: UUID, _ change: (inout Participant) -> Void) {
        guard !activeTurns.contains(pid), let w = workspaces.first(where: { $0.participants.contains { $0.id == pid } }) else { return }
        update(w.id) { w in
            guard let i = w.participants.firstIndex(where: { $0.id == pid }) else { return }
            let before = w.participants[i]
            change(&w.participants[i])
            if !w.participants[i].kind.accessLevels.contains(w.participants[i].access) { w.participants[i].access = before.access }
            if before.programPath != w.participants[i].programPath || before.arguments != w.participants[i].arguments { dropAdapter(pid) }
        }
    }

    public func startNewSession(_ pid: UUID) {
        updateParticipant(pid) { $0.sessionRef = nil }
        if !activeTurns.contains(pid) { dropAdapter(pid) }
    }

    private func adapter(for p: Participant) -> any ParticipantAdapter {
        if let a = adapters[p.id] { return a }
        let a = makeAdapter(p)
        adapters[p.id] = a
        return a
    }
    private func dropAdapter(_ id: UUID) {
        guard let a = adapters.removeValue(forKey: id) else { return }
        Task { await a.shutdown() }
    }

    /// Asks each client for its own status. Sends no message to any model.
    public func refresh(_ id: UUID, only pid: UUID? = nil) {
        guard let w = workspace(id) else { return }
        for p in w.participants where (pid == nil || p.id == pid) && !activeTurns.contains(p.id) {
            Task { await check(p, folder: w.folder) }
        }
    }

    /// Asks for fresh limits only, at most once a minute per agent. Uses no model time.
    public func refreshLimits(_ id: UUID) {
        guard let w = workspace(id) else { return }
        for p in w.participants where !activeTurns.contains(p.id) {
            let r = state(of: p.id)
            guard r.probe.availability.canSend, r.limits.map({ Date().timeIntervalSince($0.reportedAt) > 60 }) ?? false else { continue }
            Task { if let l = await adapter(for: p).limits(folder: w.folder) { runtime[p.id]?.limits = l } }
        }
    }

    private func check(_ p: Participant, folder: String) async {
        runtime[p.id, default: .init()].probe.availability = .checking
        let a = adapter(for: p)
        var probe = await a.probe(folder: folder)
        // The client's own "signed in" is not believed again until a reply proves it.
        if state(of: p.id).signInRefused, case .ready = probe.availability { probe.availability = .unverified }
        runtime[p.id, default: .init()].probe = probe
        // A fresh check replaces an old sign-in problem; other notices stay until the next turn.
        if probe.availability.canSend, case .failed(let f) = state(of: p.id).state, f.key.hasPrefix("error.sign") || f.key.hasPrefix("error.not") { runtime[p.id]?.state = .idle }
        // Figures from an earlier sign-in must not outlive it.
        if !probe.availability.canSend { runtime[p.id]?.limits = nil }
        if probe.availability.canSend, let limits = await a.limits(folder: folder) { runtime[p.id, default: .init()].limits = limits }
    }

    private func save(_ id: UUID) {
        saves[id]?.cancel()
        saves[id] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.writeNow(id)
        }
    }
    private func writeNow(_ id: UUID) {
        guard let w = workspace(id) else { return }
        do { try store.save(w); saveProblem = nil } catch { saveProblem = error.localizedDescription }
    }

    /// Call before the app closes.
    public func shutdown() async {
        stopRound()
        workspaces.forEach { writeNow($0.id) }
        for a in adapters.values { await a.shutdown() }
    }

    // MARK: Rounds

    /// True while nothing more happens until the owner decides something.
    public var waitsForOwner: Bool {
        guard let round else { return false }
        if case .paused = round.phase { return true }
        return !held.isEmpty || !approvals.isEmpty || round.plan.contains { state(of: $0).manualPrompt != nil }
    }

    /// Ends the current round because the owner has written something new. False if it would not stop.
    public func makeWay() async -> Bool {
        guard round != nil else { return true }
        superseded = true
        stopRound()
        for _ in 0..<120 where round != nil { try? await Task.sleep(for: .milliseconds(100)) }
        superseded = false
        return round == nil
    }

    /// Everything that can be wrong with a message, apart from a round being busy.
    public func problem(with draft: Draft, in id: UUID) -> SendProblem? {
        do { _ = try checked(draft, in: id); return nil } catch { return error }
    }

    private func checked(_ draft: Draft, in id: UUID) throws(SendProblem) -> (Workspace, String, [UUID]) {
        guard let w = workspace(id) else { throw .unknownProject }
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || draft.quote != nil else { throw .empty }
        guard text.count <= Bounds.maxDraftCharacters else { throw .tooLong }
        var seen = Set<UUID>()
        let to = draft.recipients.filter { r in w.participants.contains { $0.id == r } && seen.insert(r).inserted }
        guard !to.isEmpty else { throw .noRecipients }
        if case .discuss = draft.mode, to.count < 2 { throw .needsTwo }
        if draft.quote == nil, let l = lastDraft, l.text == text, l.to == to, Date().timeIntervalSince(l.at) < 3 { throw .duplicate }
        if !draft.allowSecrets, Redactor.containsSecret(text + "\n" + (draft.quote?.text ?? "")) { throw .looksSecret }
        return (w, text, to)
    }

    @discardableResult
    public func send(_ draft: Draft, in id: UUID, fromTelegram: Bool = false, keepAccess: Bool = true) throws(SendProblem) -> UUID {
        guard round == nil else { throw .busy }
        let (w, text, to) = try checked(draft, in: id)
        lastDraft = (text, to, Date())

        let rid = UUID()
        var schedule = to
        if case .discuss(let n) = draft.mode { schedule = Self.schedule(to, passes: n, lead: w.leadID) }
        let total = min(schedule.count, Bounds.maxTurnsPerRound)
        var message = Message(author: fromTelegram ? .telegram : .owner, recipients: to, kind: draft.kind, text: text, roundID: rid)
        message.delivery = .passed(to)
        message.quote = draft.quote
        if !draft.skills.isEmpty { message.skills = draft.skills.map { SkillUse(name: $0.name, url: $0.url) } }
        update(id) {
            if $0.awaitsName == true, let t = Self.title(from: text) { $0.name = t; $0.awaitsName = nil }
            $0.messages.append(message)
            $0.rounds.append(RoundRecord(id: rid, startedAt: Date(), participantIDs: to))
        }
        let isDiscussion = draft.mode != .ask
        round = ActiveRound(id: rid, workspaceID: id, plan: to, totalTurns: total, isDiscussion: isDiscussion, fromTelegram: fromTelegram)
        reports = []
        var first: [PromptBuilder.Incoming] = []
        if let q = draft.quote { first.append(.init(from: q.from, kind: draft.kind, text: q.text, isOwner: false)) }
        first.append(.init(from: "owner", kind: draft.kind, text: text.isEmpty ? "Please respond to the message above." : text, isOwner: true, skills: Array(draft.skills.prefix(SkillLibrary.maxAttached))))
        Task {
            let outcome = isDiscussion
                ? await discuss(to, schedule: schedule, first: first, review: draft.reviewHandoffs)
                : await askAll(to, first: first, keepAccess: keepAccess)
            endRound(outcome)
        }
        return rid
    }

    /// Everyone speaks in lane order. A lead opens, and also gets the last word.
    public static func schedule(_ ids: [UUID], passes: Int, lead: UUID?) -> [UUID] {
        let n = min(max(passes, 1), Bounds.maxPasses)
        guard let lead, ids.contains(lead) else { return (0..<n).flatMap { _ in ids } }
        let order = [lead] + ids.filter { $0 != lead }
        return Array((0..<n).flatMap { _ in order }.prefix(Bounds.maxTurnsPerRound - 1)) + [lead]
    }

    private func askAll(_ ids: [UUID], first: [PromptBuilder.Incoming], keepAccess: Bool) async -> RoundOutcome {
        for id in ids { runtime[id, default: .init()].state = .queued }
        var failures = 0
        var remaining = ids[...]
        let workers = (0..<min(ids.count, Bounds.concurrentAgents)).map { _ in
            Task { @MainActor in
                while let id = remaining.popFirst() {
                    guard await self.passesPauseGate() else { self.runtime[id]?.state = .idle; continue }
                    self.round?.turn += 1
                    if case .failure = await self.runTurn(id, incoming: first, others: [], turn: 1, total: 1, keepAccess: keepAccess) { failures += 1 }
                }
            }
        }
        for w in workers { await w.value }
        if round?.phase == .stopping { return .stopped }
        return failures == ids.count ? .failed : .finished
    }

    private func discuss(_ ids: [UUID], schedule: [UUID], first: [PromptBuilder.Incoming], review: Bool) async -> RoundOutcome {
        var inbox = Dictionary(uniqueKeysWithValues: ids.map { ($0, first) })
        var active = ids
        var repetition = RepetitionGuard()
        let lead = workspace(round?.workspaceID)?.leadID.flatMap { ids.contains($0) ? $0 : nil }

        for (index, id) in schedule.enumerated() {
            if index >= Bounds.maxTurnsPerRound { return .turnLimit }
            guard active.contains(id) else { continue }
            // With nothing new to read there is nothing to answer.
            guard let incoming = inbox[id], !incoming.isEmpty else { continue }
            var reply: Message?
            attempt: while true {
                guard await passesPauseGate() else { return .stopped }
                round?.turn = index + 1
                let names = active.filter { $0 != id }.compactMap { participant($0)?.name }
                switch await runTurn(id, incoming: incoming, others: names, turn: index + 1, total: round?.totalTurns ?? 1, keepAccess: true, lead: lead.flatMap(participant)?.name) {
                case .success(let m): reply = m; break attempt
                case .failure(let error):
                    if round?.phase == .stopping { return .stopped }
                    switch await pause(error.phrase, participant: id) {
                    case .proceed: continue attempt
                    case .skip: active.removeAll { $0 == id }; break attempt
                    case .stop: return .stopped
                    }
                }
            }
            inbox[id] = []
            guard let reply else { continue }
            if asksOwner { return .question }
            if reply.phrase != nil { continue }
            if repetition.isRepeat(reply.text) { note(Phrase("round.repeated", participant(id)?.name ?? ""), in: round?.workspaceID); return .repeated }

            let later = Set(schedule[(index + 1)...].prefix(max(0, Bounds.maxTurnsPerRound - index - 1)))
            let targets = active.filter { $0 != id && later.contains($0) }
            guard !targets.isEmpty else { continue }
            let secret = Redactor.containsSecret(reply.text)
            var text = reply.text
            if review || secret {
                switch await hold(reply, for: targets, secret: secret) {
                case .pass(let edited): text = edited
                case .withhold: setDelivery(reply.id, .withheld); continue
                case .stop: setDelivery(reply.id, .withheld); return .stopped
                }
            }
            setDelivery(reply.id, .passed(targets), edited: text == reply.text ? nil : text)
            let item = PromptBuilder.Incoming(from: participant(id)?.name ?? "?", kind: .handoff, text: text, isOwner: false, isLead: id == lead)
            for t in targets { inbox[t, default: []].append(item) }
        }
        return round?.phase == .stopping ? .stopped : .finished
    }

    private func runTurn(_ id: UUID, incoming: [PromptBuilder.Incoming], others: [String], turn: Int, total: Int, keepAccess: Bool, lead: String? = nil) async -> Result<Message, RelayError> {
        guard let r = round, let w = workspace(r.workspaceID), var p = participant(id) else { return .failure(.cancelled) }
        let a = adapter(for: p)
        if !state(of: id).probe.availability.canSend { await check(p, folder: w.folder) }
        if case .unavailable(let e) = state(of: id).probe.availability { return fail(id, p, e, r.id) }
        if round?.phase == .stopping { runtime[id]?.state = .idle; return .failure(.cancelled) }
        if !keepAccess, p.access == .work { p.access = .read }

        runtime[id, default: .init()].state = .working(since: Date())
        runtime[id]?.liveText = ""; runtime[id]?.activity = nil; runtime[id]?.helpers = []
        activeTurns.insert(id)

        let (events, sink) = AsyncStream.makeStream(of: TurnEvent.self)
        let listener = Task { for await e in events { self.handle(e, from: id, name: p.name, in: r) } }
        var timedOut = false
        let watchdog = Task {
            var spent = 0.0
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                // Time waiting for the owner does not count.
                if case .working = self.state(of: id).state { spent += 0.5 }
                if spent > self.turnTimeout { timedOut = true; await a.cancel(); return }
            }
        }
        let prompt = PromptBuilder.build(for: p.name, others: others, project: w.name.isEmpty ? URL(fileURLWithPath: w.folder).lastPathComponent : w.name, messages: incoming, turn: turn, of: total, lead: lead,
                                         abilities: lead == nil ? [] : r.plan.compactMap { participant($0) }.map { "\($0.name): \(PromptBuilder.ability($0))" }, helpers: p.usesHelpers)
        let result: Result<TurnResult, RelayError>
        do { result = .success(try await a.run(TurnRequest(prompt: prompt, folder: w.folder, participant: p)) { sink.yield($0) }) }
        catch let e as RelayError { result = .failure(e) }
        catch { result = .failure(.clientFailed(error.localizedDescription)) }
        watchdog.cancel()
        sink.finish()
        await listener.value

        activeTurns.remove(id)
        approvals.removeAll { $0.participantID == id }
        let helpers = state(of: id).helpers
        runtime[id]?.liveText = ""; runtime[id]?.activity = nil; runtime[id]?.manualPrompt = nil; runtime[id]?.helpers = []

        switch result {
        case .failure(let e): return fail(id, p, timedOut ? .timedOut : e, r.id)
        case .success(let t):
            runtime[id]?.state = .idle
            if state(of: id).signInRefused { setRefused(id, false); runtime[id]?.probe.availability = .ready(plan: nil) }
            if let u = t.usage {
                let total = state(of: id).usage + u
                runtime[id]?.usage = total
            }
            var text = String(t.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Bounds.maxReplyCharacters))
            // The marker is a signal to the app, not part of what the lead has to say.
            let asks = lead == p.name && text.contains(PromptBuilder.askMarker)
            if asks { text = text.replacingOccurrences(of: PromptBuilder.askMarker, with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
            asksOwner = asks && !text.isEmpty
            var m = Message(author: .participant(id), text: text, roundID: r.id)
            m.model = runtime[id]?.reportedModel
            m.blockedActions = t.blockedActions
            if !helpers.isEmpty { m.helpers = helpers }
            if text.isEmpty { m.phrase = Phrase("reply.empty", p.name) }
            else if text.contains(PromptBuilder.doneMarker), text.count < PromptBuilder.doneMarker.count + 12 { m.phrase = Phrase("reply.done", p.name) }
            update(w.id) {
                $0.messages.append(m)
                if let i = $0.rounds.firstIndex(where: { $0.id == r.id }) { $0.rounds[i].turns += 1 }
            }
            for r in SkillLibrary.requests(in: text) { if let n = saveSkill?(r.url, r.name, p.name) { note(Phrase("skill.savedBy", p.name, n), in: w.id) } }
            reports.append(TurnReport(name: p.name, text: m.phrase == nil ? text : nil, problem: m.phrase))
            return .success(m)
        }
    }

    private func setRefused(_ id: UUID, _ refused: Bool) {
        runtime[id, default: .init()].signInRefused = refused
        guard let w = workspaces.first(where: { $0.participants.contains { $0.id == id } })?.id else { return }
        update(w) { w in if let i = w.participants.firstIndex(where: { $0.id == id }) { w.participants[i].signInRefused = refused ? true : nil } }
    }

    /// A client has just finished its own sign-in, which counts for every project that uses it.
    public func signedIn(_ kind: ProviderKind, confirmed: Bool = true) {
        for p in workspaces.flatMap(\.participants) where p.kind == kind {
            if confirmed { setRefused(p.id, false) }
            if case .failed(let f) = state(of: p.id).state, f.key.hasPrefix("error.sign") { runtime[p.id]?.state = .idle }
        }
        workspaces.forEach { w in w.participants.filter { $0.kind == kind }.forEach { refresh(w.id, only: $0.id) } }
    }

    private func fail(_ id: UUID, _ p: Participant, _ e: RelayError, _ rid: UUID) -> Result<Message, RelayError> {
        switch e {
        case .cancelled: runtime[id, default: .init()].state = .idle
        case .limitReached(let until): runtime[id, default: .init()].state = .limited(until: until)
        default: runtime[id, default: .init()].state = .failed(e.phrase)
        }
        if e == .signedOut || e == .notInstalled { runtime[id]?.probe.availability = .unavailable(e) }
        if case .signInRefused = e { setRefused(id, true); runtime[id]?.probe.availability = .unverified }
        if case .notSubscription = e { runtime[id]?.probe.availability = .unavailable(e) }
        if round?.phase != .stopping || e != .cancelled {
            var m = Message(system: e.phrase, roundID: rid)
            m.author = .participant(id)
            if let w = round?.workspaceID {
                update(w) {
                    // Trying again and failing the same way is one problem, not a list of them.
                    if let last = $0.messages.last, last.author == m.author, last.phrase == m.phrase, last.roundID == rid { $0.messages.removeLast() }
                    $0.messages.append(m)
                }
            }
        }
        reports.append(TurnReport(name: p.name, text: nil, problem: e.phrase))
        return .failure(e)
    }

    private func handle(_ event: TurnEvent, from id: UUID, name: String, in r: ActiveRound) {
        switch event {
        case .session(let s):
            // The turn is active, so this bypasses updateParticipant's guard.
            update(r.workspaceID) { w in
                if let i = w.participants.firstIndex(where: { $0.id == id }) { w.participants[i].sessionRef = s }
            }
        case .model(let m): runtime[id]?.reportedModel = m
        case .text(let t):
            if (runtime[id]?.liveText.count ?? 0) < Bounds.maxReplyCharacters { runtime[id]?.liveText += t }
        case .helper(let hid, let label, let state):
            var list = self.state(of: id).helpers
            if let i = list.firstIndex(where: { $0.id == hid }) { list[i].state = state; if let label { list[i].label = String(label.prefix(80)) } }
            else if list.count < 50 { list.append(Helper(id: hid, label: String((label ?? "").prefix(80)), state: state)) }
            runtime[id]?.helpers = list
        case .activity(let a): runtime[id]?.activity = String(a.prefix(300))
        case .limits(let l):
            // A later update can omit windows; keep the last ones the client did report.
            if l.windows.isEmpty, var old = runtime[id]?.limits { old.status = l.status; old.reached = l.reached; runtime[id]?.limits = old }
            else { runtime[id]?.limits = l }
        case .manualPrompt(let t): runtime[id]?.manualPrompt = t; runtime[id]?.state = .waitingForPaste
        case .approval(let q):
            approvals.append(PendingApproval(workspaceID: r.workspaceID, participantID: id, request: q))
            runtime[id]?.state = .waitingApproval
            onEvent?(.approvalNeeded(r.id, name))
        case .approvalClosed(let q):
            approvals.removeAll { $0.participantID == id && $0.request.id == q }
            if !approvals.contains(where: { $0.participantID == id }) { runtime[id]?.state = .working(since: Date()) }
        }
    }

    private func endRound(_ outcome: RoundOutcome) {
        guard let r = round else { return }
        for id in r.plan where runtime[id]?.state == .queued { runtime[id]?.state = .idle }
        update(r.workspaceID) { w in
            if let i = w.rounds.firstIndex(where: { $0.id == r.id }) { w.rounds[i].endedAt = Date(); w.rounds[i].outcome = outcome }
            if !superseded, r.isDiscussion || outcome == .stopped { w.messages.append(Message(system: Phrase("round.end.\(outcome.rawValue)"), roundID: r.id)) }
        }
        held.removeAll()
        round = nil
        onEvent?(.roundEnded(r.id, outcome, reports))
    }

    private func note(_ phrase: Phrase, in id: UUID?) {
        guard let id else { return }
        update(id) { $0.messages.append(Message(system: phrase, roundID: round?.id)) }
    }

    private func setDelivery(_ id: UUID, _ delivery: Delivery, edited: String? = nil) {
        guard let w = round?.workspaceID else { return }
        update(w) { w in
            guard let i = w.messages.lastIndex(where: { $0.id == id }) else { return }
            w.messages[i].delivery = delivery
            w.messages[i].relayedText = edited
            if case .passed(let to) = delivery { w.messages[i].recipients = to }
        }
    }

    // MARK: Owner decisions

    private func hold(_ m: Message, for targets: [UUID], secret: Bool) async -> HandoffDecision {
        guard let r = round, r.phase != .stopping, case .participant(let from) = m.author else { return .stop }
        setDelivery(m.id, .held)
        held.append(HeldHandoff(id: m.id, workspaceID: r.workspaceID, from: from, to: targets, text: m.text, looksSecret: secret))
        let decision = await withCheckedContinuation { handoffWaiters[m.id] = $0 }
        held.removeAll { $0.id == m.id }
        return decision
    }

    public func decide(_ id: UUID, _ decision: HandoffDecision) { handoffWaiters.removeValue(forKey: id)?.resume(returning: decision) }

    /// Returns false when the round is stopping.
    private func passesPauseGate() async -> Bool {
        while round?.phase == .pausing || isPaused {
            if round?.phase == .pausing, pauseWaiter == nil {
                if await pause(Phrase("pause.owner"), participant: nil) == .stop { return false }
            } else { try? await Task.sleep(for: .milliseconds(100)) }
        }
        return round != nil && round?.phase != .stopping
    }
    private var isPaused: Bool { if case .paused = round?.phase { true } else { false } }

    private func pause(_ reason: Phrase, participant: UUID?) async -> PauseChoice {
        guard let id = round?.id, round?.phase != .stopping else { return .stop }
        round?.phase = .paused(reason, participant: participant)
        onEvent?(.paused(id, reason))
        let choice = await withCheckedContinuation { pauseWaiter = $0 }
        if choice != .stop { round?.phase = .running }
        return choice
    }

    /// Takes effect after the current reply; nothing is cut off.
    public func pauseRound() { if round?.phase == .running { round?.phase = .pausing } }

    public func continueRound(_ choice: PauseChoice = .proceed) {
        if choice == .stop { stopRound(); return }
        // The state changes with the press, not a moment later, so a second press cannot get lost.
        if let w = pauseWaiter { pauseWaiter = nil; round?.phase = .running; w.resume(returning: choice) }
        else if round?.phase == .pausing { round?.phase = .running }
    }

    public func stopRound() {
        guard round != nil else { return }
        round?.phase = .stopping
        if let w = pauseWaiter { pauseWaiter = nil; w.resume(returning: .stop) }
        for (_, w) in handoffWaiters { w.resume(returning: .stop) }
        handoffWaiters = [:]
        Task {
            // Repeat until every client has let go; cancelling twice is harmless.
            while !activeTurns.isEmpty {
                let current = activeTurns.compactMap { adapters[$0] }
                await withTaskGroup(of: Void.self) { g in for a in current { g.addTask { await a.cancel() } } }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    public func resolve(_ approval: PendingApproval, _ decision: ApprovalDecision) {
        guard approvals.contains(where: { $0.id == approval.id }), let a = adapters[approval.participantID] else { return }
        Task { await a.resolve(approval: approval.request.id, decision) }
    }

    public func submitManualReply(_ pid: UUID, _ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, state(of: pid).state == .waitingForPaste, let a = adapters[pid] else { return }
        Task { await a.submitManualReply(t) }
    }

    // MARK: Tasks

    public func addTask(_ title: String, assignee: UUID?, in id: UUID) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        update(id) { $0.tasks.append(WorkTask(title: String(t.prefix(300)), assignee: assignee)) }
    }
}
