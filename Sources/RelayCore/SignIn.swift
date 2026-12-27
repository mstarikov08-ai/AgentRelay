import Foundation
import Observation

/// Starts a client's own sign-in command. The provider's page opens in the browser and the client
/// stores the result itself: no password, code or token passes through here.
@MainActor @Observable
public final class SignIn {
    public enum State: Equatable, Sendable { case waiting, failed(String) }
    public private(set) var states: [ProviderKind: State] = [:]
    @ObservationIgnored private var running: [ProviderKind: ChildProcess] = [:]
    @ObservationIgnored private let timeout: TimeInterval
    public init(timeout: TimeInterval = 600) { self.timeout = timeout }

    public nonisolated static func arguments(for kind: ProviderKind) -> [String]? {
        switch kind {
        case .claudeCode: ["auth", "login"]
        case .codex, .antigravity, .grok: ["login"]
        case .acp, .manual: nil
        }
    }

    public enum Outcome: Sendable { case notDone, finished, confirmed }

    /// `confirmed` needs the client's own words: some clients also exit cleanly when nothing happened.
    public func start(_ p: Participant) async -> Outcome {
        guard running[p.kind] == nil, let args = Self.arguments(for: p.kind), let path = ClientLocator.find(p.kind, chosen: p.programPath) else { return .notDone }
        let child = ChildProcess(executable: path, arguments: args, directory: NSHomeDirectory())
        running[p.kind] = child; states[p.kind] = .waiting
        defer { running[p.kind] = nil }
        do { try child.start() } catch { states[p.kind] = .failed(error.localizedDescription); return .notDone }
        let limit = timeout
        let watchdog = Task { try await Task.sleep(for: .seconds(limit)); child.stop() }
        defer { watchdog.cancel(); child.closeInput() }
        // Its output can hold a one-time address, so it is read to keep the client moving and then dropped.
        var success = false
        for await line in child.lines { if line.localizedCaseInsensitiveContains("success") { success = true } }
        let status = await child.waitForExit()
        success = success || child.errorText.localizedCaseInsensitiveContains("success")
        guard states[p.kind] == .waiting else { return .notDone }
        states[p.kind] = status == 0 ? nil : .failed(child.errorText)
        return status != 0 ? .notDone : success ? .confirmed : .finished
    }

    public func cancel(_ kind: ProviderKind) { states[kind] = nil; running[kind]?.stop() }
}
