import Foundation

@MainActor
extension WebAgentSession {
    public var isAutomaticallyWaitingForNativeReply: Bool {
        guard !isSending, let latest = latestComparisonAttempt else { return false }
        let attempt = recoverableDotsAttempt() ?? recoverableWabiAttempt() ?? recoverableMuseAttempt() ??
            recoverableClaudeAttempt() ?? recoverableGrokAttempt() ?? recoverableChatGPTAttempt()
        return attempt?.id == latest.id
    }

    public var pendingNativeAttempt: WebSendAttempt? {
        guard provider.usesNativeConversation, let attempt = latestComparisonAttempt,
              [.preparing, .attempting, .waiting, .uncertain].contains(attempt.status),
              !snapshot.messages.contains(where: { $0.id == (attempt.messageID ?? attempt.id.uuidString) }) else { return nil }
        return attempt
    }

    func recordDotsReceipt(_ receipt: DotsReplyReceipt, attemptID: UUID) throws {
        guard provider == .dotsApp, !storageFailed,
              let index = state.attempts.firstIndex(where: { $0.id == attemptID }),
              state.attempts[index].status == .attempting,
              state.attempts[index].comparisonID == receipt.comparisonID,
              state.attempts[index].dotsReplyReceipt == nil, receipt.version == 1,
              !receipt.title.isEmpty, !receipt.prompt.isEmpty else {
            throw WebSessionFailure.notSent("The Dot request could not be saved. Nothing was sent.")
        }
        state.attempts[index].dotsReplyReceipt = receipt
        try save()
    }

    func recordWabiReceipt(_ receipt: WabiReplyReceipt, attemptID: UUID) throws {
        guard provider == .wabi, !storageFailed,
              let index = state.attempts.firstIndex(where: { $0.id == attemptID }),
              state.attempts[index].status == .attempting,
              state.attempts[index].comparisonID == receipt.comparisonID,
              state.attempts[index].wabiReplyReceipt == nil,
              receipt.version == 1, WabiThread.isValid(receipt.url), !receipt.prompt.isEmpty else {
            throw WebSessionFailure.notSent("The Wabi request could not be saved. Nothing was sent.")
        }
        state.attempts[index].wabiReplyReceipt = receipt
        try save()
    }

    func recordMuseReceipt(_ receipt: MuseReplyReceipt, attemptID: UUID) throws {
        guard provider == .museApp, !storageFailed,
              let index = state.attempts.firstIndex(where: { $0.id == attemptID }),
              state.attempts[index].status == .attempting,
              state.attempts[index].comparisonID == receipt.comparisonID,
              state.attempts[index].museReplyReceipt == nil, receipt.requestID == attemptID,
              receipt.version == 1, !receipt.prompt.isEmpty else {
            throw WebSessionFailure.notSent("The Muse request could not be saved. Nothing was sent.")
        }
        state.attempts[index].museReplyReceipt = receipt
        try save()
    }

    func recordClaudeReceipt(_ receipt: ClaudeReplyReceipt, attemptID: UUID) throws {
        guard provider == .claudeApp, !storageFailed,
              let index = state.attempts.firstIndex(where: { $0.id == attemptID }),
              state.attempts[index].status == .attempting,
              state.attempts[index].comparisonID == receipt.comparisonID,
              state.attempts[index].claudeReplyReceipt == nil, receipt.version == 1,
              receipt.initialURL == nil || receipt.initialURL.map(ClaudeChatURL.isChat) == true,
              !receipt.prompt.isEmpty else {
            throw WebSessionFailure.notSent("The Claude request could not be saved. Nothing was sent.")
        }
        state.attempts[index].claudeReplyReceipt = receipt
        state.attempts[index].conversationURL = receipt.initialURL
        try save()
    }

    func recordGrokReceipt(_ receipt: GrokReplyReceipt, attemptID: UUID) throws {
        guard provider == .grokBotApp, !storageFailed,
              let index = state.attempts.firstIndex(where: { $0.id == attemptID }),
              state.attempts[index].status == .attempting,
              state.attempts[index].comparisonID == receipt.comparisonID,
              state.attempts[index].grokReplyReceipt == nil, receipt.version == 1,
              state.desktopConversation?.name == receipt.bot, !receipt.bot.isEmpty,
              receipt.prompt == state.attempts[index].text, !receipt.anchor.digests.isEmpty else {
            throw WebSessionFailure.notSent("The Grok Bot request could not be saved. Nothing was sent.")
        }
        state.attempts[index].grokReplyReceipt = receipt
        try save()
    }

    func recordChatGPTReceipt(_ receipt: ChatGPTReplyReceipt, attemptID: UUID) throws {
        guard provider == .chatgptApp, !storageFailed,
              let index = state.attempts.firstIndex(where: { $0.id == attemptID }),
              state.attempts[index].status == .attempting,
              state.attempts[index].comparisonID == receipt.comparisonID,
              state.attempts[index].chatgptReplyReceipt == nil, receipt.version == 1,
              let binding = try state.chatgptBinding(for: receipt.comparisonID, kind: .chatgpt),
              binding.firstPrompt == receipt.firstPrompt, !receipt.prompt.isEmpty,
              receipt.initialTitle == nil || [binding.title, binding.fallbackTitle].contains(receipt.initialTitle) else {
            throw WebSessionFailure.notSent("The ChatGPT request could not be saved. Nothing was sent.")
        }
        state.attempts[index].chatgptReplyReceipt = receipt
        try save()
    }

    private func recoverableDotsAttempt() -> WebSendAttempt? {
        guard provider == .dotsApp, connected, isEnabled, !fixture, !storageFailed, !shuttingDown else { return nil }
        let pending = state.attempts.filter { $0.status.isUnresolved }
        // A shared Dot cannot safely attribute a reply if old state contains
        // more than one unresolved request, even if only one has a receipt.
        guard pending.count == 1, let attempt = pending.first else { return nil }
        guard [.waiting, .uncertain].contains(attempt.status), attempt.messageID == attempt.id.uuidString,
              let comparison = attempt.comparisonID, let receipt = attempt.dotsReplyReceipt,
              receipt.version == 1, receipt.automaticRecovery, receipt.comparisonID == comparison,
              let binding = state.chatgptConversations[comparison.uuidString], binding.kind == .dots,
              binding.comparisonID == comparison, binding.title == receipt.title,
              let messages = state.localConversations[comparison.uuidString],
              messages.last == WebPageMessage(id: attempt.id.uuidString, role: "user", text: attempt.text),
              !messages.contains(where: { $0.id == "native-reply-\(attempt.id.uuidString)" }),
              receipt.prompt == attempt.text || receipt.prompt == binding.firstMessage(attempt.text) else { return nil }
        return attempt
    }

    func stopNativeRecovery() {
        nativeRecoveryGeneration = UUID()
        nativeRecoveryPoll?.cancel()
        nativeRecoveryPoll = nil
    }

    func startNativeRecoveryIfNeeded() {
        guard nativeRecoveryPoll == nil, hasRecoverableNativeAttempt else { return }
        let generation = UUID()
        nativeRecoveryGeneration = generation
        nativeRecoveryPoll = Task { [weak self] in
            while !Task.isCancelled {
                guard await self?.reconcileNativeReplyOnce() == true else { break }
                do { try await Task.sleep(for: .seconds(10)) } catch { break }
            }
            guard let self, self.nativeRecoveryGeneration == generation else { return }
            self.nativeRecoveryPoll = nil
        }
    }

    private var hasRecoverableNativeAttempt: Bool {
        switch provider {
        case .dotsApp: recoverableDotsAttempt() != nil
        case .wabi: recoverableWabiAttempt() != nil
        case .museApp: recoverableMuseAttempt() != nil
        case .claudeApp: recoverableClaudeAttempt() != nil
        case .grokBotApp: recoverableGrokAttempt() != nil
        case .chatgptApp: recoverableChatGPTAttempt() != nil
        default: false
        }
    }

    private func reconcileNativeReplyOnce() async -> Bool {
        switch provider {
        case .dotsApp: await reconcileDotsReplyOnce()
        case .wabi: await reconcileWabiReplyOnce()
        case .museApp: await reconcileMuseReplyOnce()
        case .claudeApp: await reconcileClaudeReplyOnce()
        case .grokBotApp: await reconcileGrokReplyOnce()
        case .chatgptApp: await reconcileChatGPTReplyOnce()
        default: false
        }
    }

    private func recoverableWabiAttempt() -> WebSendAttempt? {
        guard provider == .wabi, connected, isEnabled, !fixture, !storageFailed, !shuttingDown else { return nil }
        let pending = state.attempts.filter { $0.status.isUnresolved }
        guard pending.count == 1, let attempt = pending.first,
              [.waiting, .uncertain].contains(attempt.status),
              let comparison = attempt.comparisonID, let receipt = attempt.wabiReplyReceipt,
              receipt.version == 1, receipt.automaticRecovery, receipt.comparisonID == comparison,
              receipt.prompt == attempt.text, WabiThread.isValid(receipt.url),
              (try? state.wabiConversation(for: comparison)) == receipt.url else { return nil }
        let messages = state.localConversations[comparison.uuidString] ?? []
        let outgoing = WebPageMessage(id: attempt.id.uuidString, role: "user", text: attempt.text)
        let confirmed = attempt.messageID == attempt.id.uuidString && messages.last == outgoing
        // The persisted pre-send receipt can also prove a previously
        // unconfirmed send, but only by matching the exact outgoing and reply
        // in the saved thread. A later attempt blocks attribution unless it
        // was never submitted, and an existing outgoing ID also blocks it.
        let laterAttempts = state.attempts.prefix { $0.id != attempt.id }.filter { $0.comparisonID == comparison }
        let awaitingProof = attempt.status == .uncertain && attempt.messageID == nil &&
            laterAttempts.allSatisfy { [.preparing, .notSent].contains($0.status) } &&
            !messages.contains(where: { $0.id == outgoing.id })
        guard (confirmed || awaitingProof),
              !messages.contains(where: { $0.id == "native-reply-\(attempt.id.uuidString)" }) else { return nil }
        return attempt
    }

    func reconcileWabiReplyOnce() async -> Bool {
        guard let attempt = recoverableWabiAttempt(), let receipt = attempt.wabiReplyReceipt else { return false }
        guard !isSending, !loading, !refreshing else { return true }
        refreshDesktopInstallation()
        guard desktopInstallation.isRunning else { return true }
        let originalMessages = state.localConversations[receipt.comparisonID.uuidString] ?? []
        let priorMessages = attempt.messageID == nil ? originalMessages : Array(originalMessages.dropLast())
        let converted = priorMessages.compactMap { message -> WabiAppMessage? in
            guard let role = WabiAppMessage.Role(rawValue: message.role) else { return nil }
            return WabiAppMessage(role: role, text: message.text)
        }
        let knownHistory = converted.count == priorMessages.count ? converted : nil
        do {
            let result = try await wabiApp.recoverReply(receipt, knownHistory: knownHistory)
            try Task.checkCancellation()
            guard let result, let current = recoverableWabiAttempt(), current.id == attempt.id,
                  current.wabiReplyReceipt == receipt,
                  (state.localConversations[receipt.comparisonID.uuidString] ?? []) == originalMessages else { return recoverableWabiAttempt() != nil }
            try finishRecoveredNativeReply(result, attempt: attempt, comparison: receipt.comparisonID, allowUnconfirmedWabi: attempt.messageID == nil)
        } catch is CancellationError { return false }
        catch {
            if storageFailed { self.error = "Could not save the Wabi reply. Repair storage before continuing." }
        }
        return recoverableWabiAttempt() != nil
    }

    private func recoverableMuseAttempt() -> WebSendAttempt? {
        guard provider == .museApp, connected, isEnabled, !fixture, !storageFailed, !shuttingDown else { return nil }
        let pending = state.attempts.filter { $0.status.isUnresolved }
        guard pending.count == 1, let attempt = pending.first,
              [.waiting, .uncertain].contains(attempt.status), attempt.messageID == attempt.id.uuidString,
              let comparison = attempt.comparisonID, let receipt = attempt.museReplyReceipt,
              receipt.version == 1, receipt.automaticRecovery, receipt.comparisonID == comparison,
              receipt.requestID == attempt.id,
              let binding = try? state.museAppBinding(for: comparison), let threadID = binding.threadID,
              receipt.initialThreadID == nil || receipt.initialThreadID == threadID,
              binding.url == attempt.conversationURL,
              receipt.prompt == (receipt.initialThreadID == nil ? MuseAppConversation.firstPrompt(attempt.text, requestID: attempt.id) : attempt.text),
              let messages = state.localConversations[comparison.uuidString],
              messages.last == WebPageMessage(id: attempt.id.uuidString, role: "user", text: attempt.text),
              !messages.contains(where: { $0.id == "native-reply-\(attempt.id.uuidString)" }) else { return nil }
        return attempt
    }

    func reconcileMuseReplyOnce() async -> Bool {
        guard let attempt = recoverableMuseAttempt(), let receipt = attempt.museReplyReceipt,
              let binding = try? state.museAppBinding(for: receipt.comparisonID) else { return false }
        guard !isSending, !loading, !refreshing else { return true }
        refreshDesktopInstallation()
        guard desktopInstallation.isRunning else { return true }
        do {
            let result = try await museApp.recoverReply(receipt, binding: binding)
            try Task.checkCancellation()
            guard let result, let current = recoverableMuseAttempt(), current.id == attempt.id,
                  current.museReplyReceipt == receipt,
                  (try? state.museAppBinding(for: receipt.comparisonID)) == binding else { return recoverableMuseAttempt() != nil }
            try finishRecoveredNativeReply(result, attempt: attempt, comparison: receipt.comparisonID)
        } catch is CancellationError { return false }
        catch {
            if storageFailed { self.error = "Could not save the Muse reply. Repair storage before continuing." }
        }
        return recoverableMuseAttempt() != nil
    }

    private func recoverableClaudeAttempt() -> WebSendAttempt? {
        guard provider == .claudeApp, connected, isEnabled, !fixture, !storageFailed, !shuttingDown else { return nil }
        let pending = state.attempts.filter { $0.status.isUnresolved }
        guard pending.count == 1, let attempt = pending.first,
              [.waiting, .uncertain].contains(attempt.status), attempt.messageID == attempt.id.uuidString,
              let comparison = attempt.comparisonID, let receipt = attempt.claudeReplyReceipt,
              receipt.version == 1, receipt.automaticRecovery, receipt.comparisonID == comparison,
              let binding = try? state.claudeBinding(for: comparison), let url = binding.url, ClaudeChatURL.isChat(url),
              attempt.conversationURL == url, receipt.initialURL == nil || receipt.initialURL == url,
              let firstPrompt = binding.firstPrompt, firstPrompt.hasPrefix("[msgblast comparison \(comparison.uuidString)]\n\n"),
              receipt.prompt == (receipt.initialURL == nil ? binding.firstMessage(attempt.text) : attempt.text),
              let messages = state.localConversations[comparison.uuidString],
              messages.last == WebPageMessage(id: attempt.id.uuidString, role: "user", text: attempt.text),
              !messages.contains(where: { $0.id == "native-reply-\(attempt.id.uuidString)" }) else { return nil }
        return attempt
    }

    func reconcileClaudeReplyOnce() async -> Bool {
        guard let attempt = recoverableClaudeAttempt(), let receipt = attempt.claudeReplyReceipt,
              let binding = try? state.claudeBinding(for: receipt.comparisonID) else { return false }
        guard !isSending, !loading, !refreshing else { return true }
        refreshDesktopInstallation()
        guard desktopInstallation.isRunning else { return true }
        do {
            let result = try await claudeApp.recoverReply(receipt, binding: binding)
            try Task.checkCancellation()
            guard let result, let current = recoverableClaudeAttempt(), current.id == attempt.id,
                  current.claudeReplyReceipt == receipt,
                  (try? state.claudeBinding(for: receipt.comparisonID)) == binding else { return recoverableClaudeAttempt() != nil }
            try finishRecoveredNativeReply(result, attempt: attempt, comparison: receipt.comparisonID)
        } catch is CancellationError { return false }
        catch {
            if storageFailed { self.error = "Could not save the Claude reply. Repair storage before continuing." }
        }
        return recoverableClaudeAttempt() != nil
    }

    private func recoverableGrokAttempt() -> WebSendAttempt? {
        guard provider == .grokBotApp, connected, isEnabled, !fixture, !storageFailed, !shuttingDown else { return nil }
        let pending = state.attempts.filter { $0.status.isUnresolved }
        guard pending.count == 1, let attempt = pending.first,
              [.waiting, .uncertain].contains(attempt.status), attempt.messageID == attempt.id.uuidString,
              let comparison = attempt.comparisonID, let receipt = attempt.grokReplyReceipt,
              receipt.version == 1, receipt.automaticRecovery, receipt.comparisonID == comparison,
              receipt.bot == state.desktopConversation?.name, receipt.prompt == attempt.text,
              let messages = state.localConversations[comparison.uuidString],
              messages.last == WebPageMessage(id: attempt.id.uuidString, role: "user", text: attempt.text),
              !messages.contains(where: { $0.id == "native-reply-\(attempt.id.uuidString)" }) else { return nil }
        return attempt
    }

    func reconcileGrokReplyOnce() async -> Bool {
        guard let attempt = recoverableGrokAttempt(), let receipt = attempt.grokReplyReceipt else { return false }
        guard !isSending, !loading, !refreshing else { return true }
        refreshDesktopInstallation()
        guard desktopInstallation.isRunning else { return true }
        do {
            let result = try await desktopDriver.recoverGrokReply(receipt)
            try Task.checkCancellation()
            guard let result, let current = recoverableGrokAttempt(), current.id == attempt.id,
                  current.grokReplyReceipt == receipt else { return recoverableGrokAttempt() != nil }
            try finishRecoveredNativeReply(result, attempt: attempt, comparison: receipt.comparisonID)
        } catch is CancellationError { return false }
        catch {
            if storageFailed { self.error = "Could not save the Grok Bot reply. Repair storage before continuing." }
        }
        return recoverableGrokAttempt() != nil
    }

    private func recoverableChatGPTAttempt() -> WebSendAttempt? {
        guard provider == .chatgptApp, connected, isEnabled, !fixture, !storageFailed, !shuttingDown else { return nil }
        let pending = state.attempts.filter { $0.status.isUnresolved }
        guard pending.count == 1, let attempt = pending.first,
              [.waiting, .uncertain].contains(attempt.status), attempt.messageID == attempt.id.uuidString,
              let comparison = attempt.comparisonID, let receipt = attempt.chatgptReplyReceipt,
              receipt.version == 1, receipt.automaticRecovery, receipt.comparisonID == comparison,
              let binding = try? state.chatgptBinding(for: comparison, kind: .chatgpt),
              binding.firstPrompt == receipt.firstPrompt,
              receipt.initialTitle == nil || [binding.title, binding.fallbackTitle].contains(receipt.initialTitle),
              receipt.prompt == (receipt.initialTitle == nil ? binding.firstMessage(attempt.text) : attempt.text),
              let messages = state.localConversations[comparison.uuidString],
              messages.last == WebPageMessage(id: attempt.id.uuidString, role: "user", text: attempt.text),
              !messages.contains(where: { $0.id == "native-reply-\(attempt.id.uuidString)" }) else { return nil }
        return attempt
    }

    func reconcileChatGPTReplyOnce() async -> Bool {
        guard let attempt = recoverableChatGPTAttempt(), let receipt = attempt.chatgptReplyReceipt,
              let binding = try? state.chatgptBinding(for: receipt.comparisonID, kind: .chatgpt) else { return false }
        guard !isSending, !loading, !refreshing else { return true }
        refreshDesktopInstallation()
        guard desktopInstallation.isRunning else { return true }
        do {
            let result = try await chatgptApp.recoverChatGPTReply(receipt)
            try Task.checkCancellation()
            guard let result, let current = recoverableChatGPTAttempt(), current.id == attempt.id,
                  current.chatgptReplyReceipt == receipt,
                  (try? state.chatgptBinding(for: receipt.comparisonID, kind: .chatgpt)) == binding else { return recoverableChatGPTAttempt() != nil }
            var saved = binding
            if saved.title == nil { saved.title = saved.dedicatedTitle; saved.fallbackTitle = result.title }
            try finishRecoveredNativeReply(result.answer, attempt: attempt, comparison: receipt.comparisonID, chatgptBinding: saved)
        } catch is CancellationError { return false }
        catch {
            if storageFailed { self.error = "Could not save the ChatGPT reply. Repair storage before continuing." }
        }
        return recoverableChatGPTAttempt() != nil
    }

    func consumeNativeDraftIfUnchanged(_ attempt: WebSendAttempt, comparison: UUID) {
        let key = comparison.uuidString
        guard let revision = attempt.nativeDraftRevision,
              state.localDraftRevisions[key] == revision,
              state.localDrafts[key] == attempt.text,
              state.comparisonID != comparison || state.draft == attempt.text else { return }
        state.localDrafts[key] = ""
        state.localDraftRevisions[key] = UUID()
        if state.comparisonID == comparison { state.draft = "" }
    }

    private func finishRecoveredNativeReply(_ result: String, attempt: WebSendAttempt, comparison: UUID, chatgptBinding: ChatGPTConversationBinding? = nil, allowUnconfirmedWabi: Bool = false) throws {
        guard let index = state.attempts.firstIndex(where: { $0.id == attempt.id }) else { return }
        let key = comparison.uuidString
        var messages = state.localConversations[key] ?? []
        let outgoing = WebPageMessage(id: attempt.id.uuidString, role: "user", text: attempt.text)
        let reply = WebPageMessage(id: "native-reply-\(attempt.id.uuidString)", role: "assistant", text: result)
        guard !messages.contains(where: { $0.id == reply.id }) else { return }
        if messages.last != outgoing {
            guard allowUnconfirmedWabi, provider == .wabi, attempt.messageID == nil,
                  !messages.contains(where: { $0.id == outgoing.id }) else { return }
            messages.append(outgoing)
        }
        messages.append(reply)
        let previous = state
        if let chatgptBinding { try state.recordChatGPTBinding(chatgptBinding) }
        state.localConversations[key] = messages
        consumeNativeDraftIfUnchanged(attempt, comparison: comparison)
        clearRecoveredAttemptReceipts(at: index, allowUnconfirmedWabi: allowUnconfirmedWabi, attemptID: attempt.id)
        do { try save() } catch { state = previous; throw error }
        if error == attempt.detail { error = nil }
        updateNativeSnapshot()
        schedulePostRecoveryRefresh(comparison: comparison)
    }

    private func clearRecoveredAttemptReceipts(at index: Int, allowUnconfirmedWabi: Bool, attemptID: UUID) {
        state.attempts[index].status = .observed
        if allowUnconfirmedWabi { state.attempts[index].messageID = attemptID.uuidString }
        state.attempts[index].detail = "Reply observed in the app conversation."
        state.attempts[index].dotsReplyReceipt = nil
        state.attempts[index].wabiReplyReceipt = nil
        state.attempts[index].museReplyReceipt = nil
        state.attempts[index].claudeReplyReceipt = nil
        state.attempts[index].grokReplyReceipt = nil
        state.attempts[index].chatgptReplyReceipt = nil
    }

    private func schedulePostRecoveryRefresh(comparison: UUID) {
        if provider == .dotsApp {
            Task { await refresh() }
        } else if Set<WebProvider>([.wabi, .museApp, .claudeApp, .grokBotApp, .chatgptApp]).contains(provider) {
            Task { await refreshAppAfterRecovery(comparison: comparison) }
        }
    }

    private func refreshAppAfterRecovery(comparison: UUID) async {
        guard !shuttingDown, isEnabled, connected, state.comparisonID == comparison,
              !isSending, !refreshing, !loading else { return }
        refreshing = true
        defer { refreshing = false }
        let grokBinding = provider == .grokBotApp ? state.desktopConversation : nil
        do {
            guard try await checkCurrentWindowAfterRecovery(grokBinding: grokBinding) else { return }
            guard canApplyPostRecoveryStatus(comparison: comparison, grokBinding: grokBinding) else { return }
            desktopConnection.markReady(status: recoveryReadyStatus())
        } catch {
            guard canApplyPostRecoveryStatus(comparison: comparison, grokBinding: grokBinding) else { return }
            desktopCheckFailed(error)
        }
        updateNativeSnapshot()
    }

    private func checkCurrentWindowAfterRecovery(grokBinding: DesktopConversationBinding?) async throws -> Bool {
        // The ordinary app refresh may navigate. Check only the current
        // window here; a later explicit send can reopen the saved chat.
        switch provider {
        case .wabi: try await wabiApp.checkAvailable()
        case .museApp: try await museApp.checkAvailable()
        case .claudeApp: try await claudeApp.checkAvailable()
        case .chatgptApp: try await chatgptApp.checkAvailable(kind: .chatgpt)
        case .grokBotApp:
            guard let binding = grokBinding else { return false }
            try await desktopDriver.checkGrokBot(named: binding.name)
        default: return false
        }
        return true
    }

    private func canApplyPostRecoveryStatus(comparison: UUID, grokBinding: DesktopConversationBinding?) -> Bool {
        !shuttingDown && state.comparisonID == comparison && (provider != .grokBotApp || state.desktopConversation == grokBinding)
    }

    private func recoveryReadyStatus() -> String {
        switch provider {
        case .wabi: "Dedicated Wabi chat ready"
        case .museApp: "Muse side chat ready"
        case .grokBotApp: "Connected to \(state.desktopConversation?.name ?? "Grok Bot")"
        case .chatgptApp: "ChatGPT ready"
        default: "Claude ready"
        }
    }

    // A single poll never opens or switches a provider conversation. A nil
    // result or ambiguous observation leaves the original request unresolved.
    func reconcileDotsReplyOnce() async -> Bool {
        guard let attempt = recoverableDotsAttempt(), let receipt = attempt.dotsReplyReceipt else { return false }
        guard !isSending, !loading, !refreshing else { return true }
        refreshDesktopInstallation()
        guard desktopInstallation.isRunning else { return true }
        do {
            let result = try await chatgptApp.recoverDotsReply(receipt, refreshUnreadReply: { [weak self] target, count in
                guard let self, try await self.reserveDotsRefresh(attemptID: attempt.id, receipt: receipt, count: count) else { return nil }
                let focus = try await self.desktopDriver.beginReplyRefresh(target, session: "msgblast-dot-recovery-\(UUID())", onRestoreFailure: { [weak self] detail in
                    await MainActor.run { self?.error = detail }
                })
                if focus == nil { try await self.undoDotsRefreshReservation(attemptID: attempt.id, count: count) }
                return focus
            })
            try Task.checkCancellation()
            guard let result, let current = recoverableDotsAttempt(), current.id == attempt.id,
                  var currentReceipt = current.dotsReplyReceipt else { return recoverableDotsAttempt() != nil }
            var expectedReceipt = receipt
            currentReceipt.refreshedUnreadCount = nil; expectedReceipt.refreshedUnreadCount = nil
            guard currentReceipt == expectedReceipt else { return recoverableDotsAttempt() != nil }
            try finishRecoveredNativeReply(result, attempt: attempt, comparison: receipt.comparisonID)
        } catch is CancellationError { return false }
        catch {
            // Closed apps, transient reads, or changed conversations never
            // cause navigation, resending, or attribution to a different chat.
            if storageFailed { self.error = "Could not save the Dot reply. Repair storage before continuing." }
        }
        return recoverableDotsAttempt() != nil
    }

    private func reserveDotsRefresh(attemptID: UUID, receipt: DotsReplyReceipt, count: Int) throws -> Bool {
        guard let attempt = recoverableDotsAttempt(), attempt.id == attemptID,
              let index = state.attempts.firstIndex(where: { $0.id == attemptID }),
              state.attempts[index].dotsReplyReceipt == receipt,
              count != receipt.initialUnreadCount, count != receipt.refreshedUnreadCount else { return false }
        state.attempts[index].dotsReplyReceipt?.refreshedUnreadCount = count
        try save()
        return true
    }

    private func undoDotsRefreshReservation(attemptID: UUID, count: Int) throws {
        guard let index = state.attempts.firstIndex(where: { $0.id == attemptID }),
              state.attempts[index].status.isUnresolved,
              state.attempts[index].dotsReplyReceipt?.refreshedUnreadCount == count else { return }
        state.attempts[index].dotsReplyReceipt?.refreshedUnreadCount = nil
        try save()
    }

    func recordMuseAppCandidate(_ url: URL, comparisonID: UUID, attemptID: UUID) throws {
        guard !storageFailed, MuseSideChatBinding.threadID(in: url) != nil,
              let index = state.attempts.firstIndex(where: { $0.id == attemptID }),
              state.attempts[index].comparisonID == comparisonID,
              state.attempts[index].recoveryConversationURL == nil || state.attempts[index].recoveryConversationURL == url else {
            throw WebSessionFailure.notSent("Muse's pending side-chat address could not be saved. Review Muse before continuing.")
        }
        state.attempts[index].recoveryConversationURL = url
        try save()
    }

    func recordMuseAppSubmission(_ binding: MuseSideChatBinding, attemptID: UUID) throws {
        guard !storageFailed, let index = state.attempts.firstIndex(where: { $0.id == attemptID }),
              state.attempts[index].comparisonID == binding.comparisonID else {
            throw WebSessionFailure.notSent("Muse's side-chat receipt could not be saved. Review Muse before continuing.")
        }
        try state.recordMuseAppBinding(binding)
        state.attempts[index].conversationURL = binding.url
        state.attempts[index].recoveryConversationURL = nil
        try save()
    }
}
