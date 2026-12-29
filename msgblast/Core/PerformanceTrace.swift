import Foundation
import os

public enum PerformanceComponent: String, CaseIterable, Codable, Hashable, Sendable {
    case sqliteChats = "sqlite.chats"
    case sqliteMessages = "sqlite.messages"
    case storeSave = "store.save"
    case projectionBuild = "projection.build"
    case projectionDiff = "projection.diff"
    case sendPrepare = "send.prepare"
    case sendSubmit = "send.submit"
    case sendAnchor = "send.anchor"
    case wantsReload = "wants.reload"
    case cuaCall = "cua.call"

    private static let signpostNames: [PerformanceComponent: StaticString] = [
        .sqliteChats: "sqlite.chats",
        .sqliteMessages: "sqlite.messages",
        .storeSave: "store.save",
        .projectionBuild: "projection.build",
        .projectionDiff: "projection.diff",
        .sendPrepare: "send.prepare",
        .sendSubmit: "send.submit",
        .sendAnchor: "send.anchor",
        .wantsReload: "wants.reload",
        .cuaCall: "cua.call",
    ]

    var signpostName: StaticString { Self.signpostNames[self] ?? "component" }
}

public struct PerformanceSample: Codable, Equatable, Sendable {
    public let component: PerformanceComponent
    public let durationMs: Double
    public let itemCount: Int?
    public let succeeded: Bool
    public let recordedAtEpochMs: Int64

    public init(component: PerformanceComponent, durationMs: Double, itemCount: Int? = nil, succeeded: Bool = true, recordedAtEpochMs: Int64) {
        self.component = component
        self.durationMs = durationMs
        self.itemCount = itemCount
        self.succeeded = succeeded
        self.recordedAtEpochMs = recordedAtEpochMs
    }
}

public struct PerformanceComponentSummary: Codable, Equatable, Sendable {
    public let component: PerformanceComponent
    public let count: Int
    public let p50Ms: Double
    public let p95Ms: Double
    public let maxMs: Double
    public let meanMs: Double
    public let failureCount: Int
}

public struct PerformanceSnapshot: Codable, Equatable, Sendable {
    public let sampleCapacity: Int
    public let retainedSampleCount: Int
    public let totalRecordedCount: Int
    public let components: [PerformanceComponentSummary]
}

public final class PerformanceTrace: Sendable {
    public struct Span: Sendable {
        fileprivate let component: PerformanceComponent
        fileprivate let started: ContinuousClock.Instant
        fileprivate let interval: OSSignpostIntervalState
    }

    private struct Buffer {
        let capacity: Int
        var entries: [PerformanceSample] = []
        var nextIndex = 0
        var totalRecorded = 0

        init(capacity: Int) {
            self.capacity = max(1, capacity)
            entries.reserveCapacity(self.capacity)
        }

        mutating func append(_ sample: PerformanceSample) {
            totalRecorded += 1
            if entries.count < capacity {
                entries.append(sample)
            } else {
                entries[nextIndex] = sample
            }
            nextIndex = (nextIndex + 1) % capacity
        }

        func orderedSamples() -> [PerformanceSample] {
            guard entries.count == capacity, nextIndex != 0 else { return entries }
            return Array(entries[nextIndex...]) + Array(entries[..<nextIndex])
        }

        mutating func reset() {
            entries.removeAll(keepingCapacity: true)
            nextIndex = 0
            totalRecorded = 0
        }
    }

    public static let shared = PerformanceTrace()

    private let signposter: OSSignposter
    private let logger: Logger
    private let clock = ContinuousClock()
    private let buffer: OSAllocatedUnfairLock<Buffer>

    public init(capacity: Int = 512, subsystem: String = "com.msgblast.performance", category: String = "ComponentLatency") {
        signposter = OSSignposter(subsystem: subsystem, category: category)
        logger = Logger(subsystem: subsystem, category: category)
        buffer = OSAllocatedUnfairLock(initialState: Buffer(capacity: capacity))
    }

    public func begin(_ component: PerformanceComponent) -> Span {
        let id = signposter.makeSignpostID()
        let interval = signposter.beginInterval(component.signpostName, id: id)
        return Span(component: component, started: clock.now, interval: interval)
    }

    public func end(_ span: Span, itemCount: Int? = nil, succeeded: Bool = true) {
        let elapsed = span.started.duration(to: clock.now)
        let durationMs = Self.milliseconds(elapsed)
        signposter.endInterval(
            span.component.signpostName,
            span.interval,
            "items=\(itemCount ?? -1, privacy: .public) ok=\(succeeded, privacy: .public)"
        )
        record(span.component, durationMs: durationMs, itemCount: itemCount, succeeded: succeeded)
    }

    public func measure<T>(_ component: PerformanceComponent, itemCount: Int? = nil, _ work: () throws -> T) rethrows -> T {
        let span = begin(component)
        do {
            let value = try work()
            end(span, itemCount: itemCount, succeeded: true)
            return value
        } catch {
            end(span, itemCount: itemCount, succeeded: false)
            throw error
        }
    }

    public func measure<T>(_ component: PerformanceComponent, itemCount: (T) -> Int, _ work: () throws -> T) rethrows -> T {
        let span = begin(component)
        do {
            let value = try work()
            end(span, itemCount: itemCount(value), succeeded: true)
            return value
        } catch {
            end(span, itemCount: nil, succeeded: false)
            throw error
        }
    }

    public func measureAsync<T>(
        _ component: PerformanceComponent,
        itemCount: Int? = nil,
        isolation: isolated (any Actor)? = #isolation,
        _ work: () async throws -> T
    ) async rethrows -> T {
        let span = begin(component)
        do {
            let value = try await work()
            end(span, itemCount: itemCount, succeeded: true)
            return value
        } catch {
            end(span, itemCount: itemCount, succeeded: false)
            throw error
        }
    }

    public func record(_ component: PerformanceComponent, durationMs: Double, itemCount: Int? = nil, succeeded: Bool = true) {
        let clamped = max(0, durationMs)
        let epochMs = Int64(Date().timeIntervalSince1970 * 1000)
        let sample = PerformanceSample(component: component, durationMs: clamped, itemCount: itemCount, succeeded: succeeded, recordedAtEpochMs: epochMs)
        buffer.withLock { $0.append(sample) }
        logger.debug("perf component=\(component.rawValue, privacy: .public) ms=\(clamped, format: .fixed(precision: 3), privacy: .public) items=\(itemCount ?? -1, privacy: .public) ok=\(succeeded, privacy: .public)")
    }

    public func samples(for component: PerformanceComponent? = nil) -> [PerformanceSample] {
        let all = buffer.withLock { $0.orderedSamples() }
        guard let component else { return all }
        return all.filter { $0.component == component }
    }

    public func snapshot() -> PerformanceSnapshot {
        let (capacity, total, all) = buffer.withLock { ($0.capacity, $0.totalRecorded, $0.orderedSamples()) }
        let grouped = Dictionary(grouping: all, by: \.component)
        let summaries = PerformanceComponent.allCases.compactMap { component -> PerformanceComponentSummary? in
            guard let items = grouped[component], !items.isEmpty else { return nil }
            let sorted = items.map(\.durationMs).sorted()
            let totalMs = sorted.reduce(0, +)
            let failures = items.reduce(0) { $0 + ($1.succeeded ? 0 : 1) }
            return PerformanceComponentSummary(
                component: component,
                count: items.count,
                p50Ms: Self.percentile(0.50, inSorted: sorted),
                p95Ms: Self.percentile(0.95, inSorted: sorted),
                maxMs: sorted.last ?? 0,
                meanMs: totalMs / Double(sorted.count),
                failureCount: failures
            )
        }
        return PerformanceSnapshot(sampleCapacity: capacity, retainedSampleCount: all.count, totalRecordedCount: total, components: summaries)
    }

    public func reset() {
        buffer.withLock { $0.reset() }
    }

    #if DEBUG
    public func debugJSON(prettyPrinted: Bool = true) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = prettyPrinted ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        let data = try encoder.encode(snapshot())
        return String(decoding: data, as: UTF8.self)
    }
    #endif

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1000.0 + Double(components.attoseconds) / 1e15
    }

    private static func percentile(_ quantile: Double, inSorted sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int(ceil(quantile * Double(sorted.count))) - 1
        let clamped = min(max(rank, 0), sorted.count - 1)
        return sorted[clamped]
    }
}
