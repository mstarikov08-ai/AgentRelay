import Foundation

/// Plain JSON files, readable only by the owner's account.
public final class Store: @unchecked Sendable {
    public let root: URL
    private let discard: @Sendable (URL) -> Void
    public init(root: URL? = nil, discard: @escaping @Sendable (URL) -> Void = { try? FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        self.discard = discard
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AgentRelay", isDirectory: true)
        try? FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    private var projects: URL { root.appendingPathComponent("projects", isDirectory: true) }

    public func loadWorkspaces() -> [Workspace] {
        let files = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            // Earlier versions had a scripted demo project. It is no longer part of the app.
            if (try? JSON(parsing: data))?["isDemo"].bool == true { discard(url); return nil }
            if let w = try? JSONDecoder().decode(Workspace.self, from: data) { return w }
            // Keep an unreadable file aside instead of overwriting it.
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("unreadable"))
            return nil
        }.sorted { $0.createdAt < $1.createdAt }
    }
    public func save(_ w: Workspace) throws { try write(w, to: projects.appendingPathComponent("\(w.id.uuidString).json")) }
    public func delete(_ id: UUID) { discard(projects.appendingPathComponent("\(id.uuidString).json")) }

    public func load<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        (try? Data(contentsOf: root.appendingPathComponent(name))).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
    public func write<T: Encodable>(_ value: T, _ name: String) throws { try write(value, to: root.appendingPathComponent(name)) }
    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
