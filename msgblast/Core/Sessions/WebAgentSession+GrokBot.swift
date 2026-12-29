import CryptoKit
import Foundation

@MainActor
extension WebAgentSession {
    func setGrokBotConnectionActivity(_ activity: GrokBotConnectionActivity?) {
        grokBotConnectionActivity = activity
        updateNativeSnapshot()
    }

    public var grokBotWebhookURL: String { grokBotCredentials?.webhookURL.absoluteString ?? "" }
    public var grokBotIsConfigured: Bool { fixture || grokBotCredentials != nil }
    public var hasPendingGrokBotRequests: Bool {
        provider == .grokbot && state.attempts.contains { $0.status.isUnresolved }
    }

    @discardableResult
    public func retryGrokBotSavedConnection() async -> Bool {
        guard provider == .grokbot, !fixture, !isSending, !configuringGrokBot, !storageFailed, !shuttingDown, state.grokBotRememberedConnection != false else { return false }
        setGrokBotConnectionActivity(.readingKey)
        return await restoreGrokBotConnection()
    }

    func restoreGrokBotConnection() async -> Bool {
        defer {
            setGrokBotConnectionActivity(nil)
            if !shuttingDown, connected, isEnabled, grokBotCredentials != nil { Task { await refresh() } }
        }
        do {
            let credentials = try await GrokBotCredentialStore.read(storageURL)
            guard !shuttingDown else { return false }
            grokBotCredentials = credentials; grokBotRemembersConnection = credentials != nil
            grokBotNeedsKeychainRetry = false
            if !storageFailed { error = nil }
            if grokBotReplyURL == nil { grokBotConnectionReady = nil }
            return credentials != nil
        } catch {
            if !shuttingDown { self.error = error.localizedDescription; grokBotNeedsKeychainRetry = true }
            return false
        }
    }

    @discardableResult
    public func configureGrokBot(webhookURL: String, webhookKey: String, selectAfterConnecting: Bool = true) async -> Bool {
        guard provider == .grokbot, !isSending, !configuringGrokBot, !hasPendingGrokBotRequests, !storageFailed, !shuttingDown else { return false }
        setGrokBotConnectionActivity(.startingTunnel)
        defer { setGrokBotConnectionActivity(nil) }
        do {
            let credentials = try GrokBotCredentials(webhookURL: webhookURL, webhookKey: webhookKey)
            var remembered = fixture
            if !fixture {
                try await startGrokBotConnection()
                setGrokBotConnectionActivity(.savingKey)
                // Failure to remember a key must not prevent a session-only connection.
                remembered = (try? await GrokBotCredentialStore.save(credentials, at: storageURL)) ?? false
            }
            guard !shuttingDown else { return false }
            guard fixture || grokBotReplyURL != nil else { throw GrokBotServiceError.callbackUnavailable }
            // A late secure-storage write must not revive an older key after a newer
            // session-only connection. Persist only this non-secret restore policy.
            state.grokBotRememberedConnection = remembered
            try save()
            grokBotCredentials = credentials
            grokBotRemembersConnection = remembered
            grokBotConnectionReady = true; grokBotNeedsKeychainRetry = false; error = nil
            if selectAfterConnecting { setEnabled(true) }
            else { updateState { $0.enabled = true; $0.selected = false } }
            connect()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func startGrokBotConnection() async throws {
        if grokBotReplyURL != nil { return }
        guard grokBotReceiver == nil else { throw GrokBotServiceError.callbackUnavailable }
        setGrokBotConnectionActivity(.startingTunnel)
        defer { if grokBotConnectionActivity == .startingTunnel { setGrokBotConnectionActivity(nil) } }
        let receiver = GrokBotCallbackReceiver { [weak self] receipt in
            guard let self else { throw GrokBotServiceError.callbackUnavailable }
            try self.receiveGrokBotReceipt(receipt)
        }
        receiver.onDrained = { [weak self] in
            guard let self, !self.isEnabled, !self.configuringGrokBot, !self.hasPendingGrokBotRequests else { return }
            self.stopGrokBotConnection()
        }
        for attempt in state.attempts { if let hash = attempt.callbackHash { receiver.register(id: attempt.id, tokenHash: hash) } }
        grokBotReceiver = receiver
        let tunnel = GrokBotTunnel(); grokBotTunnel = tunnel
        tunnel.onDisconnect = { [weak self] in
            guard let self else { return }
            self.stopGrokBotConnection()
            self.error = GrokBotServiceError.callbackUnavailable.localizedDescription
            self.updateNativeSnapshot()
        }
        do {
            let local = try await receiver.start()
            let address = try await tunnel.start(localURL: local)
            guard !shuttingDown else { throw GrokBotServiceError.callbackUnavailable }
            grokBotReplyURL = address; grokBotConnectionReady = true
        } catch { stopGrokBotConnection(); throw error }
    }

    func stopGrokBotConnection() {
        grokBotTunnel?.onDisconnect = nil; grokBotTunnel?.stop(); grokBotTunnel = nil
        grokBotReceiver?.stop(); grokBotReceiver = nil
        grokBotReplyURL = nil; grokBotConnectionReady = false
        for index in state.attempts.indices where [.attempting, .waiting].contains(state.attempts[index].status) {
            state.attempts[index].status = .uncertain
            state.attempts[index].detail = "The reply connection ended. Check Grok Bot before continuing; no automatic resend."
        }
        if provider == .grokbot { persist() }
    }

    func refreshGrokBot() async {
        refreshing = true
        defer { refreshing = false; updateNativeSnapshot() }
        guard !storageFailed, !shuttingDown, !configuringGrokBot else { return }
        if fixture {
            for attempt in state.attempts.filter({ $0.status == .waiting }) {
                do { try applyGrokBotReceipt(GrokBotReceipt(request_id: attempt.id, status: .answered, answer: "Grok Bot fixture reply: \(attempt.text)"), to: attempt) }
                catch { self.error = error.localizedDescription }
            }
        } else if isEnabled, grokBotCredentials != nil, grokBotConnectionReady == nil {
            do { try await startGrokBotConnection(); error = nil }
            catch { self.error = error.localizedDescription }
        } else if !isEnabled, !hasPendingGrokBotRequests, grokBotReceiver != nil, grokBotReceiver?.hasActiveConnections != true {
            stopGrokBotConnection()
        }
    }

    func receiveGrokBotReceipt(_ receipt: GrokBotReceipt) throws {
        guard let attempt = state.attempts.first(where: { $0.id == receipt.request_id }) else { throw GrokBotServiceError.invalidReply }
        guard storageState.isAvailable || storageState.canRetryGrokBotReply(attemptID: receipt.request_id) else {
            throw WebSessionFailure.notSent("Web session storage is unavailable.")
        }
        do { try applyGrokBotReceipt(receipt, to: attempt) }
        catch {
            self.error = "Grok Bot's reply could not be saved. Repair storage before sending again."
            updateNativeSnapshot()
            throw error
        }
        updateNativeSnapshot()
    }

    func applyGrokBotReceipt(_ receipt: GrokBotReceipt, to previous: WebSendAttempt) throws {
        guard let index = state.attempts.firstIndex(where: { $0.id == previous.id }), let comparisonID = previous.comparisonID else { throw GrokBotServiceError.invalidReply }
        var attempt = state.attempts[index]
        guard attempt.status != .dismissed else { throw GrokBotServiceError.callbackUnavailable }
        let replyID = "grokbot-\(attempt.id.uuidString)"
        if let saved = state.localConversations[comparisonID.uuidString]?.first(where: { $0.id == replyID }) {
            guard saved.text == receipt.answer else { throw GrokBotServiceError.invalidReply }
            return
        }
        let previousState = state
        state.localConversations[comparisonID.uuidString, default: []].append(WebPageMessage(id: replyID, role: "assistant", text: receipt.answer))
        attempt.status = receipt.status == .answered ? .observed : .notSent
        attempt.detail = receipt.status == .failed ? receipt.answer : fixture ? "Simulated callback. No Grok Bot or tunnel was contacted." : "Reply received on this Mac."
        // Only a callback whose write failed may retry storage; sends remain blocked.
        if storageState.canRetryGrokBotReply(attemptID: attempt.id) { storageState = .available }
        do {
            try store(attempt)
            error = nil
        } catch {
            state = previousState
            storageState = .failed(retryableGrokBotAttemptID: attempt.id)
            throw error
        }
    }

    func sendGrokBot(_ text: String, comparisonID: UUID?, consumePrivateDraft: Bool) async -> WebSendAttempt? {
        guard isEnabled, runState.canBeginSend, !configuringGrokBot, !storageFailed, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let comparisonID = comparisonID ?? state.comparisonID ?? UUID()
        guard !hasIncompleteNativeRequest(for: comparisonID) else {
            error = "Wait for Grok Bot's previous reply or stop waiting before sending another request."
            return nil
        }
        return await withSendLease { lease in
            await performGrokBotSend(text, comparisonID: comparisonID, consumePrivateDraft: consumePrivateDraft, lease: lease)
        }
    }

    private func performGrokBotSend(_ text: String, comparisonID: UUID, consumePrivateDraft: Bool, lease: SessionSendLease) async -> WebSendAttempt {
        _ = lease
        defer { updateNativeSnapshot() }
        var attempt = WebSendAttempt(text: text)
        attempt.comparisonID = comparisonID
        state.attempts.insert(attempt, at: 0)
        var submitted = false
        do {
            let (body, baseURL) = try await prepareGrokBotRequest(&attempt, text: text, comparisonID: comparisonID, consumePrivateDraft: consumePrivateDraft)
            submitted = true
            if !fixture { try await GrokBotService.submit(grokBotCredentials!, body: body) }
            try finalizeGrokBotSubmission(&attempt, baseURL: baseURL, text: text, comparisonID: comparisonID, consumePrivateDraft: consumePrivateDraft)
        } catch {
            handleGrokBotSendError(error, attempt: &attempt, comparisonID: comparisonID, submitted: submitted)
        }
        return attempt
    }

    private func prepareGrokBotRequest(_ attempt: inout WebSendAttempt, text: String, comparisonID: UUID, consumePrivateDraft: Bool) async throws -> (body: Data, baseURL: URL) {
        try save()
        guard fixture || grokBotCredentials != nil else { throw WebSessionFailure.notSent("Connect Grok Bot in Settings before sending.") }
        guard !consumePrivateDraft || state.draft.isEmpty || state.draft == text else { throw WebSessionFailure.notSent("Grok Bot has a draft. Send or clear it before continuing.") }
        if !fixture { try await startGrokBotConnection() }
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        attempt.callbackHash = Data(SHA256.hash(data: Data(token.utf8)))
        let baseURL = grokBotReplyURL ?? URL(string: "https://fixture.trycloudflare.com")!
        let body = try GrokBotService.encodeRequest(
            id: attempt.id,
            comparisonID: comparisonID,
            message: text,
            history: state.localConversations[comparisonID.uuidString] ?? [],
            callbackURL: baseURL.appendingPathComponent("reply/\(attempt.id.uuidString.lowercased())"),
            callbackToken: token
        )
        updateState { $0.comparisonID = comparisonID }
        attempt.status = .attempting
        state.localConversations[comparisonID.uuidString, default: []].append(WebPageMessage(id: attempt.id.uuidString, role: "user", text: text))
        try store(attempt)
        grokBotReceiver?.register(id: attempt.id, tokenHash: attempt.callbackHash!)
        return (body, baseURL)
    }

    private func finalizeGrokBotSubmission(_ attempt: inout WebSendAttempt, baseURL: URL, text: String, comparisonID: UUID, consumePrivateDraft: Bool) throws {
        if let saved = state.attempts.first(where: { $0.id == attempt.id && $0.status != .attempting }) {
            attempt = saved
        } else {
            attempt.status = fixture || grokBotReplyURL == baseURL ? .waiting : .uncertain
            attempt.detail = grokBotSubmittedDetail(for: attempt.status)
            try store(attempt)
        }
        if consumePrivateDraft && state.draft == text {
            state.draft = ""
            state.localDrafts[comparisonID.uuidString] = ""
            try save()
        }
        connect()
    }

    private func grokBotSubmittedDetail(for status: WebSendStatus) -> String {
        if fixture { return "Simulated webhook accepted. Waiting for the simulated callback." }
        return status == .waiting
            ? "Grok Bot accepted the request. Keep msgblast open and this Mac awake for its reply."
            : "The reply connection ended during submission. Check Grok Bot before continuing."
    }

    private func handleGrokBotSendError(_ error: Error, attempt: inout WebSendAttempt, comparisonID: UUID, submitted: Bool) {
        if let saved = state.attempts.first(where: { $0.id == attempt.id && [.observed, .notSent].contains($0.status) }) {
            attempt = saved
            return
        }
        let definitelyNotSubmitted = (error as? GrokBotServiceError)?.definitelyNotSubmitted == true
        attempt.status = submitted && !definitelyNotSubmitted ? .uncertain : .notSent
        if definitelyNotSubmitted {
            state.localConversations[comparisonID.uuidString]?.removeAll { $0.id == attempt.id.uuidString }
        }
        attempt.detail = error.localizedDescription
        self.error = error.localizedDescription
        do { try store(attempt) } catch { self.error = "Could not save Grok Bot's request. Repair storage before sending again." }
    }
}
