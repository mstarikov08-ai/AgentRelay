import AppKit
import RelayCore
import SwiftUI

// Quiet surfaces, normal-width type, and colour only where it says something:
// who is speaking, and what needs you.

private func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { a in
        let v = a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    })
}

enum Tone {
    static let field = dynamic(0xFFFFFF, 0x1A1A1D)
    static let side = dynamic(0xF6F6F8, 0x131315)
    static let raised = dynamic(0xF4F4F6, 0x26262A)
    static let control = dynamic(0xE9E9ED, 0x36363B)
    static let line = dynamic(0xE3E3E8, 0x37373C)
    static let ink = dynamic(0x1B1B1F, 0xF4F4F6)
    static let soft = dynamic(0x67676F, 0xA6A6AF)
    /// Text on an `ink` button.
    static let inkText = dynamic(0xFFFFFF, 0x1A1A1D)
    static let waiting = dynamic(0xB35A00, 0xFFB054)
    static let alarm = dynamic(0xC62B3A, 0xFF7B85)
    static let good = dynamic(0x1E8E4E, 0x4FD487)
}

enum Palette {
    private static let hues: [Color] = [
        dynamic(0xE8663F, 0xF07A54), dynamic(0x0F9D8A, 0x1FB5A1), dynamic(0x7A5AF0, 0x8E72F7), dynamic(0xD9468B, 0xE55D9D),
        dynamic(0x3F9B3C, 0x52B04E), dynamic(0x1E8FD0, 0x37A2E0), dynamic(0xD1495B, 0xE0606F), dynamic(0x6B7686, 0x7F8A9A),
    ]
    static func color(_ index: Int) -> Color { hues[((index % hues.count) + hues.count) % hues.count] }
}

extension Font {
    static func display(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font { .system(size: size, weight: weight) }
}

extension View {
    /// The system's own glass where macOS has it, and its older material elsewhere.
    @ViewBuilder func glass(_ radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(macOS 26, *) { glassEffect(.regular, in: shape) }
        else { background(.regularMaterial, in: shape).overlay(shape.strokeBorder(Tone.line)) }
    }
}

/// Initials, not provider logos: this app is not made by the providers.
struct Avatar: View {
    var name: String
    var color: Color
    var size: CGFloat = 28
    var body: some View {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let initials = words.count > 1 ? words.prefix(2).compactMap(\.first).map(String.init).joined() : String(words.first?.prefix(1) ?? "?")
        Text(verbatim: initials.uppercased()).font(.system(size: size * (initials.count > 1 ? 0.38 : 0.46), weight: .semibold, design: .rounded)).foregroundStyle(.white)
            .frame(width: size, height: size).background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.31, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A soft ring that turns while an agent is working.
struct WorkingRing: View {
    @Environment(\.accessibilityReduceMotion) private var still
    var color: Color
    var size: CGFloat
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.31, style: .continuous)
        TimelineView(.animation(paused: still)) { t in
            shape.strokeBorder(AngularGradient(colors: [color.opacity(still ? 1 : 0.1), color], center: .center, angle: .degrees(still ? 0 : t.date.timeIntervalSinceReferenceDate * 260)), lineWidth: 2)
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

// MARK: Buttons

/// The one main action on a screen.
struct PrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.system(size: 13, weight: .semibold)).lineLimit(1).padding(.horizontal, 15).padding(.vertical, 7.5)
            .foregroundStyle(enabled ? Tone.inkText : Tone.soft).background(enabled ? Tone.ink.opacity(c.isPressed ? 0.75 : 1) : Tone.control, in: Capsule()).contentShape(Capsule())
    }
}

struct QuietButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.system(size: 13, weight: .medium)).lineLimit(1).padding(.horizontal, 13).padding(.vertical, 7.5)
            .foregroundStyle(Tone.ink).background(Tone.control.opacity(c.isPressed ? 0.6 : 1), in: Capsule()).opacity(enabled ? 1 : 0.45).contentShape(Capsule())
    }
}

/// A small icon that stays out of the way until the pointer is near.
struct IconButton: ButtonStyle {
    @State private var over = false
    func makeBody(configuration c: Configuration) -> some View {
        c.label.labelStyle(.iconOnly).font(.system(size: 12.5)).foregroundStyle(over ? Tone.ink : Tone.soft).frame(width: 26, height: 24)
            .background(over ? Tone.control : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous)).contentShape(Rectangle()).onHover { over = $0 }
    }
}

// MARK: State

struct StateText {
    enum Mood { case calm, good, busy, yours, wrong }
    var text: String, icon: String, mood: Mood

    @MainActor init(_ runtime: ParticipantRuntime) {
        func make(_ t: String, _ i: String, _ m: Mood) -> StateText { StateText(text: t, icon: i, mood: m) }
        switch runtime.state {
        case .queued: self = make(L.t("state.queued"), "clock", .calm); return
        case .working: self = make(L.t("state.working"), "", .busy); return
        case .waitingApproval: self = make(L.t("state.approval"), "hand.raised.fill", .yours); return
        case .waitingForPaste: self = make(L.t("state.paste"), "doc.on.clipboard.fill", .yours); return
        case .limited(let d): self = make(d.map { L.t("state.limitedUntil", L.when($0)) } ?? L.t("state.limited"), "pause.circle.fill", .wrong); return
        case .failed(let p):
            // The conversation has the full explanation; the agent's chip only names the state.
            let short = ["error.signInRefused": "state.signInRefused", "error.clientFailed": "state.failed", "error.notSubscription": "state.billing",
                         "error.signedOut": "state.signedOut", "error.timedOut": "state.timedOut"][p.key]
            self = make(short.map { L.t($0) } ?? L.t(p), "exclamationmark.triangle.fill", .wrong); return
        case .idle: break
        }
        self = switch runtime.probe.availability {
        case .unchecked: make(L.t("avail.unchecked"), "circle.dotted", .calm)
        case .checking: make(L.t("avail.checking"), "", .busy)
        case .ready(let plan): make(plan.map { L.t("avail.readyPlan", $0.capitalized) } ?? L.t("avail.ready"), "checkmark.circle.fill", .good)
        case .unverified: make(L.t("avail.unverified"), "questionmark.circle.fill", .calm)
        case .manual: make(L.t("avail.manual"), "arrow.left.arrow.right", .calm)
        case .unavailable(.signedOut): make(L.t("state.signedOut"), "xmark.circle.fill", .wrong)
        case .unavailable(.notSubscription): make(L.t("state.billing"), "xmark.circle.fill", .wrong)
        case .unavailable(let e): make(L.t(e.phrase), "xmark.circle.fill", .wrong)
        }
    }
    init(text: String, icon: String, mood: Mood) { self.text = text; self.icon = icon; self.mood = mood }
}

struct StateLabel: View {
    var runtime: ParticipantRuntime
    var body: some View {
        let s = StateText(runtime)
        HStack(spacing: 6) {
            if s.mood == .busy { ProgressView().controlSize(.mini).accessibilityHidden(true) }
            else { Image(systemName: s.icon).foregroundStyle(s.mood == .good ? Tone.good : s.mood == .wrong ? Tone.alarm : Tone.soft).accessibilityHidden(true) }
            Text(s.text).lineLimit(2)
        }
    }
}

// MARK: Pages

struct Page<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) { content }
                .frame(maxWidth: 600, alignment: .leading).padding(.horizontal, 28).padding(.vertical, 24).frame(maxWidth: .infinity)
        }
        .foregroundStyle(Tone.ink).background(Tone.field).navigationTitle(title).navigationSubtitle("")
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 11) { content }.padding(17).frame(maxWidth: .infinity, alignment: .leading)
            .background(Tone.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct Note: View {
    var text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.system(size: 12)).foregroundStyle(Tone.soft).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true) }
}

/// Something the owner has to settle.
struct ActionCard<Content: View>: View {
    var title: String
    var alarm = false
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(alarm ? Tone.alarm : Tone.waiting).frame(width: 7, height: 7).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1.5 }.accessibilityHidden(true)
                Text(title).font(.system(size: 13.5, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            }
            content
        }
        .padding(15).frame(maxWidth: .infinity, alignment: .leading).background(Tone.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

struct Verbatim: View {
    var text: String
    var body: some View {
        ScrollView {
            Text(verbatim: text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }
        .frame(maxHeight: 120).fixedSize(horizontal: false, vertical: true).background(Tone.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct EditBox: View {
    @Binding var text: String
    var label: String
    var height: CGFloat = 84
    var body: some View {
        TextEditor(text: $text).font(.system(size: 13.5)).scrollContentBackground(.hidden).padding(8).frame(height: height)
            .background(Tone.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous)).accessibilityLabel(label)
    }
}

extension Workspace {
    /// A new project has no name until its first message.
    @MainActor var title: String { name.isEmpty ? L.t("project.untitled") : name }
}

extension AccessLevel { @MainActor var title: String { L.t("access.\(rawValue)") } }

func copyText(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

@MainActor func chooseFolder() -> URL? {
    let p = NSOpenPanel()
    p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
    p.prompt = L.t("project.choose"); p.message = L.t("project.chooseMessage")
    return p.runModal() == .OK ? p.url : nil
}
@MainActor func chooseApp() -> URL? {
    let p = NSOpenPanel()
    p.allowedContentTypes = [.application]
    p.directoryURL = URL(fileURLWithPath: "/Applications"); p.prompt = L.t("project.choose")
    return p.runModal() == .OK ? p.url : nil
}
@MainActor func chooseProgram() -> URL? {
    let p = NSOpenPanel()
    p.canChooseFiles = true; p.showsHiddenFiles = true; p.treatsFilePackagesAsDirectories = true
    p.prompt = L.t("project.choose"); p.message = L.t("add.acpChoose")
    return p.runModal() == .OK ? p.url : nil
}
