import Foundation

@MainActor
extension WebAgentSession {
    /// Preserve a shared prompt for an app that failed before any submission.
    /// This never changes the app's own draft or schedules a retry.
    public func recordUnsentPreparation(_ text: String, comparisonID: UUID, reason: String) -> WebSendAttempt? {
        guard provider.desktopApp != nil, !storageFailed, !isSending, state.comparisonID == comparisonID else { return nil }
        var attempt = WebSendAttempt(text: text, status: .notSent)
        attempt.comparisonID = comparisonID
        attempt.detail = reason
        state.attempts.insert(attempt, at: 0)
        do { try save(); objectWillChange.send(); return attempt }
        catch { self.error = "Could not save the unsent request: \(error.localizedDescription)"; return nil }
    }

    /// Persist each recipient's intent before another transport can submit.
    public func planNativePreparation(_ text: String, comparisonID: UUID) -> WebSendAttempt? {
        guard provider.desktopApp != nil, isEnabled, !storageFailed, !isSending,
              state.comparisonID == comparisonID, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var attempt = WebSendAttempt(text: text, status: .preparing)
        attempt.comparisonID = comparisonID
        state.attempts.insert(attempt, at: 0)
        do { try save(); objectWillChange.send(); return attempt }
        catch { self.error = "Could not save the request: \(error.localizedDescription)"; return nil }
    }

    /// Only a request that never reached native submission can become retryable.
    @discardableResult
    public func failNativePreparation(_ attemptID: UUID, reason: String) -> WebSendAttempt? {
        guard !storageFailed, let index = state.attempts.firstIndex(where: { $0.id == attemptID }),
              state.attempts[index].status == .preparing else { return nil }
        state.attempts[index].status = .notSent
        state.attempts[index].detail = reason
        do { try save(); objectWillChange.send(); return state.attempts[index] }
        catch { self.error = "Could not save the unsent request: \(error.localizedDescription)"; return nil }
    }

    func recordGeminiSubmission(_ binding: GeminiConversationBinding) throws {
        try state.recordGeminiBinding(binding)
        try save()
    }

    func recordClaudeSubmission(_ binding: ClaudeConversationBinding, attemptID: UUID? = nil) throws {
        let index = attemptID.flatMap { id in state.attempts.firstIndex(where: { $0.id == id && $0.comparisonID == binding.comparisonID }) }
        guard attemptID == nil || index != nil else { throw WebSessionFailure.notSent("Claude's chat identity could not be saved.") }
        try state.recordClaudeBinding(binding)
        if let index { state.attempts[index].conversationURL = binding.url }
        try save()
    }

    func recordChatGPTSubmission(_ binding: ChatGPTConversationBinding) throws {
        try state.recordChatGPTBinding(binding)
        try save()
    }

    /// Without a foreground lease, confirmed submission is what frees the next app in a blast.
    @MainActor private static func handOffAfterSubmission(leased: Bool, _ handoff: @MainActor @Sendable () -> Void) {
        if !leased { handoff() }
    }

    func sendNative(
        _ text: String,
        comparisonID: UUID?,
        onSubmissionFinished: @escaping @MainActor @Sendable () -> Void,
        onConfirmedSubmission: @escaping @MainActor @Sendable () -> Void,
        plannedAttemptID: UUID?,
        consumePrivateDraft: Bool
    ) async -> WebSendAttempt? {
        guard let plan = validateNativeSend(text: text, comparisonID: comparisonID, plannedAttemptID: plannedAttemptID) else { return nil }
        guard let draftRevision = captureNativeDraftRevision(
            text: text,
            comparisonID: plan.comparisonID,
            requestedComparisonID: comparisonID,
            consumePrivateDraft: consumePrivateDraft
        ) else { return nil }
        return await withSendLease { lease in
            await executeNativeSend(
                text: text,
                plan: plan,
                submittedDraftRevision: draftRevision.value,
                consumePrivateDraft: consumePrivateDraft,
                onSubmissionFinished: onSubmissionFinished,
                onConfirmedSubmission: onConfirmedSubmission,
                lease: lease
            )
        }
    }

    private struct NativeSendPlan {
        let comparisonID: UUID
        let plannedAttempt: WebSendAttempt?
        let plannedAttemptID: UUID?
    }

    private struct CapturedDraftRevision {
        let value: UUID?
    }

    private struct NativeSendContext {
        let text: String
        let comparisonID: UUID
        let attemptID: UUID
        let savedSessionID: String?
        let workingDirectory: URL
        let desktopBinding: DesktopConversationBinding?
        let wabiURL: URL?
        let museBinding: MuseSideChatBinding?
        let geminiBinding: GeminiConversationBinding?
        let geminiPreferences: GeminiPreferences
        let claudeBinding: ClaudeConversationBinding?
        let chatgptBinding: ChatGPTConversationBinding?
        let sendFocus: DesktopForegroundLease?
        let installedAgent: InstalledPersonalAgent?
        let submitAction: @Sendable () async -> Void
        let submitted: @Sendable () async throws -> Void
    }

    private func validateNativeSend(text: String, comparisonID: UUID?, plannedAttemptID: UUID?) -> NativeSendPlan? {
        guard isEnabled, runState.canBeginSend, !storageFailed, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard provider.desktopApp == nil || !loading else {
            error = "Wait for the app connection check to finish before sending."
            return nil
        }
        let id = comparisonID ?? state.comparisonID ?? UUID()
        guard !hasUntrackedDesktopHistory(for: id) else {
            error = "This history has no tracked native chat. Start a new comparison; its history was preserved."
            return nil
        }
        var planned: WebSendAttempt?
        if let plannedAttemptID {
            guard let existing = matchingPlannedAttempt(id: plannedAttemptID, comparisonID: id, text: text) else { return nil }
            planned = existing
        }
        guard !hasIncompleteNativeRequest(for: id) else {
            error = "An earlier request did not complete. Review it before explicitly allowing another request; usage may have been consumed."
            return nil
        }
        return NativeSendPlan(comparisonID: id, plannedAttempt: planned, plannedAttemptID: plannedAttemptID)
    }

    private func matchingPlannedAttempt(id plannedAttemptID: UUID, comparisonID: UUID, text: String) -> WebSendAttempt? {
        guard provider.desktopApp != nil, state.comparisonID == comparisonID,
              let existing = state.attempts.first(where: { $0.id == plannedAttemptID }),
              existing.status == .preparing, existing.comparisonID == comparisonID, existing.text == text else { return nil }
        return existing
    }

    private func captureNativeDraftRevision(
        text: String,
        comparisonID id: UUID,
        requestedComparisonID: UUID?,
        consumePrivateDraft: Bool
    ) -> CapturedDraftRevision? {
        // Capture the identity of the draft before opening an app, which may
        // suspend while the user edits or changes comparisons.
        let matchesComparison = state.comparisonID == id || (state.comparisonID == nil && requestedComparisonID == nil)
        guard consumePrivateDraft, state.draft == text, matchesComparison else {
            return CapturedDraftRevision(value: nil)
        }
        let key = state.comparisonID?.uuidString ?? "new"
        let previous = state
        let revision = state.localDraftRevisions[key] ?? UUID()
        state.localDraftRevisions[key] = revision
        state.localDrafts[key] = state.draft
        do { try save(); return CapturedDraftRevision(value: revision) }
        catch { state = previous; self.error = error.localizedDescription; return nil }
    }

    private func executeNativeSend(
        text: String,
        plan: NativeSendPlan,
        submittedDraftRevision: UUID?,
        consumePrivateDraft: Bool,
        onSubmissionFinished: @escaping @MainActor @Sendable () -> Void,
        onConfirmedSubmission: @escaping @MainActor @Sendable () -> Void,
        lease: SessionSendLease
    ) async -> WebSendAttempt? {
        _ = lease
        requestCancelled = false
        nativeCancellationRequestedBeforeShutdown = false
        defer { nativeRequest = nil; startNativeRecoveryIfNeeded() }
        error = nil
        guard await ensureDesktopAppLaunchedForSend() else { return nil }
        if let plannedID = plan.plannedAttemptID {
            guard !requestCancelled, !shuttingDown,
                  matchingPlannedAttempt(id: plannedID, comparisonID: plan.comparisonID, text: text) != nil else { return nil }
        }
        var attempt = registerNativeAttempt(text: text, plan: plan, draftRevision: submittedDraftRevision)
        var started = false
        var foreground: DesktopForegroundLease?
        do {
            try save()
            foreground = try await acquireForegroundLeaseIfNeeded(for: attempt.id, onSubmissionFinished: onSubmissionFinished)
            let (user, history, context) = try await prepareNativeSubmission(
                attempt: &attempt,
                started: &started,
                text: text,
                comparisonID: plan.comparisonID,
                consumePrivateDraft: consumePrivateDraft,
                foreground: foreground,
                onSubmissionFinished: onSubmissionFinished,
                onConfirmedSubmission: onConfirmedSubmission
            )
            let answer = try await runNativeReplyTask(context: context, history: history)
            try recordNativeSendSuccess(answer, attempt: &attempt, user: user, history: history, comparisonID: plan.comparisonID)
        } catch {
            recordNativeSendFailure(error, attempt: &attempt, comparisonID: plan.comparisonID, started: started)
        }
        do { try await foreground?.restore() }
        catch { self.error = error.localizedDescription }
        desktopSendPressedAttempts.remove(attempt.id)
        updateNativeSnapshot()
        return attempt
    }

    private func ensureDesktopAppLaunchedForSend() async -> Bool {
        guard provider.desktopApp != nil else { return true }
        do {
            try await launchDesktopAppForConversation()
            guard !requestCancelled else { throw CancellationError() }
            return true
        } catch is CancellationError { return false }
        catch { self.error = error.localizedDescription; return false }
    }

    private func registerNativeAttempt(text: String, plan: NativeSendPlan, draftRevision: UUID?) -> WebSendAttempt {
        var attempt = plan.plannedAttempt ?? WebSendAttempt(text: text)
        attempt.comparisonID = plan.comparisonID
        attempt.nativeDraftRevision = draftRevision
        updateState { $0.comparisonID = plan.comparisonID }
        if let plannedID = plan.plannedAttemptID, let index = state.attempts.firstIndex(where: { $0.id == plannedID }) {
            state.attempts[index] = attempt
        } else {
            state.attempts.insert(attempt, at: 0)
        }
        return attempt
    }

    private func acquireForegroundLeaseIfNeeded(
        for attemptID: UUID,
        onSubmissionFinished: @escaping @MainActor @Sendable () -> Void
    ) async throws -> DesktopForegroundLease? {
        guard !fixture, let app = provider.desktopApp, app.requiresForegroundSubmission else { return nil }
        return try await desktopDriver.beginForeground(app, session: "msgblast-foreground-\(attemptID)", onRestored: {
            await onSubmissionFinished()
        })
    }

    private func prepareNativeSubmission(
        attempt: inout WebSendAttempt,
        started: inout Bool,
        text: String,
        comparisonID id: UUID,
        consumePrivateDraft: Bool,
        foreground: DesktopForegroundLease?,
        onSubmissionFinished: @escaping @MainActor @Sendable () -> Void,
        onConfirmedSubmission: @escaping @MainActor @Sendable () -> Void
    ) async throws -> (WebPageMessage, [WebPageMessage], NativeSendContext) {
        connected = true
        await refresh()
        guard !shuttingDown, !requestCancelled else { throw CancellationError() }
        guard snapshot.ready else { throw WebSessionFailure.notSent(snapshot.reason) }
        guard !consumePrivateDraft || snapshot.draft.isEmpty || snapshot.draft == text else {
            throw WebSessionFailure.notSent("\(provider.name) has a draft. Send or clear it before continuing.")
        }
        let user = WebPageMessage(id: attempt.id.uuidString, role: "user", text: text)
        let history = (state.localConversations[id.uuidString] ?? []) + [user]
        attempt.status = .attempting
        let wabiURL = provider == .wabi ? try state.wabiConversation(for: id) : nil
        if provider == .wabi { attempt.conversationURL = wabiURL }
        try store(attempt)
        started = true
        let context = try buildNativeSendContext(
            text: text,
            comparisonID: id,
            attemptID: attempt.id,
            wabiURL: wabiURL,
            foreground: foreground,
            onSubmissionFinished: onSubmissionFinished,
            onConfirmedSubmission: onConfirmedSubmission
        )
        return (user, history, context)
    }

    private func buildNativeSendContext(
        text: String,
        comparisonID id: UUID,
        attemptID: UUID,
        wabiURL: URL?,
        foreground: DesktopForegroundLease?,
        onSubmissionFinished: @escaping @MainActor @Sendable () -> Void,
        onConfirmedSubmission: @escaping @MainActor @Sendable () -> Void
    ) throws -> NativeSendContext {
        let geminiPreferences = self.geminiPreferences
        let geminiBinding = provider == .geminiApp
            ? try state.geminiBinding(for: id) ?? GeminiConversationBinding(comparisonID: id, mode: geminiPreferences.mode)
            : nil
        let claudeBinding = provider == .claudeApp
            ? try state.claudeBinding(for: id) ?? ClaudeConversationBinding(comparisonID: id)
            : nil
        let chatgptBinding = try chatgptKind.map {
            try state.chatgptBinding(for: id, kind: $0) ?? ChatGPTConversationBinding(comparisonID: id, kind: $0)
        }
        let sendFocus = foreground
        let submitAction: @Sendable () async -> Void = { [weak self] in
            await self?.recordDesktopSendPressed(attemptID)
            await sendFocus?.restoreAfterSubmission()
        }
        let submitted: @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.recordDesktopSubmission(attemptID: attemptID)
            await Self.handOffAfterSubmission(leased: sendFocus != nil, onSubmissionFinished)
            await onConfirmedSubmission()
        }
        return NativeSendContext(
            text: text,
            comparisonID: id,
            attemptID: attemptID,
            savedSessionID: state.resumableLocalSessionID(for: id),
            workingDirectory: conversationWorkingDirectory(id),
            desktopBinding: state.desktopConversation,
            wabiURL: wabiURL,
            museBinding: provider == .museApp ? try state.museAppBinding(for: id) : nil,
            geminiBinding: geminiBinding,
            geminiPreferences: geminiPreferences,
            claudeBinding: claudeBinding,
            chatgptBinding: chatgptBinding,
            sendFocus: sendFocus,
            installedAgent: installedAgent,
            submitAction: submitAction,
            submitted: submitted
        )
    }

    private func runNativeReplyTask(context: NativeSendContext, history: [WebPageMessage]) async throws -> PersonalAgentReply {
        let request = Task {
            try await self.dispatchNativeReply(context: context, history: history)
        }
        nativeRequest = request
        let answer = try await withTaskCancellationHandler { try await request.value } onCancel: { request.cancel() }
        try Task.checkCancellation()
        return answer
    }

    private func dispatchNativeReply(context: NativeSendContext, history: [WebPageMessage]) async throws -> PersonalAgentReply {
        if fixture { return try await simulateFixtureNativeReply(context: context) }
        let refreshInput: (@Sendable (DesktopAppConversation.Target, String) async throws -> Void)?
        if context.sendFocus != nil {
            let driver = desktopDriver
            refreshInput = { target, session in try await driver.activate(target, session: session) }
        } else { refreshInput = nil }
        if provider == .museApp { return try await sendMuseNativeReply(context: context, refreshInput: refreshInput) }
        if provider == .wabi { return try await sendWabiNativeReply(context: context, refreshInput: refreshInput) }
        if provider == .geminiApp { return try await sendGeminiNativeReply(context: context) }
        if let saved = context.claudeBinding { return try await sendClaudeNativeReply(context: context, saved: saved) }
        if let saved = context.chatgptBinding { return try await sendChatGPTNativeReply(context: context, saved: saved) }
        if let app = provider.desktopApp { return try await sendGrokBotAppReply(context: context, app: app) }
        guard let installedAgent = context.installedAgent else { throw PersonalAgentError.unavailable(provider.name) }
        return try await LocalPersonalAgent.reply(to: history, using: installedAgent, sessionID: context.savedSessionID, workingDirectory: context.workingDirectory)
    }

    private func simulateFixtureNativeReply(context: NativeSendContext) async throws -> PersonalAgentReply {
        try await Task.sleep(for: .milliseconds(350))
        if var saved = context.claudeBinding {
            saved.firstPrompt = saved.firstPrompt ?? saved.firstMessage(context.text)
            saved.url = saved.url ?? URL(string: "https://claude.ai/chat/\(UUID().uuidString.lowercased())")!
            try recordClaudeSubmission(saved)
        }
        if var saved = context.chatgptBinding {
            saved.firstPrompt = saved.firstPrompt ?? saved.firstMessage(context.text)
            saved.title = saved.title ?? (saved.kind == .dots ? "Simulated dot" : saved.dedicatedTitle)
            try recordChatGPTSubmission(saved)
        }
        if provider == .museApp {
            let simulated = MuseSideChatBinding(comparisonID: context.comparisonID, threadID: context.museBinding?.threadID ?? UUID(), title: "Simulated side chat")
            try recordMuseAppSubmission(simulated, attemptID: context.attemptID)
        }
        if provider == .geminiApp, var saved = context.geminiBinding {
            saved.firstPrompt = saved.firstPrompt ?? saved.firstMessage(context.text)
            saved.title = saved.dedicatedTitle
            try recordGeminiSubmission(saved)
        }
        return PersonalAgentReply(text: "\(provider.name) fixture reply: \(context.text)", sessionID: context.savedSessionID ?? UUID().uuidString)
    }

    private func sendMuseNativeReply(
        context: NativeSendContext,
        refreshInput: (@Sendable (DesktopAppConversation.Target, String) async throws -> Void)?
    ) async throws -> PersonalAgentReply {
        guard let museBinding = context.museBinding else { throw WebSessionFailure.notSent("Prepare this comparison's Muse side chat first.") }
        let id = context.comparisonID, attemptID = context.attemptID, sendFocus = context.sendFocus
        let answer = try await museApp.reply(context.text, binding: museBinding, requestID: attemptID, onCandidate: { [weak self] url in
            guard let self else { throw CancellationError() }
            try await self.recordMuseAppCandidate(url, comparisonID: id, attemptID: attemptID)
        }, onSubmitAction: context.submitAction, onSubmitted: context.submitted, onReceipt: { [weak self] baseline, wirePrompt in
            guard let self else { throw CancellationError() }
            let receipt = try MuseReplyReceipt(comparisonID: id, requestID: attemptID, initialThreadID: museBinding.threadID, prompt: wirePrompt, baseline: baseline)
            try await self.recordMuseReceipt(receipt, attemptID: attemptID)
        }, refreshInput: refreshInput, releaseFocus: { _ = try? await sendFocus?.restore() }, onBinding: { [weak self] discovered in
            guard let self else { throw CancellationError() }
            try await self.recordMuseAppSubmission(discovered, attemptID: attemptID)
        })
        return PersonalAgentReply(text: answer, sessionID: "Muse side chat")
    }

    private func sendWabiNativeReply(
        context: NativeSendContext,
        refreshInput: (@Sendable (DesktopAppConversation.Target, String) async throws -> Void)?
    ) async throws -> PersonalAgentReply {
        guard let wabiURL = context.wabiURL else { throw WebSessionFailure.notSent("Prepare this comparison's dedicated Wabi chat first.") }
        let id = context.comparisonID, text = context.text, outgoingID = context.attemptID, sendFocus = context.sendFocus
        let answer = try await wabiApp.reply(text, in: wabiURL, onSubmitAction: context.submitAction, onSubmitted: context.submitted, onReceipt: { [weak self] baseline in
            guard let self else { throw CancellationError() }
            let receipt = try WabiReplyReceipt(comparisonID: id, url: wabiURL, prompt: text, baseline: baseline)
            try await self.recordWabiReceipt(receipt, attemptID: outgoingID)
        }, refreshInput: refreshInput, releaseFocus: { _ = try? await sendFocus?.restore() })
        return PersonalAgentReply(text: answer, sessionID: "Dedicated Wabi chat")
    }

    private func sendGeminiNativeReply(context: NativeSendContext) async throws -> PersonalAgentReply {
        guard let saved = context.geminiBinding else { throw WebSessionFailure.notSent("Prepare Gemini first.") }
        let answer = try await geminiApp.reply(context.text, binding: saved, preferences: context.geminiPreferences, onPrepared: { [weak self] prepared in
            guard let self else { throw CancellationError() }
            try await self.recordGeminiSubmission(prepared)
        }) { [weak self] discovered in
            guard let self else { throw CancellationError() }
            try await self.recordGeminiSubmission(discovered)
        }
        return PersonalAgentReply(text: answer, sessionID: "Dedicated Gemini conversation")
    }

    private func sendClaudeNativeReply(context: NativeSendContext, saved: ClaudeConversationBinding) async throws -> PersonalAgentReply {
        let id = context.comparisonID, outgoingID = context.attemptID
        let answer = try await claudeApp.reply(context.text, binding: saved, onSubmitAction: context.submitAction, onPrepared: { [weak self] pending in
            guard let self else { throw CancellationError() }
            try await self.recordClaudeSubmission(pending)
        }, onReceipt: { [weak self] baseline, wirePrompt in
            guard let self else { throw CancellationError() }
            let receipt = try ClaudeReplyReceipt(comparisonID: id, initialURL: saved.url, prompt: wirePrompt, baseline: baseline)
            try await self.recordClaudeReceipt(receipt, attemptID: outgoingID)
        }, onSubmitted: context.submitted, onBinding: { [weak self] discovered in
            guard let self else { throw CancellationError() }
            try await self.recordClaudeSubmission(discovered, attemptID: outgoingID)
        })
        return PersonalAgentReply(text: answer, sessionID: "Dedicated Claude chat")
    }

    private func sendChatGPTNativeReply(context: NativeSendContext, saved: ChatGPTConversationBinding) async throws -> PersonalAgentReply {
        let outgoingID = context.attemptID, sendFocus = context.sendFocus, driver = desktopDriver
        let answer = try await chatgptApp.reply(context.text, binding: saved, onSubmitAction: context.submitAction, refreshUnreadReply: { target in
            try await driver.beginReplyRefresh(target, session: "msgblast-dot-reply-\(UUID())", host: sendFocus?.host, onRestoreFailure: { [weak self] detail in
                await MainActor.run { self?.error = detail }
            })
        }, onPrepared: { [weak self] pending in
            guard let self else { throw CancellationError() }
            try await self.recordChatGPTSubmission(pending)
        }, onDotsReceipt: { [weak self] receipt in
            guard let self else { throw CancellationError() }
            try await self.recordDotsReceipt(receipt, attemptID: outgoingID)
        }, onChatGPTReceipt: { [weak self] receipt in
            guard let self else { throw CancellationError() }
            try await self.recordChatGPTReceipt(receipt, attemptID: outgoingID)
        }, onSubmitted: context.submitted, onBinding: { [weak self] discovered in
            guard let self else { throw CancellationError() }
            try await self.recordChatGPTSubmission(discovered)
        })
        return PersonalAgentReply(text: answer, sessionID: saved.kind == .dots ? "Your continuing dot" : "Dedicated ChatGPT chat")
    }

    private func sendGrokBotAppReply(context: NativeSendContext, app: DesktopAppProvider) async throws -> PersonalAgentReply {
        guard let binding = context.desktopBinding else { throw WebSessionFailure.notSent("Connect an app conversation first.") }
        let id = context.comparisonID, text = context.text, outgoingID = context.attemptID, sendFocus = context.sendFocus
        let answer = try await desktopDriver.reply(text, app: app, binding: binding, onSubmitAction: context.submitAction, onReceipt: { [weak self] anchor in
            guard let self else { throw CancellationError() }
            try await self.recordGrokReceipt(.init(comparisonID: id, bot: binding.name, prompt: text, anchor: anchor), attemptID: outgoingID)
        }, onSubmitted: context.submitted, releaseFocus: { _ = try? await sendFocus?.restore() })
        return PersonalAgentReply(text: answer, sessionID: binding.name)
    }

    private func recordNativeSendSuccess(
        _ answer: PersonalAgentReply,
        attempt: inout WebSendAttempt,
        user: WebPageMessage,
        history: [WebPageMessage],
        comparisonID id: UUID
    ) throws {
        state.localConversations[id.uuidString] = history + [WebPageMessage(role: "assistant", text: answer.text)]
        if state.desktopConversation == nil { state.desktopConversation = defaultDesktopConversation }
        if provider.desktopApp == nil { state.recordLocalSession(answer.sessionID, for: id) }
        consumeNativeDraftIfUnchanged(attempt, comparison: id)
        syncNativeAttemptConversationURLs(&attempt, comparisonID: id)
        attempt.status = .observed
        attempt.messageID = user.id
        attempt.detail = nativeSuccessDetail()
        try store(attempt)
    }

    private func nativeSuccessDetail() -> String {
        if fixture { return "Simulated reply. No app, local CLI or provider was contacted." }
        if provider.desktopApp != nil { return "Reply text observed in the background and stable for three seconds. The app may continue working." }
        return "Completed reply from the local CLI."
    }

    private func recordNativeSendFailure(_ error: Error, attempt: inout WebSendAttempt, comparisonID id: UUID, started: Bool) {
        let savedAttempt = state.attempts.first { $0.id == attempt.id }
        copySavedReceipts(from: savedAttempt, to: &attempt)
        if error is CancellationError, !shuttingDown || nativeCancellationRequestedBeforeShutdown {
            disableAutomaticRecovery(for: &attempt)
        }
        syncNativeAttemptConversationURLs(&attempt, comparisonID: id)
        if provider == .geminiApp, let problem = error as? GeminiSelectionError {
            geminiOptions = problem.options
            geminiConfigurationError = problem.localizedDescription
            desktopConnection.invalidateReadiness()
        }
        let submitted = desktopSendPressedAttempts.contains(attempt.id) || [.waiting, .observed].contains(savedAttempt?.status)
        attempt.status = provider == .geminiApp && error is GeminiSelectionError ? .notSent : started ? .uncertain : .notSent
        let detail = Self.failureDetail(for: error, started: started, submitted: submitted, provider: provider)
        attempt.detail = detail
        self.error = detail
        do { try store(attempt) } catch { self.error = "Could not save this request. Repair storage before sending again." }
    }

    private func copySavedReceipts(from saved: WebSendAttempt?, to attempt: inout WebSendAttempt) {
        attempt.messageID = saved?.messageID ?? attempt.messageID
        attempt.dotsReplyReceipt = saved?.dotsReplyReceipt
        attempt.wabiReplyReceipt = saved?.wabiReplyReceipt
        attempt.museReplyReceipt = saved?.museReplyReceipt
        attempt.claudeReplyReceipt = saved?.claudeReplyReceipt
        attempt.grokReplyReceipt = saved?.grokReplyReceipt
        attempt.chatgptReplyReceipt = saved?.chatgptReplyReceipt
    }

    private func disableAutomaticRecovery(for attempt: inout WebSendAttempt) {
        attempt.dotsReplyReceipt?.automaticRecovery = false
        attempt.wabiReplyReceipt?.automaticRecovery = false
        attempt.museReplyReceipt?.automaticRecovery = false
        attempt.claudeReplyReceipt?.automaticRecovery = false
        attempt.grokReplyReceipt?.automaticRecovery = false
        attempt.chatgptReplyReceipt?.automaticRecovery = false
    }

    private func syncNativeAttemptConversationURLs(_ attempt: inout WebSendAttempt, comparisonID id: UUID) {
        if provider == .claudeApp { attempt.conversationURL = state.claudeConversations[id.uuidString]?.url }
        if provider == .museApp {
            attempt.conversationURL = state.museAppConversations[id.uuidString]?.url
            attempt.recoveryConversationURL = state.attempts.first { $0.id == attempt.id }?.recoveryConversationURL
        }
    }

    private static func failureDetail(for error: Error, started: Bool, submitted: Bool, provider: WebProvider) -> String {
        if error is CancellationError {
            return started ? "Stopped waiting for a reply. Check \(provider.name) before sending again." : "Stopped before sending. Your draft is saved."
        }
        // After Send was pressed the message may have gone out, so never say nothing was sent.
        guard case let .interstitial(app, prompt) = error as? DesktopAppError, submitted else { return error.localizedDescription }
        return "\(app) needs you: it is showing \(prompt). Finish or dismiss it in \(app)."
    }

    private func recordDesktopSendPressed(_ attemptID: UUID) {
        desktopSendPressedAttempts.insert(attemptID)
    }

    private func recordDesktopSubmission(attemptID: UUID) throws {
        guard !storageFailed, let index = state.attempts.firstIndex(where: { $0.id == attemptID }),
              state.attempts[index].status == .attempting, let comparison = state.attempts[index].comparisonID else {
            throw WebSessionFailure.notSent("The app submission receipt could not be saved. Review the app before continuing.")
        }
        let message = WebPageMessage(id: attemptID.uuidString, role: "user", text: state.attempts[index].text)
        var messages = state.localConversations[comparison.uuidString] ?? []
        if let existing = messages.first(where: { $0.id == message.id }) {
            guard existing == message else { throw WebSessionFailure.notReady("The saved outgoing message conflicts with its receipt. Review this conversation before continuing.") }
        } else { messages.append(message) }
        state.localConversations[comparison.uuidString] = messages
        state.attempts[index].status = .waiting
        state.attempts[index].messageID = attemptID.uuidString
        state.attempts[index].detail = "Outgoing message observed in the app. Waiting for its reply."
        if state.desktopConversation == nil { state.desktopConversation = defaultDesktopConversation }
        try save()
        updateNativeSnapshot()
    }
}
