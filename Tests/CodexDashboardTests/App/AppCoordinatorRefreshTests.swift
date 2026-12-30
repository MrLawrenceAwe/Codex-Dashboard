import Foundation
import XCTest

@testable import CodexDashboard

@MainActor
extension AppCoordinatorTests {
    func testSavedProjectRecoversAfterMissedGitUpdate() async throws {
        let path = "/tmp/project"
        let provider = MutableProjectGitStatusProvider(status: .clean)
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(catalog: ThreadCatalog(
                threads: [], totalThreadCount: 0, savedProjectNames: [path: "Project"])),
            projectGitStatusProvider: provider, observeFileChanges: false)
        _ = try await coordinator.refreshThreadState()
        try await waitUntil { coordinator.savedProjectGitStatuses[path] == .clean }

        // A transition invalidates the coordinator's update after the service cached it.
        await provider.setStatus(.uncommittedChanges)
        let missed = await coordinator.threadSnapshotService.updateProjectGitStatuses(in: [])
        XCTAssertEqual(missed?[path], .uncommittedChanges)
        await coordinator.updateProjectGitStatuses()
        _ = try await coordinator.refreshThreadState()
        XCTAssertEqual(coordinator.savedProjectGitStatuses[path], .uncommittedChanges)
    }

    func testInitialGitScanCombinesSavedAndMonitoredProjects() async throws {
        let provider = MutableProjectGitStatusProvider(status: .clean)
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(catalog: ThreadCatalog(
                threads: [.fixture(checkoutPath: "/tmp/both"), .fixture(id: "chat", checkoutPath: "/tmp/chat")],
                totalThreadCount: 2, savedProjectNames: ["/tmp/both": "Both", "/tmp/saved": "Saved"])),
            projectGitStatusProvider: provider, observeFileChanges: false)
        _ = try await coordinator.refreshThreadState()
        try await waitUntil {
            coordinator.savedProjectGitStatuses.count == 2 &&
                coordinator.threads.allSatisfy { $0.projectGitStatus == .clean }
        }
        let requests = await provider.requestCount()
        XCTAssertEqual(requests, 1)
    }

    func testRestartAndAccountPreflightsDrainReviewsBeforeCheckingRunningChats() async throws {
        for accountChange in [false, true] {
            let catalog = SequencedCatalogProvider(catalogs: [ThreadCatalog(
                threads: [.fixture(id: "late-review", runState: .running)], totalThreadCount: 1
            )])
            let runtime = StubDashboardRuntime(codexIsRunning: true)
            var release: CheckedContinuation<Void, Never>?
            runtime.onWaitForReviewOperations = {
                await withCheckedContinuation { release = $0 }
            }
            let coordinator = makeAppCoordinator(catalogProvider: catalog, runtimeFactory: { _ in runtime })
            let transition = Task { @MainActor in
                if accountChange { await coordinator.prepareForSignIn() }
                else { await coordinator.restartCodexAndEnableDashboard() }
            }
            try await waitUntil { release != nil }
            let requestsBeforeDrain = await catalog.requestCount
            XCTAssertEqual(requestsBeforeDrain, 0)
            XCTAssertEqual(runtime.restartCallCount, 0)
            release?.resume()
            await transition.value
            XCTAssertEqual(coordinator.threads.first?.runState, .running)
            XCTAssertEqual(runtime.restartCallCount, 0)
        }
    }

    func testDisableWithoutRendererPreservesCodexProcessState() async {
        for isRunning in [false, true] {
            let runtime = StubDashboardRuntime(codexIsRunning: isRunning)
            let coordinator = makeAppCoordinator(
                observeFileChanges: false,
                runtimeFactory: { _ in runtime }
            )
            coordinator.connectionState = .dashboardMounted

            await coordinator.disableIntegration()

            XCTAssertEqual(coordinator.connectionState,
                           isRunning ? .codexRunningWithoutRenderer : .codexClosed)
            XCTAssertNil(coordinator.connectionError)
        }
    }

    func testLiveCoordinatorSynchronizationWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["CODEX_DASHBOARD_LIVE_TEST"] == "1" else {
            throw XCTSkip("Set CODEX_DASHBOARD_LIVE_TEST=1 to synchronize with the live Codex renderer.")
        }
        let coordinator = AppCoordinator(observeFileChanges: false)

        await coordinator.checkCompatibility()
        await coordinator.synchronizeDashboard()

        XCTAssertEqual(
            coordinator.connectionState,
            .dashboardMounted,
            coordinator.connectionError ?? coordinator.connectionNotice ?? "No connection detail was reported."
        )
        XCTAssertNil(coordinator.connectionError)
    }

    func testFailedRefreshPreservesAnAlreadyMountedDashboardState() async {
        let runtime = StubDashboardRuntime(
            maintainsDashboard: true,
            synchronizationError: AccountTestError.mountFailed
        )
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(catalog: ThreadCatalog(threads: [], totalThreadCount: 0)),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            runtimeFactory: { _ in runtime }
        )
        coordinator.connectionState = .dashboardMounted

        await coordinator.synchronizeDashboard()

        XCTAssertEqual(coordinator.connectionState, .dashboardMounted)
        XCTAssertNil(coordinator.connectionError)
        XCTAssertEqual(coordinator.connectionNotice, AccountTestError.mountFailed.localizedDescription)
        XCTAssertEqual(coordinator.statusPresentation.title, "Dashboard integration is live")
    }

    func testUnchangedSynchronizationDoesNotRepublishViewState() async {
        let thread = ThreadSummary.fixture(id: "thread-1")
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [thread], totalThreadCount: 1)
            ),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            observeFileChanges: false,
            accountUsageProvider: StubAccountUsageProvider(),
            runtimeFactory: { _ in StubDashboardRuntime() }
        )
        await coordinator.synchronizeDashboard()
        var publicationCount = 0
        let cancellable = coordinator.objectWillChange.sink { publicationCount += 1 }

        await coordinator.synchronizeDashboard()

        XCTAssertEqual(publicationCount, 0)
        withExtendedLifetime(cancellable) {}
    }

    func testSynchronizationUsesInjectedDependenciesWithoutStartingPolling() async {
        let thread = ThreadSummary.fixture(id: "thread-1", title: "Injected thread")
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [thread], totalThreadCount: 4)
            ),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: [thread.id]),
            runtimeFactory: { _ in StubDashboardRuntime() }
        )

        XCTAssertEqual(coordinator.connectionState, .checking)
        await coordinator.synchronizeDashboard()

        XCTAssertTrue(coordinator.threads.first?.isUnread == true)
        XCTAssertEqual(coordinator.totalThreadCount, 4)
        XCTAssertEqual(coordinator.connectionState, .codexClosed)
        XCTAssertEqual(coordinator.statusPresentation.title, "Codex is closed")
    }

    func testUnreadRefreshUpdatesThread() async throws {
        let thread = ThreadSummary.fixture(id: "thread-1")
        let unreadThreadIDProvider = MutableUnreadIDProvider()
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [thread], totalThreadCount: 1)
            ),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: unreadThreadIDProvider,
            runtimeFactory: { _ in StubDashboardRuntime() }
        )
        await coordinator.synchronizeDashboard()
        await unreadThreadIDProvider.setUnreadThreadIDs([thread.id])
        await coordinator.refreshUnreadState()

        XCTAssertTrue(coordinator.threads.first?.isUnread == true)
    }

    func testMonitoringFlagDescribesConfigurationIndependentlyOfStartedWatches() {
        let configured = RefreshScheduler(observeFileChanges: true)
        XCTAssertTrue(configured.isFileChangeMonitoringConfigured)
        configured.stop()
        XCTAssertTrue(configured.isFileChangeMonitoringConfigured)
        XCTAssertFalse(RefreshScheduler(observeFileChanges: false).isFileChangeMonitoringConfigured)
    }

    func testActivationRefreshUsesWorkingTreeCache() async {
        let thread = ThreadSummary.fixture(id: "thread-1", projectGitStatus: .notRepository)
        let projectGitStatusProvider = MutableProjectGitStatusProvider(status: .uncommittedChanges)
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [thread], totalThreadCount: 1)
            ),
            projectGitStatusProvider: projectGitStatusProvider,
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            observeFileChanges: false,
            runtimeFactory: { _ in StubDashboardRuntime() }
        )

        await coordinator.refreshAfterActivation()
        XCTAssertEqual(coordinator.threads.first?.projectGitStatus, .uncommittedChanges)

        await projectGitStatusProvider.setStatus(.clean)
        await coordinator.refreshAfterActivation()
        XCTAssertEqual(coordinator.threads.first?.projectGitStatus, .clean)
        let latestPolicy = await projectGitStatusProvider.latestPolicy()
        XCTAssertEqual(latestPolicy, .useCached)
    }

    func testActivationDoesNotDuplicateInitialWorkingTreeRefreshWhenMonitoringIsConfigured() async throws {
        let thread = ThreadSummary.fixture(id: "thread-1", projectGitStatus: .notRepository)
        let projectGitStatusProvider = MutableProjectGitStatusProvider(status: .clean)
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [thread], totalThreadCount: 1)
            ),
            projectGitStatusProvider: projectGitStatusProvider,
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            observeFileChanges: true,
            runtimeFactory: { _ in StubDashboardRuntime() }
        )

        await coordinator.refreshAfterActivation()
        // Newly discovered projects refresh in a separate task. Wait for its
        // published result before checking that activation avoids duplication.
        try await waitUntil(timeout: .seconds(10)) {
            let requestCount = await projectGitStatusProvider.requestCount()
            return requestCount >= 1 && coordinator.threads.first?.projectGitStatus == .clean
        }
        await coordinator.refreshAfterActivation()

        let requestCount = await projectGitStatusProvider.requestCount()
        XCTAssertEqual(requestCount, 1)
    }

    func testCatalogPollingKeepsLifecycleTrackingResponsiveWhenMonitoringIsConfigured() {
        XCTAssertEqual(
            RefreshScheduler.Schedule.catalog(active: true),
            .seconds(2)
        )
        XCTAssertEqual(
            RefreshScheduler.Schedule.catalog(active: false),
            .seconds(8)
        )
        XCTAssertEqual(
            RefreshScheduler.Schedule.unread(active: true, fileChangeMonitoringConfigured: true),
            .seconds(15)
        )
        XCTAssertEqual(
            RefreshScheduler.Schedule.unread(active: false, fileChangeMonitoringConfigured: true),
            .seconds(60)
        )
    }

    func testNewlyDiscoveredProjectGetsImmediateWorkingTreeRefresh() async throws {
        let thread = ThreadSummary.fixture(
            id: "new-project",
            checkoutPath: "/tmp/new-project",
            projectGitStatus: .notRepository
        )
        let projectGitStatusProvider = MutableProjectGitStatusProvider(status: .uncommittedChanges)
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [thread], totalThreadCount: 1)
            ),
            projectGitStatusProvider: projectGitStatusProvider,
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            runtimeFactory: { _ in StubDashboardRuntime() }
        )

        await coordinator.synchronizeDashboard()
        try await waitUntil {
            await projectGitStatusProvider.requestCount() == 1
                && coordinator.threads.first?.projectGitStatus == .uncommittedChanges
        }

        let latestPolicy = await projectGitStatusProvider.latestPolicy()
        XCTAssertEqual(latestPolicy, .refresh)
    }

    func testCatalogAndUnreadPollingRemainResponsiveWithoutFileEvents() {
        XCTAssertEqual(
            RefreshScheduler.Schedule.catalog(active: true),
            .seconds(2)
        )
        XCTAssertEqual(
            RefreshScheduler.Schedule.catalog(active: false),
            .seconds(8)
        )
        XCTAssertEqual(
            RefreshScheduler.Schedule.unread(active: true, fileChangeMonitoringConfigured: false),
            .milliseconds(500)
        )
        XCTAssertEqual(
            RefreshScheduler.Schedule.unread(active: false, fileChangeMonitoringConfigured: false),
            .seconds(1)
        )
    }

    func testProjectGitPollingBoundsDelayEvenWhenFileEventsFail() {
        XCTAssertEqual(RefreshScheduler.Schedule.projectGitStatus(active: true), .seconds(15))
        XCTAssertEqual(RefreshScheduler.Schedule.projectGitStatus(active: false), .seconds(60))
    }

    func testUnreadFailureShowsWarningWithoutHidingCatalog() async {
        let thread = ThreadSummary.fixture(id: "thread-1")
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [thread], totalThreadCount: 1)
            ),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: FailingViewModelUnreadIDProvider(),
            runtimeFactory: { _ in StubDashboardRuntime() }
        )

        await coordinator.synchronizeDashboard()

        XCTAssertEqual(coordinator.threads.map(\.id), [thread.id])
        XCTAssertTrue(coordinator.threadDataWarning?.contains("Unread state could not be refreshed") == true)
    }

    func testCancelledSynchronizationCannotClearNewSynchronizationTask() async throws {
        let catalogProvider = SuspendedCatalogProvider()
        let coordinator = makeAppCoordinator(
            catalogProvider: catalogProvider,
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            observeFileChanges: false,
            accountUsageProvider: StubAccountUsageProvider(),
            runtimeFactory: { _ in StubDashboardRuntime() }
        )

        coordinator.startMonitoring()
        try await waitUntil { await catalogProvider.count() == 1 }
        coordinator.stopMonitoring()
        coordinator.startMonitoring()
        try await waitUntil { await catalogProvider.count() == 2 }

        await catalogProvider.resumeNext()
        try await Task.sleep(for: .milliseconds(50))
        let coalescedRefresh = Task { @MainActor in await coordinator.synchronizeDashboard() }
        try await Task.sleep(for: .milliseconds(50))
        let requestCount = await catalogProvider.count()
        XCTAssertEqual(requestCount, 2)

        await catalogProvider.resumeNext()
        try await waitUntil { await catalogProvider.count() == 3 }
        await catalogProvider.resumeNext()
        await coalescedRefresh.value
        coordinator.stopMonitoring()
    }

}

private actor RequiredUnreadCatalogProvider: ThreadCatalogProviding {
    func loadCatalog(codexLaunchDate: Date?, requiredThreadIDs: Set<String>) -> ThreadCatalog {
        ThreadCatalog(
            threads: [.fixture(id: "recent")] + requiredThreadIDs.sorted()
                .filter { $0 != "recent" }.map { .fixture(id: $0) },
            totalThreadCount: 501
        )
    }
}

@MainActor
extension AppCoordinatorTests {
    func testActivationRefreshesUnreadBeforeLoadingCatalog() async {
        let unread = MutableUnreadIDProvider()
        let coordinator = makeAppCoordinator(
            catalogProvider: RequiredUnreadCatalogProvider(),
            unreadThreadIDProvider: unread,
            observeFileChanges: false
        )
        await coordinator.synchronizeDashboard()
        await unread.setUnreadThreadIDs(["old-unread"])

        await coordinator.refreshAfterActivation()

        XCTAssertEqual(coordinator.threads.filter(\.isUnread).map(\.id), ["old-unread"])
    }

    func testUnreadRefreshLoadsNewlyUnreadTaskOutsideCurrentCatalogImmediately() async {
        let unread = MutableUnreadIDProvider()
        let coordinator = makeAppCoordinator(
            catalogProvider: RequiredUnreadCatalogProvider(),
            unreadThreadIDProvider: unread,
            observeFileChanges: false
        )
        await coordinator.synchronizeDashboard()
        await unread.setUnreadThreadIDs(["old-unread"])

        await coordinator.refreshUnreadState()

        XCTAssertEqual(coordinator.threads.filter(\.isUnread).map(\.id), ["old-unread"])
    }
}
