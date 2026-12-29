import Foundation

@MainActor
extension WebAgentSession {
    public func checkNativeAccount() async -> Bool {
        guard provider.personalAgentProvider != nil, !shuttingDown else { return false }
        connect()
        // Finish any earlier status check, then request a current result.
        while refreshing || loading {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
            guard !shuttingDown else { return false }
        }
        await refresh()
        return !Task.isCancelled && !shuttingDown && !loading && snapshot.ready
    }

    func refreshLocalCLI(_ localProvider: PersonalAgentProvider) async {
        guard !loading, !refreshing else { return }
        refreshing = true
        setLoading(true)
        defer { refreshing = false; setLoading(false) }
        if fixture {
            accountStatus = .subscription
        } else {
            installedAgent = await LocalPersonalAgent.discover().first { $0.provider == localProvider }
            accountStatus = if let installedAgent { await LocalPersonalAgent.accountStatus(using: installedAgent) } else { .unknown }
        }
        updateNativeSnapshot()
    }

    func conversationWorkingDirectory(_ id: UUID) -> URL {
        storageURL.deletingLastPathComponent().appendingPathComponent("local-conversations/\(provider.localConversationDirectoryName)/\(id.uuidString)", isDirectory: true)
    }

    func localCLISnapshotStatus() -> (ready: Bool, reason: String) {
        let ready = isEnabled && !storageFailed && (fixture || (installedAgent != nil && [.subscription, .apiKey, .other].contains(accountStatus)))
        let reason: String
        if !isEnabled {
            reason = "Enable \(provider.name) in Settings to send."
        } else if installedAgent == nil && !fixture {
            reason = "Install \(provider.personalAgentProvider!.name), then sign in with your local account."
        } else {
            reason = accountStatus.label
        }
        return (ready, reason)
    }
}
