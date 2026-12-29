import Foundation
import XCTest
@testable import msgblastCore
import msgblastRemoteProtocol

/// Deterministic SplitMix64 PRNG so any failing simulation seed replays identically.
struct SimPRNG: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(_ upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(next() % UInt64(upperBound))
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + nextInt(range.upperBound - range.lowerBound + 1)
    }

    mutating func nextBool(probability: Double = 0.5) -> Bool {
        guard probability > 0 else { return false }
        guard probability < 1 else { return true }
        let unit = Double(next() >> 11) / Double(1 << 53)
        return unit < probability
    }

    mutating func nextUUID() -> UUID {
        var hi = next().bigEndian
        var lo = next().bigEndian
        var bytes = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: &hi) { bytes.replaceSubrange(0..<8, with: $0) }
        withUnsafeBytes(of: &lo) { bytes.replaceSubrange(8..<16, with: $0) }
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    mutating func nextBytes(count: Int) -> Data {
        var data = Data(capacity: count)
        var remaining = count
        while remaining > 0 {
            var word = next().bigEndian
            let take = min(remaining, 8)
            withUnsafeBytes(of: &word) { data.append(contentsOf: $0.prefix(take)) }
            remaining -= take
        }
        return data
    }

    mutating func pick<T>(_ values: [T]) -> T {
        precondition(!values.isEmpty)
        return values[nextInt(values.count)]
    }

    mutating func shuffled<T>(_ values: [T]) -> [T] {
        var copy = values
        guard copy.count > 1 else { return copy }
        for index in stride(from: copy.count - 1, through: 1, by: -1) {
            copy.swapAt(index, nextInt(index + 1))
        }
        return copy
    }
}

/// Controls deterministic seed selection via `MSGBLAST_SIM_SEED` and `MSGBLAST_SIM_SEEDS`.
enum SimSeedConfig {
    static func parseSeed(_ raw: String) -> UInt64? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
            return UInt64(trimmed.dropFirst(2), radix: 16)
        }
        return UInt64(trimmed)
    }

    static func seeds(
        defaultCount: Int = 250,
        salt: UInt64 = 0,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [UInt64] {
        if let raw = environment["MSGBLAST_SIM_SEED"], let single = parseSeed(raw) {
            return [single]
        }
        let requested = environment["MSGBLAST_SIM_SEEDS"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        let count = requested ?? defaultCount
        var generator = SimPRNG(seed: 0x6D73_6762_6C61_7374 ^ salt)
        return (0..<count).map { _ in generator.next() }
    }
}

/// Controllable virtual clock used by deterministic simulations without wall-clock sleeps.
final class SimClock {
    let start: Date
    private(set) var milliseconds: UInt64 = 0

    init(start: Date = Date(timeIntervalSince1970: 1_750_000_000)) {
        self.start = start
    }

    var now: Date {
        start.addingTimeInterval(Double(milliseconds) / 1000.0)
    }

    func advance(milliseconds delta: UInt64) {
        milliseconds &+= delta
    }

    func dateProvider() -> () -> Date {
        { [self] in self.now }
    }
}

/// Compact action trace printed alongside `MSGBLAST_SIM_SEED` when a simulated invariant fails.
struct SimTrace: Sendable {
    private var entries: [String] = []
    private let limit: Int

    init(limit: Int = 80) {
        self.limit = limit
    }

    mutating func record(_ entry: String) {
        entries.append(entry)
        if entries.count > limit {
            entries.removeFirst(entries.count - limit)
        }
    }

    func summary(seed: UInt64) -> String {
        let lines = entries.enumerated().map { "  [\($0.offset)] \($0.element)" }.joined(separator: "\n")
        return "MSGBLAST_SIM_SEED=\(seed)\nTrace:\n\(lines)"
    }
}

/// Fault-injection profile for `FaultInjectingRemoteConnection`.
struct RemoteFaultProfile: Sendable {
    var fragmentProbability: Double
    var coalesceProbability: Double
    var maxDelayMilliseconds: UInt64

    static let clean = RemoteFaultProfile(fragmentProbability: 0, coalesceProbability: 0, maxDelayMilliseconds: 0)
    static let hostile = RemoteFaultProfile(fragmentProbability: 0.55, coalesceProbability: 0.30, maxDelayMilliseconds: 40)
}

/// Coordinates deterministic fragmentation, coalescing, virtual-clock delay, drops, and lock toggles
/// across a paired `InMemoryRemoteConnection`.
@MainActor
final class SimRemoteLink {
    enum Direction { case serverToClient, clientToServer }

    private struct Pipe {
        let sender: InMemoryRemoteConnection
        var coalesceBuffer = Data()
        var queue: [(deliverAt: UInt64, data: Data)] = []
        var lastScheduledAt: UInt64 = 0
    }

    let clock: SimClock
    private var rng: SimPRNG
    var profile: RemoteFaultProfile
    private var serverPipe: Pipe
    private var clientPipe: Pipe
    private(set) var isClosed = false
    private(set) var isLocked = false
    var onLockChange: ((Bool) -> Void)?

    init(
        server: InMemoryRemoteConnection,
        client: InMemoryRemoteConnection,
        clock: SimClock,
        rng: SimPRNG,
        profile: RemoteFaultProfile
    ) {
        self.clock = clock
        self.rng = rng
        self.profile = profile
        serverPipe = Pipe(sender: server)
        clientPipe = Pipe(sender: client)
    }

    func setLocked(_ locked: Bool) {
        guard isLocked != locked else { return }
        isLocked = locked
        onLockChange?(locked)
    }

    func enqueue(_ data: Data, direction: Direction) {
        guard !isClosed, !data.isEmpty else { return }
        switch direction {
        case .serverToClient: enqueue(data, into: &serverPipe)
        case .clientToServer: enqueue(data, into: &clientPipe)
        }
    }

    private func enqueue(_ data: Data, into pipe: inout Pipe) {
        pipe.coalesceBuffer.append(data)
        if profile.coalesceProbability > 0, pipe.coalesceBuffer.count < 16_384,
           rng.nextBool(probability: profile.coalesceProbability) {
            return
        }
        let payload = pipe.coalesceBuffer
        pipe.coalesceBuffer = Data()
        schedule(payload, into: &pipe)
    }

    private func schedule(_ payload: Data, into pipe: inout Pipe) {
        for slice in slices(of: payload) {
            let delay = profile.maxDelayMilliseconds > 0
                ? UInt64(rng.nextInt(Int(profile.maxDelayMilliseconds) + 1))
                : 0
            let due = max(pipe.lastScheduledAt, clock.milliseconds + delay)
            pipe.lastScheduledAt = due
            pipe.queue.append((due, slice))
        }
        deliverDue(from: &pipe)
    }

    private func slices(of payload: Data) -> [Data] {
        guard payload.count > 1, profile.fragmentProbability > 0,
              rng.nextBool(probability: profile.fragmentProbability) else {
            return [payload]
        }
        let pieces = rng.nextInt(in: 2...min(6, payload.count))
        var cuts: Set<Int> = []
        while cuts.count < pieces - 1 {
            cuts.insert(rng.nextInt(in: 1...(payload.count - 1)))
        }
        var result: [Data] = []
        var offset = 0
        for cut in cuts.sorted() {
            result.append(Data(payload[offset..<cut]))
            offset = cut
        }
        result.append(Data(payload[offset..<payload.count]))
        return result
    }

    func deliverDue() {
        guard !isClosed else { return }
        deliverDue(from: &serverPipe)
        deliverDue(from: &clientPipe)
    }

    private func deliverDue(from pipe: inout Pipe) {
        while let head = pipe.queue.first, head.deliverAt <= clock.milliseconds {
            pipe.queue.removeFirst()
            pipe.sender.send(head.data)
        }
    }

    func flushAll() {
        guard !isClosed else { return }
        flushCoalesced(&serverPipe)
        flushCoalesced(&clientPipe)
        let latest = max(serverPipe.queue.last?.deliverAt ?? clock.milliseconds,
                         clientPipe.queue.last?.deliverAt ?? clock.milliseconds)
        if latest > clock.milliseconds {
            clock.advance(milliseconds: latest - clock.milliseconds)
        }
        deliverDue()
    }

    private func flushCoalesced(_ pipe: inout Pipe) {
        guard !pipe.coalesceBuffer.isEmpty else { return }
        let payload = pipe.coalesceBuffer
        pipe.coalesceBuffer = Data()
        schedule(payload, into: &pipe)
    }

    /// Drops the connection immediately, optionally delivering only a partial prefix of buffered bytes first.
    func drop(partialPrefixBytes: Int? = nil) {
        guard !isClosed else { return }
        var sentPrefix = false
        if let limit = partialPrefixBytes, limit > 0 {
            sentPrefix = sendPartialPrefix(limit, from: &serverPipe) || sentPrefix
            sentPrefix = sendPartialPrefix(limit, from: &clientPipe) || sentPrefix
        }
        isClosed = true
        serverPipe.coalesceBuffer = Data()
        clientPipe.coalesceBuffer = Data()
        serverPipe.queue.removeAll()
        clientPipe.queue.removeAll()
        let serverSender = serverPipe.sender
        let clientSender = clientPipe.sender
        if sentPrefix {
            // Let InMemoryRemoteConnection's queued @MainActor drain deliver the truncated prefix before close.
            Task { @MainActor in
                serverSender.close()
                clientSender.close()
            }
        } else {
            serverSender.close()
            clientSender.close()
        }
    }

    @discardableResult
    private func sendPartialPrefix(_ limit: Int, from pipe: inout Pipe) -> Bool {
        let pending = pipe.queue.first?.data ?? pipe.coalesceBuffer
        guard !pending.isEmpty else { return false }
        pipe.sender.send(Data(pending.prefix(min(limit, pending.count))))
        return true
    }

    var hasPendingBytes: Bool {
        !serverPipe.coalesceBuffer.isEmpty || !clientPipe.coalesceBuffer.isEmpty
            || !serverPipe.queue.isEmpty || !clientPipe.queue.isEmpty
    }
}

/// Fault-injecting `RemoteConnection` wrapping `InMemoryRemoteConnection`.
@MainActor
final class FaultInjectingRemoteConnection: RemoteConnection {
    private let underlying: InMemoryRemoteConnection
    private let link: SimRemoteLink
    private let direction: SimRemoteLink.Direction

    var onReceive: ((Data) -> Void)? {
        get { underlying.onReceive }
        set { underlying.onReceive = newValue }
    }

    var onClose: (() -> Void)? {
        get { underlying.onClose }
        set { underlying.onClose = newValue }
    }

    var peer: String { underlying.peer }

    private init(underlying: InMemoryRemoteConnection, link: SimRemoteLink, direction: SimRemoteLink.Direction) {
        self.underlying = underlying
        self.link = link
        self.direction = direction
    }

    static func pair(
        clock: SimClock,
        rng: SimPRNG,
        profile: RemoteFaultProfile = .hostile
    ) -> (server: FaultInjectingRemoteConnection, client: FaultInjectingRemoteConnection, link: SimRemoteLink) {
        let (serverBase, clientBase) = InMemoryRemoteConnection.pair()
        let link = SimRemoteLink(server: serverBase, client: clientBase, clock: clock, rng: rng, profile: profile)
        let server = FaultInjectingRemoteConnection(underlying: serverBase, link: link, direction: .serverToClient)
        let client = FaultInjectingRemoteConnection(underlying: clientBase, link: link, direction: .clientToServer)
        return (server, client, link)
    }

    func start() { underlying.start() }
    func send(_ data: Data) { link.enqueue(data, direction: direction) }
    func close() { link.drop() }
}

/// Pumps MainActor tasks and flushes virtual-clock links without wall-clock sleeps.
@MainActor
@discardableResult
func simPump(links: [SimRemoteLink] = [], maxYields: Int = 240, until: () -> Bool) async -> Bool {
    for _ in 0..<maxYields {
        for link in links { link.flushAll() }
        if until() { return true }
        await Task.yield()
    }
    for link in links { link.flushAll() }
    return until()
}

final class DeterministicSimulationTests: XCTestCase {
    func testSplitMix64AndSeedConfigAreDeterministic() {
        var first = SimPRNG(seed: 42)
        var second = SimPRNG(seed: 42)
        for _ in 0..<64 {
            XCTAssertEqual(first.next(), second.next())
        }
        XCTAssertEqual(first.nextUUID(), second.nextUUID())
        XCTAssertEqual(first.nextBytes(count: 23), second.nextBytes(count: 23))

        XCTAssertEqual(SimSeedConfig.seeds(defaultCount: 10, environment: ["MSGBLAST_SIM_SEED": "12345"]), [12345])
        XCTAssertEqual(SimSeedConfig.seeds(defaultCount: 10, environment: ["MSGBLAST_SIM_SEED": "0x2a"]), [42])
        XCTAssertEqual(SimSeedConfig.seeds(defaultCount: 10, environment: ["MSGBLAST_SIM_SEEDS": "7"]).count, 7)
        XCTAssertEqual(SimSeedConfig.seeds(defaultCount: 5, salt: 9, environment: [:]),
                       SimSeedConfig.seeds(defaultCount: 5, salt: 9, environment: [:]))
    }

    @MainActor
    func testFaultInjectingConnectionDeliversFragmentedCoalescedAndDelayedBytes() async throws {
        let clock = SimClock()
        let (server, client, link) = FaultInjectingRemoteConnection.pair(
            clock: clock,
            rng: SimPRNG(seed: 99),
            profile: RemoteFaultProfile(fragmentProbability: 1, coalesceProbability: 0.5, maxDelayMilliseconds: 25)
        )
        var decoder = RemoteFrameDecoder()
        var decoded: [Data] = []
        var truncatedBytes = Data()
        var capturingTruncated = false
        var receivedAfterClose = false
        var closed = false
        var lockEvents: [Bool] = []
        link.onLockChange = { lockEvents.append($0) }
        client.onReceive = { bytes in
            if closed { receivedAfterClose = true }
            if capturingTruncated { truncatedBytes.append(bytes) }
            if let frames = try? decoder.append(bytes) { decoded += frames }
        }
        client.onClose = { closed = true }

        let payloads = (0..<12).map { Data("payload-\($0)-".utf8) + Data(repeating: UInt8($0), count: 17) }
        for payload in payloads {
            server.send(try RemoteFraming.frame(payload))
        }
        link.setLocked(true)
        link.setLocked(false)
        XCTAssertEqual(lockEvents, [true, false])

        let delivered = await simPump(links: [link]) { decoded.count == payloads.count }
        XCTAssertTrue(delivered)
        XCTAssertEqual(decoded, payloads)
        XCTAssertEqual(decoder.bufferedByteCount, 0)

        let truncatedFrame = try RemoteFraming.frame(Data("truncated-on-drop".utf8))
        capturingTruncated = true
        link.profile = RemoteFaultProfile(fragmentProbability: 0, coalesceProbability: 1, maxDelayMilliseconds: 25)
        server.send(truncatedFrame)
        link.drop(partialPrefixBytes: 3)
        let didClose = await simPump(links: [link]) { closed }
        XCTAssertTrue(didClose)
        XCTAssertFalse(receivedAfterClose)
        XCTAssertEqual(truncatedBytes, Data(truncatedFrame.prefix(3)))
        XCTAssertEqual(decoder.bufferedByteCount, 3)
    }
}
