import CryptoKit
import Foundation
import XCTest
@testable import msgblastCore

/// Independent reference model for `BroadcastReplyGate` differential testing.
private struct GateReferenceModel {
    struct Entry {
        let nativeOnly: Bool
        var comparisonID: UUID?
        var inputsFinished = false
        var confirmedSubmission = false
    }

    var entries: [UUID: Entry] = [:]
    var independentReplies = 0

    var broadcastActive: Bool { !entries.isEmpty }
    var inputsFinished: Bool { broadcastActive && entries.values.allSatisfy(\.inputsFinished) }
    var busy: Bool { broadcastActive || independentReplies > 0 }
    var canBrowseWhileWaiting: Bool {
        broadcastActive && independentReplies == 0
            && entries.values.allSatisfy { $0.nativeOnly && $0.inputsFinished && $0.confirmedSubmission }
    }

    func canBeginBroadcast(in comparisonID: UUID?) -> Bool {
        !busy || (canBrowseWhileWaiting && !entries.values.contains { $0.comparisonID == comparisonID })
    }
}

final class SendLifecycleSimulationTests: XCTestCase {
    // MARK: - 1. BroadcastReplyGate + Barrier + SharedDraftRevision + AgentBroadcast

    @MainActor
    func testSeededBroadcastGateBarrierAndDraftLifecycle() async {
        for seed in SimSeedConfig.seeds(defaultCount: 250, salt: 0x4741_5445) {
            runBroadcastGateSeed(seed: seed)
            runSubmissionBarrierSeed(seed: seed)
            await runAgentBroadcastDraftSeed(seed: seed)
        }
    }

    private func runBroadcastGateSeed(seed: UInt64) {
        var rng = SimPRNG(seed: seed)
        var trace = SimTrace()
        var gate = BroadcastReplyGate()
        var model = GateReferenceModel()
        let comparisons = (0..<4).map { _ in rng.nextUUID() }
        var knownIDs: [UUID] = []

        for step in 0..<32 {
            stepGate(step: step, gate: &gate, model: &model, comparisons: comparisons, knownIDs: &knownIDs, rng: &rng, trace: &trace)
            assertGateMatches(gate, model, seed: seed, trace: trace)
        }
        for id in Array(model.entries.keys) {
            gate.finishBroadcast(id)
            model.entries[id] = nil
        }
        while model.independentReplies > 0 {
            gate.finishIndependentReply()
            model.independentReplies -= 1
        }
        XCTAssertFalse(gate.busy, trace.summary(seed: seed))
        assertGateMatches(gate, model, seed: seed, trace: trace)
    }

    private func stepGate(
        step: Int,
        gate: inout BroadcastReplyGate,
        model: inout GateReferenceModel,
        comparisons: [UUID],
        knownIDs: inout [UUID],
        rng: inout SimPRNG,
        trace: inout SimTrace
    ) {
        switch rng.nextInt(7) {
        case 0:
            stepGateBegin(step: step, gate: &gate, model: &model, comparisons: comparisons, knownIDs: &knownIDs, rng: &rng, trace: &trace)
        case 1:
            stepGateBind(step: step, gate: &gate, model: &model, comparisons: comparisons, knownIDs: knownIDs, rng: &rng, trace: &trace)
        case 2, 3, 6:
            stepGateProgress(step: step, op: rng.nextInt(3), gate: &gate, model: &model, knownIDs: knownIDs, rng: &rng, trace: &trace)
        case 4:
            stepGateIndependentBegin(step: step, gate: &gate, model: &model, trace: &trace)
        default:
            gate.finishIndependentReply()
            model.independentReplies = max(0, model.independentReplies - 1)
            trace.record("s\(step) finishIndependentReply")
        }
    }

    private func stepGateProgress(
        step: Int,
        op: Int,
        gate: inout BroadcastReplyGate,
        model: inout GateReferenceModel,
        knownIDs: [UUID],
        rng: inout SimPRNG,
        trace: inout SimTrace
    ) {
        guard let id = pickKnown(knownIDs, rng: &rng) else { return }
        switch op {
        case 0:
            gate.finishInputs(id); model.entries[id]?.inputsFinished = true; trace.record("s\(step) finishInputs")
        case 1:
            gate.confirmSubmission(id); model.entries[id]?.confirmedSubmission = true; trace.record("s\(step) confirmSubmission")
        default:
            gate.finishBroadcast(id); model.entries[id] = nil; trace.record("s\(step) finishBroadcast")
        }
    }

    private func stepGateIndependentBegin(step: Int, gate: inout BroadcastReplyGate, model: inout GateReferenceModel, trace: inout SimTrace) {
        let expected = model.broadcastActive && model.inputsFinished && model.independentReplies == 0
        let actual = gate.beginIndependentReply()
        trace.record("s\(step) beginIndependentReply -> \(actual)")
        XCTAssertEqual(actual, expected)
        if actual { model.independentReplies += 1 }
    }

    private func pickKnown(_ knownIDs: [UUID], rng: inout SimPRNG) -> UUID? {
        knownIDs.isEmpty ? nil : rng.pick(knownIDs)
    }

    private func stepGateBegin(
        step: Int,
        gate: inout BroadcastReplyGate,
        model: inout GateReferenceModel,
        comparisons: [UUID],
        knownIDs: inout [UUID],
        rng: inout SimPRNG,
        trace: inout SimTrace
    ) {
        let nativeOnly = rng.nextBool(probability: 0.7)
        let cid = rng.nextBool(probability: 0.75) ? rng.pick(comparisons) : nil
        let allowed = model.canBeginBroadcast(in: cid)
        let id = gate.beginBroadcast(nativeOnly: nativeOnly, comparisonID: cid)
        trace.record("s\(step) begin native=\(nativeOnly) cid=\(cid != nil) -> \(id != nil)")
        XCTAssertEqual(id != nil, allowed)
        if let id {
            model.entries[id] = GateReferenceModel.Entry(nativeOnly: nativeOnly, comparisonID: cid)
            knownIDs.append(id)
        }
    }

    private func stepGateBind(
        step: Int,
        gate: inout BroadcastReplyGate,
        model: inout GateReferenceModel,
        comparisons: [UUID],
        knownIDs: [UUID],
        rng: inout SimPRNG,
        trace: inout SimTrace
    ) {
        guard let id = pickKnown(knownIDs, rng: &rng) else { return }
        let cid = rng.pick(comparisons)
        let expected = canBindReference(model: model, id: id, comparisonID: cid)
        let actual = gate.bindComparison(cid, to: id)
        trace.record("s\(step) bind -> \(actual)")
        XCTAssertEqual(actual, expected)
        if actual { model.entries[id]?.comparisonID = cid }
    }

    private func canBindReference(model: GateReferenceModel, id: UUID, comparisonID: UUID) -> Bool {
        guard let current = model.entries[id],
              current.comparisonID == nil || current.comparisonID == comparisonID,
              !model.entries.contains(where: { $0.key != id && $0.value.comparisonID == comparisonID }) else {
            return false
        }
        return true
    }

    private func assertGateMatches(_ gate: BroadcastReplyGate, _ model: GateReferenceModel, seed: UInt64, trace: SimTrace) {
        let ctx = trace.summary(seed: seed)
        XCTAssertEqual(gate.broadcastActive, model.broadcastActive, ctx)
        XCTAssertEqual(gate.inputsFinished, model.inputsFinished, ctx)
        XCTAssertEqual(gate.busy, model.busy, ctx)
        XCTAssertEqual(gate.independentReplies, model.independentReplies, ctx)
        XCTAssertLessThanOrEqual(gate.independentReplies, 1, ctx)
        XCTAssertEqual(gate.canBrowseWhileWaiting, model.canBrowseWhileWaiting, ctx)
    }

    @MainActor
    private func runSubmissionBarrierSeed(seed: UInt64) {
        var rng = SimPRNG(seed: seed ^ 0xBEEF)
        var readyCount = 0
        let barrier = BroadcastSubmissionBarrier { readyCount += 1 }
        var nativeDone = false
        var messagesDone = false
        for _ in 0..<rng.nextInt(in: 2...8) {
            if rng.nextBool() {
                barrier.finishNativeInputs()
                nativeDone = true
            } else {
                barrier.finishMessages()
                messagesDone = true
            }
            let expected = (nativeDone && messagesDone) ? 1 : 0
            XCTAssertEqual(readyCount, expected, "MSGBLAST_SIM_SEED=\(seed)")
        }
        barrier.finishNativeInputs()
        barrier.finishMessages()
        XCTAssertEqual(readyCount, 1, "MSGBLAST_SIM_SEED=\(seed)")
    }

    @MainActor
    private func runAgentBroadcastDraftSeed(seed: UInt64) async {
        var rng = SimPRNG(seed: seed ^ 0xCAFE)
        let original = "Prompt \(seed)"
        var currentDraft = original
        var revision = SharedDraftRevision()
        let startRevision = revision.value
        var clearCount = 0

        let userEdits = rng.nextBool(probability: 0.30)
        let switchesWorkspace = rng.nextBool(probability: 0.25)
        let promotesDraft = rng.nextBool(probability: 0.50)
        let webStatuses: [WebSendStatus] = (0..<rng.nextInt(in: 0...3)).map { _ in
            rng.pick([.observed, .waiting, .uncertain, .notSent, .preparing, .attempting])
        }
        let messageStates: [Submission] = (0..<rng.nextInt(in: 0...3)).map { _ in
            rng.pick([.submitted, .uncertain, .sending, .failed, .ready])
        }
        let earlyWebConfirm = rng.nextBool(probability: 0.4) && webStatuses.contains(where: \.confirmsSubmission)
        let comparisonID = rng.nextUUID()
        if userEdits {
            let next = original + " edited"
            revision.edited(from: currentDraft, to: next)
            currentDraft = next
        }
        if switchesWorkspace { revision.switchedWorkspace(promotingDraft: promotesDraft) }

        let result = await runBroadcastCall(
            original: original, currentDraft: { currentDraft },
            shouldClear: { revision.value == startRevision },
            clear: { clearCount += 1; currentDraft = "" },
            webStatuses: webStatuses, earlyWebConfirm: earlyWebConfirm,
            messageStates: messageStates, comparisonID: comparisonID
        )
        let expectedMessagesID = messageStates.contains(where: \.mayHaveBeenSent) ? comparisonID : nil
        XCTAssertEqual(result.comparisonID, expectedMessagesID, "MSGBLAST_SIM_SEED=\(seed)")
        let untouched = !userEdits && (!switchesWorkspace || promotesDraft)
        let mayHaveSent = expectedMessagesID != nil
            || webStatuses.contains { [.observed, .waiting, .uncertain].contains($0) } || earlyWebConfirm
        XCTAssertEqual(clearCount, (untouched && mayHaveSent) ? 1 : 0, "MSGBLAST_SIM_SEED=\(seed)")
        if !untouched || !mayHaveSent {
            XCTAssertFalse(currentDraft.isEmpty, "Draft must not be lost (MSGBLAST_SIM_SEED=\(seed))")
        }
    }

    @MainActor
    private func runBroadcastCall(
        original: String,
        currentDraft: @escaping @MainActor @Sendable () -> String,
        shouldClear: @escaping @MainActor @Sendable () -> Bool,
        clear: @escaping @MainActor @Sendable () -> Void,
        webStatuses: [WebSendStatus],
        earlyWebConfirm: Bool,
        messageStates: [Submission],
        comparisonID: UUID
    ) async -> AgentBroadcastResult {
        let providers: [WebAgentID] = [.claude, .chatgpt, .grok]
        return await AgentBroadcast.send(
            draft: original, currentDraft: currentDraft, shouldClearDraft: shouldClear, clearDraft: clear,
            web: { text, confirmed in
                if earlyWebConfirm { confirmed() }
                return Dictionary(uniqueKeysWithValues: webStatuses.enumerated().map {
                    (providers[$0.offset], WebSendAttempt(text: text, status: $0.element))
                })
            },
            messages: { _, confirmed in
                AgentBroadcast.messagesResult(states: messageStates, comparisonID: comparisonID, onConfirmed: confirmed)
            }
        )
    }

    // MARK: - 2. Differential keepingSharedTurns vs. comparisonTurns

    @MainActor
    func testSeededKeepingSharedTurnsVsComparisonTurns() {
        for seed in SimSeedConfig.seeds(defaultCount: 250, salt: 0x5455_524E) {
            runSharedTurnsSeed(seed: seed)
        }
    }

    @MainActor
    private func runSharedTurnsSeed(seed: UInt64) {
        var rng = SimPRNG(seed: seed)
        var trace = SimTrace()
        let comps = [rng.nextUUID(), rng.nextUUID(), rng.nextUUID()]
        var page: [WebPageMessage] = []
        var attempts: [WebSendAttempt] = []
        var saved: [String: [WebPageMessage]] = [:]
        var nextID = 1
        let allowFallback = rng.nextBool(probability: 0.75)

        for step in 0..<14 {
            mutateSharedPage(
                step: step, comps: comps, page: &page, attempts: &attempts,
                nextID: &nextID, rng: &rng, trace: &trace
            )
            let live = WebAgentSession.comparisonTurns(page, attempts: attempts, allowTextFallback: allowFallback)
            assertComparisonTurnsInvariants(page: page, attempts: attempts, live: live, allowFallback: allowFallback, seed: seed, trace: trace)

            let onPage = Set(page.map(\.id))
            let previous = saved
            saved = WebAgentSession.keepingSharedTurns(previous, live: live, onPage: onPage)
            assertKeepingSharedTurnsInvariants(previous: previous, kept: saved, live: live, onPage: onPage, seed: seed, trace: trace)
        }
    }

    private func mutateSharedPage(
        step: Int,
        comps: [UUID],
        page: inout [WebPageMessage],
        attempts: inout [WebSendAttempt],
        nextID: inout Int,
        rng: inout SimPRNG,
        trace: inout SimTrace
    ) {
        switch rng.nextInt(6) {
        case 0, 1:
            appendSharedTurn(step: step, comps: comps, page: &page, attempts: &attempts, nextID: &nextID, rng: &rng, trace: &trace)
        case 2:
            mutateAssistantStreaming(step: step, page: &page, rng: &rng, trace: &trace)
        case 3:
            let keep = rng.nextBool(probability: 0.4) ? 0 : min(page.count, 2)
            page = Array(page.suffix(keep))
            trace.record("s\(step) reload window keep=\(keep)")
        case 4:
            renumberSharedPage(step: step, page: &page, attempts: &attempts, trace: &trace)
        default:
            guard let idx = attempts.indices.first(where: { attempts[$0].messageID != nil }) else { return }
            attempts[idx].comparisonID = rng.pick(comps)
            trace.record("s\(step) reattribute \(attempts[idx].messageID ?? "")")
        }
    }

    private func appendSharedTurn(
        step: Int,
        comps: [UUID],
        page: inout [WebPageMessage],
        attempts: inout [WebSendAttempt],
        nextID: inout Int,
        rng: inout SimPRNG,
        trace: inout SimTrace
    ) {
        let uid = "u\(nextID)"; let aid = "a\(nextID)"; nextID += 1
        let text = "Ask \(rng.nextInt(5))"
        let baseline = page
        let status: WebSendStatus = rng.pick([.observed, .waiting, .uncertain, .notSent, .preparing])
        var attempt = WebSendAttempt(text: text, status: status)
        attempt.comparisonID = rng.pick(comps)
        attempt.created = Date(timeIntervalSince1970: 1_750_000_000 + Double(step))
        if ![.preparing, .notSent].contains(status) {
            page.append(WebPageMessage(id: uid, role: "user", text: text))
            page.append(WebPageMessage(id: aid, role: "assistant", text: "Answer \(step) full text"))
            if rng.nextBool(probability: 0.7) { attempt.messageID = uid }
            else { attempt.receiptContext = WebReceiptContext(originalURL: WebProvider.alexaShopping.homeURL, baseline: baseline, existingPaths: []) }
        }
        attempts.append(attempt)
        trace.record("s\(step) append \(uid)/\(aid) status=\(status.rawValue)")
    }

    private func mutateAssistantStreaming(step: Int, page: inout [WebPageMessage], rng: inout SimPRNG, trace: inout SimTrace) {
        guard let idx = page.indices.last(where: { page[$0].role == "assistant" }) else { return }
        if rng.nextBool(probability: 0.5), page[idx].text.count > 4 {
            page[idx].text = String(page[idx].text.prefix(4))
            trace.record("s\(step) truncate \(page[idx].id)")
        } else {
            page[idx].text += " more-\(step)"
            trace.record("s\(step) grow \(page[idx].id)")
        }
    }

    private func renumberSharedPage(step: Int, page: inout [WebPageMessage], attempts: inout [WebSendAttempt], trace: inout SimTrace) {
        guard !page.isEmpty else { return }
        let oldToNew = Dictionary(uniqueKeysWithValues: page.map { ($0.id, "\($0.id)_r\(step)") })
        page = page.map { WebPageMessage(id: oldToNew[$0.id]!, role: $0.role, text: $0.text) }
        for idx in attempts.indices {
            if let old = attempts[idx].messageID, let renamed = oldToNew[old] {
                attempts[idx].messageID = renamed
            }
        }
        trace.record("s\(step) renumber \(page.count) messages")
    }

    private func assertComparisonTurnsInvariants(
        page: [WebPageMessage],
        attempts: [WebSendAttempt],
        live: [UUID: [WebPageMessage]],
        allowFallback: Bool,
        seed: UInt64,
        trace: SimTrace
    ) {
        let ctx = trace.summary(seed: seed)
        let pageIndex = Dictionary(uniqueKeysWithValues: page.enumerated().map { ($0.element.id, $0.offset) })
        var seenIDs: Set<String> = []
        for (cid, turns) in live {
            var lastPos = -1
            for turn in turns {
                XCTAssertTrue(seenIDs.insert(turn.id).inserted, "Turn \(turn.id) attributed twice\n\(ctx)")
                let pos = pageIndex[turn.id] ?? -1
                XCTAssertGreaterThan(pos, lastPos, "Turn order violated for \(cid)\n\(ctx)")
                lastPos = pos
            }
            let validAttempts = attempts.filter { $0.comparisonID == cid && ![.preparing, .notSent].contains($0.status) }
            XCTAssertFalse(validAttempts.isEmpty, "Comparison with no sent attempts claimed turns\n\(ctx)")
            if !allowFallback {
                let explicitIDs = Set(validAttempts.compactMap(\.messageID))
                for userTurn in turns where userTurn.role == "user" {
                    XCTAssertTrue(explicitIDs.contains(userTurn.id), "Fallback attribution occurred when disallowed\n\(ctx)")
                }
            }
        }
    }

    @MainActor
    private func assertKeepingSharedTurnsInvariants(
        previous: [String: [WebPageMessage]],
        kept: [String: [WebPageMessage]],
        live: [UUID: [WebPageMessage]],
        onPage: Set<String>,
        seed: UInt64,
        trace: SimTrace
    ) {
        let ctx = trace.summary(seed: seed)
        for (key, merged) in kept {
            XCTAssertEqual(Set(merged.map(\.id)).count, merged.count, "Duplicate turn IDs in \(key)\n\(ctx)")
            let current = UUID(uuidString: key).flatMap { live[$0] } ?? []
            let currentIDs = Set(current.map(\.id))
            let mergedOnPage = merged.filter { onPage.contains($0.id) }.map(\.id)
            XCTAssertEqual(mergedOnPage, current.map(\.id), "On-page attribution/order mismatch in \(key)\n\(ctx)")

            let priorByID = Dictionary(uniqueKeysWithValues: (previous[key] ?? []).map { ($0.id, $0) })
            let mergedByID = Dictionary(uniqueKeysWithValues: merged.map { ($0.id, $0) })
            for fresh in current {
                if let prior = priorByID[fresh.id], prior.formattedProducts == fresh.formattedProducts {
                    let expectedLen = max(prior.text.count, fresh.text.count)
                    XCTAssertEqual(mergedByID[fresh.id]?.text.count, expectedLen, "Longer saved text dropped\n\(ctx)")
                }
            }
            for prior in previous[key] ?? [] where !onPage.contains(prior.id) {
                let retained = mergedByID[prior.id] != nil
                let replaced = current.contains { $0.replacesReloaded(prior) && mergedByID[$0.id] != nil }
                XCTAssertTrue(retained || replaced, "Off-page saved turn \(prior.id) vanished\n\(ctx)")
            }
            _ = currentIDs
        }
        let idempotent = WebAgentSession.keepingSharedTurns(kept, live: live, onPage: onPage)
        XCTAssertEqual(idempotent, kept, "keepingSharedTurns not idempotent\n\(ctx)")
    }

    // MARK: - 3. ComparisonRange & Crash-at-Any-Step Recovery

    func testSeededComparisonRangeAndCrashRecovery() throws {
        for seed in SimSeedConfig.seeds(defaultCount: 250, salt: 0x5245_434F) {
            runComparisonRangeSeed(seed: seed)
            try runCrashRecoverySeed(seed: seed)
        }
    }

    private func runComparisonRangeSeed(seed: UInt64) {
        var rng = SimPRNG(seed: seed)
        let chat = Chat(id: "sim-chat-1", handle: "peer@example.com", lastActivity: 0)
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        var messages: [Message] = []
        var comparisons: [Comparison] = []

        for idx in 0..<3 {
            let prompt = "Prompt \(rng.nextInt(2))"
            var member = Member(agentID: rng.nextUUID(), name: "Peer", chat: chat)
            let baseline = Int64(idx * 10)
            member.baseline = baseline
            member.attemptedAt = baseDate.addingTimeInterval(Double(idx * 30))
            var comp = Comparison(prompt: prompt, members: [member])
            comp.created = member.attemptedAt!
            let matchingOutgoingCount = rng.nextInt(in: 0...2)
            for dup in 0..<matchingOutgoingCount {
                let rowID = baseline + 1 + Int64(dup)
                messages.append(Message(id: rowID, guid: "g-\(idx)-\(dup)", chatID: chat.id, text: prompt, outgoing: true, date: member.attemptedAt!.addingTimeInterval(1)))
            }
            let replyRow = baseline + 5
            let replyParent = matchingOutgoingCount == 1 ? "g-\(idx)-0" : nil
            messages.append(Message(id: replyRow, guid: "r-\(idx)", chatID: chat.id, text: "Reply \(idx)", outgoing: false, replyTo: replyParent, date: member.attemptedAt!.addingTimeInterval(2)))
            comparisons.append(comp)
        }

        // Late threaded reply pointing back to comparison 0 after later comparisons exist.
        messages.append(Message(id: 99, guid: "late-reply", chatID: chat.id, text: "Late thread", outgoing: false, replyTo: "g-0-0", date: baseDate.addingTimeInterval(500)))

        for idx in comparisons.indices {
            let member = comparisons[idx].members[0]
            let found = ComparisonRange.anchorCandidate(messages: messages, comparison: comparisons[idx], member: member, comparisons: comparisons)
            if let found {
                XCTAssertTrue(found.outgoing && found.text == comparisons[idx].prompt, "MSGBLAST_SIM_SEED=\(seed)")
                XCTAssertGreaterThan(found.id, member.baseline!, "MSGBLAST_SIM_SEED=\(seed)")
                comparisons[idx].members[0].anchor = Anchor(rowID: found.id, guid: found.guid)
            }
        }
        let anchored = comparisons.compactMap { $0.members[0].anchor?.guid }
        XCTAssertEqual(Set(anchored).count, anchored.count, "Duplicate anchor claim (MSGBLAST_SIM_SEED=\(seed))")

        for comp in comparisons {
            let member = comp.members[0]
            guard let anchor = member.anchor else { continue }
            let next = ComparisonRange.nextAnchor(for: comp, member: member, comparisons: comparisons)
            if let next { XCTAssertGreaterThan(next, anchor.rowID, "MSGBLAST_SIM_SEED=\(seed)") }
            let selected = ComparisonRange.messages(messages, anchor: anchor, next: next)
            XCTAssertEqual(selected.map(\.id), selected.map(\.id).sorted(), "MSGBLAST_SIM_SEED=\(seed)")
            XCTAssertTrue(selected.contains { $0.guid == anchor.guid }, "MSGBLAST_SIM_SEED=\(seed)")
            if anchor.guid == "g-0-0" {
                XCTAssertTrue(selected.contains { $0.guid == "late-reply" }, "Threaded reply past nextAnchor dropped (MSGBLAST_SIM_SEED=\(seed))")
            }
        }
    }

    private func runCrashRecoverySeed(seed: UInt64) throws {
        var rng = SimPRNG(seed: seed ^ 0x5151)
        let appState = makeRandomAppState(rng: &rng)
        let encodedApp = try JSONEncoder().encode(appState)
        let decodedApp = try JSONDecoder().decode(AppState.self, from: encodedApp)
        let recoveredApp = decodedApp.recoveringInFlight()
        let recoveredAppTwice = recoveredApp.recoveringInFlight()

        assertAppStateRecovery(before: appState, after: recoveredApp, twice: recoveredAppTwice, seed: seed)

        let webState = makeRandomWebState(rng: &rng)
        let encodedWeb = try JSONEncoder().encode(webState)
        let decodedWeb = try JSONDecoder().decode(WebWorkspaceState.self, from: encodedWeb)
        let recoveredWeb = decodedWeb.recoveringInFlight()
        let recoveredWebTwice = recoveredWeb.recoveringInFlight()

        assertWebStateRecovery(before: webState, after: recoveredWeb, twice: recoveredWebTwice, seed: seed)
    }

    private func makeRandomAppState(rng: inout SimPRNG) -> AppState {
        var state = AppState()
        state.draft = "shared-draft-\(rng.nextInt(1000))"
        state.workspaceDrafts = ["ws1": "ws-draft-\(rng.nextInt(1000))"]
        let choiceStatuses: [BusinessChoiceAttempt.Status] = [.attempting, .submitted, .failed, .uncertain]
        state.businessChoiceAttempts = [
            "b1": BusinessChoiceAttempt(messageGUID: "b1", chatID: "c1", optionID: 1, status: rng.pick(choiceStatuses)),
            "b2": BusinessChoiceAttempt(messageGUID: "b2", chatID: "c1", optionID: 2, status: rng.pick(choiceStatuses))
        ]
        let submissions: [Submission] = [.ready, .sending, .submitted, .failed, .uncertain]
        let chat = Chat(id: "c1", handle: "a@example.com", lastActivity: 0)
        var member = Member(agentID: rng.nextUUID(), name: "A", chat: chat)
        if rng.nextBool() {
            var payload = OutgoingPayload(text: "Hi", attachments: [MessageAttachment(filename: "f.png", path: "/tmp/f.png")])
            for idx in payload.parts.indices { payload.parts[idx].state = rng.pick(submissions) }
            member.apply(payload)
        } else {
            member.submission = rng.pick(submissions)
        }
        var comp = Comparison(prompt: "Hi", members: [member])
        comp.allDraft = "all-\(rng.nextInt(100))"
        comp.privateDrafts[member.id.uuidString] = "priv-\(rng.nextInt(100))"
        var followUp = FollowUp(text: "More", memberIDs: [member.id])
        followUp.states[member.id.uuidString] = rng.pick(submissions)
        if rng.nextBool() {
            var payload = OutgoingPayload(text: "More", attachments: [])
            payload.parts[0].state = rng.pick(submissions)
            followUp.apply(payload, for: member.id.uuidString)
        }
        comp.followUps = [followUp]
        state.comparisons = [comp]
        return state
    }

    private func assertAppStateRecovery(before: AppState, after: AppState, twice: AppState, seed: UInt64) {
        let ctx = "MSGBLAST_SIM_SEED=\(seed)"
        XCTAssertEqual(after.draft, before.draft, ctx)
        XCTAssertEqual(after.workspaceDrafts, before.workspaceDrafts, ctx)
        for (guid, prior) in before.businessChoiceAttempts ?? [:] {
            let current = after.businessChoiceAttempts?[guid]?.status
            if prior.status == .attempting || prior.status == .uncertain {
                XCTAssertEqual(current, .uncertain, ctx)
            } else {
                XCTAssertEqual(current, prior.status, ctx)
            }
        }
        for (compBefore, compAfter) in zip(before.comparisons, after.comparisons) {
            XCTAssertEqual(compAfter.allDraft, compBefore.allDraft, ctx)
            XCTAssertEqual(compAfter.privateDrafts, compBefore.privateDrafts, ctx)
            for (mBefore, mAfter) in zip(compBefore.members, compAfter.members) {
                XCTAssertNotEqual(mAfter.submission, .sending, ctx)
                if mBefore.submission == .sending || mBefore.submission == .uncertain {
                    XCTAssertEqual(mAfter.submission, .uncertain, ctx)
                    XCTAssertFalse(mAfter.submission.canRetry, ctx)
                }
            }
            for (fBefore, fAfter) in zip(compBefore.followUps, compAfter.followUps) {
                for (key, priorState) in fBefore.states {
                    let nextState = fAfter.states[key]
                    XCTAssertNotEqual(nextState, .sending, ctx)
                    if priorState == .sending || priorState == .uncertain {
                        XCTAssertEqual(nextState, .uncertain, ctx)
                    }
                }
            }
        }
        XCTAssertEqual(after.comparisons.map(\.members), twice.comparisons.map(\.members), ctx)
        XCTAssertEqual(after.businessChoiceAttempts, twice.businessChoiceAttempts, ctx)
    }

    private func makeRandomWebState(rng: inout SimPRNG) -> WebWorkspaceState {
        var state = WebWorkspaceState()
        state.draft = "web-draft-\(rng.nextInt(500))"
        state.webDrafts["c1"] = "per-comp-\(rng.nextInt(500))"
        state.localDrafts["c1"] = "cli-draft-\(rng.nextInt(500))"
        state.sharedTurns["c1"] = [WebPageMessage(id: "m1", role: "assistant", text: "Kept")]
        let statuses: [WebSendStatus] = [.preparing, .attempting, .waiting, .observed, .notSent, .uncertain, .dismissed]
        state.attempts = (0..<rng.nextInt(in: 2...8)).map { idx in
            WebSendAttempt(text: "msg-\(idx)", status: rng.pick(statuses))
        }
        return state
    }

    private func assertWebStateRecovery(before: WebWorkspaceState, after: WebWorkspaceState, twice: WebWorkspaceState, seed: UInt64) {
        let ctx = "MSGBLAST_SIM_SEED=\(seed)"
        XCTAssertEqual(after.draft, before.draft, ctx)
        XCTAssertEqual(after.webDrafts, before.webDrafts, ctx)
        XCTAssertEqual(after.localDrafts, before.localDrafts, ctx)
        XCTAssertEqual(after.sharedTurns, before.sharedTurns, ctx)
        for (old, new) in zip(before.attempts, after.attempts) {
            switch old.status {
            case .attempting, .uncertain:
                XCTAssertEqual(new.status, .uncertain, ctx)
                XCTAssertTrue(new.status.isUnresolved, ctx)
            case .preparing:
                XCTAssertEqual(new.status, .notSent, ctx)
            default:
                XCTAssertEqual(new.status, old.status, ctx)
            }
        }
        XCTAssertEqual(after.attempts, twice.attempts, ctx)
    }

    // MARK: - 4. WebProviderStateMigration Crash-at-Any-Step & Idempotence

    func testSeededWebProviderStateMigrationCrashAndIdempotence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("msgblast-dst-mig-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        for seed in SimSeedConfig.seeds(defaultCount: 100, salt: 0x4D49_4752) {
            try runMigrationSeed(seed: seed, root: root)
        }
    }

    private func runMigrationSeed(seed: UInt64, root: URL) throws {
        var rng = SimPRNG(seed: seed)
        let dir = root.appendingPathComponent("s-\(seed)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pair = rng.pick(WebProviderStateMigration.pairs)
        let cid = rng.nextUUID()

        let legacy = makeLegacyV1State(pair: pair, comparisonID: cid, rng: &rng)
        let legacyBytes = try JSONEncoder().encode(legacy)
        let sourceURL = dir.appendingPathComponent(pair.web.storageFilename)
        let destURL = dir.appendingPathComponent(pair.native.storageFilename)
        let backupURL = sourceURL.deletingPathExtension().appendingPathExtension("legacy-provider-state.json")
        try legacyBytes.write(to: sourceURL)

        let crashMode = rng.nextInt(4)
        if crashMode == 1 {
            // Simulate prior crash after writing backup only.
            try WebProviderStateMigration.preserveOriginal(legacyBytes, at: sourceURL)
        } else if crashMode == 2 {
            // Simulate prior crash after writing partial/identical destination before updating source.
            try WebProviderStateMigration.migrate(web: pair.web, native: pair.native, directory: dir)
            try legacyBytes.write(to: sourceURL)
        }

        var appState = AppState()
        var comp = Comparison(prompt: "Legacy", members: [])
        comp.id = cid
        comp.webProviders = [pair.web]
        comp.webProviderIdentityVersion = 1
        appState.comparisons = [comp]

        try WebProviderStateMigration.migrateComparisons(in: &appState, directory: dir)
        let migratedSource = try Data(contentsOf: sourceURL)
        let migratedDest = FileManager.default.fileExists(atPath: destURL.path) ? try Data(contentsOf: destURL) : nil
        let backupBytes = try Data(contentsOf: backupURL)
        XCTAssertEqual(backupBytes, legacyBytes, "Original backup bytes altered (MSGBLAST_SIM_SEED=\(seed))")
        XCTAssertEqual(appState.comparisons[0].webProviderIdentityVersion, 2, "MSGBLAST_SIM_SEED=\(seed)")

        // Repeat migration: must be a strict no-op and preserve backup bytes.
        try WebProviderStateMigration.migrate(web: pair.web, native: pair.native, directory: dir)
        try WebProviderStateMigration.migrateComparisons(in: &appState, directory: dir)
        XCTAssertEqual(try Data(contentsOf: sourceURL), migratedSource, "MSGBLAST_SIM_SEED=\(seed)")
        XCTAssertEqual(try Data(contentsOf: backupURL), legacyBytes, "MSGBLAST_SIM_SEED=\(seed)")
        if let migratedDest {
            XCTAssertEqual(try Data(contentsOf: destURL), migratedDest, "MSGBLAST_SIM_SEED=\(seed)")
        }

        // Restoring a different legacy snapshot must keep the first backup untouched and write a digest backup.
        var secondLegacy = legacy
        secondLegacy.draft += "-v2"
        let secondBytes = try JSONEncoder().encode(secondLegacy)
        try WebProviderStateMigration.preserveOriginal(secondBytes, at: sourceURL)
        XCTAssertEqual(try Data(contentsOf: backupURL), legacyBytes, "MSGBLAST_SIM_SEED=\(seed)")
        let digest = SHA256.hash(data: secondBytes).map { String(format: "%02x", $0) }.joined()
        let secondBackup = sourceURL.deletingPathExtension().appendingPathExtension("legacy-provider-state-\(digest).json")
        XCTAssertEqual(try Data(contentsOf: secondBackup), secondBytes, "MSGBLAST_SIM_SEED=\(seed)")
    }

    private func makeLegacyV1State(pair: (web: WebProvider, native: WebProvider), comparisonID: UUID, rng: inout SimPRNG) -> WebWorkspaceState {
        var legacy = WebWorkspaceState()
        legacy.providerIdentityVersion = 1
        legacy.draft = rng.nextBool() ? "draft-\(rng.nextInt(100))" : ""
        let key = comparisonID.uuidString
        if rng.nextBool(probability: 0.65) {
            legacy.localConversations[key] = [WebPageMessage(id: "l1", role: "assistant", text: "CLI reply")]
            legacy.localSessionIDs[key] = "sess-\(rng.nextInt(99))"
        }
        if rng.nextBool(probability: 0.65) {
            legacy.conversationURLs[key] = pair.web.homeURL.appendingPathComponent("c/\(comparisonID.uuidString)")
        }
        var uncertain = WebSendAttempt(text: "Pending", status: .uncertain)
        uncertain.comparisonID = comparisonID
        legacy.attempts = [uncertain]
        return legacy
    }

    // MARK: - 5. AgentControlEvents Interleavings

    @MainActor
    func testSeededAgentControlEventsInterleavings() async {
        for seed in SimSeedConfig.seeds(defaultCount: 150, salt: 0x4556_4E54) {
            await runAgentControlEventsSeed(seed: seed)
        }
    }

    @MainActor
    func testRegressionWebOnlyFirstSettlingReplyNotSwallowedByAdoption() {
        // Regression from MSGBLAST_SIM_SEED=4568661962118152593: a newly created web-only comparison
        // whose first poll runs while its agent is settling must still emit `replyArrived` once settled.
        let clock = SimClock()
        let feed = AgentControlEvents()
        feed.observe(AgentControlSnapshot(), date: clock.now)

        let c1 = UUID(uuidString: "00000000-0000-4000-8000-0000000000A1")!
        let key1 = AgentControlSnapshot.Key(comparisonID: c1, agent: "claude")
        var snap = AgentControlSnapshot()
        snap.created[c1] = clock.now.addingTimeInterval(0.5)
        snap.replies[key1] = 1
        snap.settling = [key1]
        clock.advance(milliseconds: 1000)
        feed.observe(snap, date: clock.now)
        XCTAssertTrue(feed.events.isEmpty)

        snap.settling = []
        clock.advance(milliseconds: 1000)
        feed.observe(snap, date: clock.now)
        XCTAssertEqual(feed.events.map(\.kind), [.replyArrived])
        XCTAssertEqual(feed.events.first?.comparisonID, c1)
    }

    @MainActor
    func testRegressionOlderComparisonRejoiningWhileSettlingDoesNotAnnounceHistory() {
        let clock = SimClock()
        let feed = AgentControlEvents()
        feed.observe(AgentControlSnapshot(), date: clock.now)

        let older = UUID(uuidString: "00000000-0000-4000-8000-0000000000A2")!
        let olderKey = AgentControlSnapshot.Key(comparisonID: older, agent: "claude")
        var snap = AgentControlSnapshot()
        snap.created[older] = clock.now.addingTimeInterval(-3600)
        snap.replies[olderKey] = 3
        snap.settling = [olderKey]
        clock.advance(milliseconds: 1000)
        feed.observe(snap, date: clock.now)
        XCTAssertTrue(feed.events.isEmpty)

        // Settling finishes with the same historical count: must not announce pre-existing replies.
        snap.settling = []
        clock.advance(milliseconds: 1000)
        feed.observe(snap, date: clock.now)
        XCTAssertTrue(feed.events.isEmpty)

        // A genuinely new reply arriving afterward is announced.
        snap.replies[olderKey] = 4
        clock.advance(milliseconds: 1000)
        feed.observe(snap, date: clock.now)
        XCTAssertEqual(feed.events.map(\.kind), [.replyArrived])
        XCTAssertEqual(feed.events.first?.comparisonID, older)
    }

    @MainActor
    private func runAgentControlEventsSeed(seed: UInt64) async {
        var rng = SimPRNG(seed: seed)
        let clock = SimClock()
        let feed = AgentControlEvents()
        let c1 = rng.nextUUID(), c2 = rng.nextUUID(), oldComp = rng.nextUUID()
        let oldCreated = clock.now.addingTimeInterval(-600)
        var snap = AgentControlSnapshot()
        snap.created[c1] = clock.now
        snap.created[c2] = clock.now
        feed.observe(snap, date: clock.now)
        XCTAssertEqual(feed.cursor, 0, "Initial observe must not emit (MSGBLAST_SIM_SEED=\(seed))")

        var previousCursor = feed.cursor
        for step in 0..<24 {
            clock.advance(milliseconds: 1000)
            stepAgentControlEvent(step: step, feed: feed, snap: &snap, c1: c1, c2: c2, oldComp: oldComp, oldCreated: oldCreated, clock: clock, rng: &rng, seed: seed)
            XCTAssertGreaterThanOrEqual(feed.cursor, previousCursor, "MSGBLAST_SIM_SEED=\(seed)")
            XCTAssertLessThanOrEqual(feed.events.count, AgentControlEvents.retained, "MSGBLAST_SIM_SEED=\(seed)")
            previousCursor = feed.cursor
        }
        await verifyWaiterEviction(feed: feed, comparisonID: c2, clock: clock, seed: seed)
    }

    @MainActor
    private func stepAgentControlEvent(
        step: Int,
        feed: AgentControlEvents,
        snap: inout AgentControlSnapshot,
        c1: UUID,
        c2: UUID,
        oldComp: UUID,
        oldCreated: Date,
        clock: SimClock,
        rng: inout SimPRNG,
        seed: UInt64
    ) {
        let key1 = AgentControlSnapshot.Key(comparisonID: c1, agent: "claude")
        let oldKey = AgentControlSnapshot.Key(comparisonID: oldComp, agent: "claude")
        let beforeCount = feed.events.count
        switch rng.nextInt(5) {
        case 0:
            snap.replies[key1, default: 0] += 1
            snap.settling.insert(key1)
            feed.observe(snap, date: clock.now)
            XCTAssertEqual(feed.events.count, beforeCount, "Settling reply emitted early (MSGBLAST_SIM_SEED=\(seed))")
        case 1:
            let hadPending = snap.settling.remove(key1) != nil
            let hadOldSettling = snap.settling.remove(oldKey) != nil
            feed.observe(snap, date: clock.now)
            if hadPending {
                XCTAssertTrue(feed.events.dropFirst(beforeCount).contains { $0.kind == .replyArrived && $0.comparisonID == c1 }, "MSGBLAST_SIM_SEED=\(seed)")
            }
            if hadOldSettling {
                XCTAssertFalse(feed.events.dropFirst(beforeCount).contains { $0.kind == .replyArrived && $0.comparisonID == oldComp }, "Historical reply announced after settling (MSGBLAST_SIM_SEED=\(seed))")
            }
        case 2:
            let firstJoin = snap.created[oldComp] == nil
            snap.created[oldComp] = oldCreated
            snap.replies[oldKey] = 3
            if firstJoin, rng.nextBool() { snap.settling.insert(oldKey) }
            feed.observe(snap, date: clock.now)
            if firstJoin {
                XCTAssertFalse(feed.events.dropFirst(beforeCount).contains { $0.comparisonID == oldComp && $0.kind == .replyArrived }, "MSGBLAST_SIM_SEED=\(seed)")
            }
        case 3:
            snap.states[key1] = rng.pick(["ready", "sending", "submitted", "failed", "uncertain"])
            if rng.nextBool() { snap.busy.insert("claude") } else { snap.busy.remove("claude") }
            feed.observe(snap, date: clock.now)
        default:
            feed.publish(.messageReceived, comparisonID: c2, agent: "claude", detail: "s\(step)", date: clock.now)
        }
    }

    @MainActor
    private func verifyWaiterEviction(feed: AgentControlEvents, comparisonID: UUID, clock: SimClock, seed: UInt64) async {
        let cursor = feed.cursor
        var waiterTasks: [Task<[AgentControlEvent], Never>] = []
        for _ in 0..<(AgentControlEvents.maximumWaiters + 3) {
            waiterTasks.append(Task { await feed.wait(after: cursor, comparisonID: comparisonID, timeout: .seconds(5)) })
        }
        _ = await simPump { feed.waiterCount == AgentControlEvents.maximumWaiters }
        XCTAssertEqual(feed.waiterCount, AgentControlEvents.maximumWaiters, "MSGBLAST_SIM_SEED=\(seed)")
        feed.publish(.replyArrived, comparisonID: comparisonID, agent: "claude", date: clock.now)
        var evicted = 0, woken = 0
        for task in waiterTasks {
            let events = await task.value
            if events.isEmpty { evicted += 1 } else { woken += 1 }
        }
        XCTAssertEqual(evicted, 3, "MSGBLAST_SIM_SEED=\(seed)")
        XCTAssertEqual(woken, AgentControlEvents.maximumWaiters, "MSGBLAST_SIM_SEED=\(seed)")
    }
}
