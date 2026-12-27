import AppKit
import RelayCore
import SwiftUI

@MainActor let L = L10n.shared

enum Place: Hashable { case project(UUID), skills, usage, telegram }

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()
    let store = Store()
    let engine: RelayEngine
    let telegram: TelegramInbox
    let skills: SkillLibrary
    let signIn = SignIn()
    var place: Place? { didSet { if case .project(let id) = place { lastProject = id } } }
    /// The project the notch panel writes to.
    var lastProject: UUID?
    var notchEnabled = UserDefaults.standard.object(forKey: "notch") as? Bool ?? true {
        didSet { UserDefaults.standard.set(notchEnabled, forKey: "notch"); NotchController.shared.update() }
    }
    /// Reopens the main window. Set once the window exists.
    @ObservationIgnored var openMain: () -> Void = {}
    var drafts: [UUID: ComposerDraft] = [:]
    /// A problem worth an alert.
    var alert: String?
    var showsAdd = false
    var showsTasks = false
    var showsAbout = false

    private init() {
        engine = RelayEngine(store: store)
        telegram = TelegramInbox(engine: engine, store: store) { L.t($0) }
        skills = SkillLibrary(store: store)
        place = engine.workspaces.first.map { .project($0.id) }
        lastProject = engine.workspaces.first?.id
        let library = skills
        engine.saveSkill = { library.suggest($0, name: $1, by: $2) }
    }
    var project: Workspace? { if case .project(let id) = place { engine.workspace(id) } else { nil } }
    /// With a lead in charge, a new project starts in discussion mode.
    func draft(for w: Workspace) -> ComposerDraft { drafts[w.id] ?? ComposerDraft(discuss: w.leadID != nil && w.participants.count > 1) }

    /// Sends the project's draft. Used by the main window and the notch panel alike.
    func send(in w: Workspace, allowSecrets: Bool = false) async -> SendProblem? {
        let d = draft(for: w)
        let to = w.participants.map(\.id).filter { d.recipients?.contains($0) ?? true }
        let used = await skills.prepare(d.skills)
        var out = Draft(text: d.text, kind: d.kind, recipients: to, mode: d.discuss && to.count > 1 ? .discuss(passes: d.passes) : .ask, reviewHandoffs: d.review, allowSecrets: allowSecrets, quote: d.quote)
        out.skills = used
        if let wrong = engine.problem(with: out, in: w.id) { return wrong }
        if let r = engine.round {
            // A round that waits for the owner gives way. One at work elsewhere is not cut off unasked.
            guard r.workspaceID == w.id || engine.waitsForOwner else { return .busy }
            guard await engine.makeWay() else { return .busy }
        }
        do { try engine.send(out, in: w.id) } catch { return error }
        var next = drafts[w.id] ?? d
        next.text = ""; next.quote = nil; next.kind = .note; next.skills = []
        drafts[w.id] = next
        return nil
    }

    /// Signs in, then carries on a round that was waiting for exactly this.
    func signIn(_ p: Participant) {
        Task {
            let outcome = await signIn.start(p)
            guard outcome != .notDone else { return }
            engine.signedIn(p.kind, confirmed: outcome == .confirmed)
            NSApp.activate()
            if case .paused(let why, let id?) = engine.round?.phase, why.key.hasPrefix("error.sign"), engine.participant(id)?.kind == p.kind { engine.continueRound(.proceed) }
        }
    }

    func setModel(_ m: String?, for p: Participant) {
        let efforts = (engine.state(of: p.id).probe.models.first { $0.id == m })?.efforts ?? []
        engine.updateParticipant(p.id) { $0.model = m; if let e = $0.effort, m != nil, !efforts.contains(e) { $0.effort = nil } }
    }

    private var found: [ProviderKind] { [.codex, .claudeCode, .antigravity, .grok].filter { ClientLocator.find($0) != nil } }

    func newProject() {
        do { show(try engine.newProject(agents: found)) } catch { alert = L.t("project.failed", error.localizedDescription) }
    }
    func openFolder() {
        guard let u = chooseFolder() else { return }
        if let id = engine.openFolder(u, agents: found) { show(id) } else { alert = L.t("project.badFolder") }
    }
    private func show(_ id: UUID) {
        place = .project(id)
        if engine.workspace(id)?.participants.isEmpty == true { showsAdd = true }
    }

    func start() {
        engine.workspaces.forEach { engine.refresh($0.id) }
        telegram.resumeIfEnabled()
    }
}

struct ComposerDraft: Equatable {
    var text = ""
    var kind: MessageKind = .note
    var recipients: Set<UUID>?
    var discuss = false
    var passes = 1
    var review = true
    var quote: Quote?
    var skills: [UUID] = []
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) { AppModel.shared.start()
        NotchController.shared.update()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.telegram.moveBoundary() }
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            AppModel.shared.telegram.stopPolling()
            await AppModel.shared.engine.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct AgentRelayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("AgentRelay", id: "main") {
            MainView().environment(model).environment(\.locale, L.locale)
                .frame(minWidth: 760, minHeight: 540)
        }
        .defaultSize(width: 1020, height: 720)
        .commands { RelayCommands(model: model) }

        Settings { SettingsView().environment(model).environment(\.locale, L.locale) }
    }
}

struct RelayCommands: Commands {
    @Bindable var model: AppModel
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(L.t("menu.newProject")) { model.newProject() }.keyboardShortcut("n")
            Button(L.t("menu.openFolder")) { model.openFolder() }.keyboardShortcut("o")
        }
        CommandMenu(L.t("menu.round")) {
            Button(L.t("menu.addParticipant")) { model.showsAdd = true }.disabled(model.project == nil)
            Button(L.t("menu.refresh")) { if let p = model.project { model.engine.refresh(p.id) } }.keyboardShortcut("r").disabled(model.project == nil)
            Divider()
            Button(L.t("round.pause")) { model.engine.pauseRound() }.disabled(model.engine.round?.phase != .running)
            Button(L.t("round.stop")) { model.engine.stopRound() }.keyboardShortcut(".").disabled(model.engine.round == nil)
        }
        CommandGroup(after: .sidebar) {
            Button(L.t("skill.title")) { model.place = .skills }.keyboardShortcut("3", modifiers: [.command, .option])
            Button(L.t("menu.usage")) { model.place = .usage }.keyboardShortcut("1", modifiers: [.command, .option])
            Button(L.t("menu.telegram")) { model.place = .telegram }.keyboardShortcut("2", modifiers: [.command, .option])
            Button(L.t(model.showsTasks ? "menu.hideTasks" : "menu.showTasks")) { model.showsTasks.toggle() }.keyboardShortcut("t", modifiers: [.command, .option])
            Divider()
        }
        CommandGroup(before: .windowArrangement) {
            Button(L.t("notch.toggle")) { NotchController.shared.toggle() }.keyboardShortcut("n", modifiers: [.command, .option]).disabled(!model.notchEnabled)
        }
        CommandGroup(replacing: .help) { Button(L.t("menu.data")) { model.showsAbout = true } }
    }
}
