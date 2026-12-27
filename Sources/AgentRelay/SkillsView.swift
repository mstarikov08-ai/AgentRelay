import AppKit
import RelayCore
import SwiftUI

struct SkillsView: View {
    @Environment(AppModel.self) private var model
    @State private var link = ""
    @State private var search = ""
    @State private var result: String?
    @State private var open: UUID?
    @State private var removing: Skill?

    var body: some View {
        let lib = model.skills
        let shown = lib.skills.filter { s in search.isEmpty || [s.name, s.summary ?? "", s.url].contains { $0.localizedCaseInsensitiveContains(search) } }
        Page(title: L.t("skill.title")) {
            Text(L.t("skill.intro")).font(.system(size: 13.5)).lineSpacing(2).foregroundStyle(Tone.soft).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                TextField(L.t("skill.paste"), text: $link, prompt: Text(L.t("skill.paste")).foregroundStyle(Tone.soft), axis: .vertical).textFieldStyle(.plain).font(.system(size: 13.5)).lineLimit(1...5).onSubmit(add)
                Button(L.t("add.add"), action: add).buttonStyle(PrimaryButton()).disabled(link.isEmpty)
            }.padding(.leading, 14).padding(.trailing, 7).padding(.vertical, 7).background(Tone.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            if let result { Note(result) }
            if lib.skills.count > 6 { TextField(L.t("skill.search"), text: $search).textFieldStyle(.roundedBorder) }
            if lib.skills.isEmpty {
                VStack(spacing: 7) {
                    Image(systemName: "book.closed").font(.system(size: 26)).foregroundStyle(Tone.soft).accessibilityHidden(true)
                    Text(L.t("skill.emptyTitle")).font(.display(15))
                    Text(L.t("skill.emptyBody")).font(.system(size: 13)).foregroundStyle(Tone.soft).multilineTextAlignment(.center).frame(maxWidth: 360).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity).padding(.vertical, 44)
            }
            ForEach(shown) { row($0) }
        }
        .confirmationDialog(L.t("skill.removeTitle", removing?.name ?? ""), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button(L.t("skill.remove"), role: .destructive) { if let r = removing { lib.remove(r.id) } }
            Button(L.t("common.cancel"), role: .cancel) {}
        } message: { Text(L.t("skill.removeDetail")) }
    }

    private func add() {
        guard !link.isEmpty else { return }
        switch model.skills.add(pasted: link) {
        case nil: result = L.t("skill.noLink")
        case 0?: result = L.t("skill.already"); link = ""
        default: result = nil; link = ""
        }
    }

    private func row(_ s: Skill) -> some View {
        let lib = model.skills
        return Card {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: s.name).font(.display(14)).lineLimit(1)
                    if let d = s.summary { Text(verbatim: d).font(.system(size: 12.5)).foregroundStyle(Tone.soft).lineLimit(open == s.id ? nil : 2).fixedSize(horizontal: false, vertical: true) }
                    Text(status(s)).font(.system(size: 11.5)).foregroundStyle(lib.unreadable.contains(s.id) ? Tone.alarm : Tone.soft).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if lib.fetching.contains(s.id) { ProgressView().controlSize(.small) }
                Button(L.t("skill.use")) { use(s) }.buttonStyle(QuietButton()).disabled(target == nil).help(L.t("skill.useHelp"))
                Menu {
                    Button(L.t(open == s.id ? "skill.hide" : "skill.show")) { show(s) }
                    Button(L.t("skill.github")) { if let u = URL(string: s.url) { NSWorkspace.shared.open(u) } }
                    Button(L.t("skill.copyLink")) { copyText(s.url) }
                    Button(L.t("skill.update")) { Task { await lib.fetch(s.id) } }
                    Divider()
                    Button(L.t("skill.remove"), role: .destructive) { removing = s }
                } label: { Label(L.t("skill.more"), systemImage: "ellipsis") }.menuStyle(.button).buttonStyle(IconButton()).menuIndicator(.hidden).fixedSize().padding(.top, 3)
            }
            if open == s.id, let t = s.text { ScrollView { Text(verbatim: t).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12) }.frame(height: 260).background(Tone.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous)) }
        }
    }
    private func status(_ s: Skill) -> String {
        let place = s.url.replacingOccurrences(of: "https://github.com/", with: "")
        if model.skills.unreadable.contains(s.id) { return s.text == nil ? L.t("skill.unreadable") : L.t("skill.updateFailed") }
        let by = s.addedBy.map { L.t("skill.addedBy", $0) } ?? ""
        return [place, by, s.text == nil && !model.skills.fetching.contains(s.id) ? L.t("skill.linkOnly") : ""].filter { !$0.isEmpty }.joined(separator: ". ")
    }
    private func show(_ s: Skill) {
        if open == s.id { open = nil; return }
        open = s.id
        if s.text == nil { Task { await model.skills.fetch(s.id) } }
    }
    private var target: Workspace? { model.engine.workspace(model.lastProject) ?? model.engine.workspaces.first }
    /// Attaches the skill to the next message in the project last opened.
    private func use(_ s: Skill) {
        guard let w = target else { return }
        var d = model.draft(for: w)
        if !d.skills.contains(s.id), d.skills.count < SkillLibrary.maxAttached { d.skills.append(s.id) }
        model.drafts[w.id] = d
        model.place = .project(w.id)
    }
}
