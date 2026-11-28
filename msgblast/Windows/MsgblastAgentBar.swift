import AppKit
import SwiftUI
import msgblastCore

/// Where the person expanded the msgblast agent into the whole agents area.
enum MsgblastAgentLayout {
    static let expandedKey = "MsgblastAgentBarExpanded"
    static let seenReplyKey = "MsgblastAgentSeenReply"
}

/// The msgblast agent collapsed to one 44-point row above the agents: what it is doing, or its newest message
/// with a dot until it has been read. Clicking the row (or ⌘4) opens the conversation and its composer.
struct MsgblastAgentBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var agent: MsgblastAgentController
    @ObservedObject var accounts: PersonalAgentController
    @ObservedObject var activity: AgentControlActivity
    @ObservedObject var chatGPT: ChatGPTConnection
    @AppStorage(MsgblastAgentLayout.expandedKey) private var expanded = false
    @AppStorage(MsgblastAgentLayout.seenReplyKey) private var seenReply = ""

    var body: some View {
        Button { withAnimation(.snappy) { expanded = true } } label: {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                Text("msgblast agent").fontWeight(.semibold)
                if agent.isWorking {
                    MsgblastAgentTyping(compact: true)
                    Text(MsgblastAgentThread.status(agent: agent, activity: activity)).foregroundStyle(.secondary).lineLimit(1)
                } else if let preview {
                    if unread { Circle().fill(Color.accentColor).frame(width: 7, height: 7).accessibilityLabel("Unread") }
                    Text(preview).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.down").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .help("Open the msgblast agent (⌘4)")
        .accessibilityLabel("Open msgblast agent")
        .task { await accounts.discover(); await accounts.refreshAccounts(); await chatGPT.load() }
    }

    private var latest: MsgblastAgentMessage? { agent.conversation.messages.last { $0.note != true } }
    private var unread: Bool { latest.map { $0.role == .agent && $0.id.uuidString != seenReply } ?? false }

    /// The newest message as one line of plain text.
    private var preview: String? {
        guard let latest else { return nil }
        let text = MsgblastAgentText.render(MsgblastAgentText.comparisonCards(in: latest.text).text).string
            .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        return text.isEmpty ? nil : text
    }
}

/// The msgblast agent filling the agents area, in place of the grid, comparison columns and shared composer.
/// The transcript and composer sit in one centred column, so nothing stretches in a wide window.
struct MsgblastAgentPanel: View {
    @ObservedObject var model: AppModel
    @ObservedObject var agent: MsgblastAgentController
    @ObservedObject var accounts: PersonalAgentController
    @ObservedObject var activity: AgentControlActivity
    @ObservedObject var chatGPT: ChatGPTConnection
    @AppStorage(MsgblastAgentLayout.expandedKey) private var expanded = false
    @AppStorage(MsgblastAgentLayout.seenReplyKey) private var seenReply = ""
    @State private var draft = ""
    @FocusState private var composing: Bool
    static let column: CGFloat = 680

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                Text("msgblast agent").fontWeight(.semibold)
                Spacer()
                MsgblastAgentAccountMenu(model: model, agent: agent, accounts: accounts, chatGPT: chatGPT)
                Button { withAnimation(.snappy) { expanded = false } } label: {
                    Image(systemName: "chevron.up").font(.callout.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help("Back to the agents (⌘4)")
                .accessibilityLabel("Collapse msgblast agent")
            }
            .padding(.horizontal, 18)
            .frame(height: 44)
            .background(.bar)
            Divider()
            Group {
                if agent.conversation.messages.isEmpty && !agent.isWorking {
                    VStack(spacing: 6) {
                        Image(systemName: "sparkles").font(.system(size: 28)).foregroundStyle(Color.accentColor)
                        Text("Ask your agents anything").font(.headline)
                        Text("msgblast agent sends it to your agents and sums up their replies.")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    MsgblastAgentThread(model: model, agent: agent, activity: activity) { model.openAgentLink($0) }
                }
            }
            .frame(maxWidth: Self.column).frame(maxWidth: .infinity, maxHeight: .infinity)
            MsgblastAgentComposer(agent: agent, draft: $draft, focus: $composing, send: send)
                .frame(maxWidth: Self.column).frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onChange(of: expanded, initial: true) { _, open in
            markSeen()
            if open { composing = true }
        }
        .onChange(of: agent.conversation.messages) { _, _ in markSeen() }
        .task { await accounts.discover(); await accounts.refreshAccounts(); await chatGPT.load() }
    }

    /// Only while open: the panel stays loaded under the agents when collapsed.
    private func markSeen() {
        guard expanded else { return }
        if let last = agent.conversation.messages.last(where: { $0.role == .agent && $0.note != true }) { seenReply = last.id.uuidString }
    }

    private func send() {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let sent = agent.conversation.messages.count
        agent.send(draft)
        // Keep the draft when the message could not be saved.
        if agent.conversation.messages.count > sent { draft = "" }
    }
}

/// The comparison the person opened from the msgblast agent, and the question that led to it.
struct MsgblastAgentOrigin: Equatable {
    let comparisonID: UUID
    let question: String?
}

extension MsgblastAgentController {
    /// The person's question before the newest reply that links `comparison`.
    func question(linking comparison: UUID) -> String? {
        let messages = conversation.messages
        guard let reply = messages.lastIndex(where: { $0.role == .agent && $0.text.contains(comparison.uuidString) }) else { return nil }
        return messages[..<reply].last { $0.role == .person }?.text
    }
}

extension AppModel {
    /// Opens a comparison link in the grid and scrolls to its `agent`, collapsing the msgblast agent so the
    /// comparison shows. https opens in the browser; anything else is ignored.
    func openAgentLink(_ url: URL) {
        guard url.scheme == "msgblast" else { if url.scheme == "https" { NSWorkspace.shared.open(url) }; return }
        guard url.host == "comparison", let id = UUID(uuidString: url.lastPathComponent), comparison(id) != nil else { return }
        agentOrigin = MsgblastAgentOrigin(comparisonID: id, question: msgblastAgent.question(linking: id))
        UserDefaults.standard.set(false, forKey: MsgblastAgentLayout.expandedKey)
        keepsWindowFrame = id
        coordinator?.open(id)
        let agentID = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "agent" }?.value
        if let pane = webAgents.sessions.first(where: { $0.id.gridID.id == agentID }) {
            paneFocus = PaneFocus(comparisonID: id, paneID: pane.id.id)
        }
    }
}

/// The conversation as Messages shows it. The person's bubbles are blue on the right, the agent's grey on the
/// left; a comparison the agent links is its own link-preview bubble. Bubbles from one side sit 2 points apart
/// and only the last of a group has a tail. Times, receipts and notes are small secondary text.
struct MsgblastAgentThread: View {
    @ObservedObject var model: AppModel
    @ObservedObject var agent: MsgblastAgentController
    @ObservedObject var activity: AgentControlActivity
    let open: (URL) -> Void
    private static let bottom = "msgblast-agent-bottom"
    @State private var width: CGFloat = 600
    /// Messages keeps bubbles to about 60% of the transcript, and never wider than 380 points.
    private var bubbleWidth: CGFloat { min(380, max(200, width * 0.6)) }

    var body: some View {
        let items = Self.items(Array(agent.conversation.messages.suffix(60)))
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        let previous = index > 0 ? items[index - 1] : nil, next = index + 1 < items.count ? items[index + 1] : nil
                        view(for: item, tail: next?.side != item.side || next?.side == nil)
                            .padding(.top, previous == nil ? 4 : previous?.side != nil && previous?.side == item.side ? 2 : 12)
                    }
                    if agent.isWorking {
                        HStack(spacing: 8) {
                            MsgblastAgentTyping(compact: false)
                            Text(Self.status(agent: agent, activity: activity)).font(.system(size: 11)).foregroundStyle(.secondary)
                            Spacer()
                        }.padding(.top, 12)
                    }
                    if case .failed(let message) = agent.status {
                        Text(message).font(.system(size: 11)).foregroundStyle(.red).multilineTextAlignment(.center).padding(.top, 12)
                    }
                    Color.clear.frame(height: 1).id(Self.bottom)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .onGeometryChange(for: CGFloat.self) { $0.size.width - 32 } action: { width = $0 }
            }
            .onAppear { proxy.scrollTo(Self.bottom, anchor: .bottom) }
            .onChange(of: agent.conversation.messages) { _, _ in withAnimation { proxy.scrollTo(Self.bottom, anchor: .bottom) } }
            .onChange(of: agent.isWorking) { _, _ in withAnimation { proxy.scrollTo(Self.bottom, anchor: .bottom) } }
        }
    }

    /// One thing drawn in the transcript. Bubbles have a side; times and notes do not.
    struct Item: Identifiable {
        enum Kind { case time(Date), person(String, receipt: MsgblastAgentMessage?), agent(String), comparison(UUID), note(String, detail: String?) }
        let id: String
        let kind: Kind
        var side: Bool? {
            switch kind {
            case .person: true
            case .agent, .comparison: false
            case .time, .note: nil
            }
        }
    }

    /// Splits each reply into a short text bubble and a preview bubble per comparison, and attaches each
    /// receipt to the person's message before it.
    static func items(_ messages: [MsgblastAgentMessage]) -> [Item] {
        var items: [Item] = []
        for (index, message) in messages.enumerated() {
            if let date = message.created, index == 0 || messages[index - 1].created.map({ date.timeIntervalSince($0) >= 15 * 60 }) ?? true {
                items.append(Item(id: "time-\(message.id)", kind: .time(date)))
            }
            if message.receipt == true, index > 0, messages[index - 1].role == .person { continue }
            if message.note == true {
                items.append(Item(id: message.id.uuidString, kind: .note(message.text, detail: message.detail)))
            } else if message.role == .person {
                let receipt = index + 1 < messages.count && messages[index + 1].receipt == true ? messages[index + 1] : nil
                items.append(Item(id: message.id.uuidString, kind: .person(message.text, receipt: receipt)))
            } else {
                let parts = MsgblastAgentText.comparisonCards(in: message.text)
                if !parts.text.isEmpty { items.append(Item(id: message.id.uuidString, kind: .agent(parts.text))) }
                for comparison in parts.comparisons {
                    items.append(Item(id: "\(message.id)-\(comparison)", kind: .comparison(comparison)))
                }
            }
        }
        return items
    }

    @ViewBuilder
    private func view(for item: Item, tail: Bool) -> some View {
        switch item.kind {
        case .time(let date):
            Self.timeText(date).font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        case .note(let text, let detail):
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity).help(detail ?? "")
        case .person(let text, let receipt):
            VStack(alignment: .trailing, spacing: 3) {
                AgentMessageText(text: text, person: true, open: open)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(AgentBubble(trailing: true, tail: tail, color: .accentColor))
                    .frame(maxWidth: bubbleWidth, alignment: .trailing)
                if let receipt {
                    Text(receipt.text).font(.system(size: 11)).foregroundStyle(.secondary).help(receipt.detail ?? receipt.text)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .agent(let text):
            AgentMessageText(text: text, person: false, open: open)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(AgentBubble(trailing: false, tail: tail, color: Self.agentBubble))
                .frame(maxWidth: bubbleWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .comparison(let id):
            if let comparison = model.comparison(id) {
                ComparisonPreview(model: model, comparison: comparison) { open(URL(string: "msgblast://comparison/\(id.uuidString)")!) }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Messages' grey: #E9E9EB in light mode, #3A3A3C in dark mode.
    static let agentBubble = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0x3A / 255, green: 0x3A / 255, blue: 0x3C / 255, alpha: 1)
            : NSColor(srgbRed: 0xE9 / 255, green: 0xE9 / 255, blue: 0xEB / 255, alpha: 1)
    })

    /// "Today 7:08 AM", with the day in semibold as Messages shows it.
    static func timeText(_ date: Date) -> Text {
        let time = date.formatted(date: .omitted, time: .shortened)
        let day = Calendar.current.isDateInToday(date) ? "Today" : Calendar.current.isDateInYesterday(date) ? "Yesterday"
            : date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        return Text(day).fontWeight(.semibold) + Text(" \(time)")
    }

    /// What the agent is doing, for the typing line.
    static func status(agent: MsgblastAgentController, activity: AgentControlActivity) -> String {
        guard case .working(let tool) = agent.status else { return "" }
        let own = activity.log.entries.first { $0.client == MsgblastAgent.clientName }
        switch tool {
        case "msgblast_agents_list": return "Looking at your agents…"
        case "msgblast_blast_start", "msgblast_blast_follow_up", "msgblast_agent_message": return "Sending…"
        case "msgblast_blast_wait":
            guard let count = own?.agentCount else { return "Waiting for replies…" }
            return "Waiting for \(count == 1 ? "1 reply" : "\(count) replies")…"
        case "msgblast_comparison_read": return "Reading replies…"
        default: return "Thinking…"
        }
    }
}

/// A Messages bubble: a 17-point rounded rectangle, with a tail at the bottom corner on the last of a group.
struct AgentBubble: View {
    let trailing: Bool
    let tail: Bool
    let color: Color

    var body: some View {
        ZStack(alignment: trailing ? .bottomTrailing : .bottomLeading) {
            RoundedRectangle(cornerRadius: 17, style: .continuous).fill(color)
            if tail { BubbleTail(trailing: trailing).fill(color).frame(width: 18, height: 16).offset(x: trailing ? 5 : -5) }
        }
    }
}

/// The curl at the bottom corner of the last bubble in a group.
private struct BubbleTail: Shape {
    let trailing: Bool
    func path(in rect: CGRect) -> Path {
        var path = Path()
        // Drawn for the trailing side, then mirrored for the leading side.
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 0, y: rect.height))
        path.addQuadCurve(to: CGPoint(x: rect.width, y: rect.height), control: CGPoint(x: rect.width * 0.55, y: rect.height))
        path.addQuadCurve(to: CGPoint(x: rect.width * 0.55, y: 0), control: CGPoint(x: rect.width * 0.6, y: rect.height * 0.75))
        path.closeSubpath()
        return trailing ? path : path.applying(CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -rect.width, y: 0))
    }
}

/// A comparison as Messages shows a link: the agents' icons on a tinted area, then its title and replies.
/// Clicking it opens the comparison.
private struct ComparisonPreview: View {
    @ObservedObject var model: AppModel
    let comparison: Comparison
    let open: () -> Void
    @State private var center = CGPoint.zero

    var body: some View {
        let sessions = comparison.resolvedWebAgentIDs.compactMap { id in model.webAgents.sessions.first { $0.id == id } }
        let replies = model.controlTranscript(comparison).filter { !$0.outgoing }.count
        let names = sessions.map(\.name).formatted(.list(type: .and))
        let summary = (replies == 1 ? "1 reply" : "\(replies) replies") + (names.isEmpty ? "" : " · \(names)")
        Button {
            model.agentZoomPoint = center
            open()
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: -8) {
                    ForEach(sessions.prefix(5), id: \.id) { session in
                        AgentAvatar(agent: AgentArtwork.agent(for: session), name: session.name, size: 34)
                            .overlay(Circle().stroke(Color(nsColor: .textBackgroundColor), lineWidth: 2))
                    }
                }
                .frame(maxWidth: .infinity).frame(height: 72)
                .background(Color.accentColor.opacity(0.12))
                VStack(alignment: .leading, spacing: 2) {
                    // The full prompt, not the 65-character title, so two lines end in an ellipsis rather than mid-word.
                    Text(comparison.customTitle ?? (comparison.prompt.isEmpty ? comparison.title : comparison.prompt))
                        .font(.system(size: 13, weight: .semibold)).lineLimit(2).truncationMode(.tail).multilineTextAlignment(.leading)
                        .foregroundStyle(.primary)
                    Text(summary).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MsgblastAgentThread.agentBubble)
            }
            .frame(width: 280)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGPoint.self) { let frame = $0.frame(in: .global); return CGPoint(x: frame.midX, y: frame.midY) } action: { center = $0 }
        .accessibilityLabel("Open comparison \(comparison.title), \(summary)")
    }
}

/// Messages' typing bubble: three dots that pulse in turn.
struct MsgblastAgentTyping: View {
    let compact: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.2)) { context in
            let step = Int(context.date.timeIntervalSinceReferenceDate / 0.3) % 3
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { index in
                    Circle().fill(Color.secondary).frame(width: 7, height: 7).opacity(index == step ? 0.9 : 0.35)
                }
            }
            .padding(.horizontal, compact ? 0 : 12).padding(.vertical, compact ? 0 : 10)
            .background(compact ? Color.clear : MsgblastAgentThread.agentBubble, in: Capsule())
        }
        .accessibilityLabel("msgblast agent is typing")
    }
}

/// Messages' composer: one capsule with the send arrow inside its trailing edge, which becomes Stop while the
/// agent works.
struct MsgblastAgentComposer: View {
    @ObservedObject var agent: MsgblastAgentController
    @Binding var draft: String
    var focus: FocusState<Bool>.Binding
    let send: () -> Void

    var body: some View {
        let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        HStack(spacing: 6) {
            TextField("msgblast agent", text: $draft)
                .textFieldStyle(.plain)
                .focused(focus)
                .onSubmit { if !agent.isWorking { send() } }
                .disabled(agent.loadError != nil || agent.conversation.account == nil)
                .accessibilityLabel("Message msgblast agent")
            Button {
                if agent.isWorking { Task { await agent.stop() } } else { send() }
            } label: {
                Image(systemName: agent.isWorking ? "stop.circle.fill" : "arrow.up.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(agent.isWorking || !empty ? Color.accentColor : Color.secondary.opacity(0.35))
            }
            .buttonStyle(.plain)
            .disabled(!agent.isWorking && (empty || agent.conversation.account == nil))
            .accessibilityLabel(agent.isWorking ? "Stop" : "Send")
        }
        .padding(.leading, 12).padding(.trailing, 5)
        .frame(height: 30)
        .overlay(Capsule().stroke(Color.secondary.opacity(0.35)))
        .padding(.horizontal, 16).padding(.vertical, 12)
        .help(agent.loadError ?? "")
    }
}

/// The account the agent thinks with: Claude Code, ChatGPT through `codex login`, or the ChatGPT plan.
struct MsgblastAgentAccountMenu: View {
    @ObservedObject var model: AppModel
    @ObservedObject var agent: MsgblastAgentController
    @ObservedObject var accounts: PersonalAgentController
    @ObservedObject var chatGPT: ChatGPTConnection
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Menu {
            accountSection(.claude, provider: .claude, name: "Claude Code")
            accountSection(.codexLogin, provider: .codex, name: "ChatGPT · Codex")
            chatGPTSection
        } label: {
            Text(accountName(agent.conversation.account) ?? "Choose account")
        }
        .menuStyle(.button).buttonStyle(.bordered).controlSize(.small).fixedSize()
        .tint(agent.conversation.account == nil ? Color.accentColor : nil)
        .accessibilityLabel("msgblast agent account")
    }

    @ViewBuilder
    private func accountSection(_ account: MsgblastAgentAccount, provider: PersonalAgentProvider, name: String) -> some View {
        let installed = accounts.installed.contains { $0.provider == provider }
        let status = accounts.accounts[provider]
        let connected = [.subscription, .apiKey, .other].contains(status ?? .unknown)
        Section(name) {
            if !installed {
                Link("Install \(provider.name)…", destination: URL(string: provider == .codex
                     ? "https://developers.openai.com/codex/cli" : "https://code.claude.com/docs/en/setup")!)
            } else if connected {
                Toggle("Use \(name)", isOn: Binding(get: { agent.conversation.account == account }, set: { if $0 { Task { await agent.choose(account) } } }))
                Text(status?.label ?? "")
            } else {
                Button("Sign in to \(provider.name)…") { accounts.signIn(provider) }.disabled(accounts.demo)
                Text(status?.label ?? "Checking sign-in…")
            }
        }
    }

    /// Connect with ChatGPT: the plan connected in Settings, run through Codex without `codex login`.
    @ViewBuilder
    private var chatGPTSection: some View {
        Section("ChatGPT plan") {
            if let status = chatGPT.status, status.sharesPlan {
                Toggle("Use ChatGPT plan", isOn: Binding(get: { agent.conversation.account == .chatGPT }, set: { if $0 { Task { await agent.choose(.chatGPT) } } }))
                Text(status.email.map { "Connected as \($0)" } ?? "Connected")
            } else {
                Button("Connect with ChatGPT…") {
                    model.settingsPageRequest = "CLI tools"
                    NSApp.activate()
                    openSettings()
                }
            }
        }
    }

    private func accountName(_ account: MsgblastAgentAccount?) -> String? {
        switch account {
        case .claude: "Claude Code"
        case .codexLogin: "ChatGPT · Codex"
        case .chatGPT: "ChatGPT plan"
        case nil: nil
        }
    }
}

/// Message text whose links come to `open` instead of the system, so msgblast links never leave the app.
/// It is as wide as its text, up to the width it is offered.
private struct AgentMessageText: NSViewRepresentable {
    let text: String
    let person: Bool
    let open: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView()
        view.isEditable = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.delegate = context.coordinator
        return view
    }
    func updateNSView(_ view: NSTextView, context: Context) {
        context.coordinator.open = open
        view.linkTextAttributes = person ? [.foregroundColor: NSColor.white, .underlineStyle: NSUnderlineStyle.single.rawValue,
                                            .cursor: NSCursor.pointingHand]
                                         : [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
        // The system body size, so the text follows the person's text size.
        let styled = MsgblastAgentText.render(text, size: NSFont.preferredFont(forTextStyle: .body).pointSize, color: person ? .white : .labelColor)
        guard view.textStorage?.isEqual(to: styled) != true else { return }
        view.textStorage?.setAttributedString(styled)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
        let width = proposal.width ?? 400
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        return CGSize(width: min(width, ceil(used.width)), height: ceil(used.height))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var open: (URL) -> Void = { _ in }
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = link as? URL { open(url) }
            return true
        }
    }
}

/// A request to scroll the grid to one agent's pane in a comparison.
struct PaneFocus: Equatable {
    let comparisonID: UUID
    let paneID: String
    let request = UUID()
}
