import AppKit
import Foundation
import WebKit

@MainActor
extension WebAgentSession {
    public var webView: WKWebView { currentPage().view }

    func makePage(_ id: UUID?) -> WebConversationPage {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = websiteDataStore
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        if provider == .alexaShopping {
            configuration.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        }
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let view = provider == .sparky ? SparkyWebView(frame: frame, configuration: configuration) : WKWebView(frame: frame, configuration: configuration)
        view.navigationDelegate = self; view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        return WebConversationPage(comparisonID: id, view: view)
    }

    func currentPage() -> WebConversationPage {
        if let activePage { return activePage }
        let page = makePage(state.comparisonID)
        if provider == .dots { page.avatar = state.savedAvatar }
        pages[page.key] = page
        activePage = page
        return page
    }

    public func messagesForComparison(_ id: UUID) -> [WebPageMessage] {
        // One account-wide page holds every comparison's turns; each comparison sees only its own.
        // Desktop apps share a conversation too, but their history is native and kept per comparison.
        if sharesPage {
            // The saved copy already merges everything the page has shown for this comparison.
            return state.sharedTurns[id.uuidString] ?? Self.comparisonTurns(snapshot.messages, attempts: transcriptAttempts, allowTextFallback: provider != .sparky)[id] ?? []
        }
        if state.comparisonID == id { return snapshot.messages }
        return pages[id.uuidString]?.snapshot.messages ?? state.localConversations[id.uuidString] ?? []
    }

    private var transcriptAttempts: [WebSendAttempt] {
        provider == .sparky ? state.attempts.filter { $0.action != true } : state.attempts
    }

    /// Expose only choices that belong to this comparison's latest reply.
    public func actionsForComparison(_ id: UUID) -> WebPageActions? {
        guard provider.isShoppingWebsite, let actions = snapshot.actions, !actions.labels.isEmpty, snapshot.ready, !loading, !isSending,
              !state.attempts.contains(where: { $0.comparisonID == id && [.attempting, .uncertain].contains($0.status) }),
              let latest = messagesForComparison(id).last?.id, latest == snapshot.messages.last?.id,
              messagesForComparison(id).contains(where: { $0.id == actions.messageID }) else { return nil }
        return actions
    }

    public var suggestedPrompts: [String]? {
        guard provider == .sparky, isEnabled, snapshot.ready, !snapshot.hasDraft, !loading, !isSending,
              let prompts = snapshot.suggestedPrompts, !prompts.isEmpty else { return nil }
        return prompts
    }

    var sharesPage: Bool { (provider == .dots || provider.sharesOneConversation) && !provider.usesNativeConversation }

    /// The shared page can reload without earlier comparisons' turns, so keep what it has shown.
    /// Saving waits for the page to settle rather than writing on every streamed update.
    func rememberSharedTurns() {
        guard sharesPage, !shuttingDown else { return }
        let live = Self.comparisonTurns(snapshot.messages, attempts: transcriptAttempts, allowTextFallback: provider != .sparky)
        let kept = Self.keepingSharedTurns(state.sharedTurns, live: live, onPage: Set(snapshot.messages.map(\.id)))
        guard kept != state.sharedTurns else { return }
        state.sharedTurns = kept
        sharedTurnsUnsaved = true
        sharedTurnsSave?.cancel()
        sharedTurnsSave = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.sharedTurnsUnsaved = false
            self.persist()
        }
    }

    /// Ended comparisons keep their turns in their own history; only open ones need a saved copy here.
    public func pruneSharedTurns(keeping open: Set<UUID>) {
        let kept = state.sharedTurns.filter { UUID(uuidString: $0.key).map(open.contains) == true }
        if kept != state.sharedTurns { updateState { $0.sharedTurns = kept } }
    }

    /// Merges by message. Turns the page still shows for the comparison take their page order, with
    /// the page's text unless it shows less of it; a turn the page no longer shows keeps its place;
    /// a turn the page now attributes to another comparison leaves this one. A reload can renumber
    /// a message: the saved turn in the same place with the same role and text is replaced, not repeated.
    static func keepingSharedTurns(_ saved: [String: [WebPageMessage]], live: [UUID: [WebPageMessage]], onPage: Set<String>) -> [String: [WebPageMessage]] {
        var kept = saved
        for key in Set(saved.keys).union(live.keys.map(\.uuidString)) {
            let current = UUID(uuidString: key).flatMap { live[$0] } ?? []
            kept[key] = mergeSharedTurnList(saved: saved[key] ?? [], current: current, onPage: onPage)
        }
        return kept
    }

    private static func mergeSharedTurnList(
        saved: [WebPageMessage],
        current: [WebPageMessage],
        onPage: Set<String>
    ) -> [WebPageMessage] {
        let ownIDs = Set(current.map(\.id))
        var merged = saved.filter { ownIDs.contains($0.id) || !onPage.contains($0.id) }
        // `next` is where the following page turn belongs; until a turn anchors it, new turns are newest.
        var next = 0, anchored = false
        for fresh in current {
            if let at = merged.firstIndex(where: { $0.id == fresh.id }) {
                let turn = preferredSharedTurn(fresh: fresh, prior: merged[at])
                // A turn saved ahead of an earlier page turn moves back into page order.
                if at < next { merged.remove(at: at); merged.insert(turn, at: next - 1) } else { merged[at] = turn; next = at + 1 }
                anchored = true
                continue
            }
            if next < merged.count, !onPage.contains(merged[next].id), fresh.replacesReloaded(merged[next]) {
                merged[next] = fresh
            } else if anchored {
                merged.insert(fresh, at: next)
            } else {
                merged.append(fresh); next = merged.count - 1
            }
            anchored = true
            next += 1
        }
        return merged
    }

    private static func preferredSharedTurn(fresh: WebPageMessage, prior: WebPageMessage) -> WebPageMessage {
        let useFresh = fresh.formattedProducts == prior.formattedProducts
            ? fresh.text.count >= prior.text.count
            : fresh.formattedProducts == true
        return useFresh ? fresh : prior
    }

    /// Splits a shared page by request: each request a comparison sent owns its user message and the
    /// replies up to the next user message. Turns from before any request, or from requests sent
    /// elsewhere, belong to no comparison; a comparison that has sent nothing has no turns.
    static func comparisonTurns(_ messages: [WebPageMessage], attempts: [WebSendAttempt], allowTextFallback: Bool = true) -> [UUID: [WebPageMessage]] {
        let userIndexes = messages.indices.filter { messages[$0].role == "user" }
        let indexByID = Dictionary(userIndexes.map { (messages[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        // Requests that never reached the page cannot own a turn.
        let sent = attempts.filter { $0.comparisonID != nil && ![.preparing, .notSent].contains($0.status) }.sorted { $0.created < $1.created }
        var owner: [Int: UUID] = [:]
        for attempt in sent {
            if let id = attempt.messageID, let index = indexByID[id] { owner[index] = attempt.comparisonID }
        }
        if allowTextFallback {
            assignFallbackComparisonTurnOwners(
                &owner,
                sent: sent,
                userIndexes: userIndexes,
                indexByID: indexByID,
                texts: messages.map { normalized($0.text) }
            )
        }
        var turns: [UUID: [WebPageMessage]] = [:], current: UUID?
        for index in messages.indices {
            if messages[index].role == "user" { current = owner[index] }
            if let current { turns[current, default: []].append(messages[index]) }
        }
        return turns
    }

    private static func assignFallbackComparisonTurnOwners(
        _ owner: inout [Int: UUID],
        sent: [WebSendAttempt],
        userIndexes: [Int],
        indexByID: [String: Int],
        texts: [String]
    ) {
        // An unattributed request takes the nearest unowned matching message after the previous request.
        var previous = -1
        for attempt in sent {
            if let id = attempt.messageID, let index = indexByID[id] { previous = index; continue }
            // Messages already on the page when it was submitted are never its own.
            let text = normalized(attempt.text), earliest = max(previous + 1, attempt.receiptContext?.baseline.count ?? 0)
            guard let index = userIndexes.first(where: { $0 >= earliest && owner[$0] == nil && texts[$0] == text }) else { continue }
            owner[index] = attempt.comparisonID
            previous = index
        }
    }

    public func canArchiveComparison(_ id: UUID) -> Bool {
        let submitted = state.attempts.contains { $0.comparisonID == id && $0.status.confirmsSubmission }
        if provider.usesNativeConversation {
            return !submitted || state.localConversations[id.uuidString] != nil
        }
        let historyExpected = state.conversationURLs[id.uuidString] != nil || submitted
        if !historyExpected { return true }
        guard let page = pages[id.uuidString], !page.loading else { return false }
        return !page.snapshot.messages.isEmpty
    }

    func selectPage(previous: UUID?) {
        guard let old = activePage else { return }
        let key = state.comparisonID?.uuidString ?? "new"
        if old.key == key { return }
        // Account-wide conversations keep their live page across comparisons,
        // including unsent drafts and replies that arrive between polls.
        if provider == .dots || provider.sharesOneConversation {
            rebindActivePage(old, to: state.comparisonID, key: key)
            return
        }
        // The first send adopts the signed-in new-chat pane prepared by the composer.
        if let id = state.comparisonID, canAdoptPreparedNewChatPage(old: old, previous: previous, comparisonID: id, key: key) {
            rebindActivePage(old, to: id, key: key)
            return
        }
        let page = pages[key] ?? makePage(state.comparisonID)
        pages[key] = page
        page.lastUsed = Date()
        activePage = page
        publish(page)
        if connected && page.view.url == nil { loadComparisonChat() }
    }

    private func rebindActivePage(_ page: WebConversationPage, to comparisonID: UUID?, key: String) {
        pages.removeValue(forKey: page.key)
        page.comparisonID = comparisonID
        pages[key] = page
    }

    private func canAdoptPreparedNewChatPage(
        old: WebConversationPage,
        previous: UUID?,
        comparisonID id: UUID,
        key: String
    ) -> Bool {
        guard previous == nil, pages[key] == nil,
              state.attempts.filter({ $0.comparisonID == id }).allSatisfy({ $0.status == .preparing }) else { return false }
        if let savedURL = state.conversationURLs[key] {
            return old.view.url.flatMap(provider.canonicalConversationURL) == savedURL
        }
        return !old.snapshot.messages.contains(where: { $0.role == "user" })
    }

    func publish(_ page: WebConversationPage) {
        guard activePage === page else { return }
        if snapshot != page.snapshot { snapshot = page.snapshot }
        if loading != page.loading { setLoading(page.loading) }
        if !storageFailed && error != page.error { error = page.error }
        if avatar != page.avatar { avatar = page.avatar }
    }

    func page(for view: WKWebView) -> WebConversationPage? {
        pages.values.first { $0.view === view }
    }

    private func failedNavigation(_ view: WKWebView, error: Error) {
        guard let page = page(for: view) else { return }
        page.loading = false
        if (error as NSError).code != NSURLErrorCancelled, !storageFailed {
            page.navigationError = "\(provider.name) could not load: \(error.localizedDescription)"
            page.error = page.navigationError
        }
        publish(page)
    }

    private func isAllowedNavigationURL(_ url: URL, mainFrame: Bool) -> Bool {
        // WebKit and sign-in pages use empty windows and inline child frames.
        // These load inside the browser; they never open another app or read local files.
        if fixture { return url.absoluteString == "about:blank" || provider.isChatURL(url) }
        let blankPage = url.scheme == "about" && ["blank", "srcdoc"].contains(url.path)
        return url.scheme == "https" || blankPage || (!mainFrame && ["blob", "data"].contains(url.scheme ?? ""))
    }
}

@MainActor
extension WebAgentSession: WKNavigationDelegate, WKUIDelegate {
    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard let page = page(for: webView) else { return }
        page.generation += 1; page.loading = true; page.snapshot = WebPageSnapshot()
        if provider != .dots { clearAvatar(in: page) }; page.restoredDraft = false
        publish(page)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let page = page(for: webView) else { popupURL = webView.url?.absoluteString ?? ""; return }
        page.loading = false
        (webView as? SparkyWebView)?.fitViewport()
        if let navigation = page.navigationError, page.error == navigation { page.error = nil }
        page.navigationError = nil
        publish(page)
        Task { await refreshPage(page) }
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failedNavigation(webView, error: error)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failedNavigation(webView, error: error)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let page = page(for: webView) else { return }
        page.generation += 1; page.loading = false; page.snapshot = WebPageSnapshot()
        if provider != .dots { clearAvatar(in: page) }
        page.error = "\(provider.name)’s web process stopped. Reload its page. Pending submissions will not be resent."
        publish(page)
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .cancel }
        let mainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let allowed = isAllowedNavigationURL(url, mainFrame: mainFrame)
        if !allowed, mainFrame, navigationAction.navigationType == .linkActivated, !storageFailed, let page = page(for: webView) {
            page.navigationError = "This link cannot open inside MsgBlast. Stay on \(provider.name)’s website to continue."
            page.error = page.navigationError
            publish(page)
        }
        if webView === popup { popupURL = url.absoluteString }
        return allowed ? .allow : .cancel
    }

    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard !fixture, navigationAction.targetFrame == nil, let url = navigationAction.request.url,
              url.scheme == "https" || url.absoluteString == "about:blank", popup == nil else { return nil }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self; view.uiDelegate = self
        popupURL = navigationAction.request.url?.absoluteString ?? ""
        popup = view
        return view
    }

    public func webViewDidClose(_ webView: WKWebView) {
        if webView === popup { closePopup() }
    }
}

@MainActor
final class SparkyWebView: WKWebView {
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitViewport()
    }

    func fitViewport() {
        guard bounds.width > 0 else { return }
        // Walmart removes the chat launcher below its desktop breakpoint.
        let zoom = url.map(WebProvider.sparky.isChatURL) == true ? min(1, max(320, bounds.width) / 900) : 1
        if abs(pageZoom - zoom) > 0.001 { pageZoom = zoom }
    }
}

@MainActor
final class WebConversationPage {
    let id = UUID()
    var comparisonID: UUID?
    var key: String { comparisonID?.uuidString ?? "new" }
    let view: WKWebView
    var snapshot = WebPageSnapshot()
    var loading = false
    var refreshing = false
    var generation = 0
    var error: String?
    var navigationError: String?
    var readinessError: String?
    var avatarKey: String?
    var avatar: Data?
    var restoredDraft = false
    var lastUsed = Date()
    init(comparisonID: UUID?, view: WKWebView) { self.comparisonID = comparisonID; self.view = view }
}

@MainActor
struct WebReceiptGeneration {
    let pageID: UUID
    let generation: Int
    init(page: WebConversationPage, generation: Int) { pageID = page.id; self.generation = generation }
    func matches(_ page: WebConversationPage) -> Bool { page.id == pageID && page.generation == generation }
}
