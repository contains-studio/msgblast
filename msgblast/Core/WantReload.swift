import Foundation

public struct WantReloadSnapshot: Equatable, Sendable {
    public var lists: [WantList]
    public var comments: [String: [WantComment]]
    public var suggestions: [String: [WantEntry]]
    public var entries: [String: [WantEntry]]
    public var visibleItemIDs: Set<String>

    public init(
        lists: [WantList],
        comments: [String: [WantComment]],
        suggestions: [String: [WantEntry]],
        entries: [String: [WantEntry]],
        visibleItemIDs: Set<String>
    ) {
        self.lists = lists
        self.comments = comments
        self.suggestions = suggestions
        self.entries = entries
        self.visibleItemIDs = visibleItemIDs
    }
}

public enum WantReload {
    public static func load(
        service: any WantService,
        removedLists: Set<String>,
        openItemIDs: Set<String>,
        trace: PerformanceTrace = .shared,
        checkActive: @Sendable () async throws -> Void = {}
    ) async throws -> WantReloadSnapshot {
        let span = trace.begin(.wantsReload)
        do {
            var loaded: [WantList] = []
            var loadedComments: [String: [WantComment]] = [:]
            var loadedSuggestions: [String: [WantEntry]] = [:]
            var loadedEntries: [String: [WantEntry]] = [:]
            for id in try await service.writableListIDs() where !removedLists.contains(id) {
                try await checkActive()
                loaded.append(try await service.list(id))
            }
            for list in loaded {
                try await checkActive()
                loadedComments[list.id] = try await service.comments(listID: list.id)
                try await checkActive()
                loadedSuggestions[list.id] = try await service.suggestions(listID: list.id)
            }
            let visible = Set(loaded.flatMap { ($0.items ?? []).map(\.id) })
            for id in openItemIDs where visible.contains(id) {
                try await checkActive()
                loadedEntries[id] = try await service.entries(itemID: id)
            }
            try await checkActive()
            let snapshot = WantReloadSnapshot(
                lists: loaded,
                comments: loadedComments,
                suggestions: loadedSuggestions,
                entries: loadedEntries,
                visibleItemIDs: visible
            )
            trace.end(span, itemCount: loaded.count + loadedEntries.count, succeeded: true)
            return snapshot
        } catch {
            trace.end(span, itemCount: nil, succeeded: false)
            throw error
        }
    }
}
