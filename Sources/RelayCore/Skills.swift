import Foundation
import Observation

/// A strictly checked link to something on GitHub.
public struct GitHubLink: Equatable, Sendable {
    public var owner: String, repo: String, ref: String?, path: [String], isFile: Bool

    public init?(_ text: String) {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased().hasPrefix("github.com/") || t.lowercased().hasPrefix("www.github.com/") { t = "https://" + t }
        guard let c = URLComponents(string: t), c.scheme?.lowercased() == "https", c.user == nil, c.password == nil, c.port == nil, let host = c.host?.lowercased() else { return nil }
        var parts = c.path.split(separator: "/").map(String.init)
        guard parts.allSatisfy({ $0.wholeMatch(of: /[A-Za-z0-9._\- ]+/) != nil && $0 != "." && $0 != ".." }), parts.count >= 2 else { return nil }
        owner = parts[0]; repo = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
        parts.removeFirst(2)
        ref = nil; path = []; isFile = false
        switch host {
        case "raw.githubusercontent.com":
            guard parts.count >= 2 else { return nil }
            ref = parts[0]; path = Array(parts.dropFirst()); isFile = true
        case "github.com", "www.github.com":
            guard let kind = parts.first else { break }
            // Issues, settings and the like are not skills.
            guard ["tree", "blob", "raw"].contains(kind), parts.count >= 2 else { return nil }
            ref = parts[1]; path = Array(parts.dropFirst(2)); isFile = kind != "tree"
            if isFile, path.isEmpty { return nil }
        default: return nil
        }
    }

    public var url: String {
        var s = "https://github.com/\(owner)/\(repo)"
        if let ref { s += "/\(isFile ? "blob" : "tree")/\(ref)" + path.map { "/\($0)" }.joined() }
        return s.replacingOccurrences(of: " ", with: "%20")
    }

    public var defaultName: String {
        if isFile, let file = path.last {
            let base = (file as NSString).deletingPathExtension
            return ["skill", "readme"].contains(base.lowercased()) ? (path.dropLast().last ?? repo) : base
        }
        return path.last ?? repo
    }

    /// Where the skill's text can be: the file itself, or SKILL.md, or failing that the read-me.
    var candidates: [URL] {
        let base = "https://raw.githubusercontent.com/\(owner)/\(repo)/\(ref ?? "HEAD")" + path.map { "/\($0)" }.joined()
        return (isFile ? [base] : ["\(base)/SKILL.md", "\(base)/README.md"]).compactMap { URL(string: $0.replacingOccurrences(of: " ", with: "%20")) }
    }

    /// Every GitHub link in a piece of text, in order, without repeats.
    public static func all(in text: String) -> [GitHubLink] {
        var found: [GitHubLink] = []
        for m in text.matches(of: /(?:https:\/\/)?(?:www\.)?(?:raw\.githubusercontent|github)\.com\/[^\s<>()\[\]"'`,|]+/.ignoresCase()) {
            let t = String(m.output).trimmingCharacters(in: CharacterSet(charactersIn: ".;:!?*"))
            if let l = GitHubLink(t), !found.contains(where: { $0.url == l.url }) { found.append(l) }
        }
        return found
    }
}

public struct Skill: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var url: String
    public var name: String
    public var summary: String?
    /// The copy kept on this Mac.
    public var text: String?
    /// The agent that saved it, or nil for the owner.
    public var addedBy: String?
    public var addedAt = Date()
    public var fetchedAt: Date?
    public init(url: String, name: String, addedBy: String? = nil) { self.url = url; self.name = name; self.addedBy = addedBy }
}

/// A skill as attached to one message.
public struct SkillUse: Codable, Hashable, Sendable {
    public var name: String, url: String, text: String?
    public init(name: String, url: String, text: String? = nil) { self.name = name; self.url = url; self.text = text }
}

public protocol TextFetching: Sendable { func get(_ url: URL) async throws -> (Data, Int) }

/// Public files only: no sign-in, no cookies, and no redirects to other sites.
public final class GitHubFetcher: NSObject, TextFetching, URLSessionTaskDelegate, Sendable {
    public func get(_ url: URL) async throws -> (Data, Int) {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil; c.urlCache = nil; c.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: c, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(from: url)
        var data = Data()
        for try await b in bytes { data.append(b); if data.count >= SkillLibrary.maxFile { break } }
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
    public func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest q: URLRequest) async -> URLRequest? {
        q.url?.host == "raw.githubusercontent.com" ? q : nil
    }
}

/// Skills the owner keeps. Nothing here is used until the owner attaches it to a message.
@MainActor @Observable
public final class SkillLibrary {
    public private(set) var skills: [Skill]
    public private(set) var fetching: Set<UUID> = []
    /// Links whose text could not be read, for example from a private repository.
    public private(set) var unreadable: Set<UUID> = []
    public nonisolated static let maxFile = 200_000
    public nonisolated static let maxAttached = 5
    public nonisolated static let maxPerReply = 5
    public nonisolated static let limit = 500
    @ObservationIgnored private let store: Store
    @ObservationIgnored private let fetcher: any TextFetching

    public init(store: Store, fetcher: any TextFetching = GitHubFetcher()) {
        self.store = store; self.fetcher = fetcher
        skills = store.load([Skill].self, "skills.json") ?? []
    }
    private func save() { try? store.write(skills, "skills.json") }

    /// Adds every GitHub link in the pasted text and keeps a copy of each. Returns how many are new, or nil if there was no link.
    @discardableResult
    public func add(pasted text: String) -> Int? {
        let links = GitHubLink.all(in: text)
        guard !links.isEmpty else { return nil }
        let new = links.compactMap { insert($0, name: nil, by: nil) }
        new.forEach { id in Task { await fetch(id) } }
        return new.count
    }

    /// An agent may save a link. It is only fetched once the owner opens or uses it.
    public func suggest(_ url: String, name: String?, by agent: String) -> String? {
        guard let link = GitHubLink(url), let id = insert(link, name: name, by: agent) else { return nil }
        return skills.first { $0.id == id }?.name
    }

    private func insert(_ link: GitHubLink, name: String?, by: String?) -> UUID? {
        guard skills.count < Self.limit, !skills.contains(where: { $0.url.lowercased() == link.url.lowercased() }) else { return nil }
        let clean = name.map { String($0.filter { !$0.isNewline }.trimmingCharacters(in: .whitespaces).prefix(80)) }
        let s = Skill(url: link.url, name: clean.flatMap { $0.isEmpty ? nil : $0 } ?? link.defaultName, addedBy: by)
        skills.insert(s, at: 0); save()
        return s.id
    }

    public func remove(_ id: UUID) { skills.removeAll { $0.id == id }; unreadable.remove(id); save() }
    public func rename(_ id: UUID, _ name: String) {
        guard let i = skills.firstIndex(where: { $0.id == id }), !name.isEmpty else { return }
        skills[i].name = String(name.prefix(80)); save()
    }

    /// Keeps the newest copy that could be read. A failure never discards an older one.
    public func fetch(_ id: UUID) async {
        guard let s = skills.first(where: { $0.id == id }), let link = GitHubLink(s.url), !fetching.contains(id) else { return }
        fetching.insert(id); defer { fetching.remove(id) }
        for url in link.candidates {
            guard let (data, status) = try? await fetcher.get(url), status == 200, !data.contains(0) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            guard let i = skills.firstIndex(where: { $0.id == id }) else { return }
            let head = Self.frontMatter(text)
            if skills[i].fetchedAt == nil, skills[i].name == link.defaultName, let n = head["name"] { skills[i].name = String(n.prefix(80)) }
            skills[i].summary = head["description"].map { String($0.prefix(400)) } ?? skills[i].summary
            skills[i].text = text; skills[i].fetchedAt = Date()
            unreadable.remove(id); save()
            return
        }
        unreadable.insert(id)
    }

    /// The chosen skills, with a copy fetched first where there is none yet.
    public func prepare(_ ids: [UUID]) async -> [SkillUse] {
        for id in ids.prefix(Self.maxAttached) where skills.first(where: { $0.id == id })?.text == nil { await fetch(id) }
        return ids.prefix(Self.maxAttached).compactMap { id in skills.first { $0.id == id }.map { SkillUse(name: $0.name, url: $0.url, text: $0.text) } }
    }

    /// `name:` and `description:` from the block at the top of a SKILL.md.
    nonisolated static func frontMatter(_ text: String) -> [String: String] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return [:] }
        var out: [String: String] = [:], key: String?
        for l in lines[1..<end] {
            if let m = l.wholeMatch(of: /([A-Za-z_\-]+):\s*(.*)/) {
                key = String(m.output.1).lowercased()
                let v = String(m.output.2).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                out[key!] = [">", "|", ">-", "|-"].contains(v) ? "" : v
            } else if let k = key, l.first?.isWhitespace == true { out[k] = ((out[k] ?? "") + " " + l.trimmingCharacters(in: .whitespaces)).trimmingCharacters(in: .whitespaces) }
        }
        return out.filter { !$0.value.isEmpty }
    }

    /// Lines such as `SAVE SKILL: https://github.com/owner/repo | Name` in an agent's reply.
    nonisolated static func requests(in reply: String) -> [(url: String, name: String?)] {
        reply.components(separatedBy: .newlines).compactMap { line -> (String, String?)? in
            guard let m = line.firstMatch(of: /^[\s>*\-`]*SAVE SKILL:\s*(\S+)\s*(?:\|\s*(.+))?$/.ignoresCase()) else { return nil }
            let trim = CharacterSet(charactersIn: "`*<> ")
            return (String(m.output.1).trimmingCharacters(in: trim), m.output.2.map { String($0).trimmingCharacters(in: trim) })
        }.prefix(maxPerReply).map { $0 }
    }
}
