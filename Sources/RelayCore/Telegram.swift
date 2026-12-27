import Foundation
import Observation
import Security

// MARK: Transport

public protocol HTTPTransport: Sendable {
    func post(_ url: URL, body: Data, timeout: TimeInterval) async throws -> (Data, Int)
}

public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession
    public init() {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil; c.httpCookieStorage = nil; c.httpShouldSetCookies = false
        session = URLSession(configuration: c)
    }
    public func post(_ url: URL, body: Data, timeout: TimeInterval) async throws -> (Data, Int) {
        var r = URLRequest(url: url, timeoutInterval: timeout)
        r.httpMethod = "POST"; r.httpBody = body
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.data(for: r)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// Never carries the request address, because Telegram puts the token in it.
public enum TelegramError: Error, Equatable, Sendable {
    case badToken, conflict, offline, slowDown(Int), rejected(Int)
}

public struct TelegramAPI: Sendable {
    private let token: String
    private let http: any HTTPTransport
    public init(token: String, http: any HTTPTransport) { self.token = token; self.http = http }

    public static func looksValid(_ token: String) -> Bool { token.wholeMatch(of: /[0-9]{6,12}:[A-Za-z0-9_\-]{30,60}/) != nil }

    func call(_ method: String, _ params: JSON, timeout: TimeInterval = 20) async throws(TelegramError) -> JSON {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/\(method)") else { throw .badToken }
        let data: Data, status: Int
        do { (data, status) = try await http.post(url, body: params.encoded(), timeout: timeout) } catch { throw .offline }
        let json = (try? JSON(parsing: data)) ?? .null
        if status == 200, json["ok"].bool == true { return json["result"] }
        switch status {
        case 401, 404: throw .badToken
        case 409: throw .conflict
        case 429: throw .slowDown(min(max(json["parameters"]["retry_after"].int ?? 30, 1), 3600))
        case 500...: throw .offline
        default: throw .rejected(status)
        }
    }
}

public protocol TokenVault: Sendable {
    func read() -> String?
    func write(_ token: String) throws
    func erase()
}

public struct KeychainVault: TokenVault {
    public init() {}
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "local.agentrelay.telegram-bot", kSecAttrAccount as String: "bot-token"]
    }
    public func read() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let d = item as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    public func write(_ token: String) throws {
        erase()
        var q = query
        q[kSecValueData as String] = Data(token.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        q[kSecAttrLabel as String] = "AgentRelay Telegram bot"
        let s = SecItemAdd(q as CFDictionary, nil)
        guard s == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(s)) }
    }
    public func erase() { SecItemDelete(query as CFDictionary) }
}

// MARK: Remote inbox

public struct TelegramSettings: Codable, Equatable, Sendable {
    public struct Pairing: Codable, Equatable, Sendable { public var chatID: Int, userID: Int, botID: Int; public var name: String }
    public var enabled = false
    public var hasToken = false
    public var workspaceID: UUID?
    public var participantIDs: Set<UUID> = []
    public var sendExcerpts = false
    public var allowWork = false
    public var pairing: Pairing?
    public var lastUpdateID = 0
    public init() {}
}

@MainActor @Observable
public final class TelegramInbox {
    public enum State: Equatable, Sendable {
        case off, connecting
        case pairing(code: String, expires: Date)
        case confirm(TelegramSettings.Pairing)
        case listening
        case problem(Phrase)
    }
    public struct Withheld: Identifiable, Equatable, Sendable { public var id = UUID(); public var name: String; public var text: String }

    public private(set) var settings: TelegramSettings
    public private(set) var state: State = .off
    public private(set) var botName: String?
    public private(set) var queued: [(text: String, to: [UUID])] = []
    /// Replies that looked sensitive. They leave the Mac only if the owner releases them here.
    public private(set) var withheld: [Withheld] = []
    public private(set) var lastMessageAt: Date?

    static let codeLifetime: TimeInterval = 600
    static let maxAge: TimeInterval = 120
    static let perMinute = 10
    static let maxQueue = 5
    static let excerptLength = 700

    @ObservationIgnored private let engine: RelayEngine
    @ObservationIgnored private let store: Store
    @ObservationIgnored private let vault: any TokenVault
    @ObservationIgnored private let http: any HTTPTransport
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let say: (Phrase) -> String
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var api: TelegramAPI?
    @ObservationIgnored private var botID: Int?
    @ObservationIgnored private var badCodes = 0
    @ObservationIgnored private var recent: [Date] = []
    /// Nothing sent at or before this second is ever accepted.
    @ObservationIgnored private var acceptAfter = Date.distantFuture
    @ObservationIgnored private var needsBoundary = true
    @ObservationIgnored private var remoteRounds: Set<UUID> = []

    public init(engine: RelayEngine, store: Store, vault: any TokenVault = KeychainVault(), http: any HTTPTransport = URLSessionTransport(),
                now: @escaping () -> Date = Date.init, say: @escaping (Phrase) -> String) {
        self.engine = engine; self.store = store; self.vault = vault; self.http = http; self.now = now; self.say = say
        settings = store.load(TelegramSettings.self, "telegram.json") ?? TelegramSettings()
        engine.onEvent = { [weak self] in self?.handle($0) }
    }

    private func persist() { try? store.write(settings, "telegram.json") }
    public func configure(_ change: (inout TelegramSettings) -> Void) {
        let pairing = settings.pairing, last = settings.lastUpdateID, enabled = settings.enabled, token = settings.hasToken
        change(&settings)
        settings.pairing = pairing; settings.lastUpdateID = last; settings.enabled = enabled; settings.hasToken = token
        persist()
    }

    /// The token goes straight to the Keychain and is never shown again.
    public func saveToken(_ token: String) -> Phrase? {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TelegramAPI.looksValid(t) else { return Phrase("telegram.badTokenFormat") }
        stopPolling()
        do { try vault.write(t) } catch { return Phrase("telegram.keychainFailed") }
        settings = { var s = settings; s.hasToken = true; s.enabled = false; s.pairing = nil; s.lastUpdateID = 0; return s }()
        persist()
        return nil
    }

    /// Forgets the token and the paired chat.
    public func revoke() {
        stopPolling()
        vault.erase()
        let keep = settings
        settings = TelegramSettings()
        settings.workspaceID = keep.workspaceID; settings.participantIDs = keep.participantIDs
        botName = nil; botID = nil; withheld = []
        persist()
    }

    public func disable() { stopPolling(); settings.enabled = false; persist() }

    /// Resumes only if the owner had left it on and a chat is paired.
    public func resumeIfEnabled() { if settings.enabled, settings.pairing != nil { enable() } }

    public func enable() {
        guard settings.pairing != nil else { return }
        settings.enabled = true; persist()
        start(as: .listening)
    }

    public func beginPairing() {
        settings.pairing = nil; settings.enabled = false; persist()
        badCodes = 0
        start(as: .pairing(code: Self.makeCode(), expires: now().addingTimeInterval(Self.codeLifetime)))
    }

    public func confirmPairing(_ accept: Bool) {
        guard case .confirm(let p) = state else { return }
        guard accept else { stopPolling(); return }
        settings.pairing = p; persist()
        enable()
        reply(Phrase("telegram.paired"))
    }

    static func makeCode() -> String {
        let alphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
        var rng = SystemRandomNumberGenerator()   // cryptographically secure on macOS
        let c = (0..<12).map { _ in alphabet.randomElement(using: &rng)! }
        return String(c[0..<4]) + "-" + String(c[4..<8]) + "-" + String(c[8..<12])
    }

    public func stopPolling() {
        loop?.cancel(); loop = nil; api = nil; queued = []; remoteRounds = []
        state = .off
    }

    /// Telegram keeps undelivered messages for up to a day. After a start, a wake or a lost
    /// connection, that backlog is thrown away before anything new is accepted.
    public func moveBoundary() {
        // Telegram dates have whole seconds, so the current second is ambiguous and is refused too.
        acceptAfter = Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down))
        needsBoundary = true
    }

    private func discardBacklog(_ api: TelegramAPI) async throws(TelegramError) {
        var ownerWaiting = false
        while !Task.isCancelled {
            // This does not depend on either clock: whatever is already queued is old.
            let old = try await api.call("getUpdates", ["offset": .number(Double(settings.lastUpdateID + 1)), "timeout": 0, "limit": 100, "allowed_updates": ["message"]]).array
            guard !Task.isCancelled else { return }
            if old.isEmpty { break }
            for u in old {
                guard let id = u["update_id"].int else { continue }
                settings.lastUpdateID = max(settings.lastUpdateID, id)
                if let p = settings.pairing, Self.privateSender(u["message"]) == p.userID { ownerWaiting = true }
            }
            persist()
        }
        acceptAfter = Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down))
        needsBoundary = false
        if ownerWaiting, settings.enabled { reply(Phrase("telegram.stale")) }
    }

    /// The sender of an ordinary private message, or nil for anything else.
    private static func privateSender(_ m: JSON) -> Int? {
        guard m["chat"]["type"].string == "private", let chat = m["chat"]["id"].int, let user = m["from"]["id"].int, chat == user,
              m["from"]["is_bot"].bool != true, m["sender_chat"].isNull, m["forward_origin"].isNull, m["via_bot"].isNull else { return nil }
        return user
    }

    private func start(as goal: State) {
        stopPolling()
        guard settings.hasToken, let token = vault.read() else { state = .problem(Phrase("telegram.noToken")); return }
        state = .connecting
        moveBoundary()
        let api = TelegramAPI(token: token, http: http)
        self.api = api
        loop = Task { [weak self] in
            var delay = 5
            var connected = false
            while !Task.isCancelled {
                do throws(TelegramError) {
                    if !connected {
                        let me = try await api.call("getMe", [:])
                        guard !Task.isCancelled, let self else { return }
                        self.botID = me["id"].int; self.botName = me["username"].string
                        if let p = self.settings.pairing, p.botID != self.botID {
                            self.disable(); self.settings.pairing = nil; self.persist()
                            self.state = .problem(Phrase("telegram.otherBot")); return
                        }
                        connected = true
                    }
                    guard let self else { return }
                    if self.needsBoundary { try await self.discardBacklog(api) }
                    guard !Task.isCancelled else { return }
                    switch self.state { case .connecting, .problem: self.state = goal; default: break }
                    let asked = ContinuousClock.now
                    let updates = try await api.call("getUpdates", ["offset": .number(Double(self.settings.lastUpdateID + 1)), "timeout": 25, "limit": 20, "allowed_updates": ["message"]], timeout: 40)
                    guard !Task.isCancelled else { return }
                    delay = 5
                    // A poll cannot outlast its own timeout unless the Mac slept through it.
                    if ContinuousClock.now - asked > .seconds(60) { self.moveBoundary() }
                    self.checkCodeExpiry()
                    if self.state == .off { return }
                    for u in updates.array { self.receive(u) }
                    if self.state == .off { return }
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    var wait = delay
                    self.moveBoundary()
                    switch error {
                    case .badToken: self.state = .problem(Phrase("telegram.badToken")); return
                    // Another program or a webhook owns this bot. It is reported, never changed.
                    case .conflict: self.state = .problem(Phrase("telegram.conflict")); return
                    case .slowDown(let s): wait = s
                    case .offline, .rejected: self.state = .problem(Phrase("telegram.offline"))
                    }
                    delay = min(delay * 2, 60)
                    try? await Task.sleep(for: .seconds(wait))
                    self.checkCodeExpiry(goal)
                    if self.state == .off { return }
                }
            }
        }
    }

    private func checkCodeExpiry(_ goal: State? = nil) {
        for s in [state, goal] { if case .pairing(_, let expires) = s, now() >= expires { stopPolling() } }
    }

    // MARK: Incoming

    func receive(_ update: JSON) {
        // Recorded first, so a message is never handled twice even after a crash.
        guard let id = update["update_id"].int, id > settings.lastUpdateID else { return }
        settings.lastUpdateID = id; persist()
        let m = update["message"], from = m["from"]
        guard let userID = Self.privateSender(m), let text = m["text"].string, let sent = m["date"].double else { return }
        let date = Date(timeIntervalSince1970: sent)
        let stale = now().timeIntervalSince(date) > Self.maxAge || date <= acceptAfter

        if case .pairing(let code, let expires) = state {
            guard !stale, now() < expires else { return }
            let given = text.split(separator: " ").last.map { $0.uppercased() } ?? ""
            guard given == code else {
                badCodes += 1
                if badCodes >= 5 { stopPolling() }
                return
            }
            let name = [from["first_name"].string, from["username"].string.map { "@\($0)" }].compactMap { $0 }.joined(separator: " ")
            // The code is spent now. The owner still has to accept this account on the Mac.
            state = .confirm(.init(chatID: userID, userID: userID, botID: botID ?? 0, name: String(name.prefix(80))))
            return
        }
        guard state == .listening, settings.enabled, let p = settings.pairing, p.chatID == userID, p.userID == userID else { return }
        guard !stale else { reply(Phrase("telegram.stale")); return }
        recent = recent.filter { now().timeIntervalSince($0) < 60 }
        guard recent.count < Self.perMinute else { return }
        recent.append(now())
        lastMessageAt = now()
        route(text)
    }

    private func route(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 4_000 else { reply(Phrase("telegram.tooLong")); return }
        guard let w = engine.workspace(settings.workspaceID) else { reply(Phrase("telegram.noProject")); return }
        let allowed = w.participants.filter { settings.participantIDs.contains($0.id) }
        guard !allowed.isEmpty else { reply(Phrase("telegram.noAgents")); return }

        var body = text, to = allowed.map(\.id)
        if let f = text.first, f == "/" || f == "@" {
            let parts = text.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            let word = parts[0].dropFirst().split(separator: "@").first.map { $0.lowercased() } ?? ""
            body = parts.count > 1 ? String(parts[1]) : ""
            switch word {
            case "status": reply(Phrase("telegram.status", statusLines(allowed))); return
            case "stop":
                queued = []
                // Only work that started here can be stopped from here.
                if let r = engine.round, remoteRounds.contains(r.id) { engine.stopRound() } else { reply(Phrase("telegram.nothingToStop")) }
                return
            case "all": break
            default:
                guard let p = allowed.first(where: { Self.handle(for: $0.name) == word }) else {
                    reply(Phrase("telegram.help", allowed.map { "/\(Self.handle(for: $0.name))" }.joined(separator: " "))); return
                }
                to = [p.id]
            }
            guard !body.isEmpty else { reply(Phrase("telegram.empty")); return }
        }
        if engine.round != nil {
            guard queued.count < Self.maxQueue else { reply(Phrase("telegram.queueFull")); return }
            queued.append((body, to))
            reply(Phrase("telegram.queued", "\(queued.count)"))
        } else { submit(body, to) }
    }

    /// Lets people type `/claude` for "Claude Code".
    public static func handle(for name: String) -> String {
        name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first.map(String.init) ?? name.lowercased()
    }

    private func submit(_ text: String, _ to: [UUID]) {
        guard let id = settings.workspaceID else { return }
        do {
            remoteRounds.insert(try engine.send(Draft(text: text, recipients: to), in: id, fromTelegram: true, keepAccess: settings.allowWork))
            reply(Phrase("telegram.sent", to.compactMap { engine.participant($0)?.name }.joined(separator: ", ")))
        } catch { reply(error.phrase) }
    }

    private func statusLines(_ people: [Participant]) -> String {
        people.map { p in
            let r = engine.state(of: p.id)
            let key = switch r.state {
            case .idle, .queued: r.probe.availability.canSend ? "state.idle" : "state.unavailable"
            case .working: "state.working"
            case .waitingApproval: "state.approval"
            case .waitingForPaste: "state.paste"
            case .limited: "state.limited"
            case .failed: "state.failed"
            }
            return "\(p.name): \(say(Phrase(key)))"
        }.joined(separator: "\n")
    }

    // MARK: Outgoing

    private func handle(_ event: EngineEvent) {
        switch event {
        case .approvalNeeded(let id, let name) where remoteRounds.contains(id): reply(Phrase("telegram.approval", name))
        case .paused(let id, let reason) where remoteRounds.contains(id): reply(reason)
        case .roundEnded(let id, _, let reports):
            if remoteRounds.remove(id) != nil { reports.forEach(report) }
            if state == .listening, !queued.isEmpty {
                let next = queued.removeFirst()
                Task { self.submit(next.text, next.to) }
            }
        default: break
        }
    }

    private func report(_ r: TurnReport) {
        guard let text = r.text else { if let p = r.problem { send("\(r.name): \(say(p))") }; return }
        guard settings.sendExcerpts else { reply(Phrase("telegram.answered", r.name, "\(text.count)")); return }
        if Redactor.containsSecret(text) {
            if withheld.count >= 20 { withheld.removeFirst() }
            withheld.append(Withheld(name: r.name, text: Self.excerpt(text)))
            reply(Phrase("telegram.withheld", r.name))
        } else { send("\(r.name):\n\(Self.excerpt(text))") }
    }

    static func excerpt(_ text: String) -> String {
        let clean = Redactor.redact(text).replacingOccurrences(of: NSHomeDirectory(), with: "~")
        return clean.count <= excerptLength ? clean : String(clean.prefix(excerptLength)) + "…"
    }

    public func release(_ id: UUID, send ok: Bool) {
        guard let i = withheld.firstIndex(where: { $0.id == id }) else { return }
        let w = withheld.remove(at: i)
        if ok { send("\(w.name):\n\(w.text)") }
    }

    private func reply(_ p: Phrase) { send(say(p)) }

    private func send(_ text: String) {
        // The paired chat is the only place a message can ever go.
        guard let api, let chat = settings.pairing?.chatID else { return }
        let body: JSON = ["chat_id": .number(Double(chat)), "text": .string(String(text.prefix(4_000))), "link_preview_options": ["is_disabled": true]]
        Task { _ = try? await api.call("sendMessage", body) }
    }
}
