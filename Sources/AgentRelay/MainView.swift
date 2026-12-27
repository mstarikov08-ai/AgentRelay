import AppKit
import RelayCore
import SwiftUI

struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            Sidebar().navigationSplitViewColumnWidth(min: 190, ideal: 212, max: 280)
        } detail: {
            Group { switch model.place {
            case .project(let id):
                if let w = model.engine.workspace(id) { ProjectView(workspace: w).id(id) } else { WelcomeView() }
            case .skills: SkillsView()
            case .usage: UsageView()
            case .telegram: TelegramView()
            case nil: WelcomeView()
            } }
            // One continuous surface: the title bar is the same colour as the page.
            .toolbarBackground(Tone.field, for: .windowToolbar).toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        }
        .onAppear { model.openMain = { NSApp.activate(); openWindow(id: "main"); NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true }?.deminiaturize(nil) } }
        .sheet(isPresented: $model.showsNewProject) { NewProjectSheet() }
        .sheet(isPresented: $model.showsAbout) { DataSheet() }
    }
}

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @State private var removing: Workspace?
    var body: some View {
        @Bindable var model = model
        List(selection: $model.place) {
            Section(L.t("sidebar.projects")) {
                ForEach(model.engine.workspaces) { w in
                    HStack(spacing: 8) {
                        Image(systemName: w.isDemo ? "theatermasks" : "bubble.left.and.bubble.right").foregroundStyle(.secondary).frame(width: 20)
                        Text(verbatim: w.name).lineLimit(1)
                        Spacer(minLength: 0)
                        if model.engine.round?.workspaceID == w.id { WorkingRing(color: Tone.good, size: 13).accessibilityHidden(false).accessibilityLabel(L.t("sidebar.active")) }
                    }
                    .tag(Place.project(w.id))
                    .contextMenu {
                        Button(L.t("project.reveal")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: w.folder)]) }
                        Button(L.t("project.remove"), role: .destructive) { removing = w }.disabled(model.engine.round?.workspaceID == w.id)
                    }
                }
                Button { model.showsNewProject = true } label: { HStack(spacing: 8) { Image(systemName: "plus").frame(width: 20); Text(L.t("menu.newProject")) } }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            Section(L.t("sidebar.everywhere")) {
                item("skill.title", "book.closed", .skills)
                item("usage.title", "gauge.with.needle", .usage)
                item("telegram.title", "paperplane", .telegram)
            }
        }
        .scrollContentBackground(.hidden).background(Tone.side)
        .safeAreaInset(edge: .bottom) {
            Menu {
                Picker(L.t("settings.language"), selection: Binding(get: { L.language }, set: { L.choice = $0 })) { ForEach(Language.allCases, id: \.self) { Text(verbatim: $0.nativeName).tag($0) } }.pickerStyle(.inline)
            } label: { Label { Text(verbatim: L.language.nativeName) } icon: { Image(systemName: "globe") }.font(.system(size: 12)) }
                .menuStyle(.button).buttonStyle(.borderless).fixedSize().frame(maxWidth: .infinity, alignment: .leading).padding(14).accessibilityLabel(L.t("settings.language"))
        }
        .confirmationDialog(L.t("project.removeTitle", removing?.name ?? ""), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button(L.t("project.remove"), role: .destructive) {
                if let w = removing {
                    if model.place == .project(w.id) { model.place = nil }
                    model.engine.removeWorkspace(w.id)
                }
            }
            Button(L.t("common.cancel"), role: .cancel) {}
        } message: { Text(L.t("project.removeDetail")) }
    }
    private func item(_ key: String, _ icon: String, _ place: Place) -> some View {
        HStack(spacing: 8) { Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20); Text(L.t(key)) }.tag(place)
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        Form {
            Toggle(isOn: $model.notchEnabled) { Text(L.t("notch.setting")); Text(L.t("notch.settingDetail")) }
            Picker(L.t("settings.language"), selection: Binding(get: { L.choice }, set: { L.choice = $0 })) {
                Text(L.t("settings.followSystem")).tag(Language?.none)
                ForEach(Language.allCases, id: \.self) { Text(verbatim: $0.nativeName).tag(Language?.some($0)) }
            }
            Note(L.t("settings.languageNote"))
        }
        .formStyle(.grouped).frame(width: 460, height: 270).navigationTitle(L.t("settings.title"))
    }
}

// MARK: Welcome

/// Three agents, and a message travelling between them.
struct Trio: View {
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        let who = [("Codex", 1), ("Claude Code", 0), ("Grok", 2)]
        ZStack {
            Capsule().fill(Tone.line).frame(width: 224, height: 2)
            TimelineView(.animation(paused: still)) { t in
                let x = still ? 0.25 : (1 - cos(t.date.timeIntervalSinceReferenceDate * 1.1)) / 2
                Circle().fill(Tone.ink).frame(width: 8, height: 8).offset(x: -112 + 224 * x)
            }
            HStack(spacing: 56) { ForEach(who, id: \.0) { n, c in Avatar(name: n, color: Palette.color(c), size: 56).background(Tone.field, in: RoundedRectangle(cornerRadius: 17)) } }
        }.accessibilityHidden(true)
    }
}

struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack {
            VStack(spacing: 14) {
                Trio().padding(.bottom, 18)
                Text(L.t("welcome.title")).font(.system(size: 30, weight: .semibold)).tracking(-0.6).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Text(L.t("welcome.body")).font(.system(size: 14.5)).lineSpacing(3).foregroundStyle(Tone.soft).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button(L.t("menu.newProject")) { model.showsNewProject = true }.buttonStyle(PrimaryButton())
                    Button(L.t("menu.openDemo")) { model.place = .project(model.engine.openDemo()) }.buttonStyle(QuietButton())
                }.padding(.top, 8)
                Button(L.t("menu.data")) { model.showsAbout = true }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Tone.soft).padding(.top, 14)
            }
            .frame(maxWidth: 440).padding(.horizontal, 24).padding(.bottom, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).foregroundStyle(Tone.ink).background(Tone.field).navigationTitle("AgentRelay").navigationSubtitle("")
    }
}

// MARK: Sheets

struct SheetFrame<Content: View, Actions: View>: View {
    var title: String
    var width: CGFloat = 480
    var height: CGFloat? = nil
    @ViewBuilder var content: Content
    @ViewBuilder var actions: Actions
    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.display(17)).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.top, 22)
            ScrollView { VStack(alignment: .leading, spacing: 20) { content }.padding(.horizontal, 24).padding(.vertical, 18).frame(maxWidth: .infinity, alignment: .leading) }
                .scrollBounceBehavior(.basedOnSize).frame(maxHeight: height)
                .fixedSize(horizontal: false, vertical: height == nil)
            HStack { Spacer(); actions }.padding(.horizontal, 20).padding(.bottom, 18).padding(.top, 8)
        }
        .foregroundStyle(Tone.ink).background(Tone.field).frame(width: width)
    }
}

struct NewProjectSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var folder: URL?
    @State private var name = ""
    @State private var claude = ClientLocator.find(.claudeCode) != nil
    @State private var codex = ClientLocator.find(.codex) != nil
    @State private var badFolder = false
    var body: some View {
        SheetFrame(title: L.t("project.newTitle")) {
            VStack(alignment: .leading, spacing: 9) {
                Text(L.t("project.folder")).font(.system(size: 13, weight: .semibold))
                HStack {
                    Text(verbatim: folder.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? L.t("project.noFolder")).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(folder == nil ? Tone.soft : Tone.ink).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 11).padding(.vertical, 8).background(Tone.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    Button(L.t("project.chooseButton")) {
                        guard let u = chooseFolder() else { return }
                        badFolder = !RelayEngine.isAcceptable(folder: u.path)
                        folder = badFolder ? nil : u
                        if name.isEmpty, !badFolder { name = u.lastPathComponent }
                    }.buttonStyle(QuietButton())
                }
                if badFolder { Text(L.t("project.badFolder")).font(.system(size: 12.5)).foregroundStyle(Tone.alarm).fixedSize(horizontal: false, vertical: true) }
                Note(L.t("project.folderNote"))
            }
            VStack(alignment: .leading, spacing: 9) {
                Text(L.t("project.name")).font(.system(size: 13, weight: .semibold))
                TextField(L.t("project.name"), text: $name, prompt: Text(verbatim: "")).textFieldStyle(.plain).font(.system(size: 14))
                    .padding(.horizontal, 11).padding(.vertical, 8).background(Tone.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 9) {
                Text(L.t("project.participants")).font(.system(size: 13, weight: .semibold))
                client("Codex", .codex, 1, $codex)
                client("Claude Code", .claudeCode, 0, $claude)
                Note(L.t("project.moreLater"))
            }
        } actions: {
            Button(L.t("common.cancel"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(QuietButton())
            Button(L.t("project.create")) {
                guard let folder else { return }
                var w = Workspace(name: name.trimmingCharacters(in: .whitespaces), folder: folder.path)
                if codex { w.participants.append(Participant(kind: .codex, colorIndex: 1)) }
                if claude { w.participants.append(Participant(kind: .claudeCode, colorIndex: 0)) }
                model.engine.add(w); model.engine.refresh(w.id)
                model.place = .project(w.id)
                dismiss()
            }.keyboardShortcut(.defaultAction).buttonStyle(PrimaryButton()).disabled(folder == nil || name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }
    private func client(_ name: String, _ kind: ProviderKind, _ color: Int, _ on: Binding<Bool>) -> some View {
        let missing = ClientLocator.find(kind) == nil
        return Toggle(isOn: on) {
            HStack(spacing: 11) {
                Avatar(name: name, color: Palette.color(color), size: 26)
                Text(verbatim: name).font(.system(size: 14, weight: .semibold))
                if kind == .codex { Text(L.t("lead.tag")).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Tone.soft) }
                Spacer()
                Text(L.t(missing ? "error.notInstalled" : "add.found")).font(.system(size: 12.5)).foregroundStyle(Tone.soft)
            }
        }.toggleStyle(.switch).disabled(missing).padding(.horizontal, 12).padding(.vertical, 8).background(Tone.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct DataSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        SheetFrame(title: L.t("menu.data")) {
            VStack(alignment: .leading, spacing: 13) {
                ForEach(["data.local", "data.clients", "data.bus", "data.skills", "data.approvals", "data.claude", "data.personal"], id: \.self) {
                    Text(L.t($0)).font(.system(size: 13.5)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
            }
        } actions: { Button(L.t("common.done")) { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(QuietButton()) }
    }
}
