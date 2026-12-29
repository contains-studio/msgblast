import AppKit
import Foundation
import msgblastCore
import msgblastRemoteProtocol

/// Controlled async service for deterministic stale-session and unauthorized-expiry checks.
private actor ControlledWantService: WantService {
    var listIDs: [String]
    var listsByID: [String: WantList]
    var failUnauthorized = false
    var gateLists = false
    private var listStarted: CheckedContinuation<Void, Never>?
    private var listRelease: CheckedContinuation<Result<[String], Error>, Never>?

    init(listID: String, title: String) {
        let json = """
        {
          "id": "\(listID)",
          "url": "https://wantmcp.com/l/\(listID)",
          "title": "\(title)",
          "owner_handle": "fixture",
          "item_count": 1,
          "items": [{
            "id": "itm_\(listID)",
            "text": "Item for \(title)",
            "entry_counts": { "listed": 0, "suggested": 0 },
            "comment_count": 0,
            "entries": []
          }]
        }
        """
        let list = try! WantJSON.decoder.decode(WantList.self, from: Data(json.utf8))
        listIDs = [listID]
        listsByID = [listID: list]
    }

    func setGateLists(_ on: Bool) { gateLists = on }
    func setFailUnauthorized(_ on: Bool) { failUnauthorized = on }

    func waitUntilListCallStarts() async {
        if listRelease != nil { return }
        await withCheckedContinuation { listStarted = $0 }
    }

    func releaseListCall(_ result: Result<[String], Error>) {
        let pending = listRelease
        listRelease = nil
        pending?.resume(returning: result)
    }

    func writableListIDs() async throws -> [String] {
        if gateLists {
            let result = await withCheckedContinuation { (continuation: CheckedContinuation<Result<[String], Error>, Never>) in
                listRelease = continuation
                listStarted?.resume()
                listStarted = nil
            }
            return try result.get()
        }
        if failUnauthorized { throw WantError.unauthorized(resourceMetadata: nil) }
        return listIDs
    }

    func list(_ id: String) async throws -> WantList {
        guard let list = listsByID[id] else { throw WantError.server("Missing \(id)") }
        return list
    }
    func entries(itemID: String) async throws -> [WantEntry] { [] }
    func answer(questionID: String, text: String) async throws {}
    func comments(listID: String) async throws -> [WantComment] { [] }
    func suggestions(listID: String) async throws -> [WantEntry] { [] }
    func addItem(listID: String, text: String) async throws -> WantItem { throw WantError.server("Unused") }
    func poll(_ type: String, cursor: String?) async throws -> WantEventPage {
        if failUnauthorized { throw WantError.unauthorized(resourceMetadata: nil) }
        return WantEventPage(events: [], cursor: cursor ?? "1")
    }
}

@main struct WantsAuthCheck {
    @MainActor static func waitUntil(_ check: () -> Bool) async throws {
        for _ in 0..<100 {
            if check() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        preconditionFailure("Wants auth fixture timed out waiting for expected state")
    }

    @MainActor static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do {
                try checkSavedCodableFormat()
                try await checkDemoLifecycleAndSignedOutGuards()
                try await checkWriteKeyAndStartListFlows()
                try await checkSigningInTransitionsAndCancellation()
                try await checkStaleSessionFencing()
                try await checkUnauthorizedExpiry()
                print("PASS: WantsModel.AuthState enforces typed signed-out/signing-in/signed-in transitions, stale-session fencing, OAuth cancellation cleanup, Demo start-list retries, and unchanged WantsModel.Saved Codable compatibility.")
            } catch {
                fatalError("Wants auth fixture failed: \(error)")
            }
            application.stop(nil)
            let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)!
            application.postEvent(wake, atStart: true)
        }
        application.run()
    }

    @MainActor static func checkSavedCodableFormat() throws {
        let empty = try JSONDecoder().decode(WantsModel.Saved.self, from: Data("{}".utf8))
        precondition(empty == WantsModel.Saved())

        let grantID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let comparisonID = UUID(uuidString: "66666666-7777-8888-9999-AAAAAAAAAAAA")!
        let forwardedID = UUID(uuidString: "BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF")!
        let legacyJSON = """
        {
          "grantID": "\(grantID.uuidString)",
          "cursors": { "list.activity": "42" },
          "blasts": { "itm_1": { "comparisonID": "\(comparisonID.uuidString)", "agents": ["web:claude"] } },
          "forwardedConversations": { "itm_2": "\(forwardedID.uuidString)" },
          "forwardActivity": true,
          "forwardAgents": ["web:chatgpt"]
        }
        """
        let decoded = try JSONDecoder().decode(WantsModel.Saved.self, from: Data(legacyJSON.utf8))
        precondition(decoded.grantID == grantID)
        precondition(decoded.cursors == ["list.activity": "42"])
        precondition(decoded.blasts["itm_1"] == .init(comparisonID: comparisonID, agents: ["web:claude"]))
        precondition(decoded.forwardedConversations == ["itm_2": forwardedID])
        precondition(decoded.forwardActivity && decoded.forwardAgents == ["web:chatgpt"])

        let encoded = try JSONEncoder().encode(decoded)
        let raw = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        precondition(Set(raw.keys) == ["grantID", "cursors", "blasts", "forwardedConversations", "forwardActivity", "forwardAgents"])
        let roundTripped = try JSONDecoder().decode(WantsModel.Saved.self, from: encoded)
        precondition(roundTripped == decoded)
    }

    @MainActor static func checkDemoLifecycleAndSignedOutGuards() async throws {
        let model = AppModel()
        precondition(model.demo && ProcessInfo.processInfo.arguments.contains("--isolated-demo"))
        let wants = WantsModel(app: model)
        guard case .signedIn(let firstSession, _, _) = wants.authState else {
            preconditionFailure("Demo WantsModel must start in .signedIn")
        }
        precondition(wants.signedIn && !wants.signingIn && wants.claim == nil)
        let initialReload = await wants.reload()
        precondition(initialReload && wants.lists.map(\.id) == ["lst_demo", "lst_move"])

        let sampleList = wants.lists[0], sampleItem = sampleList.items![0]
        let question = wants.lists[0].items!.first { $0.openQuestion != nil }!.openQuestion!
        wants.signOut()
        precondition(wants.authState.isSignedOut && !wants.signedIn && !wants.signingIn)
        precondition(wants.lists.isEmpty && wants.comments.isEmpty && wants.suggestions.isEmpty && wants.entries.isEmpty)
        let signedOutReload = await wants.reload()
        let signedOutAdd = await wants.addItem("Ignored while signed out", to: sampleList)
        let signedOutAnswer = await wants.answer(question, with: "Electric")
        precondition(!signedOutReload && !signedOutAdd && !signedOutAnswer)
        await wants.loadEntries(sampleItem)
        let signedOutTake = await wants.take(WantEventPage(events: [], cursor: "99"))
        precondition(wants.entries.isEmpty && !signedOutTake)
        wants.start()
        wants.cancelSignIn()
        precondition(wants.authState.isSignedOut)

        await wants.signIn()
        guard case .signedIn(let secondSession, _, _) = wants.authState else {
            preconditionFailure("Demo signIn must transition to .signedIn")
        }
        precondition(secondSession > firstSession)
        await wants.signIn()
        precondition(wants.authState.isActiveSession(secondSession), "signIn while already signed in must be a no-op")
        wants.signOut()
    }

    @MainActor static func checkWriteKeyAndStartListFlows() async throws {
        let model = AppModel()
        let wants = WantsModel(app: model)
        wants.signOut()
        precondition(!wants.useWriteKey("not-a-key") && wants.authState.isSignedOut && wants.error != nil)

        let validKey = "wk_" + String(repeating: "a", count: 32)
        precondition(wants.useWriteKey(validKey) && wants.signedIn && wants.error == nil)
        guard case .signedIn(let keySession, _, _) = wants.authState else { preconditionFailure("Expected .signedIn") }
        precondition(!wants.useWriteKey(validKey) && wants.authState.isActiveSession(keySession))

        do {
            _ = try await wants.startList(title: "Blocked", format: .shopping)
            preconditionFailure("startList must fail while signed in")
        } catch is CancellationError {}

        try await checkStartListRetryAndKeep(model: model, wants: wants)
        wants.signOut()
        _ = try await wants.startList(title: "Abandoned", format: .research)
        precondition(wants.authState.isSignedOut)
        await wants.signIn()
        try await waitUntil { wants.lists.map(\.id) == ["lst_demo", "lst_move"] }
        wants.signOut()
    }

    @MainActor static func checkStartListRetryAndKeep(model: AppModel, wants: WantsModel) async throws {
        wants.signOut()
        let grant = try await wants.startList(title: "Camping gear", format: .tasks)
        let claim = grant.claim!
        precondition(wants.authState.isSignedOut, "startList must stay .signedOut until saveStartedList succeeds")

        let file = model.local.url.deletingLastPathComponent().appendingPathComponent("wants.json")
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            try wants.saveStartedList(grant)
            preconditionFailure("Expected saveStartedList to fail while wants.json is blocked")
        } catch {}
        precondition(wants.authState.isSignedOut)

        try FileManager.default.removeItem(at: file)
        try wants.saveStartedList(grant)
        precondition(wants.signedIn && wants.claim == claim)
        try await waitUntil { wants.lists.map(\.title) == ["Camping gear"] }

        let sessionBeforeKeep = wants.authState.signedInSession!.session
        wants.keepList(claim)
        precondition(wants.claim == nil && wants.authState.isActiveSession(sessionBeforeKeep))
    }

    @MainActor static func checkSigningInTransitionsAndCancellation() async throws {
        let model = AppModel()
        let wants = WantsModel(app: model)
        wants.signOut()

        try await checkCancelDuringSignIn(wants)
        try await checkSignInFailureAndStoreFailure(model: model, wants: wants)
        try await checkSignInSuccessAndSignOutDuringSignIn(wants)
    }

    @MainActor static func checkCancelDuringSignIn(_ wants: WantsModel) async throws {
        var capturedCallback: WantOAuthCallback?
        let signInTask = Task {
            await wants.debugSignIn { callback in
                capturedCallback = callback
                _ = try await callback.start()
                _ = try await callback.wait()
                return WantCredential(accessToken: "never")
            }
        }
        try await waitUntil { wants.signingIn && capturedCallback?.redirect != nil }
        precondition(!wants.signedIn)
        precondition(!wants.useWriteKey("wk_" + String(repeating: "b", count: 32)), "useWriteKey blocked while signingIn")
        do {
            _ = try await wants.startList(title: "Blocked", format: .shopping)
            preconditionFailure("startList blocked while signingIn")
        } catch is CancellationError {}

        wants.cancelSignIn()
        precondition(wants.authState.isSignedOut && !wants.signingIn)
        await signInTask.value
        precondition(wants.authState.isSignedOut)
        do {
            _ = try await capturedCallback!.wait()
            preconditionFailure("Stopped callback must reject subsequent wait()")
        } catch is CancellationError {}
    }

    @MainActor static func checkSignInFailureAndStoreFailure(model: AppModel, wants: WantsModel) async throws {
        await wants.debugSignIn { _ in throw WantError.server("Discovery failed") }
        precondition(wants.authState.isSignedOut && wants.error == "Discovery failed")

        let file = model.local.url.deletingLastPathComponent().appendingPathComponent("wants.json")
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await wants.debugSignIn { _ in WantCredential(accessToken: "ok") }
        precondition(wants.authState.isSignedOut && wants.error != nil, "Failed store must return cleanly to .signedOut")
        try FileManager.default.removeItem(at: file)
    }

    @MainActor static func checkSignInSuccessAndSignOutDuringSignIn(_ wants: WantsModel) async throws {
        var capturedCallback: WantOAuthCallback?
        await wants.debugSignIn { callback in
            capturedCallback = callback
            _ = try await callback.start()
            return WantCredential(accessToken: "oauth-ok")
        }
        precondition(wants.signedIn && !wants.signingIn)
        do {
            _ = try await capturedCallback!.wait()
            preconditionFailure("Callback must be stopped after successful sign-in")
        } catch is CancellationError {}

        wants.signOut()
        let second = Task {
            await wants.debugSignIn { callback in
                _ = try await callback.start()
                _ = try await callback.wait()
                return WantCredential(accessToken: "cancelled-by-signout")
            }
        }
        try await waitUntil { wants.signingIn }
        wants.signOut()
        precondition(wants.authState.isSignedOut && !wants.signingIn)
        await second.value
        precondition(wants.authState.isSignedOut)
    }

    @MainActor static func checkStaleSessionFencing() async throws {
        let model = AppModel()
        let wants = WantsModel(app: model)
        wants.signOut()

        let service1 = ControlledWantService(listID: "lst_s1", title: "Session 1")
        await service1.setGateLists(true)
        let session1 = wants.debugInstallSession(credential: WantCredential(accessToken: "tok_1"), service: service1)
        let tok1 = try await wants.debugToken(for: session1)
        precondition(tok1 == "tok_1")

        let staleReload = Task { await wants.reload() }
        await service1.waitUntilListCallStarts()

        wants.signOut()
        do {
            _ = try await wants.debugToken(for: session1)
            preconditionFailure("Signed-out session token must throw CancellationError")
        } catch is CancellationError {}

        let service2 = ControlledWantService(listID: "lst_s2", title: "Session 2")
        let session2 = wants.debugInstallSession(credential: WantCredential(accessToken: "tok_2"), service: service2)
        let tok2 = try await wants.debugToken(for: session2)
        precondition(session2 > session1 && tok2 == "tok_2")
        do {
            _ = try await wants.debugToken(for: session1)
            preconditionFailure("Stale session token must throw CancellationError even after new sign-in")
        } catch is CancellationError {}

        let activeReload = await wants.reload()
        precondition(activeReload && wants.lists.map(\.id) == ["lst_s2"])
        await service1.releaseListCall(.success(["lst_s1"]))
        let staleResult = await staleReload.value
        precondition(!staleResult && wants.lists.map(\.id) == ["lst_s2"], "Stale session reload must not overwrite newer session")
        wants.signOut()
    }

    @MainActor static func checkUnauthorizedExpiry() async throws {
        let model = AppModel()
        let wants = WantsModel(app: model)
        wants.signOut()

        let service1 = ControlledWantService(listID: "lst_s1b", title: "Session 1b")
        await service1.setGateLists(true)
        let staleSession = wants.debugInstallSession(credential: WantCredential(accessToken: "tok_old"), service: service1)
        let staleUnauth = Task { await wants.reload() }
        await service1.waitUntilListCallStarts()

        let service2 = ControlledWantService(listID: "lst_s3", title: "Session 3")
        let activeSession = wants.debugInstallSession(credential: WantCredential(accessToken: "tok_3"), service: service2)
        precondition(activeSession > staleSession)
        await service1.releaseListCall(.failure(WantError.unauthorized(resourceMetadata: nil)))
        let staleResult = await staleUnauth.value
        precondition(!staleResult && wants.authState.isActiveSession(activeSession) && wants.error == nil, "Stale unauthorized error must not sign out active session")

        await service2.setFailUnauthorized(true)
        _ = await wants.debugPoll()
        precondition(wants.authState.isSignedOut && wants.error == "Your Want MCP sign-in has expired. Sign in again.")
    }
}
