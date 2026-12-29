import AppKit
import Foundation
import WebKit

@MainActor
extension WebAgentSession {
    /// Register only this website's cookies before loading its onboarding page.
    /// Existing comparison accounts must not be replaced by another browser profile.
    public func registerBrowserCookies(_ cookies: [HTTPCookie]) async throws -> Int {
        guard !provider.usesNativeConversation, !storageFailed, !isSending, !shuttingDown else {
            throw WebSessionFailure.notSent("This account cannot import a browser login right now.")
        }
        // Back can return here after a provider page has already opened. Flush
        // its draft and reconcile any manual submission before changing cookies.
        try await saveBrowserDrafts()
        guard state.conversationURLs.isEmpty, state.comparisonID == nil, state.dotsURL == nil else {
            throw WebSessionFailure.notSent("Sign in to the account used by your saved conversations.")
        }
        let host = provider.browserCookieHost
        let belongsToProvider: (HTTPCookie) -> Bool = { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return BrowserLoginImporter.matches(domain: domain, websiteHost: host)
        }
        let applicable = cookies.filter { belongsToProvider($0) && ($0.expiresDate.map { $0 > Date() } ?? true) }
        let store = websiteDataStore.httpCookieStore
        let replacingImport = await restoreBrowserImportBaseline(store: store, belongsToProvider: belongsToProvider)
        if fixture { fixtureBrowserSignInRequired = applicable.isEmpty }
        guard !applicable.isEmpty else {
            if connected && (fixture || replacingImport) { reload() }
            return 0
        }
        if browserImportCookieBaseline == nil {
            browserImportCookieBaseline = await store.allCookies().filter(belongsToProvider)
        }
        for cookie in applicable {
            try Task.checkCancellation()
            await store.setCookie(cookie)
        }
        let registered = await store.allCookies()
        if connected { reload() }
        return Self.countRegisteredCookies(applicable, registered: registered)
    }

    private func restoreBrowserImportBaseline(
        store: WKHTTPCookieStore,
        belongsToProvider: (HTTPCookie) -> Bool
    ) async -> Bool {
        // A second profile must replace this setup's first import, including
        // server-refreshed cookies, while retaining the original app session.
        guard let baseline = browserImportCookieBaseline else { return false }
        for cookie in await store.allCookies() where belongsToProvider(cookie) {
            await store.deleteCookie(cookie)
        }
        for cookie in baseline {
            await store.setCookie(cookie)
        }
        return true
    }

    private static func countRegisteredCookies(_ applicable: [HTTPCookie], registered: [HTTPCookie]) -> Int {
        applicable.filter { candidate in
            registered.contains {
                $0.name == candidate.name && $0.domain == candidate.domain &&
                $0.path == candidate.path && $0.value == candidate.value
            }
        }.count
    }

    // Inspect rendered account controls afresh; send readiness also includes busy pages and dialogs.
    public func checkSignIn() async -> Bool? {
        guard !provider.usesNativeConversation else { return nil }
        connect()
        do {
            for _ in 0..<40 {
                try Task.checkCancellation()
                if !loading, !webView.isLoading, webView.url != nil { break }
                try await Task.sleep(for: .milliseconds(250))
            }
            guard !loading, !webView.isLoading, canInspectWebsite else { return nil }
            let generation = navigationGeneration
            let result = try await webView.callAsyncJavaScript(script.signInStatus, arguments: [:], in: nil, contentWorld: .defaultClient)
            guard !loading, !webView.isLoading, generation == navigationGeneration, let result else { return nil }
            var fresh = try JSONDecoder().decode(WebPageSnapshot.self, from: JSONSerialization.data(withJSONObject: result))
            if fresh.url == snapshot.url {
                fresh.messages = snapshot.messages
                fresh.submissionInterrupted = snapshot.submissionInterrupted
            }
            if snapshot != fresh { snapshot = fresh }
            if fixture, fresh.signedIn == true { fixtureBrowserSignInRequired = false }
            return fresh.signedIn
        } catch { return nil }
    }

    var canInspectWebsite: Bool {
        guard let url = webView.url else { return false }
        return url.scheme == "https" && url.host == provider.homeURL.host
    }

    public func closePopup() { popup = nil; popupURL = ""; Task { await refresh() } }

    func refreshPages() async {
        guard connected, !shuttingDown, !flushingDrafts else { return }
        for page in Array(pages.values) { await refreshPage(page) }
        await unloadInactivePages()
    }

    func refreshPage(_ page: WebConversationPage) async {
        guard !shuttingDown, !flushingDrafts, !page.loading, !page.refreshing, pages[page.key] === page else { return }
        page.refreshing = true
        defer { page.refreshing = false }
        guard let url = page.view.url, url.scheme == "https", url.host == provider.homeURL.host else {
            handleUninspectablePage(page)
            return
        }
        let generation = page.generation
        do {
            try await inspectAndApplyPageSnapshot(page, url: url, generation: generation)
        } catch {
            handlePageRefreshError(error, page: page, generation: generation)
        }
    }

    private func handleUninspectablePage(_ page: WebConversationPage) {
        var current = WebPageSnapshot()
        current.url = page.view.url?.absoluteString ?? ""
        current.reason = "Sign in to \(provider.name) and open this comparison’s chat."
        page.snapshot = current
        if provider != .dots { clearAvatar(in: page) }
        if provider == .dots, state.savedAvatar != nil || state.dotsURL != nil,
           ["/auth/login", "/auth/logout", "/login", "/logout"].contains(page.view.url?.path ?? "") {
            clearSavedDot(in: page)
        }
        publish(page)
    }

    private func inspectAndApplyPageSnapshot(_ page: WebConversationPage, url: URL, generation: Int) async throws {
        if (provider == .chatgpt || provider == .dots || provider.isShoppingWebsite) && !isSending && provider.isChatURL(url) {
            _ = try await page.view.callAsyncJavaScript(script.configureInitialLayout, arguments: ["pageZoom": page.view.pageZoom], in: nil, contentWorld: .defaultClient)
            guard generation == page.generation, !shuttingDown, !flushingDrafts else { return }
        }
        let result = try await page.view.callAsyncJavaScript(script.inspect, arguments: [:], in: nil, contentWorld: .defaultClient)
        guard generation == page.generation, !shuttingDown, !flushingDrafts, let result else { return }
        let fresh = try JSONDecoder().decode(WebPageSnapshot.self, from: JSONSerialization.data(withJSONObject: result))
        // WebKit can expose the destination before its new document replaces about:blank.
        guard matchesDisplayedPageURL(inspected: fresh.url, displayed: page.view.url) else { return }
        page.snapshot = fresh
        if provider == .dots, page.snapshot.signedOut == true {
            clearSavedDot(in: page)
            publish(page)
            return
        }
        recordCurrentDot(from: page.snapshot, in: page)
        reconcileUnconfirmedReceipt(in: page)
        reconcileManualSubmission(in: page)
        try await restorePageDraftIfNeeded(page, generation: generation)
        guard generation == page.generation, !shuttingDown, !flushingDrafts else { return }
        try recordDraft(in: page, from: page.snapshot)
        clearReadinessErrorIfReady(page)
        publish(page)
        await refreshAvatar(in: page, generation: generation)
    }

    private func matchesDisplayedPageURL(inspected: String, displayed: URL?) -> Bool {
        guard let inspectedURL = URL(string: inspected), let displayedURL = displayed else { return false }
        if inspectedURL == displayedURL { return true }
        guard let canonical = provider.canonicalConversationURL(inspectedURL) else { return false }
        return canonical == provider.canonicalConversationURL(displayedURL)
    }

    private func restorePageDraftIfNeeded(_ page: WebConversationPage, generation: Int) async throws {
        if page.snapshot.draftAvailable != true || page.snapshot.signedIn == false { page.restoredDraft = false }
        // Restore only an empty editor at its saved destination; restoring never submits.
        guard !page.restoredDraft, page.snapshot.ready, page.snapshot.url == comparisonURL(for: page.comparisonID).absoluteString else { return }
        if !page.snapshot.hasDraft, let draft = state.webDrafts[draftKey(for: page.comparisonID)],
           !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let restored = try await page.view.callAsyncJavaScript(script.prepare, arguments: ["text": draft], in: nil, contentWorld: .defaultClient) as? [String: Any]
            guard generation == page.generation, !shuttingDown, !flushingDrafts else { return }
            if restored?["ok"] as? Bool == true {
                page.snapshot.draft = draft
                page.restoredDraft = true
            }
        } else if provider.sharesOneConversation, state.webDrafts[Self.sharedDraftKey] == nil,
                  state.webDrafts.values.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            // Ambiguous legacy drafts remain available for explicit
            // recovery; an empty editor must not mark them discarded.
            page.restoredDraft = false
        } else {
            page.restoredDraft = true
        }
    }

    private func clearReadinessErrorIfReady(_ page: WebConversationPage) {
        if page.snapshot.ready, page.snapshot.url == comparisonURL(for: page.comparisonID).absoluteString,
           let readiness = page.readinessError, page.error == readiness {
            page.error = nil
            page.readinessError = nil
        }
    }

    private func handlePageRefreshError(_ error: Error, page: WebConversationPage, generation: Int) {
        _ = error
        guard generation == page.generation, !shuttingDown, !flushingDrafts else { return }
        if storageFailed {
            self.error = "Could not save this comparison’s draft. Repair storage before quitting."
            return
        }
        var current = WebPageSnapshot()
        current.reason = "\(provider.name)’s page is not ready. Reload or use the page directly."
        page.snapshot = current
        if provider != .dots { clearAvatar(in: page) }
        publish(page)
    }

    private func recordDraft(in page: WebConversationPage, from snapshot: WebPageSnapshot) throws {
        // An unavailable editor is not an empty draft. Failed restoration retains its saved text.
        guard snapshot.draftAvailable == true, snapshot.signedIn != false,
              page.restoredDraft || snapshot.hasDraft else { return }
        let key = draftKey(for: page.comparisonID)
        if state.webDrafts[key] != snapshot.draft {
            state.webDrafts[key] = snapshot.draft
            try save()
        }
    }

    // Read the editors directly at Quit rather than waiting for unrelated avatar/media polling.
    public func saveBrowserDrafts() async throws {
        guard !provider.usesNativeConversation, connected else { return }
        flushingDrafts = true
        defer { flushingDrafts = false }
        for page in Array(pages.values) where !page.loading && page.view.url != nil {
            let generation = page.generation
            let result = try await page.view.callAsyncJavaScript(script.inspect, arguments: [:], in: nil, contentWorld: .defaultClient)
            guard generation == page.generation, pages[page.key] === page, let result else { continue }
            let fresh = try JSONDecoder().decode(WebPageSnapshot.self, from: JSONSerialization.data(withJSONObject: result))
            page.snapshot = fresh
            reconcileManualSubmission(in: page)
            try recordDraft(in: page, from: fresh)
        }
        try save()
    }

    // Four recent panes per account normally suffice. Freshly inspect each candidate:
    // an edit or a pending reply may have arrived since its last polling snapshot.
    func unloadInactivePages(limit: Int = 4) async {
        guard pages.count > limit, !shuttingDown, !flushingDrafts else { return }
        let candidates = pages.values.sorted { $0.lastUsed < $1.lastUsed }
        for page in candidates where pages.count > limit {
            await unloadPageIfSafe(page)
        }
    }

    private func unloadPageIfSafe(_ page: WebConversationPage) async {
        guard page !== activePage, !page.loading, !page.refreshing else { return }
        let generation = page.generation
        page.refreshing = true
        defer { page.refreshing = false }
        do {
            let result = try await page.view.callAsyncJavaScript(script.inspect, arguments: [:], in: nil, contentWorld: .defaultClient)
            guard !shuttingDown, !flushingDrafts, generation == page.generation, pages[page.key] === page, let result else { return }
            let fresh = try JSONDecoder().decode(WebPageSnapshot.self, from: JSONSerialization.data(withJSONObject: result))
            page.snapshot = fresh
            try recordDraft(in: page, from: fresh)
            guard canUnloadInactivePage(page, fresh: fresh) else { return }
            page.view.navigationDelegate = nil; page.view.uiDelegate = nil
            page.view.stopLoading()
            pages.removeValue(forKey: page.key)
        } catch { return } // A page we could not inspect safely stays alive.
    }

    private func canUnloadInactivePage(_ page: WebConversationPage, fresh: WebPageSnapshot) -> Bool {
        guard page !== activePage, fresh.ready, fresh.draftAvailable == true, !fresh.hasDraft,
              page.restoredDraft, state.webDrafts[page.key, default: ""].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              unresolvedWebAttempt(for: page.comparisonID) == nil else { return false }
        if page.comparisonID == nil {
            return !fresh.messages.contains(where: { $0.role == "user" })
        }
        guard let saved = state.conversationURLs[page.key],
              provider.canonicalConversationURL(page.view.url ?? provider.newChatURL) == saved,
              fresh.messages.last?.role == "assistant", fresh.messages.last?.text.isEmpty == false else { return false }
        return true
    }

    func recordCurrentDot(from fresh: WebPageSnapshot) {
        recordCurrentDot(from: fresh, in: currentPage())
    }

    private func recordCurrentDot(from fresh: WebPageSnapshot, in page: WebConversationPage) {
        guard provider == .dots, fresh.ready, !page.loading, let url = URL(string: fresh.url),
              page.view.url == url, let saved = provider.canonicalConversationURL(url), saved != state.dotsURL else { return }
        updateState { $0.dotsURL = saved; $0.savedAvatar = nil }
        clearAvatar(in: page)
    }

    func clearAvatar(in page: WebConversationPage) {
        page.avatarKey = nil; page.avatar = nil
        publish(page)
    }

    private func clearSavedDot(in page: WebConversationPage) {
        clearAvatar(in: page)
        if state.savedAvatar != nil || state.dotsURL != nil {
            updateState { $0.savedAvatar = nil; $0.dotsURL = nil }
        }
    }

    private func refreshAvatar(in page: WebConversationPage, generation: Int) async {
        guard provider == .muse || provider == .dots else { return }
        if provider == .dots && page.view.window == nil { return }
        if provider == .muse && !page.snapshot.ready { clearAvatar(in: page); return }
        do {
            let result = try await page.view.callAsyncJavaScript(script.avatar, arguments: ["previousKey": page.avatarKey ?? ""], in: nil, contentWorld: .defaultClient) as? [String: Any]
            guard generation == page.generation, !shuttingDown, !flushingDrafts else { return }
            guard let key = result?["key"] as? String else {
                if provider == .muse { clearAvatar(in: page) }
                return
            }
            if key == page.avatarKey { return }
            guard let data = try await resolveAvatarData(in: page, result: result, key: key, generation: generation) else { return }
            page.avatarKey = key
            page.avatar = data
            publish(page)
        } catch {
            if generation == page.generation && provider == .muse { clearAvatar(in: page) }
        }
    }

    private func resolveAvatarData(
        in page: WebConversationPage,
        result: [String: Any]?,
        key: String,
        generation: Int
    ) async throws -> Data? {
        if provider == .dots {
            return try await captureDotsAvatar(in: page, result: result, key: key, generation: generation)
        }
        guard let decoded = Self.decodeMuseAvatar(from: result) else {
            clearAvatar(in: page)
            return nil
        }
        return decoded
    }

    private func captureDotsAvatar(
        in page: WebConversationPage,
        result: [String: Any]?,
        key: String,
        generation: Int
    ) async throws -> Data? {
        let bounds = page.view.bounds
        guard page.view.window != nil, !page.loading, let capturedURL = page.view.url, let result,
              let crop = Self.validatedDotsAvatarCrop(from: result, capturedURL: capturedURL, bounds: bounds) else { return nil }
        let configuration = WKSnapshotConfiguration()
        // Capture the viewport first. Cropping in WebKit can reposition Dots'
        // anchored header and capture the composer instead of its pet.
        configuration.rect = bounds
        configuration.snapshotWidth = NSNumber(value: bounds.width)
        let image: NSImage = try await withCheckedThrowingContinuation { continuation in
            page.view.takeSnapshot(with: configuration) { image, error in
                if let image { continuation.resume(returning: image) }
                else { continuation.resume(throwing: error ?? WebSessionFailure.unconfirmed) }
            }
        }
        // Layout and artwork can change while WebKit captures. Leave the old
        // image and key intact on mismatch so the next refresh retries.
        let verified = try await page.view.callAsyncJavaScript(script.avatar, arguments: ["previousKey": key], in: nil, contentWorld: .defaultClient) as? [String: Any]
        guard generation == page.generation, !shuttingDown, !flushingDrafts, !page.loading,
              page.view.url == capturedURL, page.view.bounds == bounds,
              let verified, NSDictionary(dictionary: result).isEqual(to: verified),
              state.dotsURL == capturedURL, let png = Self.avatarPNG(image, crop: crop) else { return nil }
        updateState { $0.savedAvatar = png }
        return png
    }

    private static func validatedDotsAvatarCrop(from result: [String: Any], capturedURL: URL, bounds: CGRect) -> CGRect? {
        guard result["url"] as? String == capturedURL.absoluteString,
              let viewport = result["viewport"] as? [String: Double],
              let viewportWidth = viewport["width"], let viewportHeight = viewport["height"],
              // CSS viewport dimensions round native fractional pane sizes.
              abs(viewportWidth - Double(bounds.width)) < 1, abs(viewportHeight - Double(bounds.height)) < 1,
              let rect = result["rect"] as? [String: Double],
              let x = rect["x"], let y = rect["y"], let width = rect["width"], let height = rect["height"] else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func decodeMuseAvatar(from result: [String: Any]?) -> Data? {
        guard let png = result?["png"] as? String, png.hasPrefix("data:image/png;base64,"), png.count < 400_000,
              let decoded = Data(base64Encoded: String(png.dropFirst(22))),
              let image = NSBitmapImageRep(data: decoded), image.pixelsWide == 256, image.pixelsHigh == 256 else { return nil }
        return decoded
    }

    private static func avatarPNG(_ image: NSImage, crop: CGRect) -> Data? {
        guard crop.width > 0, crop.height > 0,
              CGRect(origin: .zero, size: image.size).contains(crop) else { return nil }
        // JavaScript uses a top-left origin; NSImage's source rectangle uses bottom-left.
        let source = NSRect(x: crop.minX, y: image.size.height - crop.maxY, width: crop.width, height: crop.height)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: 256, height: 256), from: source, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])
    }
}
