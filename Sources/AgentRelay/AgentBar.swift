import RelayCore
import SwiftUI

/// Everyone in the project, in speaking order. Each agent takes only the room it needs.
struct AgentBar: View {
    @Environment(AppModel.self) private var model
    var workspace: Workspace
    @State private var editing: UUID?
    private var running: Bool { model.engine.round?.workspaceID == workspace.id }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(workspace.participants.enumerated()), id: \.element.id) { chip($0, $1) }
                Button { model.showsAdd = true } label: {
                    Image(systemName: "plus").font(.system(size: 13, weight: .medium)).foregroundStyle(Tone.soft).frame(width: 42, height: 42)
                        .background(Tone.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }.buttonStyle(.plain).help(L.t("menu.addParticipant")).accessibilityLabel(L.t("menu.addParticipant"))
            }.padding(.horizontal, 20).padding(.vertical, 10)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    private func chip(_ i: Int, _ p: Participant) -> some View {
        let r = model.engine.state(of: p.id), s = StateText(r), color = Palette.color(p.colorIndex)
        let leads = workspace.leadID == p.id
        let busy = if case .working = r.state { true } else { false }
        // Calm agents show what they run; anything else shows what is going on.
        let line = s.mood == .good ? details(p, r) : busy && r.helpersAtWork > 0 ? L.n("helper.working", r.helpersAtWork) : (busy ? r.activity : nil) ?? s.text
        return Button { editing = p.id } label: {
            HStack(spacing: 9) {
                Avatar(name: p.name, color: color, size: busy ? 22 : 28).frame(width: 28, height: 28)
                    .overlay { if busy { WorkingRing(color: color, size: 30) } }
                    .overlay(alignment: .bottomTrailing) { if !busy, let dot = dot(s.mood) { Circle().fill(dot).frame(width: 9, height: 9).overlay(Circle().strokeBorder(Tone.raised, lineWidth: 1.5)).offset(x: 3, y: 3) } }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(verbatim: p.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        if leads { Text(L.t("lead.tag")).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(color).padding(.horizontal, 6).padding(.vertical, 1.5).background(color.opacity(0.15), in: Capsule()) }
                    }
                    Text(verbatim: line).font(.system(size: 11)).foregroundStyle(s.mood == .yours ? Tone.waiting : s.mood == .wrong ? Tone.alarm : Tone.soft).lineLimit(1).truncationMode(.middle)
                }.frame(maxWidth: 210, alignment: .leading).fixedSize()
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Tone.soft)
            }
            .padding(.leading, 8).padding(.trailing, 13).frame(height: 42).background(Tone.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(s.text)
        .popover(isPresented: Binding(get: { editing == p.id }, set: { if !$0 { editing = nil } }), arrowEdge: .bottom) { ParticipantEditor(id: p.id, workspace: workspace.id) }
        .contextMenu {
            Button(L.t(leads ? "lead.remove" : "lead.make")) { model.engine.chooseLead(leads ? nil : p.id, in: workspace.id) }.disabled(running)
            Divider()
            Button(L.t("participant.moveUp")) { move(p.id, -1) }.disabled(i == 0 || running || leads || workspace.leadID == workspace.participants[max(0, i - 1)].id)
            Button(L.t("participant.moveDown")) { move(p.id, 1) }.disabled(i == workspace.participants.count - 1 || running || leads)
        }
        .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton).accessibilityAction { editing = p.id }
        .accessibilityLabel(Text(verbatim: ([p.name] + (leads ? [L.t("lead.tag")] : []) + [details(p, r)]).joined(separator: ", ")))
        .accessibilityValue(s.text).accessibilityHint(L.t("participant.editHint"))
    }

    private func dot(_ m: StateText.Mood) -> Color? {
        switch m { case .good: Tone.good; case .yours: Tone.waiting; case .wrong: Tone.alarm; case .calm, .busy: nil }
    }
    private func details(_ p: Participant, _ r: ParticipantRuntime) -> String {
        var parts: [String] = []
        if p.kind.supportsModelChoice || r.reportedModel != nil {
            let id = r.reportedModel ?? p.model
            parts.append(id.map { m in r.probe.models.first { $0.id == m }?.name ?? m } ?? L.t("participant.defaultModel"))
            if let e = p.effort { parts.append(L.t("participant.effortValue", e)) }
        }
        if p.access != .none { parts.append(p.access.title) }
        return parts.joined(separator: ", ")
    }
    private func move(_ id: UUID, _ by: Int) {
        model.engine.update(workspace.id) { w in
            guard let i = w.participants.firstIndex(where: { $0.id == id }), w.participants.indices.contains(i + by) else { return }
            w.participants.swapAt(i, i + by)
        }
    }
}

/// What the round is doing, floating just above the message box.
struct RoundPill: View {
    @Environment(AppModel.self) private var model
    var round: ActiveRound
    var workspace: Workspace
    var body: some View {
        HStack(spacing: 10) {
            Text(status).font(.system(size: 12, weight: .medium)).lineLimit(1)
            if round.workspaceID == workspace.id {
                HStack(spacing: 3) { ForEach(0..<round.totalTurns, id: \.self) { Capsule().fill($0 < round.turn ? Tone.ink : Tone.ink.opacity(0.18)).frame(width: 10, height: 3) } }.accessibilityHidden(true)
            }
            switch round.phase {
            case .running: Button { model.engine.pauseRound() } label: { Label(L.t("round.pause"), systemImage: "pause.fill") }.help(L.t("round.pause")).buttonStyle(IconButton())
            case .pausing: Button { model.engine.continueRound() } label: { Label(L.t("paused.continue"), systemImage: "play.fill") }.help(L.t("paused.continue")).buttonStyle(IconButton())
            default: EmptyView()
            }
        }
        .padding(.leading, 14).padding(.trailing, round.phase == .running || round.phase == .pausing ? 5 : 14).frame(height: 32).glass(16)
    }
    private var status: String {
        let e = model.engine
        if round.workspaceID != workspace.id { return L.t("round.elsewhere", e.workspace(round.workspaceID)?.title ?? "") }
        switch round.phase {
        case .stopping: return L.t("round.stopping")
        case .pausing: return L.t("round.pausing")
        case .paused: return L.t("paused.title")
        case .running:
            if e.waitsForOwner { return L.t("round.withYou") }
            let busy = round.plan.filter { if case .working = e.state(of: $0).state { true } else { false } }.compactMap { e.participant($0)?.name }
            return busy.isEmpty ? L.t("round.progress", "\(max(1, round.turn))", "\(round.totalTurns)") : L.t("round.working", busy.joined(separator: ", "))
        }
    }
}
