import Foundation
import WebKit

@MainActor
extension WebAgentSession {
    public func reload() {
        guard !isSending else { return }
        if provider == .grokbot && grokBotReplyURL == nil { grokBotConnectionReady = nil }
        if provider.usesNativeConversation { connect(); Task { await refresh() }; return }
        if !connected { connect() }
        else if fixture || (provider.isShoppingWebsite && webView.url == nil) { loadComparisonChat() }
        else { webView.reload() }
    }

    public func openComparisonChat() {
        guard !isSending else { return }
        if provider.usesNativeConversation { reload(); return }
        if !connected { connect() }
        else { loadComparisonChat() }
    }

    var comparisonURL: URL { comparisonURL(for: state.comparisonID) }

    func comparisonURL(for id: UUID?) -> URL {
        if let id,
           let url = state.conversationURLs[id.uuidString], provider.isSavedConversation(url) { return url }
        if let url = unresolvedWebAttempt(for: id)?.pinnedConversationURL, provider.isSavedConversation(url) { return url }
        if provider == .dots, let url = state.dotsURL, provider.isSavedConversation(url) { return url }
        return provider.newChatURL
    }

    var unresolvedWebAttempt: WebSendAttempt? {
        unresolvedWebAttempt(for: state.comparisonID)
    }

    func unresolvedWebAttempt(for id: UUID?) -> WebSendAttempt? {
        guard !provider.usesNativeConversation, id != nil else { return nil }
        return state.attempts.first { $0.comparisonID == id && $0.status == .uncertain }
    }

    private var linkableWebAttempt: WebSendAttempt? {
        guard !provider.usesNativeConversation else { return nil }
        if let attempt = unresolvedWebAttempt { return attempt }
        guard let id = state.comparisonID, state.conversationURLs[id.uuidString] == nil else { return nil }
        // Older versions did not retain preparation context for a rejected send.
        // Link only after the user reviews its existing request and reply.
        return state.attempts.first {
            $0.comparisonID == id && $0.status == .notSent &&
            ($0.manualContext == nil || !canAutomaticallyRecoverManual($0, in: activePage))
        }
    }

    private func canAutomaticallyRecoverManual(_ attempt: WebSendAttempt, in page: WebConversationPage?) -> Bool {
        guard provider.sharesOneConversation else { return true }
        guard !hasCompetingUnresolvedAttempt(for: attempt),
              let scope = manualRecoveryScopes[attempt.id], let page else { return false }
        return scope.comparison == comparisonGeneration && scope.page.matches(page)
    }

    private func hasCompetingUnresolvedAttempt(for attempt: WebSendAttempt) -> Bool {
        state.attempts.contains {
            $0.id != attempt.id && $0.status.isUnresolved &&
            Self.normalized($0.text) == Self.normalized(attempt.text)
        }
    }

    public var draftRecoveryText: String? {
        guard !provider.usesNativeConversation, snapshot.ready, !snapshot.hasDraft,
              activePage?.restoredDraft == false,
              let draft = state.webDrafts[draftKey(for: state.comparisonID)] ??
                (provider.sharesOneConversation ? state.webDrafts[state.comparisonID?.uuidString ?? "new"] : nil),
              !draft.isEmpty else { return nil }
        return draft
    }

    func draftKey(for comparison: UUID?) -> String {
        provider.sharesOneConversation ? Self.sharedDraftKey : comparison?.uuidString ?? "new"
    }

    public var needsConversationLink: Bool {
        linkableWebAttempt != nil
    }

    public var canLinkCurrentConversation: Bool {
        guard needsConversationLink, !isSending, !loading, snapshot.ready,
              snapshot.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let attempt = linkableWebAttempt, let comparison = state.comparisonID,
              let current = URL(string: snapshot.url), let url = provider.canonicalConversationURL(current),
              canLinkURL(url, for: attempt, comparison: comparison) else { return false }
        let matches = linkCandidates(for: attempt)
        guard matches.count == 1 else { return false }
        return snapshot.messages.dropFirst(matches[0] + 1).prefix { $0.role != "user" }.contains { $0.role == "assistant" }
    }

    private func canLinkURL(_ url: URL, for attempt: WebSendAttempt, comparison: UUID) -> Bool {
        guard webView.url.flatMap(provider.canonicalConversationURL) == url else { return false }
        let sharedOrUnique = provider == .dots || provider.sharesOneConversation ||
            !state.conversationURLs.contains { $0.key != comparison.uuidString && provider.canonicalConversationURL($0.value) == url }
        guard sharedOrUnique else { return false }
        if provider.isShoppingWebsite,
           receiptGenerations[attempt.id]?.matches(currentPage()) != true,
           manualRecoveryScopes[attempt.id]?.page.matches(currentPage()) != true { return false }
        if let saved = state.conversationURLs[comparison.uuidString], provider.canonicalConversationURL(saved) != url { return false }
        if let candidate = attempt.pinnedConversationURL, candidate != url { return false }
        return !(provider.sharesOneConversation && hasCompetingUnresolvedAttempt(for: attempt))
    }

    // In a shared conversation, a message another attempt already observed belongs to that attempt.
    private func claimedMessageIDs(excluding attempt: WebSendAttempt) -> Set<String> {
        provider.sharesOneConversation ? Set(state.attempts.compactMap { $0.id == attempt.id ? nil : $0.messageID }) : []
    }

    private func linkCandidates(for attempt: WebSendAttempt) -> [Int] {
        let claimed = claimedMessageIDs(excluding: attempt)
        return snapshot.messages.indices.filter {
            snapshot.messages[$0].role == "user" && !claimed.contains(snapshot.messages[$0].id) &&
            Self.normalized(snapshot.messages[$0].text) == Self.normalized(attempt.text)
        }
    }

    // Explicit user linking recovers requests whose automatic attribution could not finish.
    // It observes the existing request; it never clicks Send or repeats that request.
    public func linkCurrentConversation() async {
        guard !provider.usesNativeConversation, !isSending, !loading, !storageFailed else { return }
        let comparison = state.comparisonID
        let generation = comparisonGeneration
        let navigation = navigationGeneration
        do {
            guard let result = try await webView.callAsyncJavaScript(script.inspect, arguments: [:], in: nil, contentWorld: .defaultClient),
                  generation == comparisonGeneration, navigation == navigationGeneration, !loading else { return }
            snapshot = try JSONDecoder().decode(WebPageSnapshot.self, from: JSONSerialization.data(withJSONObject: result))
        } catch { return }
        guard comparisonGeneration == generation, !isSending, canLinkCurrentConversation,
              var attempt = linkableWebAttempt, let comparison, let current = URL(string: snapshot.url),
              let url = provider.canonicalConversationURL(current) else { return }
        attempt.status = .observed
        attempt.messageID = linkCandidates(for: attempt).first.map { snapshot.messages[$0].id }
        attempt.conversationURL = url
        attempt.recoveryConversationURL = nil
        attempt.receiptContext = nil
        attempt.manualContext = nil
        manualRecoveryScopes.removeValue(forKey: attempt.id)
        receiptGenerations.removeValue(forKey: attempt.id)
        attempt.detail = "Conversation linked after the user reviewed its existing request and reply."
        state.conversationURLs[comparison.uuidString] = url
        do { try store(attempt); error = nil }
        catch { self.error = "Could not save the linked conversation. Repair storage before sending." }
    }

    func loadComparisonChat() {
        if fixture {
            var html = script.fixture
            if fixtureBrowserSignInRequired {
                html = html.replacingOccurrences(of: "<div id=\"login\" hidden>", with: "<div id=\"login\">")
                    .replacingOccurrences(of: "<main id=\"chat\">", with: "<main id=\"chat\" hidden>")
                    .replacingOccurrences(of: "<div id=\"chat\">", with: "<div id=\"chat\" hidden>")
            }
            webView.loadHTMLString(html, baseURL: comparisonURL)
        } else {
            webView.load(URLRequest(url: comparisonURL))
        }
    }

    @discardableResult
    func prepareConversation() async throws -> Bool {
        // Readiness must come from this click's inspection, not the polling cache.
        // A page that becomes ready during setup needs another explicit submission.
        if let id = state.comparisonID, let saved = state.conversationURLs[id.uuidString], !provider.isSavedConversation(saved) {
            throw WebSessionFailure.notSent("This comparison’s saved \(provider.name) chat is invalid. Nothing was sent; its saved address has been preserved.")
        }
        let request = comparisonGeneration
        let checkCurrent: () throws -> Void = { [weak self] in
            try Task.checkCancellation()
            guard let self, self.comparisonGeneration == request else { throw CancellationError() }
        }
        let readyBeforeSetup = try await inspectPageBeforeConversationNavigation(checkCurrent: checkCurrent)
        guard snapshot.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WebSessionFailure.notSent("\(provider.name) has a draft. Send or clear it before sending from the shared composer.")
        }
        let target = comparisonURL // Inspection above may have recovered a late receipt.
        if shouldKeepLiveUnlinkedConversation() { return readyBeforeSetup }
        try validateTargetReadinessBeforeNavigation(target: target)
        if isAlreadyAtTargetConversation(target) { return readyBeforeSetup }
        return try await navigateAndAwaitConversation(target: target, checkCurrent: checkCurrent, readyBeforeSetup: readyBeforeSetup)
    }

    private func inspectPageBeforeConversationNavigation(checkCurrent: () throws -> Void) async throws -> Bool {
        // Polling may be awaiting avatar media. Read the page again immediately before
        // navigation, so an in-flight poll cannot hide a draft the user just typed.
        var readyBeforeSetup = false
        if !loading, let url = webView.url, provider.isChatURL(url) {
            let result = try await webView.callAsyncJavaScript(script.inspect, arguments: [:], in: nil, contentWorld: .defaultClient)
            try checkCurrent()
            guard let result else { throw WebSessionFailure.notSent("\(provider.name)’s page could not be checked before switching chats.") }
            snapshot = try JSONDecoder().decode(WebPageSnapshot.self, from: JSONSerialization.data(withJSONObject: result))
            recordCurrentDot(from: snapshot)
            reconcileUnconfirmedReceipt()
            reconcileManualSubmission(in: currentPage())
            readyBeforeSetup = snapshot.ready
        }
        try checkCurrent()
        return readyBeforeSetup
    }

    private func shouldKeepLiveUnlinkedConversation() -> Bool {
        // Viewing an unlinked live page must not navigate it away, including a
        // request sent directly in the website after automatic preparation failed.
        if let id = state.comparisonID, state.conversationURLs[id.uuidString] == nil, !needsConversationLink,
           let current = webView.url, provider.canonicalConversationURL(current) != nil,
           snapshot.messages.contains(where: { $0.role == "user" }) || state.attempts.contains(where: { $0.comparisonID == id && $0.manualContext != nil }) {
            return true
        }
        // A missed first receipt must not erase the live chat before recovery can inspect it.
        let pinned = unresolvedWebAttempt?.pinnedConversationURL
        if needsConversationLink, state.comparisonID.flatMap({ state.conversationURLs[$0.uuidString] }) == nil,
           let current = URL(string: snapshot.url), let currentChat = provider.canonicalConversationURL(current),
           pinned == nil || pinned == currentChat {
            return true
        }
        return false
    }

    private func validateTargetReadinessBeforeNavigation(target: URL) throws {
        if !loading, snapshot.url == target.absoluteString, !snapshot.ready {
            throw WebSessionFailure.notReady(snapshot.reason)
        }
        if !provider.sharesOneConversation, target == provider.newChatURL, snapshot.url == target.absoluteString,
           snapshot.messages.contains(where: { $0.role == "user" }) {
            throw WebSessionFailure.notSent("\(provider.name) has an unfinished conversation submission. Check its page before starting another comparison.")
        }
    }

    private func matchesConversationTarget(_ location: String, target: URL) -> Bool {
        if location == target.absoluteString { return true }
        // /dots resolves to the account's ongoing dot, never a new ChatGPT chat.
        return provider == .dots && target == provider.newChatURL &&
            URL(string: location).flatMap(provider.canonicalConversationURL) != nil
    }

    private func isAlreadyAtTargetConversation(_ target: URL) -> Bool {
        guard !loading, snapshot.ready, matchesConversationTarget(snapshot.url, target: target) else { return false }
        return webView.url == target || webView.url.flatMap(provider.canonicalConversationURL) == target ||
            (provider == .dots && target == provider.newChatURL)
    }

    private func navigateAndAwaitConversation(
        target: URL,
        checkCurrent: () throws -> Void,
        readyBeforeSetup: Bool
    ) async throws -> Bool {
        let resolvingDotLanding = provider == .dots && target == provider.newChatURL &&
            (loading || webView.url == nil || webView.url.flatMap(provider.canonicalConversationURL) != nil)
        if webView.url != target && !resolvingDotLanding {
            if fixture, webView.url != nil {
                _ = try await webView.callAsyncJavaScript("navigateFixtureThread(url)", arguments: ["url": target.absoluteString], in: nil, contentWorld: .page)
            } else {
                webView.load(URLRequest(url: target))
            }
        }
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(250))
            try checkCurrent()
            await refresh()
            try checkCurrent()
            if !loading, snapshot.ready, matchesConversationTarget(snapshot.url, target: target) { return readyBeforeSetup }
        }
        throw WebSessionFailure.notReady("\(provider.name)’s comparison chat could not open. Open it in this pane and sign in if needed. Nothing was sent.")
    }

    func sendWebsite(_ text: String, comparisonID: UUID?, action: String?) async -> WebSendAttempt? {
        guard isEnabled, runState.canBeginSend, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard !storageFailed else { error = "Repair web session storage before sending."; return nil }
        await refresh()
        guard isEnabled else { return nil }
        return await withSendLease { lease in
            await executeWebsiteSend(text, comparisonID: comparisonID, action: action, lease: lease)
        }
    }

    private func executeWebsiteSend(
        _ text: String,
        comparisonID: UUID?,
        action: String?,
        lease: SessionSendLease
    ) async -> WebSendAttempt? {
        _ = lease
        guard !hasUnresolvedSend(text) else {
            error = "An earlier send of this text is unconfirmed. Check \(provider.name); MsgBlast will not resend it automatically."
            return nil
        }
        var attempt = WebSendAttempt(text: text)
        attempt.action = action.map { _ in true }
        let id = comparisonID ?? state.comparisonID ?? UUID()
        attempt.comparisonID = id
        var submissionWasPossible = false
        state.attempts.insert(attempt, at: 0)
        do {
            if try await submitWebsiteAttempt(&attempt, text: text, comparisonID: id, action: action, submissionWasPossible: &submissionWasPossible) {
                return attempt
            }
        } catch {
            recordWebsiteSendFailure(error, attempt: &attempt, submissionWasPossible: submissionWasPossible)
        }
        finalizeUnsentWebsiteAttemptIfNeeded(&attempt)
        do { try store(attempt) } catch { self.error = "Could not save the send result. Check \(provider.name) before retrying." }
        return attempt
    }

    private func submitWebsiteAttempt(
        _ attempt: inout WebSendAttempt,
        text: String,
        comparisonID id: UUID,
        action: String?,
        submissionWasPossible: inout Bool
    ) async throws -> Bool {
        try save()
        guard !state.attempts.contains(where: { $0.comparisonID == id && [.attempting, .uncertain].contains($0.status) }) else {
            throw WebSessionFailure.notSent("Open the original \(provider.name) chat and choose Use this conversation before sending a follow-up.")
        }
        updateState { $0.comparisonID = id }
        try save()
        connect()
        try await prepareConversation()
        await refresh()
        guard draftRecoveryText == nil else {
            throw WebSessionFailure.notSent("Your saved draft is preserved. Copy it into this chat before sending another message.")
        }
        guard let url = webView.url, provider.isChatURL(url), snapshot.ready, !loading else {
            throw WebSessionFailure.notSent(snapshot.reason)
        }
        try verifyConversationForSend(url, comparisonID: id)
        return try await prepareAndClickWebsiteSend(
            &attempt,
            text: text,
            url: url,
            action: action,
            submissionWasPossible: &submissionWasPossible
        )
    }

    private func prepareAndClickWebsiteSend(
        _ attempt: inout WebSendAttempt,
        text: String,
        url: URL,
        action: String?,
        submissionWasPossible: inout Bool
    ) async throws -> Bool {
        let generation = navigationGeneration
        let expectedURL = snapshot.url
        let preparation = try await runWebsitePrepare(text: text, action: action, generation: generation)
        let cartAction = provider == .sparky && action != nil
        try recordWebsiteReceiptContext(&attempt, from: preparation, url: url, generation: generation, cartAction: cartAction)
        let preparedDraft = preparation["preparedDraft"] as? String ?? text
        try await waitBeforeClick(preparedDraft, expectedURL: expectedURL, generation: generation, action: action)
        guard generation == navigationGeneration, !loading else {
            throw WebSessionFailure.notSent("\(provider.name) navigated before submission. Review its draft.")
        }
        attempt.status = .attempting
        try store(attempt) // The possible external side effect is durably recorded first.
        submissionWasPossible = true
        let result = try await runClick(text, preparedDraft: preparedDraft, expectedURL: expectedURL, action: action)
        if result?["clicked"] as? Bool == false {
            submissionWasPossible = false
            throw WebSessionFailure.notSent(result?["reason"] as? String ?? "\(provider.name)’s Send control was not clicked.")
        }
        guard result?["clicked"] as? Bool == true else { throw WebSessionFailure.unconfirmed }
        return try await settleSubmission(&attempt, cartAction: cartAction, added: result?["added"] as? Bool == true, generation: generation)
    }

    private func runWebsitePrepare(text: String, action: String?, generation: Int) async throws -> [String: Any] {
        let preparation: [String: Any]?
        do {
            preparation = try await runPrepare(text, action: action)
        } catch {
            guard generation == navigationGeneration, !loading else {
                throw WebSessionFailure.notSent("\(provider.name) navigated before submission. Review its draft.")
            }
            throw error
        }
        guard let preparation, preparation["ok"] as? Bool == true, preparation["messageIDs"] as? [String] != nil else {
            throw WebSessionFailure.notSent(preparation?["reason"] as? String ?? "Could not prepare \(provider.name)’s message field.")
        }
        return preparation
    }

    private func recordWebsiteReceiptContext(
        _ attempt: inout WebSendAttempt,
        from preparation: [String: Any],
        url: URL,
        generation: Int,
        cartAction: Bool
    ) throws {
        guard let messages = preparation["messages"], let paths = preparation["existingConversationPaths"] as? [String] else {
            throw WebSessionFailure.notSent("Could not establish the conversation before sending.")
        }
        let baseline = try JSONDecoder().decode([WebPageMessage].self, from: JSONSerialization.data(withJSONObject: messages))
        if !cartAction {
            attempt.receiptContext = WebReceiptContext(originalURL: provider.isShoppingWebsite ? provider.homeURL : url, baseline: baseline, existingPaths: Set(paths))
            receiptGenerations[attempt.id] = WebReceiptGeneration(page: currentPage(), generation: generation)
        }
    }

    private func recordWebsiteSendFailure(_ error: Error, attempt: inout WebSendAttempt, submissionWasPossible: Bool) {
        if attempt.status == .observed {
            self.error = "The message appeared in \(provider.name), but its receipt could not be saved. Repair storage before sending again."
        } else {
            attempt.status = submissionWasPossible ? .uncertain : .notSent
            attempt.detail = error.localizedDescription
        }
    }

    private func finalizeUnsentWebsiteAttemptIfNeeded(_ attempt: inout WebSendAttempt) {
        guard attempt.status == .notSent else { return }
        attempt.manualContext = attempt.receiptContext
        if provider.sharesOneConversation, attempt.manualContext != nil, let page = receiptGenerations[attempt.id] {
            manualRecoveryScopes[attempt.id] = (comparisonGeneration, page)
        }
        attempt.recoveryConversationURL = nil
        attempt.receiptContext = nil
        receiptGenerations.removeValue(forKey: attempt.id)
    }

    private func settleSubmission(_ attempt: inout WebSendAttempt, cartAction: Bool, added: Bool, generation: Int) async throws -> Bool {
        if cartAction {
            let added = added && generation == navigationGeneration
            attempt.status = added ? .observed : .uncertain
            attempt.detail = added ? "Walmart showed the item in your cart." : "Add was clicked. Check the item in your Walmart cart before taking another action."
            try store(attempt)
            await refresh()
            return true
        }
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(250))
            await refresh()
            let previous = attempt
            if observeReceipt(&attempt) { try store(attempt); return true }
            if attempt.receiptContext == nil { break }
            if attempt != previous { try store(attempt) } // Retain the safely assigned URL while markup is delayed.
        }
        attempt.status = .uncertain
        attempt.detail = "Send was clicked, but a unique outgoing message could not be confirmed. Check \(provider.name); no automatic resend."
        return false
    }

    private func verifyConversationForSend(_ url: URL, comparisonID id: UUID) throws {
        if let destination = provider.canonicalConversationURL(url), state.conversationURLs[id.uuidString] != destination,
           !provider.sharesOneConversation,
           !(provider == .dots && state.dotsURL == destination) {
            throw WebSessionFailure.notSent("This page’s conversation is not linked to this comparison. Review it and continue in the page; nothing was sent from the shared composer.")
        }
        if provider == .sparky, let previous = state.attempts.first(where: { $0.comparisonID == id && $0.messageID != nil }),
           !snapshot.messages.contains(where: { $0.role == "user" && $0.id == previous.messageID }) {
            throw WebSessionFailure.notSent("Open the original Sparky chat before sending a follow-up, or start a new comparison.")
        }
    }

    private func observeReceipt(_ attempt: inout WebSendAttempt) -> Bool {
        observeReceipt(&attempt, in: currentPage())
    }

    private func observeReceipt(_ attempt: inout WebSendAttempt, in page: WebConversationPage) -> Bool {
        let snapshot = page.snapshot
        guard var context = attempt.receiptContext else { return false }
        guard let url = validatedReceiptURL(for: &attempt, context: context, page: page) else { return false }
        context.candidateURL = url
        attempt.recoveryConversationURL = url
        attempt.receiptContext = context
        let before = Set(context.baseline.map(\.id))
        let text = Self.normalized(attempt.text)
        let claimed = claimedMessageIDs(excluding: attempt)
        // A suggestion button may put its own words in your turn, so a tap takes the one new turn of yours.
        let matches = snapshot.messages.filter {
            !before.contains($0.id) && !claimed.contains($0.id) && $0.role == "user" &&
            (attempt.action == true || Self.normalized($0.text) == text)
        }
        guard matches.count <= 1 else {
            invalidateReceiptContext(for: &attempt)
            return false
        }
        guard let match = matches.first, let comparison = attempt.comparisonID else { return false }
        attempt.status = .observed
        attempt.messageID = match.id
        attempt.conversationURL = url
        attempt.recoveryConversationURL = nil
        attempt.receiptContext = nil
        attempt.detail = "The outgoing message appeared in \(provider.name). This is a page observation, not a server delivery receipt."
        state.conversationURLs[comparison.uuidString] = url
        receiptGenerations.removeValue(forKey: attempt.id)
        return true
    }

    private func invalidateReceiptContext(for attempt: inout WebSendAttempt) {
        attempt.recoveryConversationURL = attempt.pinnedConversationURL
        attempt.receiptContext = nil
        receiptGenerations.removeValue(forKey: attempt.id)
    }

    private func validatedReceiptURL(
        for attempt: inout WebSendAttempt,
        context: WebReceiptContext,
        page: WebConversationPage
    ) -> URL? {
        let snapshot = page.snapshot
        guard snapshot.submissionInterrupted != true, let current = URL(string: snapshot.url) else {
            invalidateReceiptContext(for: &attempt); return nil
        }
        // Across reloads/restarts only the already pinned candidate can be recovered.
        let pinned = attempt.pinnedConversationURL
        guard receiptGenerations[attempt.id]?.matches(page) == true || (!provider.isShoppingWebsite && pinned != nil) else {
            invalidateReceiptContext(for: &attempt); return nil
        }
        if !provider.sharesOneConversation, context.originalURL == provider.newChatURL, current == context.originalURL {
            return nil
        }
        guard provider.acceptsReceipt(from: context.originalURL, at: current),
              let url = provider.canonicalConversationURL(current),
              pinned == nil || pinned == url,
              current.path == context.originalURL.path || (!context.existingPaths.contains(current.path) && !state.conversationURLs.values.contains(where: { provider.canonicalConversationURL($0) == url })),
              snapshot.messages.starts(with: context.baseline) else {
            invalidateReceiptContext(for: &attempt); return nil
        }
        return url
    }

    func reconcileUnconfirmedReceipt() { reconcileUnconfirmedReceipt(in: currentPage()) }

    func reconcileManualSubmission(in page: WebConversationPage) {
        guard let (attempt, url, context) = reconcilableManualSubmission(in: page) else { return }
        let previous = Set(context.baseline.map(\.id))
        let expectedText = Self.normalized(attempt.text)
        let claimed = claimedMessageIDs(excluding: attempt)
        let matches = page.snapshot.messages.filter {
            !previous.contains($0.id) && !claimed.contains($0.id) && $0.role == "user" && Self.normalized($0.text) == expectedText
        }
        guard matches.count == 1 else { return }
        var updated = attempt
        updated.status = .observed
        updated.messageID = matches[0].id
        updated.conversationURL = url
        updated.manualContext = nil
        manualRecoveryScopes.removeValue(forKey: updated.id)
        updated.detail = "The request appeared after using the page directly. MsgBlast did not click Send."
        state.conversationURLs[page.key] = url
        do { try store(updated); page.error = nil; page.readinessError = nil; publish(page) }
        catch { self.error = "Could not save the conversation used in the page. Repair storage before sending." }
    }

    private func reconcilableManualSubmission(in page: WebConversationPage) -> (WebSendAttempt, URL, WebReceiptContext)? {
        guard !isSending, !storageFailed, let comparison = page.comparisonID,
              let attempt = state.attempts.first(where: { $0.comparisonID == comparison && $0.status == .notSent && $0.manualContext != nil }),
              canAutomaticallyRecoverManual(attempt, in: page),
              let context = attempt.manualContext, let current = page.view.url,
              let url = provider.canonicalConversationURL(current),
              URL(string: page.snapshot.url).flatMap(provider.canonicalConversationURL) == url,
              page.snapshot.draftAvailable == true, page.snapshot.signedIn != false,
              page.snapshot.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              provider.acceptsReceipt(from: context.originalURL, at: current),
              state.conversationURLs[page.key] == nil || state.conversationURLs[page.key] == url,
              isManualConversationURLAvailable(url, for: page),
              current.path == context.originalURL.path || !context.existingPaths.contains(current.path),
              page.snapshot.messages.starts(with: context.baseline) else { return nil }
        return (attempt, url, context)
    }

    private func isManualConversationURLAvailable(_ url: URL, for page: WebConversationPage) -> Bool {
        provider == .dots || provider.sharesOneConversation ||
            !state.conversationURLs.contains { $0.key != page.key && provider.canonicalConversationURL($0.value) == url }
    }

    func reconcileUnconfirmedReceipt(in page: WebConversationPage) {
        guard !isSending, !storageFailed, var attempt = unresolvedWebAttempt(for: page.comparisonID), attempt.receiptContext != nil else { return }
        let previous = attempt
        _ = observeReceipt(&attempt, in: page)
        guard attempt != previous else { return }
        do { try store(attempt); if attempt.status == .observed { page.error = nil; publish(page) } }
        catch { self.error = "Could not save the recovered conversation. Repair storage before sending." }
    }

    /// Fills the composer, or for a suggestion checks the page still offers that button.
    private func runPrepare(_ text: String, action offer: String?) async throws -> [String: Any]? {
        try await webView.callAsyncJavaScript(offer == nil ? script.prepare : script.prepareAction, arguments: offer.map { ["label": text, "messageID": $0] } ?? ["text": text],
                                              in: nil, contentWorld: .defaultClient) as? [String: Any]
    }

    /// Clicks Send, or the suggestion button itself, so the page sends whatever that button sends.
    private func runClick(_ text: String, preparedDraft: String, expectedURL: String, action offer: String?) async throws -> [String: Any]? {
        try await webView.callAsyncJavaScript(offer == nil ? script.clickSend : script.clickAction,
                                              arguments: offer.map { ["label": text, "messageID": $0, "expectedURL": expectedURL] } ?? ["text": text, "preparedDraft": preparedDraft, "expectedURL": expectedURL],
                                              in: nil, contentWorld: .defaultClient) as? [String: Any]
    }

    /// A suggestion has no composer, so there is no Send control to wait for.
    private func waitBeforeClick(_ preparedDraft: String, expectedURL: String, generation: Int, action: String?) async throws {
        if provider == .muse { try await Task.sleep(for: .milliseconds(150)) }
        else if action == nil { try await waitForSendControl(preparedDraft, expectedURL: expectedURL, generation: generation) }
    }

    private func waitForSendControl(_ preparedDraft: String, expectedURL: String, generation: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            try Task.checkCancellation()
            guard generation == navigationGeneration, !loading else {
                throw WebSessionFailure.notSent("\(provider.name) navigated before submission. Review its draft.")
            }
            // Read-only polling leaves the attempt in .preparing until a click is possible.
            // A navigation that cancels this read is still "not sent", with the same detail as the generation check.
            let result: [String: Any]?
            do {
                result = try await webView.callAsyncJavaScript(script.sendReadiness, arguments: ["preparedDraft": preparedDraft, "expectedURL": expectedURL], in: nil, contentWorld: .defaultClient) as? [String: Any]
            } catch {
                guard generation == navigationGeneration, !loading else {
                    throw WebSessionFailure.notSent("\(provider.name) navigated before submission. Review its draft.")
                }
                throw error
            }
            guard ContinuousClock.now < deadline else {
                throw WebSessionFailure.notSent("\(provider.name)’s Send control is unavailable. Review the prepared draft.")
            }
            if result?["ready"] as? Bool == true { return }
            guard result?["retryable"] as? Bool == true else {
                throw WebSessionFailure.notSent(result?["reason"] as? String ?? "Could not check \(provider.name)’s Send control.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
