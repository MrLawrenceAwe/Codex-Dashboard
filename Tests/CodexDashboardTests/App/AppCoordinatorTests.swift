import XCTest

@testable import CodexDashboard

@MainActor
final class AppCoordinatorTests: XCTestCase {
    enum AccountTestError: Error { case mountFailed }

    func testSavedCheckoutBlockReachesRendererBeforeGitStatus() async throws {
        let path = "/tmp/parent"
        let catalog = ThreadCatalog(threads: [], totalThreadCount: 0, savedProjectNames: [path: "Parent"],
                                    blockedProjectPaths: [path])
        let coordinator = makeAppCoordinator(catalogProvider: StubCatalogProvider(catalog: catalog), observeFileChanges: false)
        _ = try await coordinator.refreshThreadState()
        let project = try XCTUnwrap(coordinator.dashboardSnapshotPayload().projects.first)
        XCTAssertEqual(project.path, path)
        XCTAssertTrue(project.gitActionsBlockedUntilCompletion)
        XCTAssertEqual(project.gitStatus, .unavailable)
    }

    func testUnavailableAccountPopoverRetriesPromptly() {
        XCTAssertEqual(
            AccountPopoverActionPoller.Schedule.unavailableRetry(active: true),
            .seconds(1)
        )
        XCTAssertEqual(
            AccountPopoverActionPoller.Schedule.unavailableRetry(active: false),
            .seconds(10)
        )
    }

    func testLiveProjectMonitoringKeepsRunningAndUnreadProjectsWithinItsBound() {
        let historicalThreads = (0..<70).map { index in
            ThreadSummary.fixture(
                id: "historical-\(index)",
                checkoutPath: "/tmp/historical-\(index)",
                recencyEpochMillis: Int64(1_000 - index)
            )
        }
        let priorityThreads = [
            ThreadSummary.fixture(
                id: "running", checkoutPath: "/tmp/running", recencyEpochMillis: 1, runState: .running
            ),
            ThreadSummary.fixture(
                id: "unread", checkoutPath: "/tmp/unread", recencyEpochMillis: 2, isUnread: true
            ),
        ]

        let paths = AppCoordinator.liveMonitoredProjectPaths(in: historicalThreads + priorityThreads)

        XCTAssertEqual(paths.count, 60)
        XCTAssertTrue(paths.contains("/tmp/running"))
        XCTAssertTrue(paths.contains("/tmp/unread"))
    }

    func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @escaping () async -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        let conditionWasMet = await condition()
        XCTAssertTrue(conditionWasMet)
    }
}
