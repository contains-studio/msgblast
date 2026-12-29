import CryptoKit
import Foundation
import XCTest
@testable import msgblastRemoteProtocol

/// Local SplitMix64 PRNG for the standalone `msgblastRemoteProtocolTests` target.
private struct ProtocolSimPRNG: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(_ upperBound: Int) -> Int {
        Int(next() % UInt64(upperBound))
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + nextInt(range.upperBound - range.lowerBound + 1)
    }

    mutating func nextBytes(count: Int) -> Data {
        var out = Data(capacity: count)
        var left = count
        while left > 0 {
            var word = next().bigEndian
            let take = min(left, 8)
            withUnsafeBytes(of: &word) { out.append(contentsOf: $0.prefix(take)) }
            left -= take
        }
        return out
    }

    static func seeds(defaultCount: Int = 250, salt: UInt64) -> [UInt64] {
        let env = ProcessInfo.processInfo.environment
        if let raw = env["MSGBLAST_SIM_SEED"]?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let parsed = (raw.hasPrefix("0x") || raw.hasPrefix("0X"))
                ? UInt64(raw.dropFirst(2), radix: 16)
                : UInt64(raw)
            if let parsed { return [parsed] }
        }
        let count = env["MSGBLAST_SIM_SEEDS"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil } ?? defaultCount
        var generator = ProtocolSimPRNG(seed: 0x5052_4F54_4F43_4F4C ^ salt)
        return (0..<count).map { _ in generator.next() }
    }
}

final class RemoteProtocolDifferentialTests: XCTestCase {
    func testSeededFramingFragmentationAndCoalescingDifferential() throws {
        for seed in ProtocolSimPRNG.seeds(defaultCount: 250, salt: 1) {
            try runFramingRoundTrip(seed: seed)
        }
    }

    private func runFramingRoundTrip(seed: UInt64) throws {
        var rng = ProtocolSimPRNG(seed: seed)
        let frameCount = rng.nextInt(in: 1...12)
        var payloads: [Data] = []
        var stream = Data()
        for _ in 0..<frameCount {
            let size = pickPayloadSize(&rng)
            let payload = rng.nextBytes(count: size)
            payloads.append(payload)
            stream.append(try RemoteFraming.frame(payload))
        }

        var decoder = RemoteFrameDecoder()
        var decoded: [Data] = []
        var offset = 0
        var expectedUnconsumed = 0
        while offset < stream.count {
            let maxStep = min(stream.count - offset, rng.nextInt(in: 0...max(1, stream.count / 2)))
            let chunk = Data(stream[offset..<(offset + maxStep)])
            offset += maxStep
            expectedUnconsumed += chunk.count
            let produced = try decoder.append(chunk)
            for item in produced {
                expectedUnconsumed -= (RemoteFraming.headerBytes + item.count)
                decoded.append(item)
            }
            XCTAssertEqual(decoder.bufferedByteCount, expectedUnconsumed, "MSGBLAST_SIM_SEED=\(seed)")
        }
        XCTAssertEqual(decoded, payloads, "MSGBLAST_SIM_SEED=\(seed)")
        XCTAssertEqual(decoder.bufferedByteCount, 0, "MSGBLAST_SIM_SEED=\(seed)")
    }

    private func pickPayloadSize(_ rng: inout ProtocolSimPRNG) -> Int {
        switch rng.nextInt(4) {
        case 0: return rng.nextInt(in: 1...4)
        case 1: return rng.nextInt(in: 5...64)
        case 2: return rng.nextInt(in: 65...512)
        default: return rng.nextInt(in: 513...4096)
        }
    }

    func testSeededMalformedOversizeAndEmptyFramesFailClosed() throws {
        for seed in ProtocolSimPRNG.seeds(defaultCount: 250, salt: 2) {
            try runMalformedFrameScenario(seed: seed)
        }
    }

    private func runMalformedFrameScenario(seed: UInt64) throws {
        var rng = ProtocolSimPRNG(seed: seed)
        let maximum = rng.nextInt(in: 8...4096)
        let prefixCount = rng.nextInt(in: 0...3)
        var validPayloads: [Data] = []
        var stream = Data()
        for _ in 0..<prefixCount {
            let payload = rng.nextBytes(count: rng.nextInt(in: 1...maximum))
            validPayloads.append(payload)
            stream.append(try RemoteFraming.frame(payload, maximum: maximum))
        }

        let isEmpty = rng.nextInt(2) == 0
        let claimed: UInt32 = isEmpty
            ? 0
            : UInt32(maximum + rng.nextInt(in: 1...500_000))
        var badHeader = claimed.bigEndian
        let badBytes = Data(bytes: &badHeader, count: 4)
        stream.append(badBytes)
        // Deliberately omit the claimed payload: oversized headers must fail before buffering payload bytes.
        var decoder = RemoteFrameDecoder(maximum: maximum)
        var received: [Data] = []
        var caught: RemoteProtocolError?
        var offset = 0
        while offset < stream.count, caught == nil {
            let step = min(stream.count - offset, rng.nextInt(in: 1...3))
            let chunk = Data(stream[offset..<(offset + step)])
            offset += step
            do {
                received += try decoder.append(chunk)
            } catch let error as RemoteProtocolError {
                caught = error
            }
        }

        XCTAssertEqual(received, validPayloads, "MSGBLAST_SIM_SEED=\(seed)")
        let expected: RemoteProtocolError = isEmpty ? .emptyFrame : .frameTooLarge(Int(claimed))
        XCTAssertEqual(caught, expected, "MSGBLAST_SIM_SEED=\(seed)")
        XCTAssertThrowsError(try RemoteFraming.frame(Data(), maximum: maximum))
        XCTAssertThrowsError(try RemoteFraming.frame(Data(count: maximum + 1), maximum: maximum))
    }

    func testSeededCipherMonotonicityReplayReorderAndTamperFailClosed() throws {
        for seed in ProtocolSimPRNG.seeds(defaultCount: 250, salt: 3) {
            try runCipherScenario(seed: seed)
        }
    }

    private func runCipherScenario(seed: UInt64) throws {
        var rng = ProtocolSimPRNG(seed: seed)
        let key = SymmetricKey(data: rng.nextBytes(count: 32))
        let transcript = rng.nextBytes(count: 32)
        let direction: RemoteDirection = rng.nextInt(2) == 0 ? .clientToServer : .serverToClient
        let opposite: RemoteDirection = direction == .clientToServer ? .serverToClient : .clientToServer

        var sender = RemoteCipher(key: key, direction: direction, transcript: transcript)
        var receiver = RemoteCipher(key: key, direction: direction, transcript: transcript)
        var reflected = RemoteCipher(key: key, direction: opposite, transcript: transcript)
        var wrongAAD = RemoteCipher(key: key, direction: direction, transcript: rng.nextBytes(count: 32))

        let count = rng.nextInt(in: 4...12)
        var plaintexts: [Data] = []
        var sealedFrames: [Data] = []
        for index in 0..<count {
            let plain = rng.nextBytes(count: rng.nextInt(in: 1...256))
            let sealed = try sender.seal(plain)
            XCTAssertEqual(sender.counter, UInt64(index + 1), "MSGBLAST_SIM_SEED=\(seed)")
            let wireCounter = sealed.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            XCTAssertEqual(wireCounter, UInt64(index), "MSGBLAST_SIM_SEED=\(seed)")
            plaintexts.append(plain)
            sealedFrames.append(sealed)
        }

        for index in 0..<count {
            try injectCipherFaults(
                index: index,
                sealedFrames: sealedFrames,
                receiver: &receiver,
                reflected: &reflected,
                wrongAAD: &wrongAAD,
                rng: &rng,
                seed: seed
            )
            let opened = try receiver.open(sealedFrames[index])
            XCTAssertEqual(opened, plaintexts[index], "MSGBLAST_SIM_SEED=\(seed)")
            XCTAssertEqual(receiver.counter, UInt64(index + 1), "MSGBLAST_SIM_SEED=\(seed)")
        }
    }

    private func injectCipherFaults(
        index: Int,
        sealedFrames: [Data],
        receiver: inout RemoteCipher,
        reflected: inout RemoteCipher,
        wrongAAD: inout RemoteCipher,
        rng: inout ProtocolSimPRNG,
        seed: UInt64
    ) throws {
        let before = receiver.counter
        if index > 0 {
            let replay = sealedFrames[rng.nextInt(index)]
            assertOpenError(&receiver, frame: replay, expected: .replayOrReorder, seed: seed)
        }
        if index + 1 < sealedFrames.count {
            let future = sealedFrames[rng.nextInt(in: (index + 1)...(sealedFrames.count - 1))]
            assertOpenError(&receiver, frame: future, expected: .replayOrReorder, seed: seed)
        }
        var tampered = sealedFrames[index]
        let flipAt = rng.nextInt(in: 8...(tampered.count - 1))
        tampered[flipAt] ^= UInt8(1 << rng.nextInt(8))
        assertOpenError(&receiver, frame: tampered, expected: .authenticationFailed, seed: seed)

        let truncated = Data(sealedFrames[index].prefix(rng.nextInt(24)))
        assertOpenError(&receiver, frame: truncated, expected: .authenticationFailed, seed: seed)

        if index == 0 {
            assertOpenError(&reflected, frame: sealedFrames[0], expected: .authenticationFailed, seed: seed)
            assertOpenError(&wrongAAD, frame: sealedFrames[0], expected: .authenticationFailed, seed: seed)
        }
        XCTAssertEqual(receiver.counter, before, "Failed opens must never advance counter (MSGBLAST_SIM_SEED=\(seed))")
    }

    private func assertOpenError(
        _ cipher: inout RemoteCipher,
        frame: Data,
        expected: RemoteProtocolError,
        seed: UInt64
    ) {
        do {
            _ = try cipher.open(frame)
            XCTFail("Expected \(expected) for MSGBLAST_SIM_SEED=\(seed)")
        } catch let error as RemoteProtocolError {
            XCTAssertEqual(error, expected, "MSGBLAST_SIM_SEED=\(seed)")
        } catch {
            XCTFail("Unexpected error \(error) for MSGBLAST_SIM_SEED=\(seed)")
        }
    }

    func testSeededSnapshotPartsDifferentialConvergence() throws {
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let status = MacStatus(
            macName: "Studio", variant: .demo, locked: false, awake: true,
            databaseAvailable: true, databaseStatus: "ok", messagesBusy: false,
            broadcastBusy: false, sendingAgentIDs: [], keepAwakeEnabled: true,
            keepAwakeHeld: false, messagesSendsAllowed: false, observedAt: date
        )
        for seed in ProtocolSimPRNG.seeds(defaultCount: 250, salt: 4) {
            try runSnapshotPartsScenario(seed: seed, status: status, date: date)
        }
    }

    private func runSnapshotPartsScenario(seed: UInt64, status: MacStatus, date: Date) throws {
        var rng = ProtocolSimPRNG(seed: seed)
        let conversation = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let turnCount = rng.nextInt(in: 0...18)
        let turns = (0..<turnCount).map { index in
            let length = rng.nextInt(8) == 0 ? rng.nextInt(in: 1400...2800) : rng.nextInt(in: 1...240)
            return RemoteTurn(
                id: "t-\(index)", conversationID: conversation, agentID: "claude",
                role: index % 2 == 0 ? .user : .assistant, origin: .agentTranscript,
                text: String(repeating: "x", count: length), created: nil, ordinal: index, contentHash: "h\(index)"
            )
        }
        let snapshot = RemoteSnapshot(
            seq: UInt64(rng.nextInt(in: 1...9999)), macStatus: status,
            grid: RemoteGrid(visibleAgentIDs: ["claude"]), agents: [],
            conversations: [], turns: turns, attempts: []
        )
        let maxTurns = rng.nextInt(in: 1...6)
        let maxBytes = rng.nextInt(in: 1800...4500)
        let parts = snapshot.parts(maximumTurnsPerPart: maxTurns, maximumBytes: maxBytes)
        XCTAssertFalse(parts.isEmpty, "MSGBLAST_SIM_SEED=\(seed)")
        XCTAssertEqual(parts.map(\.partIndex), Array(0..<parts.count), "MSGBLAST_SIM_SEED=\(seed)")
        XCTAssertTrue(parts.allSatisfy { $0.partCount == parts.count && $0.seq == snapshot.seq }, "MSGBLAST_SIM_SEED=\(seed)")
        let reassembled = parts.flatMap(\.turns)
        XCTAssertEqual(reassembled.map(\.id), turns.map(\.id), "MSGBLAST_SIM_SEED=\(seed)")
        for (original, received) in zip(turns, reassembled) {
            if received.text != original.text {
                XCTAssertTrue(received.text.hasSuffix("Open it on your Mac.]"), "MSGBLAST_SIM_SEED=\(seed)")
            }
        }
    }
}
