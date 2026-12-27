import Foundation
import Testing
@testable import RelayCore

struct L10nTests {
    let en = L10n.table(.en), ru = L10n.table(.ru)
    static let sources: [String] = {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        return ["AgentRelay", "RelayCore"].flatMap { d in
            (try! FileManager.default.contentsOfDirectory(at: root.appendingPathComponent(d), includingPropertiesForKeys: nil)).filter { $0.pathExtension == "swift" }
        }.map { try! String(contentsOf: $0, encoding: .utf8) }
    }()

    @Test func bothLanguagesAreComplete() {
        #expect(en.count > 250 && Set(en.keys) == Set(ru.keys))
        for (k, v) in en {
            let holes = { (s: String) in Set(s.matches(of: /\{\d\}/).map { String($0.output) }) }
            #expect(holes(v) == holes(ru[k] ?? ""), "\(k)")
            #expect(!(ru[k] ?? "").isEmpty)
        }
    }
    @Test func russianIsActuallyRussian() {
        for (k, v) in ru where !["telegram.title", "menu.telegram", "telegram.status"].contains(k) {
            #expect(v.contains { ("а"..."я").contains($0.lowercased()) || $0 == "ё" }, "\(k): \(v)")
        }
    }
    @Test func everyKeyInTheCodeExists() {
        let prefixes = Set(en.keys.map { String($0.split(separator: ".")[0]) })
        var used = Set<String>()
        for s in Self.sources {
            for m in s.matches(of: /(?:L\.t|L\.n|Phrase|described|fact)\((?:"[a-z.]+", )?"([a-zA-Z.]+)"/) { used.insert(String(m.output.1)) }
        }
        #expect(used.count > 150)
        for k in used where prefixes.contains(String(k.split(separator: ".")[0])) {
            #expect(en[k] != nil || en["\(k).many"] != nil, "missing \(k)")
        }
        let families: [String] = MessageKind.allCases.map { "kind.\($0)" } + TaskStatus.allCases.map { "task.\($0)" }
            + ["finished", "stopped", "repeated", "turnLimit", "failed", "question"].flatMap { ["outcome.\($0)", "round.end.\($0)"] }
            + ["empty", "tooLong", "noRecipients", "busy", "duplicate", "looksSecret", "needsTwo", "unknownProject"].map { "send.\($0)" }
            + ProviderKind.allCases.flatMap { k in k.accessLevels.filter { $0 != .none }.map { "access.\($0).\(k == .codex ? "codex" : k == .claudeCode ? "claude" : "other")" } }
        for k in families { #expect(en[k] != nil, "missing \(k)") }
    }
    @Test func russianCounts() {
        #expect([1, 2, 5, 11, 12, 21, 22, 25, 111].map { L10n.form($0, .ru) } == ["one", "few", "many", "many", "many", "one", "few", "many", "many"])
        #expect([1, 2].map { L10n.form($0, .en) } == ["one", "many"])
    }
    @Test func followsSystemThenRemembersChoice() async {
        await MainActor.run {
            #expect(Language.system(["ru-RU", "en-US"]) == .ru && Language.system(["fr-FR"]) == .en && Language.system(["de", "ru"]) == .ru)
            let name = "relay-test-\(UUID())", d = UserDefaults(suiteName: name)!
            defer { d.removePersistentDomain(forName: name) }
            let a = L10n(defaults: d, system: .ru)
            #expect(a.language == .ru && a.t("composer.send") == "Отправить")
            a.choice = .en
            #expect(a.t("composer.send") == "Send")
            #expect(L10n(defaults: d, system: .ru).language == .en)
            // Client text inside a phrase is left alone.
            a.choice = .ru
            #expect(a.t(Phrase("error.clientFailed", "raw client text")).hasSuffix("raw client text"))
        }
    }
}
