import Foundation

/// Interface text stored as a key plus arguments, so history follows the selected language.
/// Arguments carry client or user text and are never translated.
public struct Phrase: Codable, Hashable, Sendable {
    public var key: String
    public var args: [String]
    public init(_ key: String, _ args: String...) { self.key = key; self.args = args }
}

public enum ProviderKind: String, Codable, Sendable, CaseIterable {
    case claudeCode, codex, antigravity, grok, acp, manual

    public var defaultName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Gemini (Antigravity)"
        case .grok: "Grok"
        case .acp: "ACP"
        case .manual: "Manual"
        }
    }

    /// Only the access levels AgentRelay can really request from this client.
    public var accessLevels: [AccessLevel] {
        switch self {
        case .claudeCode: [.talk, .read, .work]
        case .codex: [.read, .work]
        case .antigravity, .grok, .acp: [.clientManaged]
        case .manual: [.none]
        }
    }

    public var supportsModelChoice: Bool { self == .claudeCode || self == .codex || self == .antigravity }
}

public enum AccessLevel: String, Codable, Sendable {
    /// No tools at all.
    case talk
    /// Client may read; cannot write.
    case read
    /// Client may work in the project, with its own approval prompts in force.
    case work
    /// The client's own settings decide.
    case clientManaged
    /// Nothing runs on this Mac.
    case none
}

public struct Participant: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var kind: ProviderKind
    public var name: String
    public var model: String?
    public var effort: String?
    public var access: AccessLevel
    /// The client's own session identifier, so its native app can continue the conversation.
    public var sessionRef: String?
    /// ACP: the program and arguments the owner picked. Manual: an app bundle to open.
    public var programPath: String?
    public var arguments: [String] = []
    /// Manual participants without an app can open a web page the owner entered.
    public var openURL: String?
    public var colorIndex: Int = 0
    /// Kept across restarts, so a refused sign-in is never shown as connected again by mistake.
    public var signInRefused: Bool?
    /// Whether it may start sub-agents. Unset means yes.
    public var helpers: Bool?

    public init(kind: ProviderKind, name: String? = nil, colorIndex: Int = 0) {
        self.kind = kind
        self.name = name ?? kind.defaultName
        self.access = kind.accessLevels[0]
        self.colorIndex = colorIndex
    }
}

extension Participant {
    /// Both clients document sub-agents. Claude Code needs at least one tool for it, so not on "Talk only".
    public var canUseHelpers: Bool { kind == .codex || (kind == .claudeCode && access != .talk) }
    public var usesHelpers: Bool { canUseHelpers && helpers != false }
}

/// A sub-agent started by one of the agents. It inherits that agent's limits.
public struct Helper: Codable, Identifiable, Hashable, Sendable {
    public enum State: String, Codable, Sendable { case working, done, failed }
    public var id: String, label: String, state: State
    public init(id: String, label: String, state: State = .working) { self.id = id; self.label = label; self.state = state }
}

public enum MessageKind: String, Codable, Sendable, CaseIterable {
    case note, handoff, question, review
}

public enum Author: Codable, Hashable, Sendable {
    case owner, telegram, participant(UUID), system
}

public enum Delivery: Codable, Hashable, Sendable {
    /// Shown here, not passed to any other participant.
    case local
    case held
    case passed([UUID])
    case withheld
}

/// Another participant's words, carried along with their author.
public struct Quote: Codable, Hashable, Sendable {
    public var from: String, text: String
    public init(from: String, text: String) { self.from = from; self.text = text }
}

public struct Message: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var author: Author
    public var recipients: [UUID] = []
    public var kind: MessageKind = .note
    /// Exactly as written by the owner or agent.
    public var text: String
    public var phrase: Phrase?
    public var date = Date()
    public var roundID: UUID?
    public var delivery: Delivery = .local
    /// Set when the owner edited the text before passing it on.
    public var relayedText: String?
    public var model: String?
    public var blockedActions: [String] = []
    public var quote: Quote?
    public var helpers: [Helper]?
    /// Skills attached by the owner. The text itself stays in the library.
    public var skills: [SkillUse]?

    public init(author: Author, recipients: [UUID] = [], kind: MessageKind = .note, text: String, roundID: UUID? = nil) {
        self.author = author; self.recipients = recipients; self.kind = kind; self.text = text; self.roundID = roundID
    }
    public init(system phrase: Phrase, roundID: UUID? = nil) {
        self.author = .system; self.text = ""; self.phrase = phrase; self.roundID = roundID
    }
}

public enum TaskStatus: String, Codable, Sendable, CaseIterable { case todo, inProgress, review, done }

public struct WorkTask: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var title: String
    public var status: TaskStatus = .todo
    public var assignee: UUID?
    public var createdAt = Date()
    public init(title: String, assignee: UUID? = nil) { self.title = title; self.assignee = assignee }
}

public enum RoundOutcome: String, Codable, Sendable { case finished, stopped, repeated, turnLimit, failed, question }

public struct RoundRecord: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var startedAt: Date
    public var endedAt: Date?
    public var participantIDs: [UUID]
    public var turns: Int = 0
    public var outcome: RoundOutcome?
}

public struct Workspace: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var name: String
    public var folder: String
    /// Set while the project still waits for its first message to give it a name.
    public var awaitsName: Bool?
    public var participants: [Participant] = []
    public var messages: [Message] = []
    public var tasks: [WorkTask] = []
    public var rounds: [RoundRecord] = []
    public var createdAt = Date()
    /// The agent the owner put in charge of discussions. It directs the work, never permissions.
    public private(set) var leadID: UUID?
    /// True once the owner has made the choice, including choosing nobody.
    public private(set) var leadChosen: Bool?

    /// Codex, the ChatGPT agent, leads unless the owner decides otherwise.
    public mutating func applyDefaultLead() {
        if let leadID, !participants.contains(where: { $0.id == leadID }) { self.leadID = nil }
        guard leadChosen != true, leadID == nil, let codex = participants.first(where: { $0.kind == .codex }) else { return }
        put(codex.id)
    }
    public mutating func chooseLead(_ id: UUID?) { leadChosen = true; put(id) }
    private mutating func put(_ id: UUID?) {
        leadID = id
        // Lane order is speaking order, and the lead speaks first.
        if let i = participants.firstIndex(where: { $0.id == id }) { participants.insert(participants.remove(at: i), at: 0) }
    }
    public init(name: String, folder: String) {
        self.name = name; self.folder = folder
    }
}

/// Hard ceilings. The interface can choose lower values, never higher ones.
public enum Bounds {
    public static let maxPasses = 5
    public static let maxTurnsPerRound = 12
    public static let maxParticipants = 8
    public static let maxRelayCharacters = 6_000
    public static let maxDraftCharacters = 20_000
    public static let maxReplyCharacters = 200_000
    public static let maxMessagesKept = 2_000
    public static let concurrentAgents = 3
    public static let helpers = 3
    public static let turnTimeout: TimeInterval = 15 * 60
}

public enum RelayError: Error, Equatable, Sendable {
    case notInstalled
    case signedOut
    /// The client believes it is signed in, but its provider said no.
    case signInRefused(String)
    /// The client reports something other than the owner's own subscription sign-in.
    case notSubscription(String)
    case limitReached(resetsAt: Date?)
    case timedOut
    case cancelled
    case clientFailed(String)
    case protocolMismatch(String)

    public var phrase: Phrase {
        switch self {
        case .notInstalled: Phrase("error.notInstalled")
        case .signedOut: Phrase("error.signedOut")
        case .signInRefused(let m): Phrase("error.signInRefused", m)
        case .notSubscription(let m): Phrase("error.notSubscription", m)
        case .limitReached(let d): d.map { Phrase("error.limitUntil", "@date:\($0.timeIntervalSince1970)") } ?? Phrase("error.limit")
        case .timedOut: Phrase("error.timedOut")
        case .cancelled: Phrase("error.cancelled")
        case .clientFailed(let m): Phrase("error.clientFailed", m)
        case .protocolMismatch(let m): Phrase("error.protocol", m)
        }
    }
}
