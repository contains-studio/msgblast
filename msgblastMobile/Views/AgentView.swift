import SwiftUI
import msgblastMobileKit
import msgblastRemoteProtocol

/// The Mac's msgblast agent as a Messages conversation: your messages in blue on the right with
/// their "Sent to" receipt, its short answers in grey on the left, each comparison as its own
/// link-preview bubble, and steps as small centred lines. It runs on the Mac with the account
/// chosen there; this screen only asks and shows.
struct AgentView: View {
    @ObservedObject var app: MobileApp
    @State private var text = ""
    @State private var focused = false
    @State private var asking = false
    /// The Mac's answer to the last ask or Stop, when it refused or never answered.
    @State private var notice: String?
    @State private var opened: AgentLinkTarget?
    @State private var width: CGFloat = 390
    private static let bottomID = "agent-bottom"
    static let setUpText = "Open msgblast on your Mac and choose Claude Code or ChatGPT for the msgblast agent"
    /// Messages' incoming grey, in light and dark.
    static let agentGrey = Color(.systemGray5)

    private var chat: RemoteAgentChat? { app.store.agentChat }
    private var messages: [RemoteAgentMessage] { chat?.messages ?? [] }
    private var working: Bool { chat?.state == .working }
    private var setUp: Bool { chat?.account != nil }
    private var connected: Bool { app.connection.state.canSend && !app.store.projection.macLocked }
    /// What went wrong with the last turn: its short line and the Mac's full text.
    private var failure: (line: String, detail: String?)? {
        if let notice { return (notice, nil) }
        guard chat?.state == .failed, let line = chat?.line else { return nil }
        return (line, chat?.detail)
    }
    /// The question a failure belongs to: your last one, as Messages marks the message that wasn't delivered.
    private var failedQuestionID: String? { failure == nil ? nil : messages.last(where: { $0.fromPerson })?.id.uuidString }
    private var canAsk: Bool { setUp && !working && !asking && connected && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let rows = AgentRow.rows(messages) { app.store.projection.agents[$0]?.displayName }
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in self.row(row).padding(.top, row.gapAbove) }
                    statusRows
                    Color.clear.frame(height: 1).id(Self.bottomID)
                }
                .padding(.horizontal, Space.screen).padding(.vertical, Space.inset)
            }
            .defaultScrollAnchor(.bottom)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .onChange(of: messages.last) { _, _ in withAnimation(.snappy) { proxy.scrollTo(Self.bottomID, anchor: .bottom) } }
            .onChange(of: working) { _, _ in withAnimation(.snappy) { proxy.scrollTo(Self.bottomID, anchor: .bottom) } }
        }
        .overlay {
            if messages.isEmpty && !working {
                ContentUnavailableView {
                    Label("msgblast agent", systemImage: "sparkles")
                } description: {
                    Text(setUp ? "Asks your agents and sums up their replies" : Self.setUpText)
                }
                // Up from the composer, so it sits in the middle of the empty transcript.
                .padding(.bottom, Space.section * 2)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .navigationTitle("msgblast agent")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(AgentSubtitle(app: app, account: chat?.account))
        .navigationDestination(item: $opened) { ConversationView(app: app, conversationID: $0.id, focusAgent: $0.agentID) }
        .environment(\.openURL, OpenURLAction { url in
            if let link = AgentChat.comparison(url) {
                if app.store.projection.conversations[link.id] != nil { opened = AgentLinkTarget(id: link.id, agentID: link.agentID) }
                return .handled
            }
            return url.scheme == "https" ? .systemAction : .discarded
        })
        .onAppear { text = app.store.draft(MobileStore.agentDraftKey) }
        .onChange(of: text) { _, value in app.store.setDraft(value, for: MobileStore.agentDraftKey) }
    }

    // MARK: Rows

    @ViewBuilder private func row(_ row: AgentRow) -> some View {
        switch row.kind {
        case .time(let day, let time):
            (Text(day).fontWeight(.semibold) + Text(" \(time)"))
                .font(.scaled(Space.threadCaption, relativeTo: .caption2)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(.bottom, Space.separator)
        case .note(let text, let detail):
            CentredLine(text: text, detail: detail)
        case .receipt(let text, let detail):
            ReceiptLine(text: text, detail: detail)
        case .question(let text):
            HStack(alignment: .center, spacing: Space.beside) {
                bubble(mine: true, tail: row.tail) { Text(Self.inline(text)).tint(.white) }
                if row.id == failedQuestionID, let failure { NotDeliveredMark(reason: failure) }
            }
        case .answer(let blocks):
            bubble(mine: false, tail: row.tail) { answer(blocks) }
        case .comparison(let id):
            ComparisonPreview(app: app, id: id, tail: row.tail) { opened = AgentLinkTarget(id: id, agentID: nil) }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func bubble<Content: View>(mine: Bool, tail: Bool, @ViewBuilder content: () -> Content) -> some View {
        MaxWidth(width: width * Space.bubbleMax) {
            content()
                .font(.body)
                .textSelection(.enabled)
                .padding(.horizontal, Space.bubbleH).padding(.vertical, Space.bubbleV)
                .background(BubbleShape(mine: mine, tail: tail).fill(mine ? Color("Bubble") : Self.agentGrey))
                .foregroundStyle(mine ? .white : .primary)
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }

    /// Paragraphs, headings and lists, tightly spaced as a text message.
    private func answer(_ blocks: [AgentBlock]) -> some View {
        VStack(alignment: .leading, spacing: Space.tight) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case .paragraph(let text): Text(Self.inline(text))
                case .heading(let text): Text(Self.inline(text)).fontWeight(.semibold)
                case .item(let text, let marker, let level):
                    HStack(alignment: .firstTextBaseline, spacing: Space.tight + Space.hairline) {
                        Text(marker).foregroundStyle(.secondary)
                        Text(Self.inline(text))
                    }
                    .padding(.leading, CGFloat(level) * Space.screen)
                }
            }
        }
    }

    private static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    /// While working, the typing bubble: the steps are the receipts and notes above it. Otherwise
    /// what went wrong, if anything.
    @ViewBuilder private var statusRows: some View {
        if working {
            TypingBubble(app: app, agentID: "", name: "msgblast agent", showsAvatar: false).padding(.top, Space.groupGap)
        } else if let failure {
            CentredLine(text: failure.line, detail: failure.detail, failed: true).padding(.top, Space.groupGap)
        } else if !setUp && !messages.isEmpty {
            CentredLine(text: Self.setUpText).padding(.top, Space.groupGap)
        }
    }

    // MARK: Composer

    /// Messages' capsule with Send inside its trailing edge; while the agent works it is Stop.
    /// No band behind it: the transcript scrolls softly under the capsule's own material.
    /// Without an account it is dimmed and disabled.
    private var composer: some View {
        HStack(alignment: .bottom, spacing: 0) {
            MessageField(text: $text, placeholder: "msgblast agent", focused: $focused)
            Button { if working { stop() } else { ask() } } label: { sendLabel }
                .buttonStyle(.plain)
                .disabled(!sendEnabled)
                .accessibilityLabel(working ? "Stop" : "Send")
        }
        .frame(minHeight: Space.fieldHeight)
        .background(.bar, in: Capsule())
        .overlay(Capsule().strokeBorder(Color(.separator)))
        .disabled(!setUp)
        .opacity(setUp ? 1 : 0.5)
        .padding(.horizontal, Space.barEdge).padding(.vertical, Space.barV)
    }

    /// Send asks; while the agent works the same button stops it.
    private var sendEnabled: Bool { working ? connected : canAsk }
    private var sendLabel: some View {
        Image(systemName: working ? "stop.fill" : "arrow.up")
            .font(.system(size: Space.glyph * (working ? 0.6 : 0.75), weight: .bold))
            .foregroundStyle(.white)
            .frame(width: Space.sendInField, height: Space.sendInField)
            .background(Circle().fill(sendEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(Color(.systemGray4))))
            // A 44 pt wide target as tall as one line of the field, so Send centres on its last line at every text size.
            .frame(width: Space.control, height: UIFont.preferredFont(forTextStyle: .body).lineHeight + 2 * Space.gap)
            .contentShape(Rectangle())
    }

    private func ask() {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAsk else { return }
        asking = true
        notice = nil
        Task {
            notice = await app.askAgent(question)
            if notice == nil { text = "" }
            asking = false
        }
    }

    private func stop() {
        Task { notice = await app.stopAgent() }
    }
}

/// One drawn row: a time header, a bubble, a comparison preview, a receipt or a centred note.
/// Bubbles of one side form a group: 2 pt apart, 12 pt from the next group, the tail on the last.
struct AgentRow: Identifiable {
    enum Kind {
        case time(day: String, time: String)
        case question(String)
        case answer([AgentBlock])
        case comparison(UUID)
        case receipt(String, detail: String?)
        case note(String, detail: String?)
    }
    let id: String
    let kind: Kind
    var gapAbove: CGFloat = 0
    var tail = false

    /// The side a bubble sits on, or nil for rows between bubbles.
    var mine: Bool? {
        switch kind {
        case .question: true
        case .answer, .comparison: false
        case .time, .receipt, .note: nil
        }
    }

    static func rows(_ messages: [RemoteAgentMessage], agentName: (String) -> String?) -> [AgentRow] {
        var rows: [AgentRow] = []
        var previous: Date?
        for message in messages {
            let key = message.id.uuidString
            if let created = message.created {
                if let header = ProjectionPresenter.timeHeaderParts(created, previous: previous) { rows.append(AgentRow(id: "t:" + key, kind: .time(day: header.day, time: header.time))) }
                previous = created
            }
            if message.note == true {
                rows.append(AgentRow(id: key, kind: message.receipt == true ? .receipt(message.text, detail: message.detail) : .note(message.text, detail: message.detail)))
            } else if message.fromPerson {
                rows.append(AgentRow(id: key, kind: .question(message.text)))
            } else {
                let reply = AgentChat.reply(message.text, agentName: agentName)
                if !reply.blocks.isEmpty { rows.append(AgentRow(id: key, kind: .answer(reply.blocks))) }
                rows += reply.comparisons.map { AgentRow(id: "c:\(key):\($0)", kind: .comparison($0)) }
            }
        }
        return spaced(rows)
    }

    private static func spaced(_ rows: [AgentRow]) -> [AgentRow] {
        var rows = rows
        for index in rows.indices {
            let side = rows[index].mine
            let before = index > 0 ? rows[index - 1] : nil
            let after = index + 1 < rows.count ? rows[index + 1] : nil
            if let side { rows[index].tail = after?.mine != side }
            switch (before, side) {
            case (nil, _): rows[index].gapAbove = 0
            case (let before?, _) where before.kind.isTime: rows[index].gapAbove = 0
            case (let before?, let side?) where before.mine == side: rows[index].gapAbove = Space.run
            case (_, _) where rows[index].kind.isReceipt: rows[index].gapAbove = Space.run
            default: rows[index].gapAbove = Space.groupGap
            }
        }
        return rows
    }
}

private extension AgentRow.Kind {
    var isTime: Bool { if case .time = self { true } else { false } }
    var isReceipt: Bool { if case .receipt = self { true } else { false } }
}

/// Messages' red Not Delivered mark beside your last message when the turn failed; tap for the reason.
private struct NotDeliveredMark: View {
    var reason: (line: String, detail: String?)
    @State private var showing = false
    var body: some View {
        Button { showing = true } label: {
            Image(systemName: "exclamationmark.circle.fill").font(.title3).foregroundStyle(.red)
                .frame(width: Space.control, height: Space.control)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Not done: \(reason.line)")
        .popover(isPresented: $showing) { DetailPopover(text: [reason.line, reason.detail].compactMap { $0 }.joined(separator: "\n\n")) }
    }
}

/// A small centred line between messages, as Messages shows events.
private struct CentredLine: View {
    var text: String
    var detail: String? = nil
    var failed = false
    @State private var showing = false
    var body: some View {
        HStack(spacing: Space.tight) {
            Text(text).font(.scaled(Space.threadCaption, relativeTo: .caption2))
                .foregroundStyle(failed ? Color.red : Color.secondary)
                .multilineTextAlignment(.center)
                // A failure's line shows its reason too, like the mark beside the message.
                .onTapGesture { if failed { showing = true } }
                .popover(isPresented: $showing) { DetailPopover(text: [text, detail].compactMap { $0 }.joined(separator: "\n\n")) }
            if let detail { DetailButton(detail: detail).font(.caption) }
        }
        .frame(maxWidth: .infinity)
    }
}

/// "Sent to 3 agents" under your message, right-aligned like Delivered; tap for every name.
private struct ReceiptLine: View {
    var text: String
    var detail: String?
    @State private var showing = false
    var body: some View {
        Text(text).font(.scaled(Space.threadCaption, weight: .medium, relativeTo: .caption2)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .contentShape(Rectangle())
            .onTapGesture { if detail != nil { showing = true } }
            .popover(isPresented: $showing) { DetailPopover(text: detail ?? text) }
            .accessibilityLabel(detail ?? text)
    }
}

/// A comparison as Messages draws a link preview: its own bubble with the agents' icons on a
/// tinted strip, then the title and "3 replies · names". Opens its thread.
private struct ComparisonPreview: View {
    @ObservedObject var app: MobileApp
    let id: UUID
    let tail: Bool
    let open: () -> Void
    var body: some View {
        let conversation = app.store.projection.conversations[id]
        let agents = conversation?.agentIDs ?? []
        let names = agents.map { app.store.projection.agents[$0]?.displayName ?? $0 }
        let replied = Set(app.store.projection.turns(in: id).filter { $0.role == .assistant }.compactMap(\.agentID)).count
        let count = conversation == nil ? "Open on your Mac" : replied == 1 ? "1 reply" : replied == 0 ? "No replies yet" : "\(replied) replies"
        Button(action: open) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: -Space.hairline) {
                    ForEach(agents.prefix(5), id: \.self) { agent in
                        AgentAvatar(app: app, agentID: agent, name: app.store.projection.agents[agent]?.displayName ?? agent, size: Space.previewIcon)
                            .background(Circle().fill(Color(.systemBackground)).padding(-Space.hairline))
                    }
                }
                .frame(maxWidth: .infinity, minHeight: Space.previewStrip)
                .background(Color.accentColor.opacity(0.12))
                VStack(alignment: .leading, spacing: Space.hairline) {
                    Text(conversation?.title ?? "Comparison").font(.subheadline.weight(.semibold)).lineLimit(2).multilineTextAlignment(.leading)
                    Text(([count] + (names.isEmpty ? [] : [names.formatted(.list(type: .and))])).joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                }
                .padding(.horizontal, Space.bubbleH).padding(.vertical, Space.gap)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: Space.previewWidth)
            .background(AgentView.agentGrey)
            .clipShape(BubbleShape(mine: false, tail: false))
            .background(BubbleShape(mine: false, tail: tail).fill(AgentView.agentGrey))
            .foregroundStyle(.primary)
            .contentShape(BubbleShape(mine: false, tail: false))
        }
        .buttonStyle(.plain)
        .disabled(conversation == nil)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the comparison")
    }
}

/// A comparison a summary link names, and the agent to show in it.
struct AgentLinkTarget: Hashable {
    let id: UUID
    let agentID: String?
}

/// The connection's subtitle while there is one to show, else the account the Mac thinks with.
private struct AgentSubtitle: ViewModifier {
    @ObservedObject var app: MobileApp
    var account: String?
    func body(content: Content) -> some View {
        let state = app.store.projection.macLocked && app.connection.state.canSend ? MacConnectionState.macLocked : app.connection.state
        let connection = state.navigationSubtitle(lastHeard: app.connection.lastHeard, reconnectingSince: app.connection.reconnectingSince, now: Date())
        content.navigationSubtitle(connection ?? account.map { "\($0) on your Mac" } ?? "")
    }
}
