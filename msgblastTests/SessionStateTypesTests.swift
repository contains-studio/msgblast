import XCTest
@testable import msgblastCore

final class SessionStateTypesTests: XCTestCase {
    func testDesktopConnectionStateInvariantsAndTransitions() {
        var state = DesktopConnectionState.initial
        XCTAssertFalse(state.isReady)
        XCTAssertFalse(state.isChecking)
        XCTAssertNil(state.failure)
        XCTAssertEqual(state.status, "Connect an open app conversation.")

        state.beginChecking(status: "Checking Muse…")
        XCTAssertTrue(state.isChecking)
        XCTAssertFalse(state.isReady)
        XCTAssertNil(state.failure)

        state.markFailed("Window missing")
        XCTAssertFalse(state.isReady)
        XCTAssertEqual(state.status, "Window missing")
        XCTAssertEqual(state.failure, "Window missing")

        state.invalidateReadiness()
        XCTAssertEqual(state.failure, "Window missing", "Invalidating readiness must preserve an observed failure")

        state.updateStatusPreservingFailure("Open Muse and sign in.")
        XCTAssertEqual(state.status, "Open Muse and sign in.")
        XCTAssertEqual(state.failure, "Window missing")

        state.markReady(status: "Connected to Muse")
        XCTAssertTrue(state.isReady)
        XCTAssertNil(state.failure, "Ready state cannot carry a check failure")
        XCTAssertEqual(state.status, "Connected to Muse")

        state.invalidateReadiness()
        XCTAssertFalse(state.isReady)
        XCTAssertNil(state.failure)
        XCTAssertEqual(state.status, "Connected to Muse")

        state.beginChecking(status: "Opening Muse…")
        state.finishChecking()
        XCTAssertEqual(state, .disconnected(status: "Opening Muse…"))
    }

    func testSessionRunStateBlocksSendsAndRefreshesDuringShutdown() {
        var state = SessionRunState.idle
        XCTAssertFalse(state.isSending)
        XCTAssertFalse(state.isLoading)
        XCTAssertFalse(state.isShuttingDown)
        XCTAssertNotNil(state.beginRefresh())

        state.setLoading(true)
        XCTAssertEqual(state, .connecting)
        XCTAssertTrue(state.isLoading)

        let sendLease = state.beginSend()
        XCTAssertNotNil(sendLease)
        XCTAssertEqual(state, .sending(loading: true))
        XCTAssertTrue(state.isSending)
        XCTAssertTrue(state.isLoading)
        XCTAssertNil(state.beginSend(), "Concurrent sends must be rejected")
        XCTAssertNotNil(state.beginRefresh(), "In-flight sends may still refresh")

        state.beginShutdown()
        XCTAssertTrue(state.isShuttingDown)
        XCTAssertTrue(state.isSending, "In-flight send must stay observable until drained")
        XCTAssertNil(state.beginSend(), "Shutdown must prevent starting another send")
        XCTAssertNil(state.beginRefresh(), "Shutdown must prevent starting a refresh")

        if let sendLease { state.endSend(sendLease) }
        XCTAssertTrue(state.isShuttingDown, "Shutdown is absorbing")
        XCTAssertFalse(state.isSending)
        XCTAssertNil(state.beginSend())

        state.setLoading(false)
        XCTAssertEqual(state, .shuttingDown(drainingSend: false, loading: false))
    }

    func testSessionRunStateRestoresIdleAfterNormalSend() {
        var state = SessionRunState.idle
        guard let lease = state.beginSend() else {
            return XCTFail("Expected send lease from idle state")
        }
        XCTAssertEqual(state, .sending(loading: false))
        state.setLoading(true)
        XCTAssertTrue(state.isLoading)
        state.setLoading(false)
        state.endSend(lease)
        XCTAssertEqual(state, .idle)
    }

    func testSessionStorageStateTracksRetryableGrokBotAttemptOnlyWhenFailed() {
        let attemptID = UUID()
        let otherID = UUID()
        var storage = SessionStorageState.available
        XCTAssertTrue(storage.isAvailable)
        XCTAssertFalse(storage.canRetryGrokBotReply(attemptID: attemptID))

        storage = .failed()
        XCTAssertFalse(storage.isAvailable)
        XCTAssertFalse(storage.canRetryGrokBotReply(attemptID: attemptID))

        storage = .failed(retryableGrokBotAttemptID: attemptID)
        XCTAssertFalse(storage.isAvailable)
        XCTAssertTrue(storage.canRetryGrokBotReply(attemptID: attemptID))
        XCTAssertFalse(storage.canRetryGrokBotReply(attemptID: otherID))
    }

    @MainActor
    func testWebAgentSessionBlocksSendAndConnectAfterShutdown() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("msgblast-state-types-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let providers: [WebProvider] = [.muse, .museApp, .claudeCode, .grokbot]
        for provider in providers {
            let session = WebAgentSession(
                provider: provider,
                storageURL: directory.appendingPathComponent("\(provider.rawValue).json"),
                fixture: true
            )
            session.setEnabled(true)
            session.beginShutdown()
            XCTAssertTrue(session.runState.isShuttingDown)
            session.connect()
            XCTAssertFalse(session.connected, "\(provider.rawValue) must not connect after shutdown")
            let attempt = await session.send("Should not run")
            XCTAssertNil(attempt, "\(provider.rawValue) must not start a send after shutdown")
            XCTAssertTrue(session.state.attempts.isEmpty)
        }
    }

    @MainActor
    func testWebAgentSessionDesktopConnectionStateClearsFailureOnSuccessAndInvalidatesOnSwitch() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("msgblast-desktop-conn-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let appURL = URL(fileURLWithPath: "/Fixture/Muse.app")
        var failOpen = true
        let client = DesktopAppInstallationClient(
            inspect: { _ in DesktopAppInstallation(url: appURL, processID: failOpen ? nil : 42) },
            open: { _, _ in
                if failOpen {
                    throw NSError(domain: "Fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Muse failed to open"])
                }
            }
        )
        let session = WebAgentSession(
            provider: .museApp,
            storageURL: directory.appendingPathComponent("muse.json"),
            fixture: true,
            museApp: .shared,
            desktopApps: client
        )
        defer { session.beginShutdown() }
        session.setEnabled(true)

        let prepared = await session.prepareDesktopConnection()
        XCTAssertFalse(prepared)
        XCTAssertEqual(session.desktopCheckFailure, "Muse failed to open")
        XCTAssertFalse(session.desktopReady)

        failOpen = false
        session.refreshDesktopInstallation()
        await session.connectDesktopConversation()
        XCTAssertTrue(session.desktopReady)
        XCTAssertNil(session.desktopCheckFailure)

        session.updateState { $0.comparisonID = UUID() }
        XCTAssertFalse(session.desktopReady)
        XCTAssertNil(session.desktopCheckFailure)
    }
}
