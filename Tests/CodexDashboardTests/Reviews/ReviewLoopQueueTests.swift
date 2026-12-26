import XCTest
@testable import CodexDashboard

@MainActor
final class ReviewLoopQueueTests: ReviewLoopTestCase {
    func testBusyFolderWaitsWithoutCheckingItsContents() async throws {
        let (coordinator, _, driver) = try make()
        driver.workspaceKind = .folder
        var checks = 0
        driver.onWorkspace = { checks += 1 }
        let running = RendererThread(.fixture(checkoutPath: project.path + "/child", runState: .running))

        for _ in 0..<3 { await coordinator.advance(using: driver, threads: [running]) }
        XCTAssertEqual(coordinator.loops.first?.phase, .waiting)
        XCTAssertEqual(checks, 0)

        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(coordinator.loops.first?.phase, .running)
    }

    private func enqueue(_ coordinator: ReviewLoopCoordinator, id: String, project: ReviewProject? = nil) throws {
        let target = project ?? self.project
        var action = startAction(id: id, kind: .queue, projectID: target.id,
                                 projectContext: .personal, maxRounds: 2, loopID: nil)
        action.reviewType = .performance
        try coordinator.apply(action, projects: [target])
    }

    private func cancel(_ coordinator: ReviewLoopCoordinator, at index: Int) throws {
        try coordinator.apply(ReviewLoopAction(id: UUID().uuidString, kind: .stop, projectID: nil,
                                               projectContext: nil, maxRounds: nil,
                                               loopID: coordinator.loops[index].id), projects: [])
    }

    func testQueuePersistsSettingsAndWaitsBehindPausedAndBlockedPredecessor() async throws {
        let (coordinator, store, driver) = try make()
        try enqueue(coordinator, id: "queued")
        try enqueue(coordinator, id: "queued") // Replayed actions do not duplicate work.
        XCTAssertEqual(coordinator.loops.count, 2)
        XCTAssertEqual(coordinator.loops[1].phase, .queued)
        XCTAssertEqual(coordinator.loops[1].reviewType, .performance)
        XCTAssertEqual(coordinator.loops[1].projectContext, .personal)
        XCTAssertEqual(coordinator.loops[1].maxRounds, 2)
        let document = try JSONEncoder().encode(ReviewLoopsDocument(
            version: ReviewLoopsDocument.currentVersion, loops: store.loops))
        store.loops = try ReviewLoopDocumentMigration.decode(document)
        let restored = ReviewLoopCoordinator(store: store)
        XCTAssertEqual(restored.loops[0].phase, .paused)
        await restored.advance(using: driver, threads: [])
        XCTAssertEqual(driver.createCalls, 0)
        XCTAssertEqual(restored.loops[1].phase, .queued)
        store.loops[0].phase = .blocked
        let blocked = ReviewLoopCoordinator(store: store)
        await blocked.advance(using: driver, threads: [])
        XCTAssertEqual(driver.createCalls, 0)
        XCTAssertEqual(blocked.loops[1].phase, .queued)
        try blocked.apply(ReviewLoopAction(id: "resume", kind: .resume, projectID: nil,
                                          projectContext: nil, maxRounds: nil,
                                          loopID: blocked.loops[0].id), projects: [])
        XCTAssertEqual(blocked.loops[0].phase, .waiting)
        await blocked.advance(using: driver, threads: [])
        XCTAssertEqual(blocked.loops[0].phase, .running)
        XCTAssertEqual(blocked.loops[1].phase, .queued)
    }

    func testFIFOQueueStartsOnlyOneLoopAndCancellationReleasesNext() async throws {
        let (coordinator, _, driver) = try make()
        try enqueue(coordinator, id: "second")
        try enqueue(coordinator, id: "third")
        try cancel(coordinator, at: 0)
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(driver.createCalls, 1)
        XCTAssertEqual(coordinator.loops[1].phase, .running)
        XCTAssertEqual(coordinator.loops[2].phase, .queued)
        try cancel(coordinator, at: 1)
        await coordinator.advance(using: driver, threads: [])
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(driver.createCalls, 2)
        XCTAssertEqual(coordinator.loops[1].phase, .stopped)
        XCTAssertEqual(coordinator.loops[2].phase, .running)
    }

    func testCancellingQueuedLoopDoesNotInterruptActiveChat() async throws {
        let (coordinator, _, driver) = try make()
        await coordinator.advance(using: driver, threads: [])
        try enqueue(coordinator, id: "second")
        try cancel(coordinator, at: 1)
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(coordinator.loops[0].phase, .running)
        XCTAssertEqual(coordinator.loops[1].phase, .stopped)
        XCTAssertTrue(driver.interruptedTurns.isEmpty)
        XCTAssertEqual(driver.createCalls, 1)
    }

    func testCanonicalProjectAliasesQueueTogetherWhileOtherProjectsRun() async throws {
        let (coordinator, _, driver) = try make()
        let alias = ReviewProject(id: "alias", name: "Alias", path: "/tmp/example/../example")
        try enqueue(coordinator, id: "alias-loop", project: alias)
        let other = ReviewProject(id: "other", name: "Other", path: "/tmp/other")
        XCTAssertEqual(coordinator.projectChoices(for: [project, alias, other], pushableProjectIDs: []).map(\.requiresQueue),
                       [true, true, false])
        XCTAssertThrowsError(try coordinator.apply(
            startAction(id: "alias-start", kind: .start, projectID: alias.id,
                        projectContext: .general, maxRounds: 2, loopID: nil), projects: [alias]))
        try enqueue(coordinator, id: "other-loop", project: other)
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(driver.createCalls, 2)
        XCTAssertEqual(coordinator.loops[1].phase, .queued)
        XCTAssertEqual(coordinator.loops[2].phase, .running)
    }

    func testProjectChoicesReleaseAliasesAfterTheLastLoopFinishes() async throws {
        let (coordinator, _, _) = try make()
        let alias = ReviewProject(id: "alias", name: "Alias", path: "/tmp/example/../example")
        XCTAssertTrue(try XCTUnwrap(coordinator.projectChoices(for: [alias], pushableProjectIDs: []).first).requiresQueue)
        try cancel(coordinator, at: 0)
        XCTAssertFalse(try XCTUnwrap(coordinator.projectChoices(for: [alias], pushableProjectIDs: []).first).requiresQueue)
    }

    func testCompletedPredecessorReleasesQueueAndLaunchStillChecksWorkspace() async throws {
        let (coordinator, _, driver) = try make()
        try enqueue(coordinator, id: "second")
        await coordinator.advance(using: driver, threads: [])
        driver.review(priorities: [])
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(coordinator.loops[0].phase, .completed)
        driver.clean = false
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(driver.createCalls, 1)
        XCTAssertEqual(coordinator.loops[1].phase, .blocked)
    }

    func testRepeatFromHistoryCopiesSettingsAndStartsFreshAfterEarlierLoops() async throws {
        let (coordinator, _, driver) = try make(limit: 3, reloadExtension: true)
        let repeatAction = ReviewLoopAction(id: "repeat", kind: .repeatLoop, projectID: nil,
                                            projectContext: nil, maxRounds: nil, loopID: coordinator.loops[0].id)
        XCTAssertThrowsError(try coordinator.apply(repeatAction, projects: [project]))

        await coordinator.advance(using: driver, threads: [])
        driver.review(priorities: [])
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(coordinator.loops[0].phase, .completed)
        try coordinator.apply(action(.moveToHistory, for: coordinator), projects: [project])
        let original = coordinator.loops[0]
        XCTAssertThrowsError(try coordinator.apply(repeatAction, projects: []))
        try enqueue(coordinator, id: "earlier")
        try coordinator.apply(repeatAction, projects: [project])
        try coordinator.apply(repeatAction, projects: [project])

        XCTAssertEqual(coordinator.loops.count, 3)
        let repeated = coordinator.loops[2]
        XCTAssertEqual(repeated.phase, .queued)
        XCTAssertEqual(repeated.project, original.project)
        XCTAssertEqual(repeated.maxRounds, original.maxRounds)
        XCTAssertEqual(repeated.reviewSelection, original.reviewSelection)
        XCTAssertEqual(repeated.fixSelection, original.fixSelection)
        XCTAssertTrue(repeated.allowsExtensionReload)
        XCTAssertTrue(repeated.rounds.isEmpty)
        XCTAssertNil(repeated.movedToHistoryAt)
        XCTAssertEqual(coordinator.loops[0], original)

        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(coordinator.loops[1].phase, .running)
        XCTAssertEqual(coordinator.loops[2].phase, .queued)
        try cancel(coordinator, at: 1)
        await coordinator.advance(using: driver, threads: [])
        driver.commit = "new-head"
        await coordinator.advance(using: driver, threads: [])
        let round = try XCTUnwrap(coordinator.loops[2].rounds.first)
        XCTAssertEqual(round.number, 1)
        XCTAssertEqual(round.baseRevision, "new-head")
        XCTAssertNotEqual(round.threadID, original.rounds.first?.threadID)
    }

    func testSeparateAccountsShareCheckoutReservationsAcrossCoordinatorReplacement() async throws {
        let reservations = ReviewWorkspaceReservations()
        let firstStore = ReviewTestStore()
        let first = ReviewLoopCoordinator(store: firstStore, workspaceReservations: reservations)
        let second = ReviewLoopCoordinator(store: ReviewTestStore(), workspaceReservations: reservations)
        let alias = ReviewProject(id: "other-account-project", name: "Alias", path: project.path + "/nested")
        let firstDriver = ReviewTestDriver()
        let secondDriver = ReviewTestDriver()
        secondDriver.workspaceRoot = project.path
        try first.apply(startAction(id: "first", kind: .start, projectID: project.id,
                                    projectContext: nil, maxRounds: 2, loopID: nil), projects: [project])
        try second.apply(startAction(id: "second", kind: .start, projectID: alias.id,
                                     projectContext: nil, maxRounds: 2, loopID: nil), projects: [alias])

        await first.advance(using: firstDriver, threads: [])
        let restored = ReviewLoopCoordinator(store: firstStore, workspaceReservations: reservations)
        XCTAssertEqual(restored.loops.last?.phase, .paused)
        await second.advance(using: secondDriver, threads: [])
        XCTAssertEqual(second.loops.last?.phase, .blocked)
        XCTAssertEqual(secondDriver.createCalls, 0)

        try cancel(restored, at: 0)
        await restored.advance(using: firstDriver, threads: [])
        XCTAssertEqual(restored.loops.last?.phase, .stopped)
        try second.apply(action(.resume, for: second), projects: [])
        await second.advance(using: secondDriver, threads: [])
        XCTAssertEqual(secondDriver.createCalls, 1)
        XCTAssertEqual(second.loops.last?.phase, .running)
    }

    func testChatInAnotherAccountBlocksReviewAndFixInTheSameCheckout() async throws {
        let reservations = ReviewWorkspaceReservations()
        let account = ReviewTestDriver()
        let coordinator = ReviewLoopCoordinator(store: ReviewTestStore(), workspaceReservations: reservations)
        try coordinator.apply(startAction(id: "review", kind: .start, projectID: project.id,
                                         projectContext: nil, maxRounds: 2, loopID: nil), projects: [project])
        let driver = ReviewTestDriver()
        let competingChat = ThreadSummary.fixture(id: "other-chat", checkoutPath: project.path + "/Sources", runState: .running)
        var accountThreads = [competingChat]
        reservations.monitorChats(from: account) { accountThreads }

        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(coordinator.loops.last?.phase, .waiting)
        XCTAssertTrue(driver.createdThreads.isEmpty)

        accountThreads = [ThreadSummary.fixture(id: "other-chat", checkoutPath: "/tmp/unrelated", runState: .running)]
        await coordinator.advance(using: driver, threads: [])
        let reviewThreadID = try XCTUnwrap(driver.createdThreads.first)
        driver.review(priorities: [.p2])
        await coordinator.advance(using: driver, threads: [])

        accountThreads = [competingChat]
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(coordinator.loops.last?.phase, .blocked)
        XCTAssertEqual(driver.prompts.count, 1)

        // Managed windows may report the loop's own chat from their shared history.
        accountThreads = [ThreadSummary.fixture(id: reviewThreadID, checkoutPath: project.path, runState: .running)]
        try coordinator.apply(action(.resume, for: coordinator), projects: [project])
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(driver.prompts.count, 2)
    }

    func testChatStartingDuringReviewLaunchBlocksSubmissionAndReusesTheChatAfterRestart() async throws {
        let reservations = ReviewWorkspaceReservations()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ReviewLoopFileStore(url: directory.appendingPathComponent("review-loop.json"))
        let driver = ReviewTestDriver()
        let coordinator = ReviewLoopCoordinator(store: store, workspaceReservations: reservations)
        try coordinator.apply(startAction(id: "review", kind: .start, projectID: project.id,
                                         projectContext: nil, maxRounds: 2, loopID: nil), projects: [project])
        let competingChat = ThreadSummary.fixture(id: "other-chat", checkoutPath: project.path, runState: .running)
        driver.onCreateThread = {
            reservations.monitorChats(from: store) { [competingChat] }
        }

        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(coordinator.loops.last?.phase, .blocked)
        XCTAssertTrue(coordinator.loops.last?.message.contains("Another chat is running") == true)
        XCTAssertEqual(driver.createCalls, 1)
        XCTAssertTrue(driver.prompts.isEmpty)

        reservations.stopMonitoringChats(from: store)
        let recovered = ReviewLoopCoordinator(store: store, workspaceReservations: reservations)
        try recovered.apply(action(.resume, for: recovered), projects: [project])
        await recovered.advance(using: driver, threads: [])
        XCTAssertEqual(driver.createCalls, 1)
        XCTAssertEqual(driver.prompts.count, 1)
        XCTAssertEqual(recovered.loops.last?.rounds.last?.reviewTurnID, "turn-1")
        XCTAssertEqual(recovered.loops.last?.rounds.last?.allowsFollowUpTurns, false)
    }

    func testChatStartingDuringFixCheckpointBlocksSubmissionUntilResume() async throws {
        let reservations = ReviewWorkspaceReservations()
        let store = ReviewTestStore()
        let driver = ReviewTestDriver()
        let coordinator = ReviewLoopCoordinator(store: store, workspaceReservations: reservations)
        try coordinator.apply(startAction(id: "review", kind: .start, projectID: project.id,
                                         projectContext: nil, maxRounds: 2, loopID: nil), projects: [project])
        await coordinator.advance(using: driver, threads: [])
        driver.review(priorities: [.p2])
        await coordinator.advance(using: driver, threads: [])
        let competingChat = ThreadSummary.fixture(id: "other-chat", checkoutPath: project.path, runState: .running)
        driver.beforeStartTurnCheck = {
            reservations.monitorChats(from: store) { [competingChat] }
        }

        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(coordinator.loops.last?.phase, .blocked)
        XCTAssertTrue(coordinator.loops.last?.message.contains("Another chat is running") == true)
        XCTAssertEqual(coordinator.loops.last?.rounds.last?.fixRequested, false)
        XCTAssertEqual(driver.prompts.count, 1)

        reservations.stopMonitoringChats(from: store)
        driver.beforeStartTurnCheck = nil
        try coordinator.apply(action(.resume, for: coordinator), projects: [project])
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(driver.prompts.count, 2)
        XCTAssertEqual(coordinator.loops.last?.rounds.last?.fixTurnID, "turn-2")
    }

    func testLostReviewSubmissionResponseStillPreventsResendingOnAnEmptyThread() async throws {
        let (coordinator, store, driver) = try make()
        driver.loseStartTurnResponse = true
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(coordinator.loops.last?.phase, .blocked)
        XCTAssertEqual(driver.prompts.count, 1)

        // An empty response after a connection failure does not prove the turn was never sent.
        driver.thread = ReviewThreadState(cwd: project.path, turns: [])
        let recovered = ReviewLoopCoordinator(store: store)
        try recovered.apply(action(.resume, for: recovered), projects: [project])
        await recovered.advance(using: driver, threads: [])
        XCTAssertEqual(recovered.loops.last?.phase, .blocked)
        XCTAssertEqual(driver.createCalls, 1)
        XCTAssertEqual(driver.prompts.count, 1)
    }
}
