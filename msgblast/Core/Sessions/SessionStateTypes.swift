import Foundation

/// Explicit desktop-app connection state replacing coupled `desktopReady`,
/// `desktopCheckFailure`, and `desktopStatus` flags.
/// Because `.ready` and `.failed` are mutually exclusive cases,
/// `desktopReady == true && desktopCheckFailure != nil` is unrepresentable.
public enum DesktopConnectionState: Equatable, Sendable {
    case disconnected(status: String)
    case checking(status: String)
    case ready(status: String)
    case failed(status: String, failure: String)

    public static let initial = DesktopConnectionState.disconnected(
        status: "Connect an open app conversation."
    )

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var isChecking: Bool {
        if case .checking = self { return true }
        return false
    }

    public var status: String {
        switch self {
        case .disconnected(let status), .checking(let status), .ready(let status), .failed(let status, _):
            return status
        }
    }

    public var failure: String? {
        if case .failed(_, let failure) = self { return failure }
        return nil
    }

    public mutating func beginChecking(status: String) {
        self = .checking(status: status)
    }

    public mutating func markReady(status: String) {
        self = .ready(status: status)
    }

    public mutating func markFailed(_ message: String) {
        self = .failed(status: message, failure: message)
    }

    public mutating func markDisconnected(status: String) {
        self = .disconnected(status: status)
    }

    /// Drops readiness without discarding an existing check failure.
    public mutating func invalidateReadiness() {
        switch self {
        case .ready(let status), .checking(let status):
            self = .disconnected(status: status)
        case .disconnected, .failed:
            break
        }
    }

    /// Exits `.checking` without losing a terminal `.ready` or `.failed` outcome.
    public mutating func finishChecking() {
        if case .checking(let status) = self {
            self = .disconnected(status: status)
        }
    }

    /// Updates visible status text while retaining readiness or any recorded failure for recovery UI.
    public mutating func updateStatusPreservingFailure(_ status: String) {
        switch self {
        case .disconnected:
            self = .disconnected(status: status)
        case .checking:
            self = .checking(status: status)
        case .ready:
            self = .ready(status: status)
        case .failed(_, let failure):
            self = .failed(status: status, failure: failure)
        }
    }
}

/// Proof token minted only by `SessionRunState.beginSend()`.
/// Send execution entry points accepting this lease cannot be invoked while
/// the session is shutting down or already sending.
public struct SessionSendLease: Sendable {
    fileprivate init() {}
}

/// Proof token minted only by `SessionRunState.beginRefresh()`.
/// Refresh entry points accepting this lease cannot start once shutdown begins.
public struct SessionRefreshLease: Sendable {
    fileprivate init() {}
}

/// Explicit session run lifecycle replacing overlapping `isSending`, `loading`,
/// and `shuttingDown` flags. Shutdown is absorbing: no new sends or refreshes
/// can start after `beginShutdown()`, while an in-flight send finishes draining
/// so `cancelAndWait()` observes completion.
public enum SessionRunState: Equatable, Sendable {
    case idle
    case connecting
    case sending(loading: Bool = false)
    case shuttingDown(drainingSend: Bool = false, loading: Bool = false)

    public var isSending: Bool {
        switch self {
        case .sending, .shuttingDown(drainingSend: true, _):
            return true
        case .idle, .connecting, .shuttingDown(drainingSend: false, _):
            return false
        }
    }

    public var isLoading: Bool {
        switch self {
        case .idle:
            return false
        case .connecting:
            return true
        case .sending(let loading):
            return loading
        case .shuttingDown(_, let loading):
            return loading
        }
    }

    public var isShuttingDown: Bool {
        if case .shuttingDown = self { return true }
        return false
    }

    public var canStartWork: Bool { !isShuttingDown }
    public var canBeginSend: Bool { !isSending && !isShuttingDown }

    public mutating func setLoading(_ loading: Bool) {
        switch self {
        case .idle:
            if loading { self = .connecting }
        case .connecting:
            if !loading { self = .idle }
        case .sending:
            self = .sending(loading: loading)
        case .shuttingDown(let drainingSend, _):
            self = .shuttingDown(drainingSend: drainingSend, loading: loading)
        }
    }

    public mutating func beginSend() -> SessionSendLease? {
        switch self {
        case .idle:
            self = .sending(loading: false)
            return SessionSendLease()
        case .connecting:
            self = .sending(loading: true)
            return SessionSendLease()
        case .sending, .shuttingDown:
            return nil
        }
    }

    public mutating func endSend(_ lease: SessionSendLease) {
        _ = lease
        switch self {
        case .sending(let loading):
            self = loading ? .connecting : .idle
        case .shuttingDown(drainingSend: true, let loading):
            self = .shuttingDown(drainingSend: false, loading: loading)
        case .idle, .connecting, .shuttingDown(drainingSend: false, _):
            assertionFailure("SessionRunState.endSend called without an active send")
        }
    }

    public func beginRefresh() -> SessionRefreshLease? {
        guard !isShuttingDown else { return nil }
        return SessionRefreshLease()
    }

    public mutating func beginShutdown() {
        switch self {
        case .idle:
            self = .shuttingDown(drainingSend: false, loading: false)
        case .connecting:
            self = .shuttingDown(drainingSend: false, loading: true)
        case .sending(let loading):
            self = .shuttingDown(drainingSend: true, loading: loading)
        case .shuttingDown:
            break
        }
    }
}

/// Explicit storage health replacing separate `storageFailed` and
/// `grokBotReplyStorageFailure` properties so a retryable Grok Bot callback ID
/// can exist only when storage is in the failed state.
public enum SessionStorageState: Equatable, Sendable {
    case available
    case failed(retryableGrokBotAttemptID: UUID? = nil)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    public var isFailed: Bool { !isAvailable }

    public func canRetryGrokBotReply(attemptID: UUID) -> Bool {
        if case .failed(let retryable) = self { return retryable == attemptID }
        return false
    }
}
