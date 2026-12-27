import Foundation
import Observation

public enum Language: String, CaseIterable, Sendable {
    case en, ru
    public var nativeName: String { self == .en ? "English" : "Русский" }

    /// The first system language AgentRelay speaks, or English.
    public static func system(_ preferred: [String] = Locale.preferredLanguages) -> Language {
        preferred.lazy.compactMap { Language(rawValue: String($0.prefix(2)).lowercased()) }.first ?? .en
    }
}

@MainActor @Observable
public final class L10n {
    public static let shared = L10n()
    /// nil follows the system.
    public var choice: Language? {
        didSet {
            defaults.set(choice?.rawValue, forKey: "language")
            // The same per-app setting as System Settings. macOS reads it for its own menus at launch.
            if let choice { defaults.set([choice.rawValue], forKey: "AppleLanguages") } else { defaults.removeObject(forKey: "AppleLanguages") }
        }
    }
    public var language: Language { choice ?? systemLanguage }
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let systemLanguage: Language
    @ObservationIgnored private let tables: [Language: [String: String]]

    public init(defaults: UserDefaults = .standard, system: Language? = nil) {
        self.defaults = defaults
        // Read the user's global order, not this app's own override.
        let global = CFPreferencesCopyValue("AppleLanguages" as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String]
        systemLanguage = system ?? Language.system(global ?? Locale.preferredLanguages)
        tables = Dictionary(uniqueKeysWithValues: Language.allCases.map { ($0, Self.table($0)) })
        choice = defaults.string(forKey: "language").flatMap(Language.init(rawValue:))
    }

    public nonisolated static func table(_ l: Language) -> [String: String] {
        let url = Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: l.rawValue)
            ?? Bundle.module.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: l.rawValue)
        return url.flatMap { NSDictionary(contentsOf: $0) as? [String: String] } ?? [:]
    }

    public var locale: Locale {
        let region = Locale.current.region?.identifier ?? (language == .ru ? "RU" : "US")
        return Locale(identifier: "\(language.rawValue)_\(region)")
    }

    public func t(_ key: String, _ args: String...) -> String { format(key, args) }
    public func t(_ p: Phrase) -> String { format(p.key, p.args) }

    private func format(_ key: String, _ args: [String]) -> String {
        var s = tables[language]?[key] ?? tables[.en]?[key] ?? key
        for (i, a) in args.enumerated() {
            var value = a
            if a.hasPrefix("@date:"), let t = Double(a.dropFirst(6)) { value = when(Date(timeIntervalSince1970: t)) }
            s = s.replacingOccurrences(of: "{\(i)}", with: value)
        }
        return s
    }

    /// Picks the grammatical form for a count, including Russian one/few/many.
    public func n(_ key: String, _ count: Int) -> String { format("\(key).\(Self.form(count, language))", ["\(count)"]) }
    public nonisolated static func form(_ n: Int, _ l: Language) -> String {
        guard l == .ru else { return n == 1 ? "one" : "many" }
        let d = n % 10, h = n % 100
        if d == 1, h != 11 { return "one" }
        return (2...4).contains(d) && !(12...14).contains(h) ? "few" : "many"
    }

    public func when(_ d: Date) -> String {
        Calendar.current.isDateInToday(d) ? time(d) : d.formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(locale))
    }
    public func time(_ d: Date) -> String { d.formatted(.dateTime.hour().minute().locale(locale)) }
}
