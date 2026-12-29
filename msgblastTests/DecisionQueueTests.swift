import XCTest
@testable import msgblastCore

final class DecisionQueueTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    func testPriorityOrderingPlacesBlockersBeforeChoicesBeforeWantsQuestions() throws {
        let comparison = makeComparison("Compare kitchen gear", created: now.addingTimeInterval(-30),
                                        webAgents: [WebAgentID(provider: .claudeApp), WebAgentID(provider: .alexaShopping)])
        let actions = WebPageActions(messageID: "m1", labels: ["Compare top 2", "Add to cart"])
        let blocker = DecisionAgentSnapshot(agentID: WebAgentID(provider: .claudeApp), name: "Claude",
            desktopInstalled: true, desktopReady: false,
            desktopRecoveryMessage: "Claude needs you: it is showing a model promotion. Finish or dismiss it in Claude.")
        let shopping = DecisionAgentSnapshot(agentID: WebAgentID(provider: .alexaShopping), name: "Alexa Shopping")
        let items = DecisionQueue.build(from: DecisionQueueInput(
            wantsSignedIn: true, wantLists: [makeWantList(status: "waiting_on_owner", answered: false)],
            comparisons: [comparison],
            webActions: [comparison.id: [WebAgentID(provider: .alexaShopping): actions]],
            webLatestReply: [comparison.id: [WebAgentID(provider: .alexaShopping): "Found two kettles."]],
            agentSnapshots: [blocker.agentID: blocker, shopping.agentID: shopping]
        ), now: now)

        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items.map(\.priority), [.blocking, .choice, .question])
        guard case .blockedAgent(_, _, _, _, .desktopInterstitial(true), _) = items[0].kind else { return XCTFail("Expected interstitial first") }
        guard case .shoppingActions(_, _, _, _, let offered, let preview) = items[1].kind else { return XCTFail("Expected shopping choice second") }
        XCTAssertEqual(offered.labels, ["Compare top 2", "Add to cart"])
        XCTAssertEqual(preview, "Found two kettles.")
        guard case .wantsQuestion(_, _, _, "Gooseneck kettle", let question) = items[2].kind else { return XCTFail("Expected Wants question third") }
        XCTAssertEqual(question.options, ["Electric", "Stovetop"])
    }

    func testExcludesEndedComparisonsAndHealthyBusyAgents() {
        var ended = makeComparison("Ended comparison", created: now.addingTimeInterval(-120),
                                   webAgents: [WebAgentID(provider: .chatgpt), WebAgentID(provider: .alexaShopping)])
        ended.endedAt = now.addingTimeInterval(-60)
        let active = makeComparison("Active comparison", created: now.addingTimeInterval(-10),
                                    webAgents: [WebAgentID(provider: .chatgpt), WebAgentID(provider: .claudeApp)])
        var inFlight = WebSendAttempt(text: "Still working", status: .waiting)
        inFlight.created = now.addingTimeInterval(-5); inFlight.comparisonID = active.id
        let sending = DecisionAgentSnapshot(agentID: WebAgentID(provider: .chatgpt), name: "ChatGPT", isSending: true, signedIn: false)
        let awaitingReply = DecisionAgentSnapshot(agentID: WebAgentID(provider: .claudeApp), name: "Claude",
            desktopInstalled: true, desktopReady: false, desktopRecoveryMessage: "Claude needs you: it is showing a model promotion.", attempts: [inFlight])
        let items = DecisionQueue.build(from: DecisionQueueInput(
            comparisons: [ended, active],
            webActions: [ended.id: [WebAgentID(provider: .alexaShopping): WebPageActions(messageID: "m1", labels: ["Buy"])]],
            agentSnapshots: [sending.agentID: sending, awaitingReply.agentID: awaitingReply]
        ), now: now)
        XCTAssertTrue(items.isEmpty)
    }

    func testIncompleteAttemptBlocksAndClearsImmediatelyWhenDismissed() {
        let comparison = makeComparison("Check flights", created: now.addingTimeInterval(-300), webAgents: [WebAgentID(provider: .codexCLI)])
        var uncertain = WebSendAttempt(text: "Check flights", status: .uncertain)
        uncertain.created = now.addingTimeInterval(-20); uncertain.comparisonID = comparison.id
        let blocked = DecisionAgentSnapshot(agentID: WebAgentID(provider: .codexCLI), name: "Codex CLI", accountStatus: .subscription, attempts: [uncertain])
        let queued = DecisionQueue.build(from: DecisionQueueInput(comparisons: [comparison], agentSnapshots: [blocked.agentID: blocked]), now: now)
        XCTAssertEqual(queued.count, 1)
        guard case .blockedAgent(_, _, _, _, .incompleteAttempt(let attemptID), _) = queued[0].kind else { return XCTFail("Expected incomplete attempt") }
        XCTAssertEqual(attemptID, uncertain.id)

        uncertain.status = .dismissed
        let resolved = DecisionAgentSnapshot(agentID: WebAgentID(provider: .codexCLI), name: "Codex CLI", accountStatus: .subscription, attempts: [uncertain])
        XCTAssertTrue(DecisionQueue.build(from: DecisionQueueInput(comparisons: [comparison], agentSnapshots: [resolved.agentID: resolved]), now: now).isEmpty)
    }

    func testBusinessChoiceOfferAndUncertainAttemptAndResolution() throws {
        let address = "urn:biz:00000000-0000-0000-0000-000000000001"
        let chat = Chat(id: "iMessage;-;" + address, handle: address, lastActivity: 0, displayName: "Poke", businessConversation: true)
        var member = Member(agentID: UUID(), name: "Poke", chat: chat)
        member.anchor = Anchor(rowID: 1, guid: "prompt")
        let comparison = Comparison(prompt: "Need a plumber", members: [member])
        let payload = try makeBusinessPayload()
        let history = [
            Message(id: 1, guid: "prompt", chatID: chat.id, text: comparison.prompt, outgoing: true),
            Message(id: 2, guid: "context", chatID: chat.id, text: "Want me to find local repair options?", outgoing: false),
            Message(id: 3, guid: "choice", chatID: chat.id, text: payload.title, outgoing: false, businessPayload: payload)
        ]

        let offered = DecisionQueue.build(from: DecisionQueueInput(comparisons: [comparison], chats: [chat], messages: [chat.id: history]), now: now)
        XCTAssertEqual(offered.count, 1)
        XCTAssertEqual(offered[0].priority, .choice)
        XCTAssertEqual(offered[0].optionTitles, ["Find Plumbers", "Not Now"])

        let submitted = BusinessChoiceAttempt(messageGUID: "choice", chatID: chat.id, optionID: 0, status: .submitted)
        XCTAssertTrue(DecisionQueue.build(from: DecisionQueueInput(comparisons: [comparison], chats: [chat], messages: [chat.id: history], businessChoiceAttempts: ["choice": submitted]), now: now).isEmpty)

        let uncertain = BusinessChoiceAttempt(messageGUID: "choice", chatID: chat.id, optionID: 0, status: .uncertain, detail: "Check Messages.")
        let afterUncertain = DecisionQueue.build(from: DecisionQueueInput(comparisons: [comparison], chats: [chat], messages: [chat.id: history], businessChoiceAttempts: ["choice": uncertain]), now: now)
        XCTAssertEqual(afterUncertain.count, 1)
        XCTAssertEqual(afterUncertain[0].priority, .blocking)
        guard case .blockedAgent(_, _, _, _, .uncertainBusinessChoice(let memberID, "choice"), _) = afterUncertain[0].kind else { return XCTFail("Expected uncertain business choice") }
        XCTAssertEqual(memberID, member.id)
    }

    func testDeduplicatesIdenticalItemsAndClearsAnsweredWantsQuestion() {
        let openList = makeWantList(status: "waiting_on_owner", answered: false)
        XCTAssertEqual(DecisionQueue.build(from: DecisionQueueInput(wantsSignedIn: true, wantLists: [openList, openList]), now: now).count, 1)
        XCTAssertTrue(DecisionQueue.build(from: DecisionQueueInput(wantsSignedIn: true, wantLists: [makeWantList(status: "waiting_on_owner", answered: true)]), now: now).isEmpty)
        XCTAssertTrue(DecisionQueue.build(from: DecisionQueueInput(wantsSignedIn: false, wantLists: [openList]), now: now).isEmpty)
    }

    func testDetectsSignInOpenDialogAndCLISignedOutWithoutDuplicatingPerAgent() {
        let comparison = makeComparison("Research bikes", created: now,
                                        webAgents: [WebAgentID(provider: .chatgpt), WebAgentID(provider: .claude), WebAgentID(provider: .claudeCode)])
        let dialogAndSignedOut = DecisionAgentSnapshot(agentID: WebAgentID(provider: .chatgpt), name: "ChatGPT",
            snapshotReason: "Finish the open dialog in ChatGPT.", signedIn: false, signedOut: true)
        let webSignedOut = DecisionAgentSnapshot(agentID: WebAgentID(provider: .claude), name: "Claude", signedIn: false, signedOut: true)
        let cliSignedOut = DecisionAgentSnapshot(agentID: WebAgentID(provider: .claudeCode), name: "Claude Code", accountStatus: .signedOut)
        let items = DecisionQueue.build(from: DecisionQueueInput(comparisons: [comparison], agentSnapshots: [
            dialogAndSignedOut.agentID: dialogAndSignedOut, webSignedOut.agentID: webSignedOut, cliSignedOut.agentID: cliSignedOut
        ]), now: now)
        XCTAssertEqual(items.count, 3)
        guard case .blockedAgent(_, _, _, "ChatGPT", .openDialog, _) = items[0].kind else { return XCTFail("Expected open dialog first") }
        guard case .blockedAgent(_, _, _, "Claude", .signInRequired(nil), _) = items[1].kind else { return XCTFail("Expected web sign-in") }
        guard case .blockedAgent(_, _, _, "Claude Code", .signInRequired(.claude), _) = items[2].kind else { return XCTFail("Expected CLI sign-in") }
    }

    func testExcludesDisabledAndUnavailableShoppingAgentsAndPrefersNewestAttempt() {
        let disabledID = WebAgentID(provider: .alexaShopping)
        let unavailableID = WebAgentID(provider: .sparky)
        let desktopID = WebAgentID(provider: .claudeApp)
        let comparison = makeComparison("Shop kettles", created: now, webAgents: [disabledID, unavailableID, desktopID])

        var newest = WebSendAttempt(text: "Newest attempt", status: .uncertain)
        newest.created = now.addingTimeInterval(-10); newest.comparisonID = comparison.id
        var older = WebSendAttempt(text: "Older attempt", status: .uncertain)
        older.created = now.addingTimeInterval(-50); older.comparisonID = comparison.id

        let disabled = DecisionAgentSnapshot(agentID: disabledID, name: "Alexa Shopping", isEnabled: false)
        let unavailable = DecisionAgentSnapshot(agentID: unavailableID, name: "Sparky", isAvailableInBuild: false)
        let desktop = DecisionAgentSnapshot(agentID: desktopID, name: "Claude", desktopInstalled: true, desktopReady: true, attempts: [newest, older])

        let items = DecisionQueue.build(from: DecisionQueueInput(
            comparisons: [comparison],
            webActions: [comparison.id: [
                disabledID: WebPageActions(messageID: "m1", labels: ["Buy now"]),
                unavailableID: WebPageActions(messageID: "m2", labels: ["Compare"])
            ]],
            agentSnapshots: [disabledID: disabled, unavailableID: unavailable, desktopID: desktop]
        ), now: now)

        XCTAssertEqual(items.count, 1)
        guard case .blockedAgent(_, _, desktopID, _, .incompleteAttempt(let attemptID), _) = items[0].kind else {
            return XCTFail("Expected only newest incomplete attempt from enabled agent")
        }
        XCTAssertEqual(attemptID, newest.id)
    }

    private func makeComparison(_ prompt: String, created: Date, webAgents: [WebAgentID]) -> Comparison {
        var comparison = Comparison(prompt: prompt, members: [])
        comparison.created = created; comparison.setWebAgents(webAgents)
        return comparison
    }

    private func makeWantList(status: String, answered: Bool) -> WantList {
        let question = WantQuestion(id: "q1", text: "Electric or stovetop?", options: ["Electric", "Stovetop"],
            askedBy: .agent(name: "Claude", ownerHandle: "owner"), answer: answered ? .init(text: "Electric") : nil)
        let item = WantItem(id: "itm_1", text: "Gooseneck kettle", entryCounts: .init(listed: 0, suggested: 0),
                            commentCount: 0, status: status, openQuestion: question, entries: [])
        return WantList(id: "lst_1", url: "https://wantmcp.com/l/lst_1", title: "Holiday wants", ownerHandle: "owner", itemCount: 1, items: [item])
    }

    private func makeBusinessPayload() throws -> BusinessMessagePayload {
        let json: [String: Any] = ["mspVersion": "1.0", "requestIdentifier": "fixture",
            "quick-reply": ["summaryText": "Plumbers", "items": [["title": "Find Plumbers", "identifier": "find"], ["title": "Not Now", "identifier": "later"]]]]
        let data = try JSONSerialization.data(withJSONObject: json)
        let archive = try NSKeyedArchiver.archivedData(withRootObject: ["data": data, "ldtext": "Plumbers"] as NSDictionary, requiringSecureCoding: true)
        return try XCTUnwrap(BusinessMessagePayload.decode(archive, bundleID: "com.apple.icloud.apps.messages.business.extension"))
    }
}
