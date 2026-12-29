import Foundation

@MainActor
extension WebAgentSession {
    var defaultDesktopConversation: DesktopConversationBinding? {
        guard provider.isAvailableInBuild, let app = provider.desktopApp, app != .grokBot else { return nil }
        return .init(name: app.name)
    }

    public var canSubmitNativePrompt: Bool {
        guard isEnabled, !storageFailed, !loading, !isSending, !shuttingDown,
              !hasUntrackedDesktopHistory(for: state.comparisonID) else { return false }
        return snapshot.ready || (provider.desktopApp != nil && desktopInstallation.isInstalled &&
            (state.desktopConversation != nil || defaultDesktopConversation != nil) &&
            !hasIncompleteNativeRequest(for: state.comparisonID))
    }

    func desktopCheckFailed(_ error: Error) {
        desktopConnection.markFailed(error.localizedDescription)
    }

    public var desktopRecoveryMessage: String? {
        guard let app = provider.desktopApp, isEnabled, !desktopReady else { return nil }
        if !desktopInstallation.isInstalled { return "Install \(app.name) to continue." }
        if isAutomaticallyWaitingForNativeReply, error == latestComparisonAttempt?.detail { return nil }
        if let error, !error.isEmpty { return error }
        if let desktopCheckFailure, !desktopCheckFailure.isEmpty { return desktopCheckFailure }
        // A saved chat reconnects during the next explicit send. Only an
        // observed failure needs a recovery action; stale readiness is normal.
        return nil
    }

    public var geminiPreferences: GeminiPreferences {
        state.comparisonID.flatMap { state.geminiComparisonPreferences[$0.uuidString] } ?? state.geminiPreferences
    }

    public var geminiModeLocked: Bool {
        state.comparisonID.flatMap { state.geminiConversations[$0.uuidString]?.firstPrompt } != nil
    }

    public func configureGemini(_ preferences: GeminiPreferences) async {
        guard provider == .geminiApp, provider.isAvailableInBuild, !loading, !isSending, !storageFailed, !shuttingDown else { return }
        guard !geminiModeLocked || preferences.mode == geminiPreferences.mode else { return }
        guard !hasIncompleteNativeRequest(for: state.comparisonID) else { return }
        setLoading(true); desktopConnection.beginChecking(status: desktopStatus)
        defer { setLoading(false); desktopConnection.finishChecking(); updateNativeSnapshot() }
        do {
            try await waitForDesktopRefresh()
            try await prepareGemini(preferences)
            desktopConnection.markReady(status: "Gemini ready · \(geminiPreferences.mode.name) · background input"); error = nil
        } catch { self.error = error.localizedDescription; desktopCheckFailed(error) }
    }

    func prepareGemini(_ desired: GeminiPreferences? = nil) async throws {
        let comparison = state.comparisonID
        let binding = try comparison.flatMap { try state.geminiBinding(for: $0) }
        guard binding != nil || comparison.flatMap({ state.localConversations[$0.uuidString] })?.isEmpty != false else {
            throw WebSessionFailure.notReady("This comparison has Gemini history without a tracked conversation. Start a new comparison; its history was preserved.")
        }
        let requested = desired ?? geminiPreferences
        let result = try await resolveGeminiPreparation(binding: binding, requested: requested, comparison: comparison)
        guard state.comparisonID == comparison, !shuttingDown else { throw CancellationError() }
        if let comparison { state.geminiComparisonPreferences[comparison.uuidString] = result.0 }
        else { state.geminiPreferences = result.0 }
        geminiOptions = result.1
        geminiConfigurationError = nil
        try save()
    }

    private func resolveGeminiPreparation(
        binding: GeminiConversationBinding?,
        requested: GeminiPreferences,
        comparison: UUID?
    ) async throws -> (GeminiPreferences, GeminiOptions) {
        if fixture {
            let models = requested.mode == .chat
                ? ["3.5 Flash-Lite, Fastest answers", "3.8 Flash, All-around help", "3.1 Pro, Advanced reasoning", "4 Argon, Complex tasks"]
                : ["3.8 Flash, All-around help", "4 Argon, Complex tasks"]
            var selected = requested
            selected.model = selected.model ?? models[0]
            let levels = requested.mode == .chat && selected.model == "4 Argon, Complex tasks" ? ["Low, Quick and efficient", "Medium, Balanced depth", "High, Extra thorough"] : []
            selected.thinking = levels.isEmpty ? nil : selected.thinking ?? levels[0]
            return (selected, .init(models: models, thinkingLevels: levels))
        }
        do { return try await geminiApp.prepare(binding: binding, preferences: requested) }
        catch let problem as GeminiSelectionError {
            guard state.comparisonID == comparison else { throw CancellationError() }
            geminiOptions = problem.options
            geminiConfigurationError = problem.localizedDescription
            throw problem
        }
    }

    public var desktopConnectionConfirmation: String? {
        guard isReadyForOnboarding, desktopReady, let app = provider.desktopApp, let binding = state.desktopConversation else { return nil }
        switch app {
        case .dots: return "Your comparisons continue your existing dot in the ChatGPT Mac app. This check didn’t send a message."
        case .chatgpt, .claude: return "Each comparison gets its own \(app.name) chat. msgblast opens the installed app when a conversation starts. This check didn’t send a message."
        case .gemini: return "Each comparison gets its own Gemini conversation. Choose Chat or Task, model, and available thinking level here. This check didn’t send a message."
        case .wabi: return "Your first prompt in a new comparison starts a dedicated AI chat in Wabi. Follow-ups stay in that chat. This check didn’t send a message."
        case .grokBot: return "Messages go to “\(binding.name)” in Grok Bot, using that bot’s existing chat. No message was sent."
        case .muse: return "Your first prompt in a new comparison starts a new side chat in Muse. This check didn’t send a message."
        }
    }

    public func refreshGrokBots(activateIfNeeded: Bool = false) async {
        guard provider == .grokBotApp, !loading, !isSending, !shuttingDown, !storageFailed else { return }
        refreshDesktopInstallation()
        guard desktopInstallation.isRunning else { grokBotNames = []; return }
        setLoading(true)
        defer { setLoading(false); desktopConnection.finishChecking(); updateNativeSnapshot() }
        // A restart can invalidate discovery while the saved bot is checked.
        // Re-read the new process once; never restore its predecessor's list.
        for _ in 0..<2 {
            if await attemptRefreshGrokBots(activateIfNeeded: activateIfNeeded) { return }
        }
        grokBotNames = []
        desktopConnection.invalidateReadiness()
        desktopConnection.updateStatusPreservingFailure("Grok Bot changed while connecting. Try connecting again.")
    }

    private func attemptRefreshGrokBots(activateIfNeeded: Bool) async -> Bool {
        refreshDesktopInstallation()
        guard desktopInstallation.isRunning, !shuttingDown, !Task.isCancelled else { return true }
        let installation = desktopInstallation
        desktopConnection.invalidateReadiness()
        desktopConnection.updateStatusPreservingFailure("Finding your bots…")
        updateNativeSnapshot()
        do {
            try await waitForDesktopRefresh()
            let names = fixture ? ["Demo Bot", "Research Bot", "Writing Bot"] : try await DesktopAppWorkflow.connection(.grokBot, driver: activateIfNeeded ? desktopDriver : nil) {
                try await self.desktopDriver.availableGrokBots()
            }
            refreshDesktopInstallation()
            guard desktopInstallation == installation else { return false }
            guard !shuttingDown, !Task.isCancelled else { return true }
            grokBotNames = names
            desktopConnection.updateStatusPreservingFailure("Choose a bot to start chatting.")
            if let name = state.desktopConversation?.name, grokBotNames.contains(name), isEnabled {
                connected = true
                await refreshDesktop(duringConnection: true)
            }
            refreshDesktopInstallation()
            return desktopInstallation == installation
        } catch {
            refreshDesktopInstallation()
            if desktopInstallation != installation, !shuttingDown, !Task.isCancelled { return false }
            grokBotNames = []
            desktopCheckFailed(error)
            return true
        }
    }

    private func waitForDesktopRefresh() async throws {
        while refreshing && !shuttingDown { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
        guard !shuttingDown else { throw CancellationError() }
    }

    public func refreshDesktopInstallation() {
        guard let app = provider.desktopApp else { return }
        let fresh = desktopApps.inspect(app)
        let changed = fresh != desktopInstallation
        if changed { desktopConnection.invalidateReadiness(); grokBotNames = [] }
        desktopInstallation = fresh
        if !fresh.isInstalled { desktopConnection.updateStatusPreservingFailure("Install \(app.name) on this Mac to connect.") }
        else if !fresh.isRunning { desktopConnection.updateStatusPreservingFailure(app == .grokBot ? "Open Grok Bot and sign in to choose your bot." : "Open \(app.name) and sign in, then check the connection.") }
        else if !desktopReady && (changed || desktopStatus.isEmpty) { desktopConnection.updateStatusPreservingFailure("Check the connection to get ready for your first prompt.") }
        updateNativeSnapshot()
    }

    public func openDesktopApp() async {
        guard provider.desktopApp != nil, !loading, !isSending else { return }
        refreshDesktopInstallation()
        guard let url = desktopInstallation.url else { return }
        setLoading(true)
        defer { setLoading(false) }
        do { try await desktopApps.open(url, true); refreshDesktopInstallation() }
        catch { desktopCheckFailed(error); self.error = error.localizedDescription }
    }

    /// An explicit Connect may reopen a closed window; passive refreshes never do.
    public func prepareDesktopConnection() async -> Bool {
        do {
            try await launchDesktopAppForConversation()
            return true
        } catch is CancellationError { return false }
        catch {
            desktopCheckFailed(error)
            self.error = error.localizedDescription
            updateNativeSnapshot()
            return false
        }
    }

    /// A background open captures msgblast's window first, so ChatGPT's self-activation can be handed back to it.
    /// `check` runs again after that capture, so a comparison change or shutdown during it opens nothing.
    private func openDesktopApp(_ url: URL, activates: Bool, check: @escaping () throws -> Void) async throws {
        guard !activates else { return try await desktopApps.open(url, true) }
        try await handBackHost.whileOpening {
            try check()
            try await desktopApps.open(url, false)
        }
    }

    func launchDesktopAppForConversation() async throws {
        guard let app = provider.desktopApp else { return }
        try Task.checkCancellation()
        guard isEnabled, !storageFailed, !shuttingDown else { throw CancellationError() }
        guard !loading else { throw WebSessionFailure.notReady("Wait for the app connection check to finish before starting a conversation.") }
        refreshDesktopInstallation()
        if desktopInstallation.isRunning, fixture, !desktopApps.isHidden(app) { return }
        guard let url = desktopInstallation.url else { throw WebSessionFailure.notReady(desktopStatus) }
        let generation = comparisonGeneration
        let checkCurrent: () throws -> Void = { [weak self] in
            try Task.checkCancellation()
            guard let self, !self.shuttingDown, self.isEnabled, self.comparisonGeneration == generation else { throw CancellationError() }
        }
        setLoading(true)
        desktopConnection.updateStatusPreservingFailure("Opening \(app.name)…")
        updateNativeSnapshot()
        defer { setLoading(false) }
        do {
            if try await hasReadyRunningDesktopTarget(app, checkCurrent: checkCurrent) { return }
            try await openDesktopApp(url, activates: app.requiresForegroundSubmission, check: checkCurrent)
            try checkCurrent()
            try await waitForDesktopWindow(app, checkCurrent: checkCurrent)
        } catch {
            try checkCurrent()
            desktopCheckFailed(error)
            updateNativeSnapshot()
            throw error
        }
    }

    private func hasReadyRunningDesktopTarget(_ app: DesktopAppProvider, checkCurrent: () throws -> Void) async throws -> Bool {
        guard desktopInstallation.isRunning, !desktopApps.isHidden(app) else { return false }
        do {
            _ = try await desktopDriver.target(app)
            try checkCurrent()
            return true
        } catch is CancellationError { throw CancellationError() }
        catch { try checkCurrent(); return false }
    }

    private func waitForDesktopWindow(_ app: DesktopAppProvider, checkCurrent: () throws -> Void) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        repeat {
            refreshDesktopInstallation()
            if desktopInstallation.isRunning {
                if fixture { return }
                do {
                    _ = try await desktopDriver.target(app)
                    try checkCurrent()
                    return
                } catch is CancellationError { throw CancellationError() }
                catch { /* Window creation may lag behind the process launch. */ }
            }
            try checkCurrent()
            guard ContinuousClock.now < deadline else { break }
            try await Task.sleep(for: .milliseconds(200))
        } while true
        throw WebSessionFailure.notReady("\(app.name) opened, but its main window is not ready. Finish signing in or dismiss any dialogs, then try again.")
    }

    func prepareAdditionalDesktopConversation(foreground: Bool = false) async {
        guard provider == .claudeApp || chatgptKind != nil, let comparison = state.comparisonID,
              !loading, !shuttingDown else { return }
        let generation = comparisonGeneration
        setLoading(true)
        defer { setLoading(false) }
        do {
            if provider == .claudeApp {
                try await prepareAdditionalClaudeConversation(comparison, foreground: foreground, generation: generation)
            } else if let kind = chatgptKind {
                try await prepareAdditionalChatGPTConversation(comparison, kind: kind, foreground: foreground, generation: generation)
            }
        } catch {
            desktopCheckFailed(error)
            self.error = error.localizedDescription
        }
        updateNativeSnapshot()
    }

    private func prepareAdditionalClaudeConversation(_ comparison: UUID, foreground: Bool, generation: Int) async throws {
        let saved = try state.claudeBinding(for: comparison)
        let prepared = fixture ? saved ?? .init(comparisonID: comparison) : try await DesktopAppWorkflow.preparation(.claude, driver: foreground ? desktopDriver : nil) {
            try await claudeApp.prepare(comparisonID: comparison, binding: saved)
        }
        guard !shuttingDown, comparisonGeneration == generation else { throw CancellationError() }
        try recordClaudeSubmission(prepared)
    }

    private func prepareAdditionalChatGPTConversation(_ comparison: UUID, kind: ChatGPTAppKind, foreground: Bool, generation: Int) async throws {
        let saved = try state.chatgptBinding(for: comparison, kind: kind)
        let prepared = fixture ? saved ?? .init(comparisonID: comparison, kind: kind) : try await DesktopAppWorkflow.preparation(kind == .dots ? .dots : .chatgpt, driver: foreground ? desktopDriver : nil) {
            try await chatgptApp.prepare(comparisonID: comparison, kind: kind, binding: saved)
        }
        guard !shuttingDown, comparisonGeneration == generation else { throw CancellationError() }
        try recordChatGPTSubmission(prepared)
    }

    public func connectDesktopConversation(botName: String? = nil) async {
        guard let app = provider.desktopApp, !isSending, !storageFailed, !loading, !shuttingDown else { return }
        refreshDesktopInstallation()
        guard isEnabled, desktopInstallation.isRunning else { return }
        guard validateGrokBotConnectRequest(app: app, botName: botName) else { return }
        let installation = desktopInstallation
        desktopConnection.beginChecking(status: "Checking \(app.name)'s conversation…")
        setLoading(true)
        updateNativeSnapshot()
        defer { setLoading(false); desktopConnection.finishChecking() }
        do {
            try await waitForDesktopRefresh()
            guard isEnabled else { throw CancellationError() }
            let binding = try await DesktopAppWorkflow.connection(app, driver: fixture ? nil : desktopDriver) {
                try await self.connectDesktopBinding(for: app, botName: botName)
            }
            refreshDesktopInstallation()
            guard isEnabled, !shuttingDown else { throw CancellationError() }
            guard desktopInstallation == installation else { throw DesktopAppError.unavailable("\(app.name) changed while checking. Check the connection again.") }
            state.desktopConversation = binding
            try save()
            connected = true
            desktopConnection.markReady(status: "Connected to \(binding.name)")
            error = nil
        } catch { desktopCheckFailed(error); self.error = error.localizedDescription }
        updateNativeSnapshot()
    }

    private func validateGrokBotConnectRequest(app: DesktopAppProvider, botName: String?) -> Bool {
        guard app == .grokBot else { return true }
        if hasIncompleteNativeRequest(for: state.comparisonID) {
            desktopConnection.invalidateReadiness()
            desktopConnection.updateStatusPreservingFailure("Review the previous incomplete request before changing bots.")
            updateNativeSnapshot()
            return false
        }
        if botName == nil {
            desktopConnection.updateStatusPreservingFailure("Choose your bot in msgblast.")
            return false
        }
        return true
    }

    private func connectDesktopBinding(for app: DesktopAppProvider, botName: String?) async throws -> DesktopConversationBinding {
        if app == .grokBot {
            return try await connectGrokBotBinding(botName: botName)
        }
        if !fixture {
            try await checkDesktopAppAvailable(app)
        }
        return DesktopConversationBinding(name: app.name)
    }

    private func checkDesktopAppAvailable(_ app: DesktopAppProvider) async throws {
        switch app {
        case .muse: try await museApp.checkAvailable()
        case .claude: try await claudeApp.checkAvailable()
        case .chatgpt, .dots:
            guard let kind = chatgptKind else { throw DesktopAppError.unavailable("ChatGPT is unavailable.") }
            try await chatgptApp.checkAvailable(kind: kind)
        case .gemini: try await geminiApp.checkAvailable()
        case .wabi: try await wabiApp.checkAvailable()
        case .grokBot: break
        }
    }

    private func connectGrokBotBinding(botName: String?) async throws -> DesktopConversationBinding {
        guard let botName else { throw DesktopAppError.unavailable("Choose your bot in msgblast.") }
        if fixture {
            guard grokBotNames.contains(botName) else { throw DesktopAppError.unavailable("Refresh the bots and choose your bot again.") }
            return .init(name: botName)
        }
        return try await desktopDriver.connectGrokBot(named: botName)
    }

    /// A send may open a new chat from Claude's Code or other pages; it holds
    /// the foreground for that, as preparing the chat does next.
    private func checkClaude(sending: Bool) async throws {
        do { try await claudeApp.checkAvailable() }
        catch ClaudeObservationError.otherPage where sending {
            try await DesktopAppWorkflow.preparation(.claude, driver: desktopDriver) { try await claudeApp.checkAvailable() }
        }
    }

    func refreshDesktop(duringConnection: Bool = false, connectIfNeeded: Bool = false) async {
        guard let app = provider.desktopApp, provider.isAvailableInBuild, (!loading || duringConnection), !refreshing, let _ = runState.beginRefresh() else { return }
        refreshing = true
        let generation = comparisonGeneration
        let candidate = state.desktopConversation ?? ((connectIfNeeded || isSending) ? defaultDesktopConversation : nil)
        defer { refreshing = false }
        refreshDesktopInstallation()
        desktopConnection.invalidateReadiness()
        guard desktopInstallation.isRunning else { updateNativeSnapshot(); return }
        guard let binding = candidate else {
            desktopConnection.updateStatusPreservingFailure(app == .grokBot ? "Choose your bot in msgblast." : "Open the intended conversation in \(app.name), then connect it here.")
            updateNativeSnapshot()
            return
        }
        do {
            try await refreshDesktopApp(app, binding: binding, generation: generation, connectIfNeeded: connectIfNeeded)
        } catch {
            guard generation == comparisonGeneration, !shuttingDown else { return }
            desktopCheckFailed(error)
        }
        updateNativeSnapshot()
    }

    private func refreshDesktopApp(_ app: DesktopAppProvider, binding: DesktopConversationBinding, generation: Int, connectIfNeeded: Bool) async throws {
        switch app {
        case .claude, .chatgpt, .dots:
            try await refreshClaudeOrChatGPT(app: app, generation: generation, connectIfNeeded: connectIfNeeded)
        case .gemini:
            try await refreshGeminiDesktop(generation: generation)
        case .wabi:
            try await refreshWabiDesktop(generation: generation)
        case .muse:
            try await refreshMuseDesktop(generation: generation)
        case .grokBot:
            guard !hasIncompleteNativeRequest(for: state.comparisonID) else { throw WebSessionFailure.notReady("Review the previous incomplete request before changing bots.") }
            if !fixture { try await desktopDriver.checkGrokBot(named: binding.name) }
            guard generation == comparisonGeneration, !shuttingDown else { return }
            desktopConnection.markReady(status: "Connected to \(binding.name)")
        }
    }

    private func refreshClaudeOrChatGPT(app: DesktopAppProvider, generation: Int, connectIfNeeded: Bool) async throws {
        guard !hasIncompleteNativeRequest(for: state.comparisonID) else { throw WebSessionFailure.notReady("Review the previous native app request before continuing.") }
        if let comparison = state.comparisonID {
            try validateClaudeOrChatGPTBinding(app: app, comparison: comparison)
        }
        if !fixture {
            if app == .claude { try await checkClaude(sending: connectIfNeeded) }
            else if let kind = chatgptKind { try await chatgptApp.checkAvailable(kind: kind) }
        }
        guard generation == comparisonGeneration, !shuttingDown else { return }
        desktopConnection.markReady(status: app == .dots ? "Your continuing dot is ready · background input" : "\(app.name) ready · dedicated chat · background input")
    }

    private func validateClaudeOrChatGPTBinding(app: DesktopAppProvider, comparison: UUID) throws {
        let hasHistory = state.localConversations[comparison.uuidString]?.isEmpty == false
        if app == .claude {
            let saved = try state.claudeBinding(for: comparison)
            guard saved?.firstPrompt == nil || saved?.url != nil else { throw WebSessionFailure.notReady("Claude’s first submission was interrupted. Review it before starting a new comparison.") }
            guard saved != nil || !hasHistory else { throw WebSessionFailure.notReady("Claude’s history has no tracked native chat. Start a new comparison; its history was preserved.") }
        } else if let kind = chatgptKind {
            let saved = try state.chatgptBinding(for: comparison, kind: kind)
            guard saved?.firstPrompt == nil || saved?.title != nil else { throw WebSessionFailure.notReady("The first native ChatGPT submission was interrupted. Review it before starting a new comparison.") }
            guard saved != nil || !hasHistory else { throw WebSessionFailure.notReady("This history has no tracked native chat. Start a new comparison; its history was preserved.") }
        }
    }

    private func refreshGeminiDesktop(generation: Int) async throws {
        if let geminiConfigurationError { throw WebSessionFailure.notReady(geminiConfigurationError) }
        guard !hasIncompleteNativeRequest(for: state.comparisonID) else { throw WebSessionFailure.notReady("Review the previous Gemini request before navigating.") }
        if let comparison = state.comparisonID {
            let saved = try state.geminiBinding(for: comparison)
            guard saved?.firstPrompt == nil || saved?.title != nil else { throw WebSessionFailure.notReady("Gemini’s first submission was interrupted. Review it before starting a new comparison.") }
            guard saved != nil || state.localConversations[comparison.uuidString]?.isEmpty != false else { throw WebSessionFailure.notReady("Gemini’s saved history has no tracked conversation. Start a new comparison; its history was preserved.") }
        }
        if !fixture { try await geminiApp.checkAvailable(binding: try state.comparisonID.flatMap { try state.geminiBinding(for: $0) }) }
        guard generation == comparisonGeneration, !shuttingDown else { return }
        desktopConnection.markReady(status: "Gemini ready · \(geminiPreferences.mode.name) · background input")
    }

    private func refreshWabiDesktop(generation: Int) async throws {
        guard !hasIncompleteNativeRequest(for: state.comparisonID) else { throw WebSessionFailure.notReady("Review the previous incomplete Wabi request before navigating to another chat.") }
        if let comparison = state.comparisonID {
            let saved = try state.wabiConversation(for: comparison)
            guard saved != nil || state.localConversations[comparison.uuidString]?.isEmpty != false else {
                throw WebSessionFailure.notReady("This comparison has Wabi history without a tracked dedicated chat. Its history was preserved; start a new comparison.")
            }
            if isSending || desktopDriver.delivery == .background {
                try await prepareWabiConversation(comparison, saved: saved, generation: generation)
            } else if !fixture { try await wabiApp.checkAvailable() }
        } else if !fixture { try await wabiApp.checkAvailable() }
        guard generation == comparisonGeneration, !shuttingDown else { return }
        desktopConnection.markReady(status: state.comparisonID == nil ? "Connected to Wabi · each comparison gets its own AI chat" : "Dedicated Wabi chat ready")
    }

    private func prepareWabiConversation(_ comparison: UUID, saved: URL?, generation: Int) async throws {
        let url: URL
        if fixture {
            url = saved ?? URL(string: "wabi://app/threads/\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(24))")!
        } else {
            let refreshNavigation: (@Sendable (DesktopAppConversation.Target, String) async throws -> Void)?
            if isSending && desktopDriver.delivery == .foreground {
                let driver = desktopDriver
                refreshNavigation = { target, session in try await driver.activate(target, session: session) }
            } else { refreshNavigation = nil }
            url = try await wabiApp.prepare(savedURL: saved, refreshNavigation: refreshNavigation)
        }
        guard generation == comparisonGeneration, state.comparisonID == comparison, !shuttingDown else { throw CancellationError() }
        try state.recordWabiConversation(url, for: comparison)
        try save()
    }

    private func refreshMuseDesktop(generation: Int) async throws {
        guard !hasIncompleteNativeRequest(for: state.comparisonID) else { throw WebSessionFailure.notReady("Review the previous incomplete Muse request before navigating to another side chat.") }
        let comparison = state.comparisonID
        if let comparison {
            try await refreshMuseComparison(comparison, generation: generation)
        } else if !fixture { try await museApp.checkAvailable() }
        guard generation == comparisonGeneration, !shuttingDown else { return }
        desktopConnection.markReady(status: comparison == nil ? "Connected to Muse · each comparison gets its own side chat" : "Muse side chat ready")
    }

    private func refreshMuseComparison(_ comparison: UUID, generation: Int) async throws {
        let saved = try state.museAppBinding(for: comparison)
        guard saved != nil || state.localConversations[comparison.uuidString]?.isEmpty != false else {
            throw WebSessionFailure.notReady("This comparison has Muse history without a tracked side chat. Its history was preserved; no replacement chat was created.")
        }
        if isSending || desktopDriver.delivery == .background {
            try await prepareMuseConversation(comparison, saved: saved, generation: generation)
        } else {
            if !fixture { try await museApp.checkAvailable() }
            guard generation == comparisonGeneration, state.comparisonID == comparison, !shuttingDown else { throw CancellationError() }
            if saved == nil {
                try state.recordMuseAppBinding(.init(comparisonID: comparison, threadID: nil, title: "New side chat"))
                try save()
            }
        }
    }

    private func prepareMuseConversation(_ comparison: UUID, saved: MuseSideChatBinding?, generation: Int) async throws {
        let pending = state.attempts.first { $0.comparisonID == comparison && $0.recoveryConversationURL != nil }
        let prepared: MuseSideChatBinding
        if fixture {
            prepared = saved ?? MuseSideChatBinding(comparisonID: comparison, threadID: nil, title: "Simulated side chat")
        } else if saved?.threadID == nil, let pending, let candidate = pending.recoveryConversationURL {
            prepared = try await museApp.recover(comparisonID: comparison, candidateURL: candidate, prompt: pending.text, requestID: pending.id)
        } else {
            prepared = try await museApp.prepare(comparisonID: comparison, binding: saved)
        }
        guard generation == comparisonGeneration, state.comparisonID == comparison, !shuttingDown else { throw CancellationError() }
        try state.recordMuseAppBinding(prepared)
        if prepared.threadID != nil, saved?.threadID == nil, let pending {
            try recordMuseAppSubmission(prepared, attemptID: pending.id)
        } else { try save() }
    }

    public var incompleteDesktopAttempt: WebSendAttempt? {
        guard provider.desktopApp != nil else { return nil }
        return state.attempts.first { $0.status.isUnresolved }
    }

    public func acknowledgeIncompleteRequest(attemptID: UUID? = nil) {
        guard provider.usesNativeConversation, !isSending else { return }
        let dismissedDetails = state.attempts.filter { attempt in
            (attemptID.map { attempt.id == $0 } ?? (attempt.comparisonID == state.comparisonID)) && [.waiting, .uncertain].contains(attempt.status)
        }.compactMap(\.detail)
        updateState { state in
            for i in state.attempts.indices where (attemptID.map { state.attempts[i].id == $0 } ?? (state.attempts[i].comparisonID == state.comparisonID)) && [.waiting, .uncertain].contains(state.attempts[i].status) {
                state.attempts[i].status = .dismissed
            }
        }
        if !storageFailed, let error, dismissedDetails.contains(error) { self.error = nil }
    }

    /// How long an unfinished Mac app request may keep the app Busy.
    public static let staleDesktopRequestAge: TimeInterval = 15 * 60

    /// Treats a Mac app request as reviewed once it is this old and no reply is being read.
    /// History is kept and nothing is resent; recovery skips dismissed requests, so a late reply is not attached.
    public func releaseStaleDesktopRequests(now: Date = Date()) {
        guard provider.desktopApp != nil, !isSending else { return }
        let stale = Set(state.attempts.filter { $0.status.isUnresolved && now.timeIntervalSince($0.created) >= Self.staleDesktopRequestAge }.map(\.id))
        guard !stale.isEmpty else { return }
        let detail = "msgblast stopped waiting after 15 minutes. Nothing was resent."
        let cleared = state.attempts.filter { stale.contains($0.id) }.compactMap(\.detail)
        updateState { state in
            for i in state.attempts.indices where stale.contains(state.attempts[i].id) {
                state.attempts[i].status = .dismissed
                state.attempts[i].detail = detail
            }
        }
        if !storageFailed, let error, cleared.contains(error) { self.error = nil }
    }

    func hasUntrackedDesktopHistory(for comparison: UUID?) -> Bool {
        guard let app = provider.desktopApp, let comparison,
              state.localConversations[comparison.uuidString]?.isEmpty == false else { return false }
        switch app {
        case .muse: return (try? state.museAppBinding(for: comparison)) == nil
        case .wabi: return (try? state.wabiConversation(for: comparison)) == nil
        case .claude: return (try? state.claudeBinding(for: comparison)) == nil
        case .chatgpt: return (try? state.chatgptBinding(for: comparison, kind: .chatgpt)) == nil
        case .dots: return (try? state.chatgptBinding(for: comparison, kind: .dots)) == nil
        case .gemini: return (try? state.geminiBinding(for: comparison)) == nil
        case .grokBot: return false
        }
    }
}
