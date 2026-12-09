import XCTest
@testable import CodexDashboard

@MainActor
final class ReviewLoopPresentationTests: ReviewLoopTestCase {
    func testQueuedFolderPreviewUsesSetupHintUntilWorkspaceIsInspected() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = ReviewProject(id: "folder", name: "Ordinary folder", path: folder.path)
        let choice = ReviewProjectChoice(project, requiresQueue: true, canPush: false)
        var loop = ReviewLoop(id: UUID(), startActionID: "queue", project: project,
                              promptContext: .general, maxRounds: 5, phase: .queued)
        let display = ReviewLoopDisplaySnapshot(loop: loop)
        XCTAssertNil(loop.workspaceKind)
        XCTAssertEqual(choice.workspaceKind, .folder)
        XCTAssertEqual(display.loop.workspaceKind, choice.workspaceKind)
        let preview = ReviewLoopPresentation.progress(for: display.loop)?.upcoming.preview?.text
        XCTAssertTrue(preview?.contains("This is an ordinary folder.") == true)

        loop.workspaceKind = .git
        let inspected = ReviewLoopDisplaySnapshot(loop: loop)
        XCTAssertEqual(inspected.loop.workspaceKind, .git)
    }

    func testDisplayCountIncludesCompletedRoundsAndExcludesUnfinishedRounds() throws {
        var loop = ReviewLoop(id: UUID(), startActionID: "display", project: project,
                              promptContext: .general, maxRounds: 5)
        loop.phase = .blocked
        loop.rounds = [
            ReviewRound(number: 1, baseRevision: "base", result: ReviewRoundResult(
                outcome: .fixed, addressedFindingCount: 1, fixCommit: "fixed", summary: "Fixed")),
            ReviewRound(number: 2, baseRevision: "fixed", result: ReviewRoundResult(
                outcome: .withdrawn, addressedFindingCount: 0, fixCommit: nil, summary: "Withdrawn")),
            ReviewRound(number: 3, baseRevision: "fixed"),
        ]
        let display = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            ReviewLoopDisplaySnapshot(loop: loop))) as? [String: Any]
        XCTAssertEqual(display?["completedRoundCount"] as? Int, 2)
        XCTAssertEqual(display?["id"] as? String, loop.id.uuidString)
        XCTAssertEqual((display?["rounds"] as? [Any])?.count, 3)
        let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(loop)) as? [String: Any]
        XCTAssertNil(saved?["completedRoundCount"], "Derived counts must not be persisted")
        XCTAssertNil(saved?["isFinished"], "Derived phase state must not be persisted")
    }

    func testDisplaySnapshotMarksOnlyTerminalPhasesAsFinished() throws {
        let cases: [(ReviewLoopPhase, Bool)] = [
            (.waiting, false), (.running, false), (.paused, false),
            (.blocked, false), (.awaitingExtensionReload, false), (.stopping, false),
            (.completed, true), (.limitReached, true), (.stopped, true),
        ]
        for (phase, expected) in cases {
            var loop = ReviewLoop(id: UUID(), startActionID: "display", project: project,
                                  promptContext: .general, maxRounds: 5)
            loop.phase = phase
            let display = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
                ReviewLoopDisplaySnapshot(loop: loop))) as? [String: Any]
            XCTAssertEqual(display?["isFinished"] as? Bool, expected, "Phase: \(phase)")
        }
    }

    func testProgressShowsConfiguredAndConditionalPromptPreviews() async throws {
        let (coordinator, _, driver) = try make()
        let reviewFormat = "\n\n" + ReviewReportContract.instructions(for: .review(coordinator.loops.last?.priorityLimit))
        let fixFormat = "\n\n" + ReviewReportContract.instructions(for: .fix)
        XCTAssertNil(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.current)
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.preview?.text, "Review project for bugs and issues." + reviewBoundary + reviewFormat)
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.preview?.note,
                       "After the project is idle and workspace checks pass.")
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.step, "Reviewing")
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.current?.text, driver.prompts.last.map { $0 + reviewFormat })
        XCTAssertTrue(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.preview?.note.contains("Only if") == true)
        driver.review(priorities: [.p1, .p2])
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.step, "Preparing fixes")
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.preview?.note,
                       "After workspace checks pass.")
        let fixPrompt = """
        Fix both findings and commit. Verify each finding first. Mark invalid findings as withdrawn; if all are invalid, make no commit.

        Dashboard expects 2 findings to be accounted for. Before submitting, check that the number addressed plus the number of withdrawn findings equals this total.
        """
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.preview?.text, fixPrompt + fixFormat)
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.current?.text, driver.prompts.last.map { $0 + fixFormat })
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.preview?.text, "Review project for bugs and issues." + reviewBoundary + reviewFormat)
        try coordinator.apply(action(.pause, for: coordinator), projects: [project])
        XCTAssertTrue(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.preview?.note.contains("resume") == true)
        driver.finish(findings: 2, commit: "fixed")
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.step, "Paused")
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.preview?.note,
                       "After you resume and workspace checks pass.")
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.preview?.text, "Review project for bugs and issues." + reviewBoundary + reviewFormat)
        try coordinator.apply(action(.stop, for: coordinator), projects: [project])
        XCTAssertNil(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.preview)
    }

    func testProgressDoesNotQueuePastRoundLimitOrCleanReview() async throws {
        let (coordinator, _, driver) = try make(limit: 1)
        await coordinator.advance(using: driver, threads: [])
        driver.review(priorities: [.p1])
        await coordinator.advance(using: driver, threads: [])
        XCTAssertNotNil(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.preview)
        await coordinator.advance(using: driver, threads: [])
        XCTAssertNil(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.preview)
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.message,
                       "Final round in progress; no further review scheduled.")
        driver.finish(findings: 1, commit: "fixed")
        await coordinator.advance(using: driver, threads: [])
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.step, "Round limit reached")
        XCTAssertEqual(ReviewLoopPresentation.progress(for: coordinator.loops.last)?.upcoming.message,
                       "No further prompts scheduled.")
        let (clean, _, cleanDriver) = try make()
        await clean.advance(using: cleanDriver, threads: [])
        cleanDriver.review(priorities: [])
        await clean.advance(using: cleanDriver, threads: [])
        XCTAssertEqual(ReviewLoopPresentation.progress(for: clean.loops.last)?.step, "Complete")
        XCTAssertNil(ReviewLoopPresentation.progress(for: clean.loops.last)?.upcoming.preview)
    }

    func testUpcomingPromptEncodesOneStateForRenderer() throws {
        let preview = ReviewPromptPreview(title: "Review", text: "Inspect files", note: "")
        let prompt = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(
            UpcomingReviewPrompt.prompt(preview: preview))) as? [String: Any])
        let unavailable = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(
            UpcomingReviewPrompt.unavailable(message: "No further prompts scheduled."))) as? [String: Any])

        XCTAssertEqual(Set(prompt.keys), ["prompt"])
        XCTAssertEqual((prompt["prompt"] as? [String: [String: String]])?["preview"]?["text"], preview.text)
        XCTAssertEqual(Set(unavailable.keys), ["unavailable"])
        XCTAssertEqual((unavailable["unavailable"] as? [String: String])?["message"], "No further prompts scheduled.")
    }
}
