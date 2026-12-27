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
        .alert(model.alert ?? "", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) { Button(L.t("common.done")) {} }
        .sheet(isPresented: $model.showsAbout) { DataSheet() }
    }
}

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @State private var removing: Workspace?
    @State private var renaming: Workspace?
    @State private var newName = ""
    var body: some View {
        @Bindable var model = model
        List(selection: $model.place) {
            Section(L.t("sidebar.projects")) {
                ForEach(model.engine.workspaces) { w in
                    HStack(spacing: 8) {
                        Image(systemName: "bubble.left.and.bubble.right").foregroundStyle(.secondary).frame(width: 20)
                        Text(verbatim: w.title).lineLimit(1)
                        Spacer(minLength: 0)
                        if model.engine.round?.workspaceID == w.id { WorkingRing(color: Tone.good, size: 13).accessibilityHidden(false).accessibilityLabel(L.t("sidebar.active")) }
                    }
                    .tag(Place.project(w.id))
                    .contextMenu {
                        Button(L.t("project.rename")) { newName = w.title; renaming = w }
                        Button(L.t("project.reveal")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: w.folder)]) }
                        Button(L.t("project.remove"), role: .destructive) { removing = w }.disabled(model.engine.round?.workspaceID == w.id)
                    }
                }
                Button { model.newProject() } label: { HStack(spacing: 8) { Image(systemName: "plus").frame(width: 20); Text(L.t("menu.newProject")) } }.buttonStyle(.plain).foregroundStyle(.secondary)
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
        .alert(L.t("project.rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L.t("project.name"), text: $newName)
            Button(L.t("project.renameDone")) { if let r = renaming { model.engine.rename(r.id, newName) } }
            Button(L.t("common.cancel"), role: .cancel) {}
        }
        .confirmationDialog(L.t("project.removeTitle", removing?.title ?? ""), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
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
                    Button(L.t("menu.newProject")) { model.newProject() }.buttonStyle(PrimaryButton())
                    Button(L.t("menu.openFolder")) { model.openFolder() }.buttonStyle(QuietButton())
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
