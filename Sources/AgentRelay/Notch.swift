import AppKit
import RelayCore
import SwiftUI

/// A panel that lives around the notch and stays there when the main window is closed or minimised.
@MainActor @Observable
final class NotchState {
    var open = false
    /// The physical notch, or a stand-in on displays without one.
    var notch = CGSize(width: 185, height: 32)
    var hasNotch = true
    var typing = false
    var problem: SendProblem?
}

private final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { NotchController.shared.dismiss() }
}

private final class NotchHost: NSHostingView<AnyView> {
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self && $0.userInfo?["notch"] != nil }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: ["notch": true]))
    }
    override func mouseEntered(with e: NSEvent) { super.mouseEntered(with: e); NotchController.shared.pointer(inside: true) }
    override func mouseExited(with e: NSEvent) { super.mouseExited(with: e); NotchController.shared.pointer(inside: false) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class NotchController {
    static let shared = NotchController()
    let state = NotchState()
    private var panel: NotchPanel?
    private var pending: Task<Void, Never>?
    /// Closed on purpose: stay closed until the pointer has left and come back.
    private var dismissed = false
    static let openSize = CGSize(width: 460, height: 330)

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { NotchController.shared.update() }
        }
    }

    private var screen: NSScreen? { NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.screens.first }

    /// Creates, moves or removes the panel to match the setting and the displays.
    func update() {
        guard AppModel.shared.notchEnabled, let screen else { panel?.orderOut(nil); panel = nil; state.open = false; return }
        state.hasNotch = screen.safeAreaInsets.top > 0
        if state.hasNotch, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            state.notch = CGSize(width: screen.frame.width - l.width - r.width, height: screen.safeAreaInsets.top)
        } else { state.notch = CGSize(width: 150, height: max(24, screen.frame.maxY - screen.visibleFrame.maxY)) }
        if panel == nil {
            let p = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false; p.isMovable = false; p.hidesOnDeactivate = false
            p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            p.appearance = NSAppearance(named: .darkAqua)
            p.title = "AgentRelay notch"
            let host = NotchHost(rootView: AnyView(NotchView(state: state).environment(AppModel.shared)))
            host.sizingOptions = []; host.safeAreaRegions = []
            p.contentView = host
            panel = p
        }
        place()
        panel?.orderFrontRegardless()
    }

    private func place() {
        guard let panel, let screen else { return }
        // Closed, the panel covers only the notch and its two small wings, so it never blocks the menu bar.
        let size = state.open ? Self.openSize : CGSize(width: state.notch.width + 2 * NotchView.wing + 12, height: state.notch.height + 4)
        panel.setFrame(CGRect(x: (screen.frame.midX - size.width / 2).rounded(), y: screen.frame.maxY - size.height, width: size.width, height: size.height), display: true)
    }

    func toggle() { if state.open { dismiss() } else { dismissed = false; setOpen(true); panel?.makeKey() } }
    func dismiss() { dismissed = true; setOpen(false) }

    func pointer(inside: Bool) {
        pending?.cancel()
        if inside { if !state.open, !dismissed { setOpen(true) }; return }
        if let panel, !panel.frame.contains(NSEvent.mouseLocation) { dismissed = false }
        pending = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let panel, !panel.frame.contains(NSEvent.mouseLocation) else { return }
            // Half-written messages are not whisked away.
            if state.typing, let w = NotchView.project, !AppModel.shared.draft(for: w).text.isEmpty { return }
            setOpen(false)
        }
    }

    func setOpen(_ open: Bool) {
        guard panel != nil, state.open != open else { return }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if open {
            state.open = true; place(); state.open = false
            withAnimation(still ? nil : .spring(duration: 0.38, bounce: 0.2)) { state.open = true }
            if let w = NotchView.project { AppModel.shared.engine.refreshLimits(w.id) }
        } else {
            withAnimation(still ? nil : .spring(duration: 0.3, bounce: 0)) { state.open = false }
            state.typing = false; panel?.resignKey()
            Task { try? await Task.sleep(for: .milliseconds(320)); if !state.open { place() } }
        }
    }
}

/// Square to the screen edge at the top, with small flares, and rounded below.
struct NotchShape: Shape {
    var flare: CGFloat, radius: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> { get { .init(flare, radius) } set { flare = newValue.first; radius = newValue.second } }
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX + flare, y: r.minY + flare), control: CGPoint(x: r.minX + flare, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + flare, y: r.maxY - radius))
        p.addQuadCurve(to: CGPoint(x: r.minX + flare + radius, y: r.maxY), control: CGPoint(x: r.minX + flare, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - flare - radius, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - flare, y: r.maxY - radius), control: CGPoint(x: r.maxX - flare, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - flare, y: r.minY + flare))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.maxX - flare, y: r.minY))
        p.closeSubpath()
        return p
    }
}

struct NotchView: View {
    @Environment(AppModel.self) private var model
    var state: NotchState
    @FocusState private var focused: Bool
    static let wing: CGFloat = 46

    /// The project with a round running, else the one last opened.
    static var project: Workspace? {
        let m = AppModel.shared, e = m.engine
        return e.workspace(e.round?.workspaceID) ?? e.workspace(m.lastProject) ?? e.workspaces.last
    }
    private var running: [Participant] {
        guard let w = model.engine.workspace(model.engine.round?.workspaceID) else { return [] }
        return w.participants.filter { if case .working = model.engine.state(of: $0.id).state { true } else { false } }
    }
    /// Sub-agents count as agents at work.
    private var helpersAtWork: Int { running.reduce(0) { $0 + model.engine.state(of: $1.id).helpersAtWork } }
    private var needsOwner: Bool { model.engine.waitsForOwner }

    var body: some View {
        let live = model.engine.round != nil
        let shape = NotchShape(flare: state.open ? 10 : 5, radius: state.open ? 26 : 10)
        VStack(spacing: 0) {
            Group {
                if state.open { opened.transition(.opacity) } else { closed(live) }
            }
            .background(.black, in: shape).clipShape(shape)
            // With nothing going on and a real notch to hide behind, there is nothing to see.
            .opacity(state.open || live || state.hasNotch ? 1 : 0.001)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark).environment(\.locale, L.locale)
        .onChange(of: focused) { state.typing = focused }
    }

    private func closed(_ live: Bool) -> some View {
        HStack(spacing: 0) {
            if live { ring.frame(width: Self.wing) }
            Color.clear.frame(width: state.notch.width - (live ? 0 : 2))
            if live { Text(verbatim: "\(running.count + helpersAtWork)").font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(.white).contentTransition(.numericText()).frame(width: Self.wing) }
        }
        .frame(height: state.notch.height)
        .accessibilityElement(children: .ignore).accessibilityLabel(counted)
    }
    @ViewBuilder private var ring: some View {
        if needsOwner { Image(systemName: "hand.raised.fill").font(.system(size: 13)).foregroundStyle(Tone.waiting) }
        else if let p = running.first { Avatar(name: p.name, color: Palette.color(p.colorIndex), size: 15).overlay { WorkingRing(color: Palette.color(p.colorIndex), size: 21) } }
        else { WorkingRing(color: .white, size: 16) }
    }
    private var counted: String {
        let all = Self.project?.participants.count ?? 0
        if running.isEmpty { return L.t("notch.idle", "\(all)") }
        return L.t("notch.running", "\(running.count)", "\(all)") + (helpersAtWork > 0 ? " + \(helpersAtWork)" : "")
    }

    // MARK: Open

    private var opened: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 7) {
                    Circle().fill(needsOwner ? Tone.waiting : running.isEmpty ? Color.white.opacity(0.35) : Tone.good).frame(width: 7, height: 7).accessibilityHidden(true)
                    Text(counted).font(.system(size: 11.5, weight: .medium)).lineLimit(1).minimumScaleFactor(0.85)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(width: state.hasNotch ? state.notch.width - 30 : 0)
                Button { NotchController.shared.dismiss(); model.openMain() } label: {
                    HStack(spacing: 4) { Text(L.t("notch.open")); Image(systemName: "arrow.up.forward") }.font(.system(size: 11.5, weight: .medium)).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.white.opacity(0.75)).frame(maxWidth: .infinity, alignment: .trailing)
            }.frame(height: state.notch.height)
            if let w = Self.project {
                gauges(w)
                status(w)
                message(w)
            } else {
                VStack(spacing: 10) {
                    Text(L.t("notch.noProject")).font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
                    Button(L.t("menu.newProject")) { NotchController.shared.dismiss(); model.openMain(); model.newProject() }.buttonStyle(PrimaryButton())
                }.frame(maxWidth: .infinity).padding(.vertical, 14)
            }
        }
        .foregroundStyle(.white).padding(.horizontal, 28).padding(.bottom, 16).frame(width: 440)
    }

    private func gauges(_ w: Workspace) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(w.participants.prefix(4)) { p in
                let r = model.engine.state(of: p.id)
                // The tightest limit is the one that matters.
                let tight = r.limits?.windows.filter { $0.usedPercent != nil }.max { ($0.usedPercent ?? 0) < ($1.usedPercent ?? 0) }
                Gauge(participant: p, left: tight?.usedPercent.map { max(0, 100 - $0) }, resets: tight?.resetsAt, busy: running.contains { $0.id == p.id }).frame(maxWidth: .infinity)
            }
        }
    }

    private struct Gauge: View {
        var participant: Participant, left: Int?, resets: Date?, busy: Bool
        var body: some View {
            let color = Palette.color(participant.colorIndex)
            VStack(spacing: 6) {
                ZStack {
                    Circle().stroke(.white.opacity(0.13), style: left == nil ? .init(lineWidth: 5, dash: [2, 5]) : .init(lineWidth: 5))
                    if let left { Circle().trim(from: 0, to: max(0.01, CGFloat(left) / 100)).stroke((left <= 10 ? Tone.alarm : color).gradient, style: .init(lineWidth: 5, lineCap: .round)).rotationEffect(.degrees(-90)) }
                    if let left { Text(verbatim: "\(left)%").font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit() }
                    else { Avatar(name: participant.name, color: color, size: 26).opacity(0.9) }
                }.frame(width: 54, height: 54).overlay { if busy { WorkingRing(color: .white, size: 68).clipShape(Circle()).opacity(0) } }
                Text(verbatim: participant.name).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                Text(resets.map { L.t("usage.resets", L.when($0)) } ?? (left == nil ? L.t(participant.kind == .manual ? "notch.manual" : "notch.unknown") : L.t("notch.left")))
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.55)).lineLimit(2).multilineTextAlignment(.center).frame(height: 25, alignment: .top)
            }
            .accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: participant.name)).accessibilityValue(left.map { L.t("usage.left", "\($0)") } ?? L.t("usage.unknown"))
        }
    }

    @ViewBuilder private func status(_ w: Workspace) -> some View {
        let e = model.engine
        if needsOwner {
            HStack {
                Text(L.t("round.withYou")).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Tone.waiting)
                Spacer()
                Button(L.t("notch.review")) { NotchController.shared.dismiss(); model.place = .project(w.id); model.openMain() }.buttonStyle(QuietButton())
            }
        } else if let p = running.first {
            let text = e.state(of: p.id).liveText
            Text(verbatim: helpersAtWork > 0 ? "\(p.name): \(L.n("helper.working", helpersAtWork))" : text.isEmpty ? L.t("round.working", running.map(\.name).joined(separator: ", ")) : "\(p.name): \(text.suffix(160))")
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.7)).lineLimit(2).truncationMode(.head).frame(maxWidth: .infinity, alignment: .leading)
        } else if let m = w.messages.last(where: { if case .participant = $0.author { $0.phrase == nil } else { false } }), case .participant(let id) = m.author {
            Text(verbatim: "\(e.participant(id)?.name ?? ""): \(m.text)").font(.system(size: 12)).foregroundStyle(.white.opacity(0.7)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func message(_ w: Workspace) -> some View {
        let text = Binding(get: { model.draft(for: w).text }, set: { v in var d = model.draft(for: w); d.text = v; model.drafts[w.id] = d; state.problem = nil })
        let written = !text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let stops = model.engine.round != nil && !written, ready = stops || written
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField(L.t("notch.message"), text: text, prompt: Text(L.t("notch.message")).foregroundStyle(.white.opacity(0.45))).textFieldStyle(.plain).font(.system(size: 13.5)).focused($focused).onSubmit { send(w) }
                Button { if stops { model.engine.stopRound() } else { send(w) } } label: {
                    Image(systemName: stops ? "stop.fill" : "arrow.up").font(.system(size: stops ? 10 : 12.5, weight: .bold)).foregroundStyle(ready ? .black : .white.opacity(0.4))
                        .frame(width: 26, height: 26).background(ready ? .white : .white.opacity(0.12), in: Circle())
                }.buttonStyle(.plain).disabled(!ready).accessibilityLabel(L.t(stops ? "round.stop" : "composer.send"))
            }.padding(.leading, 14).padding(.trailing, 6).frame(height: 38).background(.white.opacity(0.11), in: Capsule())
            Text(state.problem.map { L.t($0 == .looksSecret ? "notch.secret" : $0.phrase.key) } ?? L.t("notch.target", w.title)).font(.system(size: 10.5)).foregroundStyle(state.problem == nil ? .white.opacity(0.5) : Tone.alarm).lineLimit(1).padding(.leading, 14)
        }
    }

    /// Always goes to everyone in the project, whatever is ticked in the main window.
    private func send(_ w: Workspace) {
        guard !model.draft(for: w).text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let before = model.draft(for: w).recipients
        var d = model.draft(for: w); d.recipients = nil; model.drafts[w.id] = d
        Task {
            state.problem = await model.send(in: w)
            if var after = model.drafts[w.id] { after.recipients = before; model.drafts[w.id] = after }
        }
    }
}
