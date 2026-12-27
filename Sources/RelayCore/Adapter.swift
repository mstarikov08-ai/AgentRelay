import Foundation

public struct ModelOption: Hashable, Sendable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var efforts: [String]
    public var isDefault: Bool
    public init(id: String, name: String, efforts: [String], isDefault: Bool = false) {
        self.id = id; self.name = name; self.efforts = efforts; self.isDefault = isDefault
    }
}

public enum Availability: Equatable, Sendable {
    case unchecked
    case checking
    /// The official client confirmed a subscription sign-in. `plan` is what it reported.
    case ready(plan: String?)
    /// Installed, but the client offers no documented way to confirm its sign-in first.
    case unverified
    case manual
    case unavailable(RelayError)

    public var canSend: Bool {
        switch self {
        case .ready, .unverified, .manual: true
        case .unchecked, .checking, .unavailable: false
        }
    }
}

public struct Probe: Equatable, Sendable {
    public var availability: Availability
    public var version: String?
    public var programPath: String?
    public var models: [ModelOption] = []
    public var checkedAt = Date()
    public init(_ availability: Availability, version: String? = nil, programPath: String? = nil, models: [ModelOption] = []) {
        self.availability = availability; self.version = version; self.programPath = programPath; self.models = models
    }
}

public struct LimitWindow: Equatable, Sendable, Codable {
    public var name: String?
    public var minutes: Int?
    public var usedPercent: Int?
    public var resetsAt: Date?
    public init(name: String? = nil, minutes: Int? = nil, usedPercent: Int? = nil, resetsAt: Date? = nil) {
        self.name = name; self.minutes = minutes; self.usedPercent = usedPercent; self.resetsAt = resetsAt
    }
}

/// What an official client itself reported about plan limits. Nothing here is estimated.
public struct LimitReport: Equatable, Sendable, Codable {
    public var windows: [LimitWindow]
    /// The client's own word, such as "allowed" or "rejected".
    public var status: String?
    public var plan: String?
    public var source: String
    public var reportedAt: Date
    public var reached: Bool
    /// Shown exactly as the client printed it, when it documents text but not fields.
    public var clientText: String?
    public init(windows: [LimitWindow], status: String? = nil, plan: String? = nil, source: String, reportedAt: Date = Date(), reached: Bool = false, clientText: String? = nil) {
        self.clientText = clientText; self.windows = windows; self.status = status; self.plan = plan; self.source = source
        self.reportedAt = reportedAt; self.reached = reached
    }
}

/// Token counts the client reported for turns run here. Not a share of any plan.
public struct RunUsage: Equatable, Sendable, Codable {
    public var input = 0, cached = 0, output = 0, turns = 0
    public init(input: Int = 0, cached: Int = 0, output: Int = 0, turns: Int = 0) {
        self.input = input; self.cached = cached; self.output = output; self.turns = turns
    }
    public static func + (a: Self, b: Self) -> Self {
        .init(input: a.input + b.input, cached: a.cached + b.cached, output: a.output + b.output, turns: a.turns + b.turns)
    }
}

public struct ApprovalRequest: Identifiable, Equatable, Sendable {
    public enum Subject: String, Sendable { case command, files, permissions, tool }
    public var id: String
    public var subject: Subject
    /// Exactly what the client asked to do.
    public var detail: String
    public var reason: String?
    public var folder: String?
    public init(id: String, subject: Subject, detail: String, reason: String? = nil, folder: String? = nil) {
        self.id = id; self.subject = subject; self.detail = detail; self.reason = reason; self.folder = folder
    }
}

public enum ApprovalDecision: Sendable { case allowOnce, decline }

public enum TurnEvent: Sendable {
    case session(String)
    case model(String)
    case text(String)
    case activity(String)
    /// A sub-agent started or finished. `label` is nil when only the state changed.
    case helper(id: String, label: String?, state: Helper.State)
    case approval(ApprovalRequest)
    case approvalClosed(String)
    case limits(LimitReport)
    /// Manual participants: the prompt is ready for the owner to carry across.
    case manualPrompt(String)
}

public struct TurnRequest: Sendable {
    public var prompt: String
    public var folder: String
    public var participant: Participant
    public init(prompt: String, folder: String, participant: Participant) {
        self.prompt = prompt; self.folder = folder; self.participant = participant
    }
}

public struct TurnResult: Sendable {
    public var text: String
    public var usage: RunUsage?
    public var blockedActions: [String]
    public init(text: String, usage: RunUsage? = nil, blockedActions: [String] = []) {
        self.text = text; self.usage = usage; self.blockedActions = blockedActions
    }
}

public protocol ParticipantAdapter: Sendable {
    func probe(folder: String) async -> Probe
    /// Fresh plan limits, when the client documents a read-only way to ask.
    func limits(folder: String) async -> LimitReport?
    func run(_ request: TurnRequest, emit: @escaping @Sendable (TurnEvent) -> Void) async throws -> TurnResult
    func resolve(approval id: String, _ decision: ApprovalDecision) async
    func submitManualReply(_ text: String) async
    func cancel() async
    func shutdown() async
}

extension ParticipantAdapter {
    public func limits(folder: String) async -> LimitReport? { nil }
    public func resolve(approval id: String, _ decision: ApprovalDecision) async {}
    public func submitManualReply(_ text: String) async {}
    public func shutdown() async { await cancel() }
}

public enum ClientLocator {
    static let codexInApp = "Contents/Resources/codex-cli/bin/codex"

    public static func find(_ kind: ProviderKind, chosen: String? = nil) -> String? {
        if let chosen { return FileManager.default.isExecutableFile(atPath: chosen) ? chosen : nil }
        switch kind {
        case .claudeCode: return onPath("claude")
        case .codex:
            return onPath("codex") ?? ["/Applications/ChatGPT.app", "\(NSHomeDirectory())/Applications/ChatGPT.app"]
                .map { "\($0)/\(codexInApp)" }.first(where: FileManager.default.isExecutableFile(atPath:))
        case .antigravity: return onPath("agy")
        case .grok: return onPath("grok")
        case .acp, .manual: return nil
        }
    }

    static func onPath(_ name: String) -> String? {
        ClientEnvironment.searchPath.map { "\($0)/\(name)" }.first(where: FileManager.default.isExecutableFile(atPath:))
    }

    /// Google's terms bar third-party software from using the Gemini CLI sign-in.
    public static func isDisallowedACPProgram(_ path: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path.lowercased()
        return URL(fileURLWithPath: path).lastPathComponent.lowercased() == "gemini" || resolved.contains("gemini-cli")
    }

    static func version(_ path: String) async -> String? {
        guard let r = try? await ChildProcess.capture(path, ["--version"]), r.status == 0 else { return nil }
        return r.output.split(separator: "\n").first.map(String.init)
    }

    /// Well-known AI apps found in the Applications folders. Finding an app says nothing about its sign-in.
    public static func installedAIApps() -> [URL] {
        let known: Set<String> = ["claude", "chatgpt", "gemini", "grok", "grok build", "perplexity", "comet", "copilot", "microsoft copilot",
                                  "cursor", "windsurf", "antigravity", "lm studio", "ollama", "jan", "deepseek", "poe", "le chat", "msty", "zed", "kimi", "qwen"]
        return ["/Applications", "\(NSHomeDirectory())/Applications"].flatMap { dir in
            ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "app" && known.contains($0.deletingPathExtension().lastPathComponent.lowercased()) }
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
