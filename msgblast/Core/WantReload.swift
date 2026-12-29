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
    public static let maxConcurrency = 8

    private enum DetailFetch: Sendable {
        case comments(listID: String)
        case suggestions(listID: String)
        case entries(itemID: String)
    }

    private enum DetailResult: Sendable {
        case comments(listID: String, [WantComment])
        case suggestions(listID: String, [WantEntry])
        case entries(itemID: String, [WantEntry])
    }

    public static func load(
        service: any WantService,
        removedLists: Set<String>,
        openItemIDs: Set<String>,
        trace: PerformanceTrace = .shared,
        checkActive: @escaping @Sendable () async throws -> Void = {}
    ) async throws -> WantReloadSnapshot {
        let span = trace.begin(.wantsReload)
        do {
            let listIDs = try await service.writableListIDs().filter { !removedLists.contains($0) }
            try await checkActive()
            let loaded = try await fetchLists(ids: listIDs, service: service, checkActive: checkActive)
            try await checkActive()
            let visible = Set(loaded.flatMap { ($0.items ?? []).map(\.id) })
            let details = try await fetchDetails(
                lists: loaded,
                openItemIDs: openItemIDs.intersection(visible),
                service: service,
                checkActive: checkActive
            )
            try await checkActive()
            let snapshot = WantReloadSnapshot(
                lists: loaded,
                comments: details.comments,
                suggestions: details.suggestions,
                entries: details.entries,
                visibleItemIDs: visible
            )
            trace.end(span, itemCount: loaded.count + details.entries.count, succeeded: true)
            return snapshot
        } catch {
            trace.end(span, itemCount: nil, succeeded: false)
            throw error
        }
    }

    private static func fetchLists(
        ids: [String],
        service: any WantService,
        checkActive: @escaping @Sendable () async throws -> Void
    ) async throws -> [WantList] {
        guard !ids.isEmpty else { return [] }
        let pairs = try await runBounded(Array(ids.enumerated()), limit: maxConcurrency) { offset, id in
            try await checkActive()
            let list = try await service.list(id)
            try await checkActive()
            return (offset, list)
        }
        return pairs.sorted { $0.0 < $1.0 }.map(\.1)
    }

    private static func fetchDetails(
        lists: [WantList],
        openItemIDs: Set<String>,
        service: any WantService,
        checkActive: @escaping @Sendable () async throws -> Void
    ) async throws -> (comments: [String: [WantComment]], suggestions: [String: [WantEntry]], entries: [String: [WantEntry]]) {
        var jobs: [DetailFetch] = []
        jobs.reserveCapacity(lists.count * 2 + openItemIDs.count)
        for list in lists {
            jobs.append(.comments(listID: list.id))
            jobs.append(.suggestions(listID: list.id))
        }
        for itemID in openItemIDs { jobs.append(.entries(itemID: itemID)) }
        guard !jobs.isEmpty else { return ([:], [:], [:]) }

        let results = try await runBounded(jobs, limit: maxConcurrency) { job -> DetailResult in
            try await checkActive()
            let result: DetailResult
            switch job {
            case .comments(let listID):
                result = .comments(listID: listID, try await service.comments(listID: listID))
            case .suggestions(let listID):
                result = .suggestions(listID: listID, try await service.suggestions(listID: listID))
            case .entries(let itemID):
                result = .entries(itemID: itemID, try await service.entries(itemID: itemID))
            }
            try await checkActive()
            return result
        }

        var comments: [String: [WantComment]] = [:]
        var suggestions: [String: [WantEntry]] = [:]
        var entries: [String: [WantEntry]] = [:]
        for result in results {
            switch result {
            case .comments(let listID, let items): comments[listID] = items
            case .suggestions(let listID, let items): suggestions[listID] = items
            case .entries(let itemID, let items): entries[itemID] = items
            }
        }
        return (comments, suggestions, entries)
    }

    private static func runBounded<Input: Sendable, Output: Sendable>(
        _ inputs: [Input],
        limit: Int,
        operation: @escaping @Sendable (Input) async throws -> Output
    ) async throws -> [Output] {
        let concurrency = max(1, min(limit, inputs.count))
        return try await withThrowingTaskGroup(of: Output.self) { group in
            var nextIndex = 0
            for _ in 0..<concurrency {
                let input = inputs[nextIndex]
                nextIndex += 1
                group.addTask { try await operation(input) }
            }
            var outputs: [Output] = []
            outputs.reserveCapacity(inputs.count)
            while let value = try await group.next() {
                outputs.append(value)
                if nextIndex < inputs.count {
                    let input = inputs[nextIndex]
                    nextIndex += 1
                    group.addTask { try await operation(input) }
                }
            }
            return outputs
        }
    }
}
