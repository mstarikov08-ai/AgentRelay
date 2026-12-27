import RelayCore
import SwiftUI

struct ParticipantEditor: View {
    @Environment(AppModel.self) private var model
    var id: UUID
    var workspace: UUID
    var body: some View {
        if let p = model.engine.participant(id) { form(p) }
    }
    private func bind<T>(_ p: Participant, _ path: WritableKeyPath<Participant, T>) -> Binding<T> {
        Binding(get: { model.engine.participant(id)?[keyPath: path] ?? p[keyPath: path] }, set: { v in model.engine.updateParticipant(id) { $0[keyPath: path] = v } })
    }
    private func needsSignIn(_ r: ParticipantRuntime) -> Bool { r.signInRefused || r.probe.availability == .unavailable(.signedOut) }
    private func form(_ p: Participant) -> some View {
        let r = model.engine.state(of: id)
        let busy = model.engine.round?.plan.contains(id) == true
        let models = r.probe.models
        let efforts = (models.first { $0.id == p.model } ?? models.first { $0.isDefault } ?? models.first)?.efforts ?? []
        return Form {
            Section {
                TextField(L.t("participant.name"), text: bind(p, \.name))
                StateLabel(runtime: r)
                if let v = r.probe.version { LabeledContent(L.t("participant.version")) { Text(verbatim: v).textSelection(.enabled) } }
                if let path = r.probe.programPath { LabeledContent(L.t("participant.program")) { Text(verbatim: path).lineLimit(1).truncationMode(.middle).help(path) } }
                if p.kind != .manual, p.kind != .demo { LabeledContent(L.t("participant.checked")) { Text(L.when(r.probe.checkedAt)) } }
            }
            Section {
                Toggle(L.t("lead.toggle"), isOn: Binding(get: { model.engine.workspace(workspace)?.leadID == id }, set: { model.engine.chooseLead($0 ? id : nil, in: workspace) }))
                Note(L.t("lead.detail"))
            }
            if needsSignIn(r), let c = signInCommand(p) { Section { ContinueButton(command: c, title: "signIn.button", note: "signIn.note") } }
            if p.kind.supportsModelChoice, !models.isEmpty {
                Section {
                    Picker(L.t("participant.model"), selection: bind(p, \.model)) {
                        Text(L.t("participant.defaultModel")).tag(String?.none)
                        ForEach(models) { Text(verbatim: $0.name).tag(String?.some($0.id)) }
                    }
                    if !efforts.isEmpty {
                        Picker(L.t("participant.effort"), selection: bind(p, \.effort)) {
                            Text(L.t("participant.defaultEffort")).tag(String?.none)
                            ForEach(efforts, id: \.self) { Text(verbatim: $0).tag(String?.some($0)) }
                        }
                    }
                } footer: { Text(L.t("participant.modelNote")).foregroundStyle(Tone.soft).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading) }
            }
            if p.kind.accessLevels != [.none] {
                Section {
                    Picker(L.t("participant.access"), selection: bind(p, \.access)) { ForEach(p.kind.accessLevels, id: \.self) { Text($0.title).tag($0) } }
                    Text(L.t("access.\(p.access.rawValue).\(p.kind == .codex ? "codex" : p.kind == .claudeCode ? "claude" : "other")"))
                        .font(.system(size: 12.5)).foregroundStyle(Tone.soft).fixedSize(horizontal: false, vertical: true)
                }
            }
            if p.kind == .manual {
                Section {
                    LabeledContent(L.t("manual.app")) {
                        HStack {
                            Text(verbatim: p.programPath.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? "–")
                            Button(L.t("project.chooseButton")) { if let u = chooseApp() { model.engine.updateParticipant(id) { $0.programPath = u.path } } }
                        }
                    }
                    TextField(L.t("manual.url"), text: Binding(get: { p.openURL ?? "" }, set: { v in model.engine.updateParticipant(id) { $0.openURL = v.isEmpty ? nil : v } }), prompt: Text(verbatim: "https://"))
                }
            }
            if let c = continueCommand(p, folder: model.engine.workspace(workspace)?.folder ?? "/") { Section { ContinueButton(command: c) } }
            Section {
                if p.sessionRef != nil { Button(L.t("participant.newSession")) { model.engine.startNewSession(id) } }
                if [.claudeCode, .codex, .antigravity, .grok].contains(p.kind) {
                    Button(L.t("participant.locate")) {
                        if let u = chooseProgram() { model.engine.updateParticipant(id) { $0.programPath = u.path }; model.engine.refresh(workspace, only: id) }
                    }
                }
                Button(L.t("participant.remove"), role: .destructive) { model.engine.removeParticipant(id, from: workspace) }
            }
        }
        .formStyle(.grouped).disabled(busy).frame(width: 410, height: p.kind == .manual ? 470 : p.kind == .demo ? 330 : 580)
    }
}

struct AddParticipantSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var workspace: Workspace
    @State private var program: URL?
    @State private var arguments = ""
    @State private var refused = false
    @State private var url = ""
    @State private var webName = ""

    var body: some View {
        SheetFrame(title: L.t("add.title"), width: 500, height: 430) {
            if workspace.isDemo { Text(L.t("add.demoOnly")).font(.system(size: 13.5)).fixedSize(horizontal: false, vertical: true) }
            else {
                group("add.clients") { client(.codex, "add.codex"); client(.claudeCode, "add.claude"); client(.antigravity, "add.gemini"); client(.grok, "add.grok") }
            }
            group("add.manual") {
                ForEach(ClientLocator.installedAIApps(), id: \.self) { app in
                    let name = app.deletingPathExtension().lastPathComponent
                    row(name, L.t("add.appFound")) { add(manual(name, app: app)) }
                }
                row(L.t("add.anyApp"), L.t("add.anyAppDetail")) { if let u = chooseApp() { add(manual(u.deletingPathExtension().lastPathComponent, app: u)) } }
                HStack(spacing: 8) {
                    field(L.t("add.webName"), $webName, L.t("add.webNamePrompt")); field(L.t("manual.url"), $url, "https://")
                    Button(L.t("add.add")) { var p = manual(webName, app: nil); p.openURL = url.hasPrefix("https://") ? url : nil; add(p) }.buttonStyle(QuietButton()).disabled(webName.isEmpty)
                }
                Note(L.t("add.manualNote"))
            }
            if !workspace.isDemo {
                group("add.acp") {
                    HStack(spacing: 8) {
                        Text(verbatim: program?.lastPathComponent ?? L.t("project.noFolder")).foregroundStyle(program == nil ? Tone.soft : Tone.ink).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        Button(L.t("project.chooseButton")) {
                            guard let u = chooseProgram() else { return }
                            refused = ClientLocator.isDisallowedACPProgram(u.path); program = refused ? nil : u
                        }.buttonStyle(QuietButton())
                    }
                    if refused { Text(L.t("add.geminiRefused")).font(.system(size: 12.5)).foregroundStyle(Tone.alarm).fixedSize(horizontal: false, vertical: true) }
                    HStack(spacing: 8) {
                        field(L.t("add.arguments"), $arguments, L.t("add.argumentsPrompt"))
                        Button(L.t("add.add")) {
                            guard let program else { return }
                            var p = Participant(kind: .acp, name: program.lastPathComponent)
                            p.programPath = program.path; p.arguments = arguments.split(separator: " ").map(String.init)
                            add(p)
                        }.buttonStyle(QuietButton()).disabled(program == nil)
                    }
                    Note(L.t("add.acpNote"))
                }
            }
        } actions: { Button(L.t("common.done")) { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(QuietButton()) }
    }

    private func group(_ key: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L.t(key)).font(.display(13)).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) { content() }.padding(8).frame(maxWidth: .infinity, alignment: .leading).background(Tone.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
    private func field(_ label: String, _ text: Binding<String>, _ prompt: String) -> some View {
        TextField(label, text: text, prompt: Text(verbatim: prompt)).textFieldStyle(.plain).padding(.horizontal, 10).padding(.vertical, 7).background(Tone.field, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
    private func client(_ kind: ProviderKind, _ detail: String) -> some View {
        let path = ClientLocator.find(kind)
        return row(kind.defaultName, L.t(detail) + " " + L.t(path == nil ? "add.missing" : "add.foundCheck"), title: path == nil ? L.t("add.addManual") : L.t("add.add")) {
            add(path == nil ? manual(kind == .antigravity ? "Gemini" : kind.defaultName, app: nil, url: Self.pages[kind]) : Participant(kind: kind))
        }
    }
    static let pages: [ProviderKind: String] = [.antigravity: "https://gemini.google.com", .grok: "https://grok.com", .claudeCode: "https://claude.ai", .codex: "https://chatgpt.com"]

    private func row(_ name: String, _ detail: String, title: String? = nil, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Avatar(name: name, color: Tone.soft, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: name).font(.system(size: 13.5, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(Tone.soft).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button(title ?? L.t("add.add"), action: action).buttonStyle(QuietButton()).accessibilityLabel("\(title ?? L.t("add.add")): \(name)")
        }.padding(.horizontal, 12).padding(.vertical, 9)
    }
    private func manual(_ name: String, app: URL?, url: String? = nil) -> Participant {
        var p = Participant(kind: .manual, name: name); p.programPath = app?.path; p.openURL = url; return p
    }
    private func add(_ p: Participant) {
        var p = p
        let used = Set(model.engine.workspace(workspace.id)?.participants.map(\.colorIndex) ?? [])
        p.colorIndex = (0..<Bounds.maxParticipants).first { !used.contains($0) } ?? 0
        model.engine.addParticipant(p, to: workspace.id)
        dismiss()
    }
}

// MARK: Usage

struct UsageView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let real = model.engine.workspaces.filter { !$0.isDemo }
        Page(title: L.t("usage.title")) {
            Text(L.t("usage.intro")).font(.system(size: 13.5)).lineSpacing(2).foregroundStyle(Tone.soft).fixedSize(horizontal: false, vertical: true)
            if !real.contains(where: { !$0.participants.isEmpty }) { Text(L.t("usage.empty")) }
            // Each participant is its own client instance, so figures are never merged between them.
            ForEach(real) { w in ForEach(w.participants) { UsageSection(participant: $0, project: w.name) } }
        }
        .toolbar {
            ToolbarItem {
            Button { model.engine.workspaces.forEach { model.engine.refresh($0.id) } } label: { Label(L.t("menu.refresh"), systemImage: "arrow.clockwise") }.help(L.t("menu.refresh"))
            }
        }
    }
}

struct UsageSection: View {
    @Environment(AppModel.self) private var model
    var participant: Participant
    var project: String
    private var kind: ProviderKind { participant.kind }
    var body: some View {
        let state = model.engine.state(of: participant.id)
        let report = state.limits, runs = state.usage
        Card {
            HStack(spacing: 11) {
                Avatar(name: participant.name, color: Palette.color(participant.colorIndex), size: 26)
                Text(verbatim: participant.name).font(.display(14))
                Text(verbatim: project).font(.system(size: 12.5)).foregroundStyle(Tone.soft).lineLimit(1)
                Spacer()
                if let plan = report?.plan { Text(L.t("usage.planName", plan.capitalized)).font(.system(size: 12.5, weight: .semibold)) }
            }
            if let report {
                if report.reached { Text(L.t("error.limit")).font(.system(size: 13, weight: .semibold)).foregroundStyle(Tone.alarm) }
                ForEach(Array(report.windows.enumerated()), id: \.offset) { _, w in window(w) }
                if let t = report.clientText { Verbatim(text: t) }
                if let s = report.status { HStack { Text(L.t("usage.status")); Text(verbatim: s).fontWeight(.semibold) }.font(.system(size: 13)) }
                Note(L.t("usage.source", report.source, L.when(report.reportedAt)))
            } else {
                Text(L.t("usage.unknown")).font(.display(20)).foregroundStyle(Tone.soft)
            }
            if let why = note(report) { Note(L.t(why)) }
            if runs.turns > 0 {
                Text(L.t("usage.runs") + ": " + L.t("usage.tokens", number(runs.input), number(runs.cached), number(runs.output), "\(runs.turns)")).font(.system(size: 13)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                Note(L.t("usage.runsNote"))
            }
        }
    }
    private func note(_ r: LimitReport?) -> String? {
        switch kind {
        case .claudeCode: "usage.claudeNote"
        case .codex: r == nil ? "usage.codexNote" : nil
        case .manual: "usage.manualNote"
        case .antigravity: r == nil ? "usage.antigravityNote" : nil
        case .grok, .acp: "usage.noInterface"
        case .demo: nil
        }
    }
    private func number(_ n: Int) -> String { n.formatted(.number.locale(L.locale)) }

    private func window(_ w: LimitWindow) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(w.usedPercent.map { L.t("usage.left", "\(max(0, 100 - $0))") } ?? L.t("usage.unknown")).font(.display(20)).monospacedDigit()
                Text(title(w)).font(.system(size: 13)).foregroundStyle(Tone.soft)
                Spacer()
                if let d = w.resetsAt { Text(L.t("usage.resets", L.when(d))).font(.system(size: 12)).foregroundStyle(Tone.soft) }
            }
            if let u = w.usedPercent {
                let left = Double(min(max(100 - u, 0), 100)) / 100
                GeometryReader { g in
                    Capsule().fill(Tone.control).overlay(alignment: .leading) { Capsule().fill(left <= 0.1 ? Tone.alarm : Palette.color(participant.colorIndex)).frame(width: max(7, g.size.width * left)) }
                }
                .frame(height: 7).accessibilityElement().accessibilityLabel(title(w)).accessibilityValue(L.t("usage.left", "\(max(0, 100 - u))"))
            }
        }
    }
    private func title(_ w: LimitWindow) -> String {
        let span: String = switch w.minutes {
        case nil: L.t("usage.window")
        case let m? where m % 1440 == 0: L.n("usage.days", m / 1440)
        case let m? where m % 60 == 0: L.n("usage.hours", m / 60)
        case let m?: L.n("usage.minutes", m)
        }
        return w.name.map { "\($0), \(span)" } ?? span
    }
}

// MARK: Telegram

struct TelegramView: View {
    @Environment(AppModel.self) private var model
    @State private var token = ""
    @State private var problem: Phrase?
    @State private var confirmsRevoke = false

    var body: some View {
        let t = model.telegram, s = t.settings
        Page(title: L.t("telegram.title")) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    status(t.state)
                    Spacer()
                    if s.pairing != nil {
                        Toggle(L.t("telegram.enabled"), isOn: Binding(get: { s.enabled }, set: { $0 ? t.enable() : t.disable() })).toggleStyle(.switch)
                    }
                }
                Text(L.t("telegram.intro")).font(.system(size: 13.5)).lineSpacing(2).foregroundStyle(Tone.soft).fixedSize(horizontal: false, vertical: true)
            }
            step(1, "telegram.step1") {
                if s.hasToken {
                    HStack { Text(L.t("telegram.token")); Spacer(); Text(L.t("telegram.tokenSaved")).foregroundStyle(Tone.soft) }
                    if let b = t.botName { HStack { Text(L.t("telegram.bot")); Spacer(); Text(verbatim: "@\(b)").foregroundStyle(Tone.soft) } }
                } else {
                    Text(L.t("telegram.tokenHelp")).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        SecureField(L.t("telegram.token"), text: $token, prompt: Text(verbatim: "123456789:AA…")).textFieldStyle(.plain).padding(.horizontal, 11).padding(.vertical, 8).background(Tone.field, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        Button(L.t("telegram.saveToken")) { problem = t.saveToken(token); token = "" }.buttonStyle(QuietButton()).disabled(token.isEmpty)
                    }
                    if let problem { Text(L.t(problem)).foregroundStyle(Tone.alarm).fixedSize(horizontal: false, vertical: true) }
                }
            }
            step(2, "telegram.step2") {
                Picker(L.t("telegram.project"), selection: Binding(get: { s.workspaceID }, set: { v in
                    t.configure { $0.workspaceID = v; $0.participantIDs = Set(model.engine.workspace(v)?.participants.map(\.id) ?? []) }
                })) {
                    Text(L.t("telegram.chooseProject")).tag(UUID?.none)
                    ForEach(model.engine.workspaces) { Text(verbatim: $0.name).tag(UUID?.some($0.id)) }
                }.fixedSize()
                ForEach(model.engine.workspace(s.workspaceID)?.participants ?? []) { p in
                    Toggle(isOn: Binding(get: { s.participantIDs.contains(p.id) }, set: { on in t.configure { if on { $0.participantIDs.insert(p.id) } else { $0.participantIDs.remove(p.id) } } })) {
                        HStack(spacing: 10) { Text(verbatim: p.name).fontWeight(.medium); Text(verbatim: "/\(TelegramInbox.handle(for: p.name))").foregroundStyle(Tone.soft) }
                    }
                }
            }
            step(3, "telegram.step3") { pairing(t) }
            Card {
                Text(L.t("telegram.permissions")).font(.display(14))
                Toggle(isOn: Binding(get: { s.sendExcerpts }, set: { v in t.configure { $0.sendExcerpts = v } })) { described("telegram.excerpts") }.toggleStyle(.switch)
                Toggle(isOn: Binding(get: { s.allowWork }, set: { v in t.configure { $0.allowWork = v } })) { described("telegram.allowWork") }.toggleStyle(.switch)
                Note(L.t("telegram.neverRemote"))
            }
            if !t.withheld.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L.t("telegram.withheldTitle")).font(.display(14))
                    ForEach(t.withheld) { w in
                        ActionCard(title: w.name, alarm: true) {
                            Verbatim(text: w.text)
                            HStack { Button(L.t("telegram.discard")) { t.release(w.id, send: false) }; Button(L.t("telegram.release")) { t.release(w.id, send: true) } }.buttonStyle(QuietButton())
                        }
                    }
                }
            }
            if s.hasToken { Button(L.t("telegram.revoke"), role: .destructive) { confirmsRevoke = true }.buttonStyle(QuietButton()) }
        }
        .font(.system(size: 13.5))
        .confirmationDialog(L.t("telegram.revokeTitle"), isPresented: $confirmsRevoke) {
            Button(L.t("telegram.revoke"), role: .destructive) { t.revoke() }
            Button(L.t("common.cancel"), role: .cancel) {}
        } message: { Text(L.t("telegram.revokeDetail")) }
    }

    /// These really are steps: each one needs the one before it.
    private func step(_ n: Int, _ key: String, @ViewBuilder _ content: () -> some View) -> some View {
        Card {
            HStack(spacing: 9) {
                Text(verbatim: "\(n)").font(.system(size: 12, weight: .semibold)).monospacedDigit().frame(width: 21, height: 21).background(Tone.control, in: Circle()).accessibilityHidden(true)
                Text(L.t(key)).font(.display(14))
            }
            content()
        }
    }

    private func described(_ key: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L.t(key))
            Text(L.t("\(key)Detail")).font(.system(size: 12.5)).foregroundStyle(Tone.soft).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func status(_ s: TelegramInbox.State) -> some View {
        let (text, icon, color): (String, String, Color) = switch s {
        case .off: (L.t(model.telegram.settings.pairing == nil ? "telegram.state.notConnected" : "telegram.state.off"), "circle.dotted", Tone.soft)
        case .connecting: (L.t("telegram.state.connecting"), "ellipsis.circle", Tone.soft)
        case .pairing: (L.t("telegram.state.pairing"), "key", Tone.waiting)
        case .confirm: (L.t("telegram.state.confirm"), "person.crop.circle.badge.questionmark", Tone.waiting)
        case .listening: (L.t("telegram.state.listening"), "checkmark.circle.fill", Tone.good)
        case .problem(let p): (L.t(p), "exclamationmark.triangle.fill", Tone.alarm)
        }
        return Label { Text(text).font(.display(17)).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: icon).foregroundStyle(color) }
    }

    @ViewBuilder private func pairing(_ t: TelegramInbox) -> some View {
        switch t.state {
        case .pairing(let code, let expires):
            Text(L.t("telegram.sendCode", t.botName.map { "@\($0)" } ?? "Telegram")).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: "/pair \(code)").font(.system(size: 22, weight: .bold, design: .monospaced)).textSelection(.enabled)
            Text(L.t("telegram.codeExpires", L.time(expires))).foregroundStyle(Tone.soft)
            Button(L.t("common.cancel")) { t.stopPolling() }.buttonStyle(QuietButton())
        case .confirm(let p):
            Text(L.t("telegram.confirm", p.name, "\(p.userID)")).fixedSize(horizontal: false, vertical: true)
            HStack { Button(L.t("telegram.reject")) { t.confirmPairing(false) }; Button(L.t("telegram.accept")) { t.confirmPairing(true) } }.buttonStyle(QuietButton())
        default:
            if let p = t.settings.pairing { LabeledContent(L.t("telegram.pairedWith")) { Text(verbatim: p.name) } }
            Button(L.t(t.settings.pairing == nil ? "telegram.pair" : "telegram.pairAgain")) { t.beginPairing() }.buttonStyle(QuietButton()).disabled(!t.settings.hasToken)
            Text(L.t("telegram.pairNote")).font(.system(size: 12.5)).foregroundStyle(Tone.soft).fixedSize(horizontal: false, vertical: true)
        }
    }
}
