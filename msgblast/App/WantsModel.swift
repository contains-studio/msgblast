import AppKit
import CryptoKit
import LocalAuthentication
import Security
import msgblastCore
import msgblastRemoteProtocol

/// The Wants panel's state: the person's Want MCP lists, sign-in, the event feed, and the blasts
/// that ask their agents for offers. Sends run through the same executor as outside agents and
/// the phone, so they get every readiness and duplicate-send check and are never retried.
@MainActor final class WantsModel: ObservableObject {
    struct Saved: Codable, Equatable {
        struct Blast: Codable, Equatable {
            var comparisonID: UUID?
            var agents: [String]
        }
        var grantID: UUID?
        /// `events/poll` cursor per event type.
        var cursors: [String: String] = [:]
        /// The newest blast for each item, so its replies show and activity goes to the same agents.
        var blasts: [String: Blast] = [:]
        var forwardedConversations: [String: UUID] = [:]
        var forwardActivity = false
        var forwardAgents: [String] = []

        init() {}
        /// Each field is optional on disk, so a file from a build that knew fewer of them still loads.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            grantID = try c.decodeIfPresent(UUID.self, forKey: .grantID)
            cursors = try c.decodeIfPresent([String: String].self, forKey: .cursors) ?? [:]
            blasts = try c.decodeIfPresent([String: Blast].self, forKey: .blasts) ?? [:]
            forwardedConversations = try c.decodeIfPresent([String: UUID].self, forKey: .forwardedConversations) ?? [:]
            forwardActivity = try c.decodeIfPresent(Bool.self, forKey: .forwardActivity) ?? false
            forwardAgents = try c.decodeIfPresent([String].self, forKey: .forwardAgents) ?? []
        }
    }
    enum AuthState {
        case signedOut
        case signingIn(callback: WantOAuthCallback, task: Task<Void, Never>)
        case signedIn(session: Int, credential: WantCredential, service: any WantService)

        var signedInSession: (session: Int, credential: WantCredential, service: any WantService)? {
            guard case .signedIn(let session, let credential, let service) = self else { return nil }
            return (session, credential, service)
        }

        func activeSession(_ session: Int) -> (credential: WantCredential, service: any WantService)? {
            guard case .signedIn(let current, let credential, let service) = self, current == session else { return nil }
            return (credential, service)
        }

        func isActiveSession(_ session: Int) -> Bool { activeSession(session) != nil }
        var isSignedIn: Bool { signedInSession != nil }
        var isSigningIn: Bool { if case .signingIn = self { true } else { false } }
        var isSignedOut: Bool { if case .signedOut = self { true } else { false } }
    }

    /// Every event type on the lists this credential writes, in one poll.
    static let activity = "list.activity"
    static var endpoint: URL {
        UserDefaults.standard.string(forKey: "WantMCPURL").flatMap(URL.init(string:)) ?? WantOAuth.resource
    }

    @Published private(set) var authState: AuthState = .signedOut
    var signedIn: Bool { authState.isSignedIn }
    var signingIn: Bool { authState.isSigningIn }
    @Published private(set) var lists: [WantList] = []
    @Published private(set) var comments: [String: [WantComment]] = [:]
    @Published private(set) var suggestions: [String: [WantEntry]] = [:]
    /// Each opened item's entries by item id, from `get_item_entries`.
    @Published private(set) var entries: [String: [WantEntry]] = [:]
    @Published private(set) var saved = Saved()
    @Published private(set) var answering: Set<String> = []
    @Published private(set) var sendsInFlight = 0
    var sending: Bool { sendsInFlight > 0 }
    @Published var error: String?

    private unowned let app: AppModel
    private let fileURL: URL
    /// False when `wants.json` exists but could not be read: it is kept, not overwritten.
    private var canSave = true
    private var accessMonitor: Task<Void, Never>?
    private var removedLists: Set<String> = []
    private var poller: Task<Void, Never>?
    private var latestReload = UUID()
    private var reloadPending = false
    /// Monotonic id allocator so every new sign-in gets a distinct session id.
    private var nextSession = 1
    private var forwardingRevision = 0
    private var refreshing: Task<String, Error>?
    private var rotation = WantTokenRotation()
    private var pendingDemoService: WantFixture?
    private lazy var sends = AgentControlSends(model: app, source: .wants)
    private let keychain: WantKeychain
    private var forwardingGrant: String { saved.grantID?.uuidString ?? "unbound" }
    private var forwardingRevoked: Bool {
        UserDefaults.standard.string(forKey: keychain.forwardingRevocationKey) == forwardingGrant
    }

    init(app: AppModel) {
        self.app = app
        let directory = app.local.url.deletingLastPathComponent()
        fileURL = directory.appendingPathComponent("wants.json")
        keychain = WantKeychain(directory: directory, endpoint: Self.endpoint)
        do { saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: fileURL)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile {}
        catch { canSave = false; self.error = "Wants settings could not be read. The existing file has been preserved." }
        if app.demo {
            let session = allocateSession()
            authState = .signedIn(session: session, credential: WantCredential(accessToken: "demo"), service: WantFixture(activityDelay: 60))
        } else {
            authState = restoreStoredSession()
        }
        if forwardingRevoked { saved.forwardActivity = false }
    }

    private func restoreStoredSession() -> AuthState {
        guard var existing = keychain.read() else {
            saved = Saved()
            return .signedOut
        }
        removedLists = existing.removedLists ?? []
        if existing.grantID == nil {
            var migrated = existing
            migrated.grantID = UUID()
            if keychain.save(migrated) { existing = migrated }
        }
        if existing.grantID == nil || saved.grantID != existing.grantID {
            saved = Saved()
            saved.grantID = existing.grantID
        }
        let session = allocateSession()
        return .signedIn(session: session, credential: existing, service: makeService(for: session))
    }

    func start() {
        guard let active = authState.signedInSession, poller == nil else { return }
        if keychain.endpoint == WantOAuth.resource, let client = active.service as? WantMCPClient {
            accessMonitor = Task { [weak self] in await self?.followAccess(client, session: active.session) }
        }
        poller = Task { [weak self] in
            await self?.reload()
            while !Task.isCancelled, let self {
                let delay = await self.poll()
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    @discardableResult func reload() async -> Bool {
        guard let active = authState.signedInSession else { return false }
        let reloadID = UUID()
        latestReload = reloadID
        do {
            let result = try await WantReload.load(
                service: active.service,
                removedLists: removedLists,
                openItemIDs: Set(entries.keys),
                checkActive: { @MainActor in
                    guard self.latestReload == reloadID, self.authState.isActiveSession(active.session) else { throw CancellationError() }
                }
            )
            guard latestReload == reloadID, authState.isActiveSession(active.session) else { throw CancellationError() }
            lists = result.lists
            comments = result.comments
            suggestions = result.suggestions
            entries = entries.filter { result.visibleItemIDs.contains($0.key) }.merging(result.entries) { _, new in new }
            reloadPending = false
            return true
        } catch {
            if authState.isActiveSession(active.session), latestReload == reloadID {
                reloadPending = true
                fail(error, session: active.session)
            }
            return false
        }
    }

    // MARK: Sign-in

    func signIn() async {
        guard authState.isSignedOut else { return }
        if app.demo {
            pendingDemoService = nil
            store(WantCredential(accessToken: "demo"))
            return
        }
        await runSignIn { try await self.authorize($0) }
    }

    private func runSignIn(authorize: @escaping @MainActor (WantOAuthCallback) async throws -> WantCredential) async {
        guard authState.isSignedOut else { return }
        pendingDemoService = nil
        error = nil
        let callback = WantOAuthCallback()
        let task = Task {
            do {
                let grant = try await authorize(callback)
                try Task.checkCancellation()
                guard case .signingIn(let active, _) = self.authState, active === callback else { return }
                callback.stop()
                store(grant)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled, case .signingIn(let active, _) = self.authState, active === callback { fail(error) }
            }
        }
        authState = .signingIn(callback: callback, task: task)
        await task.value
        if case .signingIn(let active, _) = authState, active === callback { cancelSignIn() }
    }

    private func authorize(_ callback: WantOAuthCallback) async throws -> WantCredential {
        let resource = keychain.endpoint
        let redirect = try await callback.start()
        let server = try await WantOAuth.discover(resource: resource, hint: nil)
        try Task.checkCancellation()
        let clientID = try await WantOAuth.register(server, redirect: redirect)
        try Task.checkCancellation()
        let pkce = WantOAuth.PKCE()
        NSWorkspace.shared.open(WantOAuth.authorizeURL(server, clientID: clientID, redirect: redirect, pkce: pkce, resource: resource))
        let answer = try await callback.wait()
        try Task.checkCancellation()
        NSApp.activate()
        return try await WantOAuth.exchange(callback: answer, server: server, clientID: clientID, redirect: redirect, pkce: pkce, resource: resource)
    }

    func cancelSignIn() {
        guard case .signingIn(let callback, let task) = authState else { return }
        authState = .signedOut
        task.cancel()
        callback.stop()
    }

    var claim: WantClaim? {
        authState.signedInSession?.credential.claim.flatMap { removedLists.contains($0.listID) ? nil : $0 }
    }

    func startList(title: String, format: WantFormat) async throws -> WantCredential {
        guard canSave else { throw WantError.server("Wants settings could not be read. The existing file has been preserved.") }
        guard authState.isSignedOut else { throw CancellationError() }
        if app.demo {
            let fixture = WantFixture()
            let grant = await fixture.startList(title: title, format: format)
            guard authState.isSignedOut else { throw CancellationError() }
            pendingDemoService = fixture
            return grant
        } else {
            guard keychain.endpoint == WantOAuth.resource else { throw WantError.server("Start a list requires The Want MCP.") }
            return try await WantClaim.start(title: title, format: format)
        }
    }

    func saveStartedList(_ grant: WantCredential) throws {
        guard authState.isSignedOut else { throw CancellationError() }
        guard store(grant, demoService: pendingDemoService) else {
            throw WantError.server("The list was created. Retry saving it on this Mac.")
        }
        pendingDemoService = nil
    }

    func keepList(_ claim: WantClaim) {
        guard let active = authState.signedInSession, self.claim == claim, claim.active else { return }
        if app.demo {
            var updated = active.credential
            updated.claim = nil
            setCredential(updated, for: active.session)
        } else {
            NSWorkspace.shared.open(claim.url)
        }
    }

    func useWriteKey(_ text: String) -> Bool {
        guard authState.isSignedOut else { return false }
        guard let credential = WantCredential.writeKey(text) else { error = "That isn't a write key. Keys start with wk_."; return false }
        error = nil
        pendingDemoService = nil
        return store(credential)
    }

    func signOut() {
        cancelSignIn()
        accessMonitor?.cancel(); accessMonitor = nil; removedLists.removeAll()
        poller?.cancel(); poller = nil; latestReload = UUID()
        refreshing?.cancel(); refreshing = nil; rotation.received = nil
        pendingDemoService = nil
        if !app.demo, !keychain.delete() { error = "Signed out on this Mac. The Keychain could not remove the saved key." }
        reloadPending = false; answering = []
        authState = .signedOut
        lists = []; comments = [:]; suggestions = [:]; entries = [:]
        if !update({ $0 = Saved() }) { saved = Saved() }
    }

    @discardableResult private func store(_ grant: WantCredential, demoService: (any WantService)? = nil) -> Bool {
        var credential = grant
        credential.grantID = UUID()
        guard app.demo || WantMCPClient.allowsEndpoint(keychain.endpoint) else { error = "Use an HTTPS Want MCP endpoint, or HTTP on localhost."; return false }
        var clean = Saved()
        clean.grantID = credential.grantID
        guard update({ $0 = clean }) else { return false }
        guard app.demo || keychain.save(credential) else { error = "msgblast could not save your sign-in to the Keychain."; return false }
        let session = allocateSession()
        let service: any WantService = app.demo ? (demoService ?? WantFixture(activityDelay: 60)) : makeService(for: session)
        authState = .signedIn(session: session, credential: credential, service: service)
        start()
        return true
    }

    private func allocateSession() -> Int {
        defer { nextSession += 1 }
        return nextSession
    }

    private func setCredential(_ credential: WantCredential, for session: Int) {
        guard case .signedIn(let current, _, let service) = authState, current == session else { return }
        authState = .signedIn(session: current, credential: credential, service: service)
    }

    private func makeService(for session: Int) -> any WantService {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return WantMCPClient(endpoint: keychain.endpoint, version: version, renew: { [weak self] refused in
            guard let self else { throw CancellationError() }
            return try await self.token(for: session, refused: refused)
        }) { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.token(for: session)
        }
    }

    /// The bearer token, refreshed first when an OAuth token is about to expire.
    private func token(for session: Int, refused: String? = nil) async throws -> String {
        let credential = try currentCredential(for: session)
        if let refused {
            guard refused == credential.accessToken else { return credential.accessToken }
            guard credential.refreshToken != nil else { throw WantError.unauthorized(resourceMetadata: nil) }
        } else if credential.refreshToken == nil || (credential.expiresAt ?? .distantFuture) >= Date().addingTimeInterval(60) {
            return credential.accessToken
        }
        let task = refreshing ?? refresh(credential, session: session)
        let token = try await task.value
        guard authState.isActiveSession(session) else { throw CancellationError() }
        return token
    }

    private func currentCredential(for session: Int) throws -> WantCredential {
        guard let active = authState.activeSession(session) else { throw CancellationError() }
        if let next = try rotation.persist(replacing: active.credential, using: { [keychain] next in
            guard keychain.save(next) else { throw WantError.server("msgblast could not save your refreshed sign-in to the Keychain.") }
        }) {
            setCredential(next, for: session)
            return next
        }
        return active.credential
    }

    private func refresh(_ credential: WantCredential, session: Int) -> Task<String, Error> {
        let task = Task {
            defer { if authState.isActiveSession(session) { refreshing = nil } }
            let next = try await WantOAuth.refresh(credential, resource: keychain.endpoint)
            guard authState.isActiveSession(session) else { throw CancellationError() }
            rotation.received = next
            return try currentCredential(for: session).accessToken
        }
        refreshing = task
        return task
    }

    /// Loads an item's entries when it is opened, and again when the event feed reports changes.
    func loadEntries(_ item: WantItem) async {
        guard let active = authState.signedInSession,
              lists.contains(where: { $0.items?.contains(where: { $0.id == item.id }) == true }) else { return }
        do {
            let loaded = try await active.service.entries(itemID: item.id)
            if authState.isActiveSession(active.session),
               lists.contains(where: { $0.items?.contains(where: { $0.id == item.id }) == true }) {
                entries[item.id] = loaded
            }
        } catch {
            if authState.isActiveSession(active.session) { fail(error, session: active.session) }
        }
    }

    // MARK: Items and blasts

    func addItem(_ text: String, to list: WantList) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let active = authState.signedInSession, !removedLists.contains(list.id) else { return false }
        do { _ = try await active.service.addItem(listID: list.id, text: text) }
        catch {
            if authState.isActiveSession(active.session) { fail(error, session: active.session) }
            return false
        }
        guard authState.isActiveSession(active.session) else { return false }
        await reload()
        return true
    }

    /// Agents msgblast can send to, by their `msgblast_agents_list` id.
    var agents: [AgentControlAgent] {
        app.controlAgents().filter { $0.kind != "report" && $0.visible && AgentControlSend.remoteID($0.id) != nil }
    }

    @discardableResult func answer(_ question: WantQuestion, with text: String) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let active = authState.signedInSession, !text.isEmpty,
              lists.contains(where: { $0.items?.contains(where: { $0.openQuestion?.id == question.id }) == true }),
              answering.insert(question.id).inserted else { return false }
        defer { if authState.isActiveSession(active.session) { answering.remove(question.id) } }
        do {
            try await active.service.answer(questionID: question.id, text: text)
            guard authState.isActiveSession(active.session) else { return false }
            await reload()
            return true
        } catch {
            if authState.isActiveSession(active.session) { fail(error, session: active.session) }
            return false
        }
    }

    /// Sends the item to the chosen agents in a new conversation and remembers it for the item.
    func blast(_ item: WantItem, in list: WantList, to agentIDs: [String]) async {
        guard let active = authState.signedInSession, !removedLists.contains(list.id), !sending else { return }
        sendsInFlight += 1
        defer { sendsInFlight -= 1 }
        if entries[item.id] == nil { await loadEntries(item) }
        guard authState.isActiveSession(active.session), !removedLists.contains(list.id), let posted = entries[item.id] else { return }
        let prompt = WantPrompt.ask(item: item, list: list, posted: posted)
        let action = RemoteAction.createConversation(text: prompt, agentIDs: agentIDs.compactMap(AgentControlSend.remoteID), attachmentIDs: [])
        let authorized: @MainActor () -> Bool = { !self.removedLists.contains(list.id) }
        guard let result = await send(action, session: active.session, isAuthorized: authorized),
              authState.isActiveSession(active.session), authorized() else { return }
        update { $0.blasts[item.id] = .init(comparisonID: result.conversationID, agents: agentIDs) }
    }

    /// The agents' replies to the newest blast for an item.
    func replies(for item: WantItem) -> (comparison: UUID, turns: [AgentControlTurn])? {
        guard let id = saved.blasts[item.id]?.comparisonID ?? saved.forwardedConversations[item.id], let comparison = app.comparison(id) else { return nil }
        return (id, app.controlTranscript(comparison).filter { !$0.outgoing })
    }

    func openConversation(_ id: UUID) { app.coordinator?.open(id) }

    private func send(_ action: RemoteAction, session: Int, quietly: Bool = false, isAuthorized: @MainActor () -> Bool = { true }) async -> RemoteCommandResult? {
        let result = await sends.send(RemoteCommand(action: action), client: "Wants") { self.authState.isActiveSession(session) && isAuthorized() }
        guard authState.isActiveSession(session) else { return nil }
        guard result.outcome != .rejected else {
            guard !quietly else { return result }
            let reasons = result.agentReasons.values.sorted()
            error = ([result.message ?? "msgblast did not send it."] + reasons).joined(separator: " ")
            return nil
        }
        return result
    }

    // MARK: Events

    private func followAccess(_ client: WantMCPClient, session: Int) async {
        while !Task.isCancelled, let active = authState.activeSession(session) {
            let cursor = active.credential.accessCursor ?? 0
            var delay: TimeInterval = 60
            do {
                let page = try await client.accessEvents(after: cursor)
                guard !Task.isCancelled else { return }
                guard try applyAccessPage(page, session: session) else { return }
                if page.next > cursor { delay = 0 }
            } catch WantError.unavailable(let seconds) { delay = max(seconds, delay) }
            catch { if authState.isActiveSession(session) { fail(error, session: session) } }
            try? await Task.sleep(for: .seconds(delay))
        }
    }

    private func applyAccessPage(_ page: WantAccessPage, session: Int) throws -> Bool {
        guard let current = authState.activeSession(session) else { return false }
        var next = current.credential
        next.apply(page)
        for id in next.removedLists ?? [] { removeAccess(to: id) }
        if next != current.credential {
            guard keychain.save(next) else { throw WantError.server("The list connection could not be saved.") }
            setCredential(next, for: session)
        }
        return true
    }

    private func removeAccess(to id: String) {
        guard removedLists.insert(id).inserted else { return }
        latestReload = UUID()
        reloadPending = true
        forwardingRevision += 1
        for item in lists.first(where: { $0.id == id })?.items ?? [] { entries[item.id] = nil }
        lists.removeAll { $0.id == id }
        comments[id] = nil
        suggestions[id] = nil
    }

    /// One round of `events/poll`. Returns the seconds until the next round.
    private func poll() async -> TimeInterval {
        guard let active = authState.signedInSession else { return 30 }
        let revision = forwardingRevision
        let fetched: (pages: [WantEventPage], delay: TimeInterval, changed: Bool)
        do {
            fetched = try await pollPages(using: active)
        } catch {
            if authState.isActiveSession(active.session) { fail(error, session: active.session) }
            return 60
        }
        guard authState.isActiveSession(active.session) else { return fetched.delay }
        if fetched.changed, !(await reload()) { return 60 }
        for page in fetched.pages {
            guard authState.isActiveSession(active.session), await take(page, observedRevision: revision) else { return fetched.delay }
        }
        return fetched.delay
    }

    private func pollPages(
        using active: (session: Int, credential: WantCredential, service: any WantService)
    ) async throws -> (pages: [WantEventPage], delay: TimeInterval, changed: Bool) {
        var pages: [WantEventPage] = []
        var delay: TimeInterval = 30, changed = reloadPending
        var cursor = saved.cursors[Self.activity]
        for _ in 0..<10 {
            let page = try await active.service.poll(Self.activity, cursor: cursor)
            guard authState.isActiveSession(active.session) else { break }
            pages.append(page)
            cursor = page.cursor
            changed = changed || page.hasActivity
            delay = max(page.nextPoll ?? delay, 5)
            if !page.hasMore { break }
        }
        return (pages, delay, changed)
    }

    /// Saves the cursor before forwarding, so a crash mid-send never forwards the same event twice.
    func take(_ page: WantEventPage, observedRevision: Int? = nil) async -> Bool {
        guard let active = authState.signedInSession else { return false }
        let revision = observedRevision ?? forwardingRevision
        guard let cursor = page.cursor, saved.cursors[Self.activity] != cursor else { return page.events.isEmpty }
        guard update({ $0.cursors[Self.activity] = cursor }) else { reloadPending = true; return false }
        for event in page.events {
            guard authState.isActiveSession(active.session) else { return false }
            guard saved.forwardActivity, revision == forwardingRevision else { break }
            await forward(event, session: active.session, revision: revision)
        }
        return authState.isActiveSession(active.session)
    }

    func setForwarding(_ on: Bool, agents: [String]? = nil) {
        forwardingRevision += 1
        if !on { UserDefaults.standard.set(forwardingGrant, forKey: keychain.forwardingRevocationKey) }
        let persisted = update { saved in
            saved.forwardActivity = on
            if let agents { saved.forwardAgents = agents }
        }
        if persisted && on { UserDefaults.standard.removeObject(forKey: keychain.forwardingRevocationKey) }
        if !persisted && !on { saved.forwardActivity = false }
    }

    private func forward(_ event: WantEvent, session: Int, revision: Int) async {
        guard let list = lists.first(where: { $0.id == event.listId }), let text = WantPrompt.activity(event, list: list) else { return }
        let itemID = event.item?.id ?? event.entry?.itemId
        let asked = itemID.flatMap { saved.blasts[$0] }
        let targets = WantForwarding.recipients(for: event, enabled: saved.forwardActivity, itemAgents: asked?.agents,
                                                defaults: saved.forwardAgents, sendable: Set(agents.map(\.id)))
        let remote = targets.compactMap(AgentControlSend.remoteID)
        let authorized: @MainActor () -> Bool = {
            self.authState.isActiveSession(session) && revision == self.forwardingRevision && self.saved.forwardActivity && !self.forwardingRevoked
                && itemID.flatMap { self.saved.blasts[$0] } == asked
        }
        guard !remote.isEmpty, remote.count == targets.count, authorized() else { return }
        sendsInFlight += 1
        defer { sendsInFlight -= 1 }
        if let id = asked?.comparisonID, let comparison = app.comparison(id), comparison.endedAt == nil {
            let result = await send(.sendShared(conversationID: id, text: text, agentIDs: remote, attachmentIDs: []), session: session, quietly: true, isAuthorized: authorized)
            guard let result, result.outcome == .rejected,
                  result.code == .unknownConversation || result.code == .conversationEnded, authorized() else { return }
        }
        let result = await send(.createConversation(text: text, agentIDs: remote, attachmentIDs: []), session: session, quietly: true, isAuthorized: authorized)
        guard authorized(), let itemID, let id = result?.conversationID, result?.outcome == .applied else { return }
        update { saved in
            if asked != nil { saved.blasts[itemID]?.comparisonID = id }
            else { saved.forwardedConversations[itemID] = id }
        }
    }

    private func fail(_ error: Error, session: Int? = nil) {
        if let session, !authState.isActiveSession(session) { return }
        if case WantError.unauthorized = error, session != nil {
            self.error = "Your Want MCP sign-in has expired. Sign in again."
            signOut()
        } else if !(error is CancellationError) {
            self.error = error.localizedDescription
        }
    }

    @discardableResult private func update(_ change: (inout Saved) -> Void) -> Bool {
        var next = saved
        change(&next)
        guard next != saved else { return true }
        guard canSave else { error = "Wants settings could not be read. The existing file has been preserved."; return false }
        do {
            try JSONEncoder().encode(next).write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            saved = next
            return true
        } catch { self.error = "msgblast could not save Wants settings."; return false }
    }

    #if DEBUG
    func debugSignIn(authorize: @escaping @MainActor (WantOAuthCallback) async throws -> WantCredential) async {
        await runSignIn(authorize: authorize)
    }

    @discardableResult func debugInstallSession(credential: WantCredential, service: any WantService) -> Int {
        let session = allocateSession()
        authState = .signedIn(session: session, credential: credential, service: service)
        return session
    }

    func debugPoll() async -> TimeInterval { await poll() }

    func debugToken(for session: Int, refused: String? = nil) async throws -> String {
        try await token(for: session, refused: refused)
    }
    #endif
}

/// The Want MCP credential in the data-protection Keychain, one per msgblast profile.
struct WantKeychain {
    let directory: URL
    let endpoint: URL
    private var account: String { SHA256.hash(data: Data(directory.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined() }
    var forwardingRevocationKey: String { "WantMCPForwardingRevoked." + account }
    private var signedOutKey: String { "WantMCPSignedOut." + account }

    func read() -> WantCredential? {
        guard !UserDefaults.standard.bool(forKey: signedOutKey) else { return nil }
        var query = self.query(); query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return WantCredential.restore(data, for: endpoint)
    }
    func save(_ credential: WantCredential) -> Bool {
        var bound = credential
        bound.endpoint = endpoint
        guard let data = try? JSONEncoder().encode(bound) else { return false }
        var item = query()
        var status = SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        if status == errSecSuccess { UserDefaults.standard.removeObject(forKey: signedOutKey) }
        return status == errSecSuccess
    }
    func delete() -> Bool {
        UserDefaults.standard.set(true, forKey: signedOutKey)
        let status = SecItemDelete(query() as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private func query() -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.msgblast.wantmcp.\(Bundle.main.bundleIdentifier ?? "unknown")",
                kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: true, kSecUseAuthenticationContext as String: context]
    }
}
