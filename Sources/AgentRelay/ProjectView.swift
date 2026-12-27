import RelayCore
import SwiftUI

struct ProjectView: View {
    @Environment(AppModel.self) private var model
    var workspace: Workspace
    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            // Stacked, not overlaid: the scroll view must never sit over the message box and take its clicks.
            VStack(spacing: 0) {
                AgentBar(workspace: workspace)
                Transcript(workspace: workspace)
                Composer(workspace: workspace).layoutPriority(1)
            }
                // Text measured at zero width would otherwise demand a window taller than the screen.
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            if model.showsTasks {
                Rectangle().fill(Tone.line).frame(width: 1)
                TasksPanel(workspace: workspace).frame(width: 260)
            }
        }
        .foregroundStyle(Tone.ink).background(Tone.field)
        .navigationTitle(workspace.title)
        .navigationSubtitle(Text(verbatim: (workspace.folder as NSString).abbreviatingWithTildeInPath))
        .toolbar {
            Button { model.engine.refresh(workspace.id) } label: { Label(L.t("menu.refresh"), systemImage: "arrow.clockwise") }.help(L.t("menu.refresh"))
            Button { model.showsTasks.toggle() } label: { Label(L.t("tasks.title"), systemImage: "checklist") }.help(L.t("tasks.title"))
        }
        .sheet(isPresented: $model.showsAdd) { AddParticipantSheet(workspace: workspace) }
    }
}

// MARK: Conversation

struct Transcript: View {
    @Environment(AppModel.self) private var model
    var workspace: Workspace

    var body: some View {
        let e = model.engine
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if workspace.messages.isEmpty { empty }
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(workspace.messages) { MessageRow(message: $0, workspace: workspace) }
                        ForEach(live, id: \.0.id) { p, text in
                            AgentRow(participant: p, busy: true) {
                                Text(verbatim: p.name).font(.system(size: 13, weight: .semibold))
                                HelperList(helpers: e.state(of: p.id).helpers)
                                if !text.isEmpty { Text(verbatim: text).font(.system(size: 14)).lineSpacing(3.5) }
                            }
                        }
                        ForEach(e.approvals.filter { $0.workspaceID == workspace.id }) { a in AgentRow(participant: e.participant(a.participantID)) { ApprovalCard(approval: a) } }
                        ForEach(workspace.participants.filter { e.state(of: $0.id).manualPrompt != nil }) { p in AgentRow(participant: p) { ManualCard(participant: p, prompt: e.state(of: p.id).manualPrompt ?? "") } }
                        if let r = e.round, r.workspaceID == workspace.id, case .paused(let reason, let id) = r.phase {
                            AgentRow(participant: id.flatMap(e.participant)) { PausedCard(reason: reason, participant: id.flatMap(e.participant)) }
                        }
                    }
                    Color.clear.frame(height: 14).id("end")
                }
                .frame(maxWidth: 700, alignment: .leading).padding(.horizontal, 24).padding(.top, 14).frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.top, for: .alignment)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .onChange(of: waiting) { settle(proxy) }
            .onChange(of: workspace.messages.count) { settle(proxy) }
            .onChange(of: live.reduce(0) { $0 + $1.1.count / 200 }) { proxy.scrollTo("end", anchor: .bottom) }
        }
    }
    private func settle(_ proxy: ScrollViewProxy) {
        Task { try? await Task.sleep(for: .milliseconds(80)); withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) } }
    }
    /// Changes whenever something starts or stops waiting for the owner.
    private var waiting: Int {
        let e = model.engine
        let paused = if case .paused = e.round?.phase { 1 } else { 0 }
        return e.approvals.count + 10 * e.held.count + 100 * paused + 1000 * workspace.participants.filter { e.state(of: $0.id).manualPrompt != nil }.count
    }
    private var live: [(Participant, String)] {
        workspace.participants.compactMap { p in
            let t = model.engine.state(of: p.id).liveText
            return t.isEmpty && model.engine.state(of: p.id).helpers.isEmpty ? nil : (p, t)
        }
    }
    private var empty: some View {
        VStack(spacing: 9) {
            HStack(spacing: -7) { ForEach(workspace.participants.prefix(5)) { p in Avatar(name: p.name, color: Palette.color(p.colorIndex), size: 38).overlay(RoundedRectangle(cornerRadius: 11.8, style: .continuous).strokeBorder(Tone.field, lineWidth: 2)) } }.padding(.bottom, 6)
            Text(L.t("transcript.emptyTitle")).font(.display(20))
            Text(L.t(workspace.leadID == nil ? "transcript.emptyBody" : "transcript.emptyLead", workspace.leadID.flatMap(model.engine.participant)?.name ?? ""))
                .font(.system(size: 13.5)).lineSpacing(2.5).foregroundStyle(Tone.soft).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 380)
        }.frame(maxWidth: .infinity).padding(.top, 90)
    }
}

struct AgentRow<Content: View>: View {
    var participant: Participant?
    var busy = false
    @ViewBuilder var content: Content
    var body: some View {
        let color = participant.map { Palette.color($0.colorIndex) } ?? Tone.soft
        HStack(alignment: .top, spacing: 12) {
            Avatar(name: participant?.name ?? "AgentRelay", color: color, size: busy ? 22 : 28).frame(width: 28, height: 28).overlay { if busy { WorkingRing(color: color, size: 30) } }
            VStack(alignment: .leading, spacing: 4) { content }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct MessageRow: View {
    @Environment(AppModel.self) private var model
    var message: Message
    var workspace: Workspace

    var body: some View {
        switch message.author {
        case .system: if let p = message.phrase { Text(L.t(p)).font(.system(size: 12)).foregroundStyle(Tone.soft).frame(maxWidth: .infinity) }
        case .owner, .telegram: mine
        case .participant: theirs
        }
    }

    private var mine: some View {
        VStack(alignment: .trailing, spacing: 5) {
            VStack(alignment: .leading, spacing: 8) {
                if let q = message.quote { QuoteView(quote: q, lines: 4) }
                if let s = message.skills { ForEach(s, id: \.url) { SkillChip(name: $0.name) } }
                if !message.text.isEmpty { Text(verbatim: message.text).font(.system(size: 14)).lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            }
            .padding(.horizontal, 14).padding(.vertical, 10).background(Tone.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            HStack(spacing: 5) {
                if message.author == .telegram { Image(systemName: "paperplane.fill").accessibilityLabel(L.t("message.youTelegram")) }
                if message.kind != .note { Text(L.t("kind.\(message.kind.rawValue)")) }
                Text(L.t("message.toNames", names(message.recipients))).lineLimit(1)
                Text(L.time(message.date)).monospacedDigit()
            }.font(.system(size: 11)).foregroundStyle(Tone.soft)
        }
        .frame(maxWidth: 520, alignment: .trailing).frame(maxWidth: .infinity, alignment: .trailing)
        .contextMenu { Button(L.t("message.copy")) { copyText(message.text) } }
    }

    private var theirs: some View {
        AgentRow(participant: sender) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(verbatim: sender?.name ?? L.t("message.removed")).font(.system(size: 13, weight: .semibold))
                Text(L.time(message.date)).font(.system(size: 11)).foregroundStyle(Tone.soft).monospacedDigit()
            }
            if let held { HandoffCard(item: held).padding(.top, 3) }
            else if let p = message.phrase { Text(L.t(p)).font(.system(size: 13.5)).foregroundStyle(Tone.soft).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            else if !message.text.isEmpty { Text(styled).font(.system(size: 14)).lineSpacing(3.5).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            if let s = sender, message.phrase?.key.hasPrefix("error.sign") == true, model.engine.round == nil, model.engine.state(of: s.id).signInRefused, workspace.messages.last(where: { $0.author == message.author })?.id == message.id {
                SignInBox(participant: s).padding(.top, 4)
            }
            if let h = message.helpers { HelperSummary(helpers: h) }
            if !message.blockedActions.isEmpty {
                ActionCard(title: L.t("message.blocked")) {
                    Verbatim(text: message.blockedActions.joined(separator: "\n"))
                    Note(L.t("message.blockedDetail"))
                    if let s = sender, let c = continueCommand(s, folder: workspace.folder) { ContinueButton(command: c) }
                }.padding(.top, 4)
            }
            if held == nil { footer }
        }
        .contextMenu { Button(L.t("message.copy")) { copyText(message.text) } }
    }

    private var held: HeldHandoff? { message.delivery == .held ? model.engine.held.first { $0.id == message.id } : nil }
    private var sender: Participant? { if case .participant(let id) = message.author { workspace.participants.first { $0.id == id } } else { nil } }
    private func names(_ ids: [UUID]) -> String { ids.compactMap { id in workspace.participants.first { $0.id == id }?.name }.joined(separator: ", ") }

    /// Inline formatting only. Text with links is shown as written, so an address is never hidden.
    private var styled: AttributedString {
        guard sender != nil, let a = try? AttributedString(markdown: message.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)),
              !a.runs.contains(where: { $0.link != nil }) else { return AttributedString(message.text) }
        return a
    }

    @ViewBuilder private var footer: some View {
        if let s = sender, message.phrase == nil {
            let links = GitHubLink.all(in: message.text).filter { l in !model.skills.skills.contains { $0.url.lowercased() == l.url.lowercased() } }
            HStack(spacing: 2) {
                Button { copyText(message.text) } label: { Label(L.t("message.copy"), systemImage: "square.on.square") }.buttonStyle(IconButton()).help(L.t("message.copy"))
                Menu {
                    ForEach(workspace.participants.filter { $0.id != s.id }) { p in Button { handOff(to: p, from: s) } label: { Text(verbatim: p.name) } }
                } label: { Label(L.t("message.handOff"), systemImage: "arrowshape.turn.up.right") }
                    .menuStyle(.button).buttonStyle(IconButton()).menuIndicator(.hidden).fixedSize().help(L.t("message.handOff")).disabled(workspace.participants.count < 2)
                if !links.isEmpty {
                    Button { model.skills.add(pasted: message.text) } label: { Label(L.t("skill.saveLinks"), systemImage: "bookmark") }.buttonStyle(IconButton()).help(L.t("skill.saveLinks"))
                }
                Text(delivery).font(.system(size: 11)).foregroundStyle(Tone.soft).lineLimit(1).padding(.leading, 5)
            }.padding(.leading, -6)
        }
    }
    private var delivery: String {
        switch message.delivery {
        case .passed: L.t(message.relayedText == nil ? "delivery.passed" : "delivery.passedEdited", names(message.recipients))
        case .withheld: L.t("delivery.withheld")
        case .held, .local: ""
        }
    }

    private func handOff(to p: Participant, from s: Participant) {
        var d = model.drafts[workspace.id] ?? ComposerDraft()
        d.quote = Quote(from: s.name, text: message.text); d.recipients = [p.id]; d.kind = .handoff; d.discuss = false
        model.drafts[workspace.id] = d
    }
}

/// Sub-agents while they work.
struct HelperList: View {
    var helpers: [Helper]
    var body: some View {
        if !helpers.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(helpers) { h in
                    HStack(spacing: 8) {
                        Group {
                            switch h.state {
                            case .working: ProgressView().controlSize(.mini)
                            case .done: Image(systemName: "checkmark").foregroundStyle(Tone.good)
                            case .failed: Image(systemName: "xmark").foregroundStyle(Tone.alarm)
                            }
                        }.font(.system(size: 10.5, weight: .bold)).frame(width: 14).accessibilityHidden(true)
                        Text(verbatim: h.label.isEmpty ? L.t("helper.one") : h.label).font(.system(size: 12.5)).lineLimit(1)
                    }.accessibilityElement(children: .combine).accessibilityValue(L.t("helper.\(h.state.rawValue)"))
                }
            }.padding(.horizontal, 12).padding(.vertical, 9).background(Tone.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

/// Sub-agents afterwards: a count, and the list on request.
struct HelperSummary: View {
    var helpers: [Helper]
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { open.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "person.2.fill").font(.system(size: 10))
                    Text(L.n("helper.used", helpers.count))
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold))
                }.font(.system(size: 12, weight: .medium)).foregroundStyle(Tone.soft).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if open { HelperList(helpers: helpers) }
        }.padding(.top, 2)
    }
}

struct QuoteView: View {
    var quote: Quote
    var lines: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(L.t("message.quoted", quote.from)).font(.system(size: 11.5, weight: .semibold))
            Text(verbatim: quote.text).font(.system(size: 12.5)).lineLimit(lines).foregroundStyle(Tone.soft)
        }.padding(.leading, 10).overlay(alignment: .leading) { Capsule().fill(Tone.soft.opacity(0.5)).frame(width: 2.5) }
    }
}

struct SkillChip: View {
    var name: String
    var remove: (() -> Void)?
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "book.closed.fill").font(.system(size: 10)).accessibilityHidden(true)
            Text(verbatim: name).lineLimit(1)
            if let remove { Button(action: remove) { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }.buttonStyle(.plain).accessibilityLabel(L.t("skill.detach", name)) }
        }.font(.system(size: 12, weight: .medium)).padding(.horizontal, 9).padding(.vertical, 4).background(Tone.control, in: Capsule())
    }
}

/// The command that reopens this conversation in the client's own interface.
func continueCommand(_ p: Participant, folder: String) -> String? {
    guard let s = p.sessionRef, s.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else { return nil }
    func quoted(_ t: String) -> String { "'" + t.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    guard let path = ClientLocator.find(p.kind, chosen: p.programPath) else { return nil }
    switch p.kind {
    case .claudeCode: return "cd \(quoted(folder)) && \(quoted(path)) --resume \(s)"
    case .codex: return "cd \(quoted(folder)) && \(quoted(path)) resume \(s)"
    default: return nil
    }
}

/// The client's own sign-in command. The owner runs it; AgentRelay never does.
func signInCommand(_ p: Participant) -> String? {
    guard let path = ClientLocator.find(p.kind, chosen: p.programPath) else { return nil }
    let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    return switch p.kind {
    case .claudeCode: "\(quoted) auth login"
    case .codex, .grok, .antigravity: "\(quoted) login"
    default: nil
    }
}

struct ContinueButton: View {
    var command: String
    var title = "continue.button"
    var note = "continue.note"
    @State private var copied = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(L.t(copied ? "continue.copied" : title)) {
                copyText(command); copied = true
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"))
            }.buttonStyle(QuietButton())
            Note(L.t(note))
        }
    }
}

/// Signs in to a client from here. The page opens in the browser; the client keeps the result.
struct SignInBox: View {
    @Environment(AppModel.self) private var model
    var participant: Participant
    var body: some View {
        let state = model.signIn.states[participant.kind]
        VStack(alignment: .leading, spacing: 8) {
            if state == .waiting {
                HStack(spacing: 9) {
                    ProgressView().controlSize(.small)
                    Text(L.t("signIn.waiting")).font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                    Button(L.t("common.cancel")) { model.signIn.cancel(participant.kind) }.buttonStyle(QuietButton())
                }
            } else { Button(L.t("signIn.start", participant.name)) { model.signIn(participant) }.buttonStyle(PrimaryButton()) }
            if case .failed(let why) = state {
                Text(why.isEmpty ? L.t("signIn.failed") : L.t("signIn.failedWhy", why)).font(.system(size: 12.5)).foregroundStyle(Tone.alarm).fixedSize(horizontal: false, vertical: true)
                if let c = signInCommand(participant) { ContinueButton(command: c, title: "signIn.terminal", note: "signIn.note") }
            } else { Note(L.t("signIn.private")) }
        }
    }
}

/// Buttons in a row, or stacked when the row would cut one off.
struct Choices<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { content }.fixedSize()
            VStack(alignment: .leading, spacing: 8) { content }
        }
    }
}

// MARK: Things that need the owner

struct ApprovalCard: View {
    @Environment(AppModel.self) private var model
    var approval: PendingApproval
    var body: some View {
        let name = model.engine.participant(approval.participantID)?.name ?? "?"
        ActionCard(title: L.t("approval.\(approval.request.subject.rawValue)", name)) {
            if !approval.request.detail.isEmpty { Verbatim(text: approval.request.detail) }
            if let r = approval.request.reason { Text(L.t("approval.reason", r)).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true) }
            if let f = approval.request.folder { Note(L.t("approval.folder", f)) }
            // Both choices look alike: the app does not nudge towards allowing.
            HStack {
                Button(L.t("approval.decline")) { model.engine.resolve(approval, .decline) }
                Button(L.t("approval.allow")) { model.engine.resolve(approval, .allowOnce) }
            }.buttonStyle(QuietButton())
        }
    }
}

struct HandoffCard: View {
    @Environment(AppModel.self) private var model
    var item: HeldHandoff
    @State private var text = ""
    var body: some View {
        let e = model.engine
        ActionCard(title: L.t("held.title", item.to.compactMap { e.participant($0)?.name }.joined(separator: ", ")), alarm: item.looksSecret) {
            if item.looksSecret { Text(L.t("held.secret")).font(.system(size: 13, weight: .medium)).foregroundStyle(Tone.alarm).fixedSize(horizontal: false, vertical: true) }
            EditBox(text: $text, label: L.t("held.editLabel"), height: min(220, max(60, CGFloat(item.text.count / 46 + item.text.filter(\.isNewline).count + 1) * 18 + 18)))
            HStack {
                Button(L.t("held.pass")) { e.decide(item.id, .pass(text)) }.buttonStyle(PrimaryButton()).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(L.t("held.withhold")) { e.decide(item.id, .withhold) }.buttonStyle(QuietButton())
            }
        }.onAppear { text = item.text }
    }
}

struct ManualCard: View {
    @Environment(AppModel.self) private var model
    var participant: Participant
    var prompt: String
    @State private var reply = ""
    @State private var copied = false
    var body: some View {
        ActionCard(title: L.t("manual.title", participant.name)) {
            Note(L.t("manual.steps", participant.name))
            HStack {
                Button(L.t(copied ? "manual.copied" : "manual.copy")) { copyText(prompt); copied = true }
                if let open = opener { Button(L.t("manual.open", participant.name), action: open) }
            }.buttonStyle(QuietButton())
            EditBox(text: $reply, label: L.t("manual.replyLabel", participant.name), height: 68)
            Button(L.t("manual.submit")) { model.engine.submitManualReply(participant.id, reply) }.buttonStyle(PrimaryButton())
                .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
    private var opener: (() -> Void)? {
        if let p = participant.programPath, p.hasSuffix(".app") { return { NSWorkspace.shared.open(URL(fileURLWithPath: p)) } }
        if let u = participant.openURL.flatMap(URL.init(string:)), u.scheme == "https" { return { NSWorkspace.shared.open(u) } }
        return nil
    }
}

struct PausedCard: View {
    @Environment(AppModel.self) private var model
    var reason: Phrase
    var participant: Participant?
    var body: some View {
        ActionCard(title: participant.map { L.t("paused.titleFor", $0.name) } ?? L.t("paused.title")) {
            // A participant's problem is already in its own message just above.
            if participant == nil { Text(L.t(reason)).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true) }
            let signsIn = reason.key.hasPrefix("error.sign") && participant.map { SignIn.arguments(for: $0.kind) != nil } == true
            if signsIn, let participant { SignInBox(participant: participant) }
            Choices {
                if signsIn { retry.buttonStyle(QuietButton()) } else { retry.buttonStyle(PrimaryButton()) }
                if let participant { Button(L.t("paused.skip", participant.name)) { model.engine.continueRound(.skip) }.buttonStyle(QuietButton()) }
                Button(L.t("round.stop")) { model.engine.continueRound(.stop) }.buttonStyle(QuietButton())
            }
        }
    }
    private var retry: some View { Button(L.t(participant == nil ? "paused.continue" : "paused.retry")) { model.engine.continueRound(.proceed) } }
}

// MARK: Message box

struct Composer: View {
    @Environment(AppModel.self) private var model
    var workspace: Workspace
    @State private var problem: SendProblem?
    @State private var preparing = false
    @FocusState private var focused: Bool

    private var draft: Binding<ComposerDraft> { Binding(get: { model.draft(for: workspace) }, set: { model.drafts[workspace.id] = $0 }) }
    private var chosen: [UUID] {
        let picked = draft.wrappedValue.recipients
        return workspace.participants.map(\.id).filter { picked?.contains($0) ?? true }
    }
    private var canSend: Bool {
        let d = draft.wrappedValue
        return !preparing && !chosen.isEmpty && (!d.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || d.quote != nil)
    }

    var body: some View {
        let d = draft
        VStack(spacing: 8) {
            if let r = model.engine.round { RoundPill(round: r, workspace: workspace) }
            VStack(alignment: .leading, spacing: 10) {
                if let q = d.wrappedValue.quote {
                    HStack(alignment: .top) {
                        QuoteView(quote: q, lines: 2); Spacer()
                        Button { d.wrappedValue.quote = nil } label: { Label(L.t("composer.removeQuote"), systemImage: "xmark") }.buttonStyle(IconButton())
                    }
                }
                let attached = d.wrappedValue.skills.compactMap { id in model.skills.skills.first { $0.id == id } }
                if !attached.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 6) { ForEach(attached) { s in SkillChip(name: s.name) { d.wrappedValue.skills.removeAll { $0 == s.id } } } } }
                }
                TextField(L.t("composer.placeholder"), text: d.text, prompt: Text(L.t("composer.placeholder")).foregroundStyle(Tone.soft), axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 14.5)).lineSpacing(2).lineLimit(1...9).focused($focused).padding(.horizontal, 4)
                    // Return sends; Shift or Option with Return starts a new line.
                    .onKeyPress(keys: [.return], phases: .down) { k in
                        guard k.modifiers.isDisjoint(with: [.shift, .option]) else { return .ignored }
                        send(); return .handled
                    }
                    .onSubmit { send() }
                ViewThatFits(in: .horizontal) { controls(d, compact: false); controls(d, compact: true) }
            }
            .padding(12).glass(22)
            Text(problem.map { L.t($0.phrase) } ?? summary).font(.system(size: 11)).foregroundStyle(problem == nil ? Tone.soft : Tone.alarm).lineLimit(2).multilineTextAlignment(.center)
                // A set height: nothing above may squeeze this to one line.
                .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .top).padding(.horizontal, 14)
        }
        .padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 4).frame(maxWidth: 740).frame(maxWidth: .infinity)
        .onChange(of: d.wrappedValue) { problem = nil }
        .onChange(of: d.wrappedValue.quote) { if d.wrappedValue.quote != nil { focused = true } }
        .onAppear { focused = true }
        .confirmationDialog(L.t("secret.title"), isPresented: Binding(get: { problem == .looksSecret }, set: { if !$0 { problem = nil } })) {
            Button(L.t("secret.send"), role: .destructive) { send(allowSecrets: true) }
            Button(L.t("common.cancel"), role: .cancel) {}
        } message: { Text(L.t("secret.detail")) }
    }

    private func controls(_ d: Binding<ComposerDraft>, compact: Bool) -> some View {
        HStack(spacing: 7) {
            HStack(spacing: 5) { ForEach(workspace.participants) { recipient($0) } }.padding(.trailing, 4)
            ModelMenu(workspace: workspace)
            Menu {
                Picker(L.t("composer.mode"), selection: d.discuss) { Text(L.t("composer.discuss")).tag(true); Text(L.t("composer.ask")).tag(false) }.pickerStyle(.inline)
                if d.wrappedValue.discuss { Picker(L.t("composer.length"), selection: d.passes) { ForEach(1...Bounds.maxPasses, id: \.self) { Text(L.n("composer.passes", $0)).tag($0) } }.pickerStyle(.inline) }
                Picker(L.t("composer.kind"), selection: d.kind) { ForEach(MessageKind.allCases, id: \.self) { Text(L.t("kind.\($0.rawValue)")).tag($0) } }.pickerStyle(.inline)
            } label: {
                pill(d.wrappedValue.discuss ? "bubble.left.and.bubble.right" : "bubble.left", L.t(d.wrappedValue.discuss ? "composer.discuss" : "composer.ask"), on: false, compact: compact)
            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help(L.t("composer.mode"))
            Menu {
                if model.skills.skills.isEmpty { Text(L.t("skill.none")) }
                ForEach(model.skills.skills) { s in
                    Toggle(isOn: Binding(get: { d.wrappedValue.skills.contains(s.id) }, set: { on in if on { d.wrappedValue.skills.append(s.id) } else { d.wrappedValue.skills.removeAll { $0 == s.id } } })) { Text(verbatim: s.name) }
                        .disabled(!d.wrappedValue.skills.contains(s.id) && d.wrappedValue.skills.count >= SkillLibrary.maxAttached)
                }
                Divider()
                Button(L.t("skill.open")) { model.place = .skills }
            } label: { pill("book.closed", L.t("skill.title"), on: !d.wrappedValue.skills.isEmpty, compact: compact) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help(L.t("skill.attach"))
            if d.wrappedValue.discuss {
                Button { d.wrappedValue.review.toggle() } label: { pill(d.wrappedValue.review ? "checkmark.shield.fill" : "shield.slash", L.t("composer.review"), on: d.wrappedValue.review, compact: compact) }
                    .buttonStyle(.plain).help(L.t("composer.review")).accessibilityAddTraits(d.wrappedValue.review ? .isSelected : [])
            }
            Spacer(minLength: 0)
            sendButton
        }
    }
    private func pill(_ icon: String, _ title: String, on: Bool, compact: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 11.5, weight: .medium))
            if !compact { Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1).fixedSize() }
        }
        .foregroundStyle(on ? Tone.ink : Tone.soft).padding(.horizontal, compact ? 8 : 10).frame(height: 28).background(on ? Tone.control : Tone.control.opacity(0.45), in: Capsule())
        .contentShape(Capsule()).accessibilityElement(children: .ignore).accessibilityLabel(title)
    }
    private func recipient(_ p: Participant) -> some View {
        let on = chosen.contains(p.id)
        return Button {
            var s = Set(chosen)
            if on { s.remove(p.id) } else { s.insert(p.id) }
            draft.wrappedValue.recipients = s
        } label: { Avatar(name: p.name, color: on ? Palette.color(p.colorIndex) : Tone.soft, size: 26).opacity(on ? 1 : 0.35).contentShape(Rectangle()) }
            .buttonStyle(.plain).help(L.t(on ? "composer.leaveOut" : "composer.include", p.name)).accessibilityLabel(Text(verbatim: p.name)).accessibilityAddTraits(on ? .isSelected : [])
    }
    private var sendButton: some View {
        // With something written, the button always sends it. Only an empty box offers Stop.
        let stops = model.engine.round != nil && !canSend && !preparing
        return Button { if stops { model.engine.stopRound() } else { send() } } label: {
            Group { if preparing { ProgressView().controlSize(.mini) } else { Image(systemName: stops ? "stop.fill" : "arrow.up").font(.system(size: stops ? 11 : 14, weight: .bold)) } }
                .foregroundStyle(stops || canSend ? Tone.inkText : Tone.soft).frame(width: 30, height: 30).background(stops || canSend ? Tone.ink : Tone.control, in: Circle()).contentShape(Circle())
        }.buttonStyle(.plain).disabled(!stops && !canSend).help(L.t(stops ? "round.stop" : "composer.send")).accessibilityLabel(L.t(stops ? "round.stop" : "composer.send"))
    }

    /// Says what pressing Send will do.
    private var summary: String {
        let d = draft.wrappedValue
        let names = workspace.participants.filter { chosen.contains($0.id) }.map(\.name)
        if names.isEmpty { return L.t("send.noRecipients") }
        // One agent alone has nobody to discuss with, so it is simply asked.
        guard d.discuss, names.count > 1 else { return names.count == 1 ? L.t("summary.one", names[0]) : L.t("summary.each", names.joined(separator: ", ")) }
        let lead = workspace.leadID.flatMap { chosen.contains($0) ? model.engine.participant($0)?.name : nil }
        let turns = min(RelayEngine.schedule(chosen, passes: d.passes, lead: workspace.leadID).count, Bounds.maxTurnsPerRound)
        let who = lead.map { L.t("summary.lead", $0) } ?? L.t("summary.order", names.joined(separator: ", "))
        return who + " " + L.t(d.review ? "summary.discussReview" : "summary.discuss", L.n("summary.replies", turns))
    }

    private func send(allowSecrets: Bool = false) {
        guard canSend else { return }
        preparing = true
        Task {
            problem = await model.send(in: workspace, allowSecrets: allowSecrets)
            preparing = false
        }
    }
}

/// Model, effort and access for each agent, one click from the message box. Its label never collapses.
struct ModelMenu: View {
    @Environment(AppModel.self) private var model
    var workspace: Workspace
    var body: some View {
        let people = workspace.participants.filter { $0.kind != .manual }
        if !people.isEmpty {
            Menu {
                ForEach(people) { p in
                    let r = model.engine.state(of: p.id), models = r.probe.models
                    let current = models.first { $0.id == p.model }
                    Menu {
                        if p.kind.supportsModelChoice, !models.isEmpty {
                            Picker(L.t("participant.model"), selection: Binding(get: { p.model }, set: { model.setModel($0, for: p) })) {
                                Text(L.t("participant.defaultModel")).tag(String?.none)
                                ForEach(models) { Text(verbatim: $0.name).tag(String?.some($0.id)) }
                            }.pickerStyle(.inline)
                            let efforts = (current ?? models.first { $0.isDefault } ?? models.first)?.efforts ?? []
                            if !efforts.isEmpty {
                                Picker(L.t("participant.effort"), selection: Binding(get: { p.effort }, set: { v in model.engine.updateParticipant(p.id) { $0.effort = v } })) {
                                    Text(L.t("participant.defaultEffort")).tag(String?.none)
                                    ForEach(efforts, id: \.self) { Text(verbatim: $0).tag(String?.some($0)) }
                                }
                            }
                        }
                        if p.kind == .codex || p.kind == .claudeCode {
                            Toggle(L.t("helper.toggle"), isOn: Binding(get: { p.usesHelpers }, set: { v in model.engine.updateParticipant(p.id) { $0.helpers = v } })).disabled(!p.canUseHelpers)
                            if !p.canUseHelpers { Text(L.t("helper.needsRead")) }
                        }
                        Picker(L.t("participant.access"), selection: Binding(get: { p.access }, set: { v in model.engine.updateParticipant(p.id) { $0.access = v } })) {
                            ForEach(p.kind.accessLevels, id: \.self) { Text($0.title).tag($0) }
                        }
                    } label: { Text(verbatim: "\(p.name): \(current?.name ?? L.t("participant.defaultModel"))") }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "cpu").font(.system(size: 11.5, weight: .medium))
                    Text(L.t("composer.model")).font(.system(size: 12, weight: .medium)).lineLimit(1).fixedSize()
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                }.foregroundStyle(Tone.ink).padding(.horizontal, 10).frame(height: 28).background(Tone.control, in: Capsule()).contentShape(Capsule())
                    .accessibilityElement(children: .ignore).accessibilityLabel(L.t("composer.modelHelp"))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help(L.t("composer.modelHelp")).accessibilityLabel(L.t("composer.modelHelp"))
        }
    }
}

// MARK: Tasks

struct TasksPanel: View {
    @Environment(AppModel.self) private var model
    var workspace: Workspace
    @State private var title = ""
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 11) {
                Text(L.t("tasks.title")).font(.display(14))
                HStack {
                    TextField(L.t("tasks.new"), text: $title).textFieldStyle(.plain).onSubmit(add).padding(.horizontal, 10).padding(.vertical, 7).background(Tone.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    Button(action: add) { Image(systemName: "plus") }.buttonStyle(.borderless).accessibilityLabel(L.t("tasks.add")).disabled(title.isEmpty)
                }
                if workspace.tasks.isEmpty { Text(L.t("tasks.empty")).foregroundStyle(Tone.soft) }
                ForEach(workspace.tasks) { row($0) }
            }
            VStack(alignment: .leading, spacing: 11) {
                Text(L.t("history.title")).font(.display(14))
                if workspace.rounds.isEmpty { Text(L.t("history.empty")).foregroundStyle(Tone.soft) }
                ForEach(workspace.rounds.suffix(30).reversed()) { r in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: r.participantIDs.compactMap { id in workspace.participants.first { $0.id == id }?.name }.joined(separator: ", ")).font(.system(size: 13, weight: .medium)).lineLimit(2)
                        Text("\(L.when(r.startedAt)), \(L.n("summary.replies", r.turns)), \(L.t("outcome.\(r.outcome?.rawValue ?? "running")"))").font(.caption).foregroundStyle(Tone.soft)
                    }
                }
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading) }
    }
    private func add() { model.engine.addTask(title, assignee: nil, in: workspace.id); title = "" }
    private func change(_ t: WorkTask, _ f: @escaping (inout WorkTask) -> Void) {
        model.engine.update(workspace.id) { w in if let i = w.tasks.firstIndex(where: { $0.id == t.id }) { f(&w.tasks[i]) } }
    }
    private func row(_ t: WorkTask) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: t.title).font(.system(size: 13.5, weight: .semibold)).strikethrough(t.status == .done).fixedSize(horizontal: false, vertical: true)
            Picker(L.t("tasks.status"), selection: Binding(get: { t.status }, set: { v in change(t) { $0.status = v } })) {
                ForEach(TaskStatus.allCases, id: \.self) { Text(L.t("task.\($0.rawValue)")).tag($0) }
            }.labelsHidden()
            Picker(L.t("tasks.assignee"), selection: Binding(get: { t.assignee }, set: { v in change(t) { $0.assignee = v } })) {
                Text(L.t("tasks.nobody")).tag(UUID?.none)
                ForEach(workspace.participants) { Text(verbatim: $0.name).tag(UUID?.some($0.id)) }
            }.labelsHidden()
            HStack {
                if let a = t.assignee {
                    Button(L.t("tasks.draft")) {
                        var d = model.drafts[workspace.id] ?? ComposerDraft()
                        d.text = t.title; d.recipients = [a]; d.discuss = false; d.kind = .note
                        model.drafts[workspace.id] = d
                    }
                }
                Spacer()
                Button(role: .destructive) { model.engine.update(workspace.id) { $0.tasks.removeAll { $0.id == t.id } } } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).accessibilityLabel(L.t("tasks.delete"))
            }
        }.padding(12).background(Tone.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
