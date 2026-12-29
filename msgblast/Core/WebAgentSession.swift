import AppKit
import Combine
import WebKit

@MainActor
public final class WebAgentSession: NSObject, ObservableObject {
    @Published public internal(set) var state = WebWorkspaceState()
    @Published public internal(set) var snapshot = WebPageSnapshot() { didSet { activePage?.snapshot = snapshot; rememberSharedTurns() } }
    @Published public internal(set) var runState: SessionRunState = .idle {
        didSet {
            if oldValue.isLoading != runState.isLoading {
                activePage?.loading = runState.isLoading
            }
        }
    }
    @Published public internal(set) var connected = false
    @Published public internal(set) var desktopConnection: DesktopConnectionState = .initial
    @Published public internal(set) var storageState: SessionStorageState = .available
    @Published public internal(set) var error: String? { didSet { activePage?.error = error } }
    @Published public internal(set) var popup: WKWebView?
    @Published public internal(set) var popupURL = ""
    @Published public internal(set) var avatar: Data? { didSet { activePage?.avatar = avatar } }
    public var isSending: Bool { runState.isSending }
    public var loading: Bool { runState.isLoading }
    public var desktopReady: Bool { desktopConnection.isReady }
    /// The last app connection check that failed (a refresh, Connect, or opening the app),
    /// until a check succeeds. The pane then offers Reconnect, and remote availability
    /// reports the agent as blocked instead of ready.
    public var desktopCheckFailure: String? { desktopConnection.failure }
    public var desktopStatus: String { desktopConnection.status }
    var shuttingDown: Bool { runState.isShuttingDown }
    var storageFailed: Bool { storageState.isFailed }
    func setLoading(_ isLoading: Bool) { runState.setLoading(isLoading) }
    func withSendLease<T>(_ body: (SessionSendLease) async -> T?) async -> T? {
        guard let lease = runState.beginSend() else { return nil }
        defer { runState.endSend(lease) }
        return await body(lease)
    }
    // Account cookies are shared; DOM, navigation and receipt ownership belong to a comparison.
    lazy var websiteDataStore = fixture ? WKWebsiteDataStore.nonPersistent() : WKWebsiteDataStore(forIdentifier: state.sessionID)
    var pages: [String: WebConversationPage] = [:]
    var activePage: WebConversationPage?
    var fixtureBrowserSignInRequired = false
    var browserImportCookieBaseline: [HTTPCookie]?
    var sharedTurnsSave: Task<Void, Never>?
    var sharedTurnsUnsaved = false
    @Published public internal(set) var desktopInstallation = DesktopAppInstallation(url: nil, processID: nil)
    @Published public internal(set) var grokBotNames: [String] = []
    @Published public internal(set) var accountStatus: PersonalAgentAccountStatus = .unknown
    var installedAgent: InstalledPersonalAgent?
    var nativeRequest: Task<PersonalAgentReply, Error>?
    var desktopSendPressedAttempts: Set<UUID> = []
    let museApp: MuseAppConversation
    let claudeApp: ClaudeAppConversation
    let chatgptApp: ChatGPTAppConversation
    var chatgptKind: ChatGPTAppKind? { provider == .chatgptApp ? .chatgpt : provider == .dotsApp ? .dots : nil }
    let geminiApp: GeminiAppConversation
    @Published public internal(set) var geminiOptions = GeminiOptions()
    var geminiConfigurationError: String?
    let wabiApp: WabiAppConversation
    let desktopApps: DesktopAppInstallationClient
    let desktopDriver: DesktopAppConversation
    let handBackHost = DesktopHandBackHost()
    var grokBotCredentials: GrokBotCredentials?
    var grokBotConnectionReady: Bool?
    var grokBotReceiver: GrokBotCallbackReceiver?
    var grokBotTunnel: GrokBotTunnel?
    var grokBotReplyURL: URL?
    @Published public internal(set) var grokBotConnectionActivity: GrokBotConnectionActivity?
    @Published public internal(set) var grokBotNeedsKeychainRetry = false
    @Published public internal(set) var grokBotRemembersConnection = false
    public var configuringGrokBot: Bool { grokBotConnectionActivity != nil }
    var requestCancelled = false
    var nativeCancellationRequestedBeforeShutdown = false
    public let fixture: Bool
    let storageURL: URL
    var poll: Task<Void, Never>?
    var nativeRecoveryPoll: Task<Void, Never>?
    var nativeRecoveryGeneration = UUID()
    var refreshing = false
    var flushingDrafts = false
    var navigationGeneration: Int { activePage?.generation ?? 0 }
    var comparisonGeneration = 0
    var readinessError: String? { get { activePage?.readinessError } set { currentPage().readinessError = newValue } }
    var receiptGenerations: [UUID: WebReceiptGeneration] = [:]
    var manualRecoveryScopes: [UUID: (comparison: Int, page: WebReceiptGeneration)] = [:]
    static let sharedDraftKey = "shared-account"
    public let provider: WebProvider
    public let id: WebAgentID
    public var name: String { state.displayName ?? provider.name }
    public var isStorageAvailable: Bool { storageState.isAvailable }
    var script: WebPageScript { WebPageScript(provider: provider) }

    public var isReadyForOnboarding: Bool {
        guard isEnabled, connected, !storageFailed, !loading else { return false }
        if provider.usesNativeConversation { return snapshot.ready }
        return !webView.isLoading && canInspectWebsite && snapshot.signedIn == true && (!provider.isShoppingWebsite || snapshot.draftAvailable == true)
    }

    public convenience init(provider: WebProvider, storageURL: URL, fixture: Bool, migrationError: String? = nil, agentID: WebAgentID? = nil, accountID: UUID? = nil, name: String? = nil) {
        self.init(provider: provider, storageURL: storageURL, fixture: fixture, migrationError: migrationError, agentID: agentID, accountID: accountID, name: name, museApp: .shared)
    }
    init(provider: WebProvider, storageURL: URL, fixture: Bool, migrationError: String? = nil, agentID: WebAgentID? = nil, accountID: UUID? = nil, name: String? = nil, museApp: MuseAppConversation, desktopApps: DesktopAppInstallationClient? = nil, wabiApp: WabiAppConversation = .shared, desktopDriver: DesktopAppConversation = .shared, geminiApp: GeminiAppConversation = .shared, claudeApp: ClaudeAppConversation = .shared, chatgptApp: ChatGPTAppConversation = .shared) {
        self.museApp = museApp
        self.claudeApp = claudeApp
        self.chatgptApp = chatgptApp
        self.geminiApp = geminiApp
        self.wabiApp = wabiApp
        self.desktopApps = desktopApps ?? (fixture ? .demo : handBackHost.systemClient(driver: desktopDriver))
        self.desktopDriver = desktopDriver
        self.provider = provider
        self.id = agentID ?? WebAgentID(provider: provider)
        self.storageURL = storageURL
        self.fixture = fixture
        var loaded = WebWorkspaceState()
        loaded.selected = false
        if let accountID { loaded.sessionID = accountID }
        loaded.displayName = name
        var failure: String? = migrationError
        do { loaded = try JSONDecoder().decode(WebWorkspaceState.self, from: Data(contentsOf: storageURL)).recoveringInFlight() }
        catch CocoaError.fileReadNoSuchFile { }
        catch { failure = "Web session state could not be read. The saved file has been preserved: \(error.localizedDescription)" }
        // Import the last active draft before WebAgents can select a different
        // comparison. Retain old entries for recovery; an empty shared value
        // records an explicit clear and must never revive a legacy draft.
        if failure == nil, provider.sharesOneConversation, loaded.webDrafts[Self.sharedDraftKey] == nil {
            if let draft = loaded.webDrafts[loaded.comparisonID?.uuidString ?? "new"] {
                loaded.webDrafts[Self.sharedDraftKey] = draft
            } else {
                let drafts = Set(loaded.webDrafts.values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                if drafts.count == 1 { loaded.webDrafts[Self.sharedDraftKey] = drafts.first }
            }
        }
        super.init()
        state = loaded
        if provider == .dots { avatar = loaded.savedAvatar }
        storageState = failure == nil ? .available : .failed()
        error = failure
        if provider == .grokbot {
            for index in state.attempts.indices where state.attempts[index].status == .waiting {
                state.attempts[index].status = .uncertain
                state.attempts[index].detail = "msgblast stopped waiting for this reply. Check Grok Bot before continuing."
            }
        }
        if provider == .grokbot && !fixture && !storageFailed && state.grokBotRememberedConnection != false {
            setGrokBotConnectionActivity(.readingKey)
            Task { [weak self] in _ = await self?.restoreGrokBotConnection() }
        }
        if provider.desktopApp != nil { refreshDesktopInstallation() }
        else if provider.usesNativeConversation { updateNativeSnapshot() }
        if failure == nil { persist() }
    }

    deinit { poll?.cancel(); nativeRecoveryPoll?.cancel() }

    public func rename(_ name: String) throws {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 80 else { throw WebAgentConfigurationError.invalidName }
        let previous = state.displayName
        state.displayName = cleaned
        do { try save() } catch { state.displayName = previous; throw error }
    }

    public func updateState(_ edit: (inout WebWorkspaceState) -> Void) {
        guard !storageFailed else { return }
        let previous = state.comparisonID
        let previousDraft = state.draft
        edit(&state)
        if state.comparisonID != previous {
            if provider.sharesOneConversation {
                // Keep failed request context for review, but a later echo may
                // belong to the next comparison. Automatic recovery requires
                // continuous ownership of the page in this running session.
                manualRecoveryScopes.removeAll()
            }
            browserImportCookieBaseline = nil
            comparisonGeneration += 1
            if provider.desktopApp != nil { desktopConnection.invalidateReadiness() }
            if !provider.usesNativeConversation { selectPage(previous: previous) }
        }
        if provider.usesNativeConversation {
            if previous != state.comparisonID {
                state.localDrafts[previous?.uuidString ?? "new"] = previousDraft
                let target = state.comparisonID?.uuidString ?? "new"
                if let saved = state.localDrafts[target] { state.draft = saved }
                else if previous != nil || state.comparisonID == nil || state.localConversations[target] != nil {
                    state.draft = ""
                } else {
                    // A new comparison inherits its unsent draft and its identity.
                    state.localDraftRevisions[target] = state.localDraftRevisions["new"]
                    state.localDrafts["new"] = ""
                    state.localDraftRevisions["new"] = UUID()
                }
            } else if state.draft != previousDraft {
                state.localDraftRevisions[state.comparisonID?.uuidString ?? "new"] = UUID()
            }
            state.localDrafts[state.comparisonID?.uuidString ?? "new"] = state.draft
            updateNativeSnapshot()
        }
        persist()
    }

    public var isEnabled: Bool { provider.isAvailableInBuild && (provider.usesNativeConversation ? state.enabled == true : state.websiteEnabled != false) }

    public func setEnabled(_ enabled: Bool) {
        if enabled, provider.desktopApp != nil {
            refreshDesktopInstallation()
            guard desktopInstallation.isInstalled else { return }
        }
        updateState {
            if provider.usesNativeConversation { $0.enabled = enabled }
            else { $0.websiteEnabled = enabled }
            if !enabled { $0.selected = false }
        }
        if !enabled { cancelNativeRequest(); stopNativeRecovery() }
        else { startNativeRecoveryIfNeeded() }
        if provider == .grokbot {
            if enabled, grokBotReplyURL == nil { grokBotConnectionReady = nil }
            if connected { Task { await refresh() } }
        }
    }

    public func connect() {
        connect(automaticallyRefresh: true)
    }

    // Controlled fixtures can own refresh boundaries without racing the poller.
    func connect(automaticallyRefresh: Bool) {
        guard runState.canStartWork else { return }
        if connected {
            if automaticallyRefresh { startNativeRecoveryIfNeeded() }
            return
        }
        connected = true
        if provider == .grokbot {
            if !fixture { Task { await refresh() }; return }
            startPollLoop(interval: .seconds(3)) { await $0.refresh() }
            return
        }
        if provider.personalAgentProvider != nil || provider.desktopApp != nil {
            if automaticallyRefresh { startNativeRecoveryIfNeeded(); Task { await refresh() } }
            return
        }
        loadComparisonChat()
        guard automaticallyRefresh else { return }
        startPollLoop(interval: .seconds(1)) { await $0.refreshPages() }
    }

    private func startPollLoop(interval: Duration, work: @escaping @MainActor (WebAgentSession) async -> Void) {
        poll = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.runState.canStartWork else { return }
                await work(self)
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    public var latestComparisonAttempt: WebSendAttempt? {
        guard state.comparisonID != nil else { return nil }
        return state.attempts.first { $0.comparisonID == state.comparisonID }
    }

    public var locationLabel: String {
        if provider.desktopApp != nil {
            if fixture { return "Simulated desktop app · no app contacted" }
            switch provider {
            case .chatgptApp: return "ChatGPT app · Dedicated chat"
            case .claudeApp: return "Claude app · Dedicated chat"
            case .dotsApp: return "ChatGPT app · Your continuing dot"
            case .museApp: return "Muse app · Side chat"
            case .geminiApp: return "Gemini · Dedicated \(geminiPreferences.mode.name.lowercased())"
            case .wabi: return "Wabi · Dedicated chat"
            default: return "Desktop app · Shared conversation"
            }
        }
        if provider == .grokbot { return fixture ? "Simulated webhook · no Bot contacted" : "Webhook connection" }
        if let agent = provider.personalAgentProvider { return fixture ? "\(agent.name) · Simulated local account" : "\(agent.name) · Local account" }
        let host = webView.url?.host ?? provider.homeURL.host!
        if provider.sharesOneConversation { return "\(host) · Shared account conversation" }
        return provider == .dots ? "\(host) · Your dot" : provider == .muse && webView.url.map(provider.isChatURL) == true ? "\(host) · Side chat" : host
    }

    /// Only an explicit first submission may launch an app without a comparison ID.
    @discardableResult
    public func openComparison(_ id: UUID?, startNativeApp: Bool = false, allowSavedPrivateDraft: Bool = false, foregroundPreparation: Bool = false) async -> Bool {
        guard !isSending else { return false }
        if state.comparisonID != id {
            if provider == .geminiApp { geminiConfigurationError = nil; geminiOptions = .init() }
            updateState { $0.comparisonID = id }
        }
        connect(automaticallyRefresh: !provider.usesNativeConversation)
        if provider.usesNativeConversation {
            // An explicit first shared prompt is prepared before it has a
            // comparison ID. Passive blank selection must remain read-only.
            if provider.desktopApp != nil, id != nil || startNativeApp {
                do { try await launchDesktopAppForConversation() }
                catch is CancellationError { return false }
                catch { self.error = error.localizedDescription; return false }
            }
            while provider.desktopApp != nil && refreshing {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return false }
                guard state.comparisonID == id, !shuttingDown else { return false }
            }
            guard state.comparisonID == id, !shuttingDown else { return false }
            if provider.desktopApp != nil {
                await refreshDesktop(connectIfNeeded: startNativeApp || foregroundPreparation)
            } else { await refresh() }
            if provider == .geminiApp, snapshot.ready { await configureGemini(geminiPreferences) }
            if snapshot.ready { await prepareAdditionalDesktopConversation(foreground: foregroundPreparation) }
            guard state.comparisonID == id, !shuttingDown, isEnabled else { return false }
            let ready = snapshot.ready && (allowSavedPrivateDraft || snapshot.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) && !hasIncompleteNativeRequest(for: id)
            if ready {
                if state.desktopConversation == nil, let binding = defaultDesktopConversation {
                    state.desktopConversation = binding
                    do { try save() }
                    catch {
                        state.desktopConversation = nil
                        desktopCheckFailed(error)
                        self.error = error.localizedDescription
                        updateNativeSnapshot()
                        return false
                    }
                }
                error = nil
            }
            else if !snapshot.ready || hasIncompleteNativeRequest(for: id) { error = snapshot.reason }
            else { error = "\(provider.name) has an unsent draft. It was preserved." }
            return ready
        }
        do {
            let readyBeforeSetup = try await prepareConversation()
            self.error = nil
            readinessError = nil
            return readyBeforeSetup
        }
        catch is CancellationError { return false }
        catch WebSessionFailure.notReady(let message) {
            readinessError = message
            error = message
            return false
        }
        catch WebSessionFailure.notSent(let message) {
            // Viewing a retained draft is allowed; only shared submission is blocked.
            if !snapshot.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               webView.url == comparisonURL || webView.url.flatMap(provider.canonicalConversationURL) == comparisonURL {
                self.error = nil
            } else { self.error = message }
            return false
        }
        catch { self.error = error.localizedDescription; return false }
    }

    public func refresh() async {
        guard connected, let lease = runState.beginRefresh() else { return }
        await performRefresh(lease: lease)
    }

    private func performRefresh(lease: SessionRefreshLease) async {
        _ = lease
        if provider.desktopApp != nil {
            await refreshDesktop(); return
        }
        if provider == .grokbot {
            guard !loading, !refreshing else { return }
            await refreshGrokBot(); return
        }
        if let localProvider = provider.personalAgentProvider {
            await refreshLocalCLI(localProvider)
            return
        }
        await refreshPage(currentPage())
    }

    @discardableResult
    public func send(_ text: String, comparisonID: UUID? = nil,
                     onSubmissionFinished: @escaping @MainActor @Sendable () -> Void = {},
                     onConfirmedSubmission: @escaping @MainActor @Sendable () -> Void = {},
                     plannedAttemptID: UUID? = nil, consumePrivateDraft: Bool = true, action: String? = nil) async -> WebSendAttempt? {
        defer { onSubmissionFinished() }
        guard plannedAttemptID == nil || provider.desktopApp != nil, action == nil || provider.isShoppingWebsite else { return nil }
        if provider == .grokbot { return await sendGrokBot(text, comparisonID: comparisonID, consumePrivateDraft: consumePrivateDraft) }
        if provider.personalAgentProvider != nil || provider.desktopApp != nil {
            return await sendNative(text, comparisonID: comparisonID, onSubmissionFinished: onSubmissionFinished, onConfirmedSubmission: onConfirmedSubmission, plannedAttemptID: plannedAttemptID, consumePrivateDraft: consumePrivateDraft)
        }
        return await sendWebsite(text, comparisonID: comparisonID, action: action)
    }

    func updateNativeSnapshot() {
        var fresh = snapshot
        fresh.messages = state.comparisonID.flatMap { state.localConversations[$0.uuidString] } ?? []
        fresh.draft = state.draft
        if provider.desktopApp != nil {
            if provider == .museApp { fresh.url = state.comparisonID.flatMap { state.museAppConversations[$0.uuidString]?.url?.absoluteString } ?? "" }
            if provider == .wabi { fresh.url = state.comparisonID.flatMap { state.conversationURLs[$0.uuidString]?.absoluteString } ?? "" }
            fresh.ready = isEnabled && !storageFailed && desktopInstallation.isRunning && desktopReady && !hasIncompleteNativeRequest(for: state.comparisonID)
            fresh.reason = !isEnabled ? "Enable \(provider.name) to send." : hasIncompleteNativeRequest(for: state.comparisonID) ? "Review the previous incomplete request before continuing." : desktopStatus
            if fresh != snapshot { snapshot = fresh }
            return
        }
        if provider == .grokbot {
            fresh.ready = isEnabled && !storageFailed && !configuringGrokBot && (fixture || (grokBotConnectionReady == true && grokBotCredentials != nil)) && !hasIncompleteNativeRequest(for: state.comparisonID)
            fresh.reason = !isEnabled ? "Enable Grok Bot in Settings to send." : hasIncompleteNativeRequest(for: state.comparisonID) ? "Waiting for the previous request. No automatic resend." : grokBotConnectionActivity?.title ?? (fresh.ready ? "Grok Bot ready" : "Connect Grok Bot's webhook in Settings.")
            if fresh != snapshot { snapshot = fresh }
            return
        }
        let localCLI = localCLISnapshotStatus()
        fresh.ready = localCLI.ready
        fresh.reason = localCLI.reason
        if fresh != snapshot { snapshot = fresh }
    }

    public func hasUnresolvedSend(_ text: String) -> Bool {
        if provider.desktopApp != nil { return hasIncompleteNativeRequest(for: state.comparisonID) }
        if provider.sharesOneConversation {
            return state.attempts.contains { $0.status.isUnresolved && Self.normalized($0.text) == Self.normalized(text) }
        }
        if !provider.usesNativeConversation { return state.hasUnresolvedSend(text) }
        return hasIncompleteNativeRequest(for: state.comparisonID)
    }
    func hasIncompleteNativeRequest(for id: UUID?) -> Bool {
        state.attempts.contains { (provider.desktopApp != nil || $0.comparisonID == id) && $0.status.isUnresolved }
    }

    public func cancelNativeRequest() {
        if !shuttingDown { nativeCancellationRequestedBeforeShutdown = true }
        requestCancelled = true
        nativeRequest?.cancel()
    }
    public func beginShutdown() {
        runState.beginShutdown(); poll?.cancel(); stopNativeRecovery(); cancelNativeRequest(); stopGrokBotConnection()
        // A reply that arrived just before quitting is still waiting for its debounced save.
        sharedTurnsSave?.cancel(); sharedTurnsSave = nil
        if sharedTurnsUnsaved { sharedTurnsUnsaved = false; persist() }
    }
    public func cancelAndWait() async {
        if !shuttingDown { try? await saveBrowserDrafts() }
        beginShutdown()
        while provider.usesNativeConversation && isSending { try? await Task.sleep(for: .milliseconds(20)) }
    }

    static func normalized(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    func store(_ attempt: WebSendAttempt) throws {
        if let index = state.attempts.firstIndex(where: { $0.id == attempt.id }) { state.attempts[index] = attempt }
        // A receipt can name a turn the page already shows, in words other than the request's.
        if attempt.messageID != nil { rememberSharedTurns() }
        try save()
    }
    func save() throws {
        guard storageState.isAvailable else { throw WebSessionFailure.notSent("Web session storage is unavailable.") }
        do {
            try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(state).write(to: storageURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
        } catch {
            storageState = .failed()
            throw error
        }
    }
    func persist() {
        do { try save() } catch { self.error = "Could not save the web session: \(error.localizedDescription)" }
    }
}

enum WebSessionFailure: LocalizedError {
    case notSent(String), notReady(String), unconfirmed
    var errorDescription: String? {
        switch self {
        case .notSent(let message), .notReady(let message): message
        case .unconfirmed: "The page did not return a reliable result after Send. Check its page; no automatic resend."
        }
    }
}
