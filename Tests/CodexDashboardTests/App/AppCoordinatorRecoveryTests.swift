import AppKit
import XCTest

@testable import CodexDashboard

@MainActor
final class AppCoordinatorRecoveryTests: XCTestCase {
    private var warning: CompatibilityCheck {
        CompatibilityCheck(id: "composer-controls", title: "Composer controls", status: .warning, detail: "Controls missing")
    }

    private var modelSettingsWarning: CompatibilityCheck {
        CompatibilityCheck(id: RendererCompatibilityChecker.modelSettingsID,
                           title: "Model settings controls", status: .warning, detail: "Controls missing")
    }

    func testCopyDiagnosticsRechecksStaleToolbarWarningWithoutRefreshingOtherChecks() async {
        let missing = CompatibilityCheck(id: GitControlsBridge.toolbarID, title: "Git toolbar actions",
                                         status: .warning, detail: "Shortcuts missing")
        let visible = CompatibilityCheck(id: missing.id, title: missing.title,
                                         status: .compatible, detail: "Shortcuts visible")
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        runtime.gitControlsCompatibilityChecks = [missing]
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        coordinator.compatibilityReport = CompatibilityReport(checks: [missing, warning])
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        for result in [nil, missing, visible] {
            runtime.liveGitToolbarCheck = result
            await coordinator.copyDiagnostics(to: pasteboard)
            let text = pasteboard.string(forType: .string) ?? ""
            XCTAssertEqual(text.contains("Shortcuts missing"), result != visible)
            XCTAssertTrue(text.contains("Controls missing"))
            XCTAssertTrue(text.contains(result == visible ? "1 warning" : "2 warnings"))
        }
        XCTAssertEqual(coordinator.compatibilityReport?.checks, [visible, warning])
        XCTAssertEqual(runtime.synchronizeCallCount, 0)
        XCTAssertEqual(runtime.restartCallCount, 0)
    }

    func testGitToolbarWarningStaysVisibleUntilSynchronizationRepairsItWithoutRestartingCodex() async {
        let warning = CompatibilityCheck(id: GitControlsBridge.toolbarID, title: "Git toolbar actions",
                                         status: .warning, detail: "Shortcuts missing")
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true, compatibilityChecks: [warning])
        runtime.gitControlsCompatibilityChecks = [warning]
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })

        await coordinator.synchronizeDashboard()

        XCTAssertEqual(coordinator.compatibilityReport?.checks, [warning])
        XCTAssertEqual(runtime.restartCallCount, 0)

        runtime.gitControlsCompatibilityChecks = [CompatibilityCheck(
            id: warning.id, title: warning.title, status: .compatible, detail: "Shortcuts visible"
        )]
        await coordinator.synchronizeDashboard()

        XCTAssertEqual(coordinator.compatibilityReport?.nonBlockingAttentionCount, 0)
        XCTAssertEqual(runtime.restartCallCount, 0)
    }

    func testSuccessfulLiveModelSettingsCheckClearsWarningWhileCodexIsForeground() async {
        let foregrounder = RecordingCodexForegrounder()
        foregrounder.isCodexFrontmost = true
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        runtime.modelSettingsStatus = .compatible
        let coordinator = makeAppCoordinator(codexForegrounder: foregrounder, runtimeFactory: { _ in runtime })
        let renderer = CompatibilityCheck(id: "renderer", title: "Renderer", status: .compatible, detail: "Available")
        coordinator.compatibilityReport = CompatibilityReport(checks: [renderer, modelSettingsWarning])

        await coordinator.synchronizeDashboard()
        await coordinator.synchronizeDashboard()

        XCTAssertEqual(runtime.composerCheckRequests.count, 1)
        XCTAssertEqual(runtime.restartCallCount, 0)
        XCTAssertEqual(coordinator.compatibilityReport?.checks.map(\.status), [.compatible, .compatible])
        XCTAssertEqual(coordinator.compatibilityReport?.checks.first, renderer)
    }

    func testModelSettingsWarningStaysVisibleUntilLiveProbePassesWithoutRestartingCodex() async {
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        coordinator.compatibilityReport = CompatibilityReport(checks: [modelSettingsWarning])

        await coordinator.synchronizeDashboard()
        await coordinator.synchronizeDashboard()

        XCTAssertEqual(runtime.composerCheckRequests.count, 1)
        XCTAssertEqual(runtime.restartCallCount, 0)
        XCTAssertEqual(coordinator.compatibilityReport?.checks, [modelSettingsWarning])

        coordinator.nextComposerCheckRetry = .now
        runtime.modelSettingsStatus = .compatible
        await coordinator.synchronizeDashboard()

        XCTAssertEqual(runtime.composerCheckRequests.count, 2)
        XCTAssertEqual(runtime.restartCallCount, 0)
        XCTAssertEqual(coordinator.compatibilityReport?.checks.first?.status, .compatible)
    }

    func testPendingComposerChecksResolveOnRefreshWithoutRestarting() async {
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        let composer = CompatibilityCheck(
            id: "composer", title: "Composer integration", status: .pending, detail: "Waiting"
        )
        let controls = CompatibilityCheck(
            id: warning.id, title: warning.title, status: .pending, detail: "Waiting"
        )
        let modelSettings = CompatibilityCheck(
            id: modelSettingsWarning.id, title: modelSettingsWarning.title, status: .pending, detail: "Waiting"
        )
        coordinator.compatibilityReport = CompatibilityReport(checks: [composer, controls, modelSettings])
        runtime.composerCheckResults = [composer, controls]

        await coordinator.synchronizeDashboard()
        XCTAssertEqual(coordinator.compatibilityReport?.checks.map(\.status), [.pending, .pending, .warning])

        coordinator.nextComposerCheckRetry = .now
        runtime.composerCheckResults = [composer, controls].map {
            CompatibilityCheck(id: $0.id, title: $0.title, status: .compatible, detail: "Available")
        }
        runtime.modelSettingsStatus = .compatible
        await coordinator.synchronizeDashboard()

        XCTAssertEqual(runtime.composerCheckRequests, Array(repeating: Set([composer.id, controls.id, modelSettings.id]), count: 2))
        XCTAssertEqual(coordinator.compatibilityReport?.checks.map(\.status), [.compatible, .compatible, .compatible])
        XCTAssertEqual(runtime.restartCallCount, 0)
    }

    func testMountedDashboardWithWarningTriggersBackgroundRestart() async {
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true, compatibilityChecks: [warning])
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        await coordinator.checkCompatibility()
        coordinator.connectionState = .dashboardMounted

        await coordinator.synchronizeDashboard()

        XCTAssertEqual(runtime.restartActivations, [false])
        XCTAssertEqual(coordinator.automaticRestartAttempts, 1)
    }

    func testPersistentWarningStopsAtThreeDespiteSuccessfulMounts() async {
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true, compatibilityChecks: [warning])
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        await coordinator.checkCompatibility()
        coordinator.connectionState = .dashboardMounted
        for _ in 0..<8 { await coordinator.synchronizeDashboard() }

        XCTAssertEqual(runtime.restartActivations, [false, false, false])
        XCTAssertEqual(coordinator.automaticRestartAttempts, 3)
        XCTAssertEqual(coordinator.connectionNotice, AppCoordinator.automaticRecoveryLimitMessage)
    }

    func testWarningClearedByFreshPreflightCheckDoesNotRestartHealthyMount() async {
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        coordinator.connectionState = .dashboardMounted
        coordinator.compatibilityReport = CompatibilityReport(checks: [warning])
        coordinator.automaticRestartAttempts = 2

        await coordinator.synchronizeDashboard()

        XCTAssertEqual(runtime.restartCallCount, 0)
        XCTAssertEqual(coordinator.compatibilityReport?.nonBlockingAttentionCount, 0)
        XCTAssertEqual(coordinator.automaticRestartAttempts, 0)
    }

    func testPostRestartWarningCheckMustBeHealthyBeforeResettingBudget() async {
        let checker = SequencedCompatibilityChecker(results: [[warning], [warning], []])
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        let coordinator = makeAppCoordinator(compatibilityChecker: checker, runtimeFactory: { _ in runtime })
        await coordinator.checkCompatibility()
        coordinator.connectionState = .dashboardMounted
        coordinator.automaticRestartAttempts = 2

        await coordinator.synchronizeDashboard()
        await coordinator.synchronizeDashboard()

        XCTAssertEqual(runtime.restartCallCount, 1)
        XCTAssertEqual(coordinator.compatibilityReport?.nonBlockingAttentionCount, 0)
        XCTAssertEqual(coordinator.automaticRestartAttempts, 0)
        XCTAssertNil(coordinator.connectionNotice)
    }

    func testUnavailableCompatibilityCheckAlsoTriggersBoundedRecovery() async {
        let unavailable = CompatibilityCheck(id: "renderer", title: "Renderer", status: .unavailable, detail: "Connection lost")
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true, compatibilityChecks: [unavailable])
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        await coordinator.checkCompatibility()
        for _ in 0..<5 { await coordinator.synchronizeDashboard() }
        XCTAssertEqual(runtime.restartCallCount, 3)
    }

    func testChatStartingDuringWarningPreflightPreventsRestart() async {
        let catalog = SequencedCatalogProvider(catalogs: [
            ThreadCatalog(threads: [], totalThreadCount: 0),
            ThreadCatalog(threads: [.fixture(id: "newly-running", runState: .running)], totalThreadCount: 1),
        ])
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true, compatibilityChecks: [warning])
        let coordinator = makeAppCoordinator(catalogProvider: catalog, runtimeFactory: { _ in runtime })
        coordinator.connectionState = .dashboardMounted
        coordinator.compatibilityReport = CompatibilityReport(checks: [warning])

        await coordinator.recoverDashboardIfNeeded()

        XCTAssertEqual(runtime.restartCallCount, 0)
        XCTAssertEqual(coordinator.automaticRestartAttempts, 0)
        XCTAssertEqual(coordinator.connectionNotice, "Finish or cancel active Codex chats before restarting.")
    }

    func testMissingDashboardRecoversInBackgroundThroughNormalSynchronization() async {
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        // An enabled integration with no renderer models a normal Codex launch.
        runtime.targetsAreAvailable = false
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })

        await coordinator.synchronizeDashboard()

        XCTAssertEqual(runtime.restartActivations, [false])
        XCTAssertEqual(coordinator.connectionState, .dashboardMounted)
    }

    func testRendererAppearingDuringPreflightMountsWithoutRestartingCodex() async {
        let unavailable = CompatibilityCheck(id: "renderer", title: "Renderer", status: .unavailable, detail: "Still loading")
        let checker = SequencedCompatibilityChecker(results: [[unavailable], []])
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        runtime.targetsAreAvailable = false
        let coordinator = makeAppCoordinator(compatibilityChecker: checker, runtimeFactory: { _ in runtime })
        runtime.onWaitForReviewOperations = { runtime.targetsAreAvailable = true }

        await coordinator.synchronizeDashboard()

        XCTAssertEqual(runtime.rendererTargetRefreshes, [false, true])
        XCTAssertEqual(runtime.synchronizeCallCount, 1)
        XCTAssertEqual(runtime.restartCallCount, 0)
        XCTAssertEqual(coordinator.connectionState, .dashboardMounted)
        XCTAssertEqual(coordinator.compatibilityReport?.nonBlockingAttentionCount, 0)
        XCTAssertEqual(coordinator.automaticRestartAttempts, 0)
    }

    func testTransientSyncFailureRecoversWithoutRestartingCodex() async {
        let runtime = StubDashboardRuntime(
            codexIsRunning: true, maintainsDashboard: true,
            synchronizationError: DashboardError.mountFailed("Renderer is loading")
        )
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        coordinator.connectionState = .dashboardMounted
        coordinator.compatibilityReport = CompatibilityReport(checks: [warning])
        coordinator.automaticRestartAttempts = 2
        runtime.onWaitForReviewOperations = { runtime.synchronizationError = nil }

        await coordinator.synchronizeDashboard()

        XCTAssertEqual(runtime.synchronizeCallCount, 2)
        XCTAssertEqual(runtime.restartCallCount, 0)
        XCTAssertEqual(coordinator.connectionState, .dashboardMounted)
        XCTAssertNil(coordinator.connectionError)
        XCTAssertNil(coordinator.connectionNotice)
        XCTAssertEqual(coordinator.automaticRestartAttempts, 0)
    }

    func testFailedMountStopsAfterThreeActualRestartsAcrossPolls() async {
        let runtime = StubDashboardRuntime(
            codexIsRunning: true, maintainsDashboard: true,
            synchronizationError: DashboardError.mountFailed("Mount warning")
        )
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        for _ in 0..<6 { await coordinator.synchronizeDashboard() }

        XCTAssertEqual(runtime.restartActivations, [false, false, false])
        XCTAssertEqual(coordinator.automaticRestartAttempts, 3)
        XCTAssertTrue(coordinator.connectionNotice?.contains("3 restart attempts") == true)
    }

    func testSuccessfulMountResetsBudgetAndClearsWarning() async {
        let runtime = StubDashboardRuntime(
            codexIsRunning: true, maintainsDashboard: true,
            synchronizationError: DashboardError.mountFailed("Mount warning")
        )
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        for _ in 0..<3 { await coordinator.synchronizeDashboard() }
        runtime.synchronizationError = nil
        await coordinator.synchronizeDashboard()
        XCTAssertEqual(coordinator.automaticRestartAttempts, 0)
        XCTAssertNil(coordinator.connectionNotice)

        runtime.synchronizationError = DashboardError.mountFailed("New failure")
        await coordinator.synchronizeDashboard()
        XCTAssertEqual(runtime.restartCallCount, 4)
    }

    func testForegroundCodexIsNeverRestartedAutomatically() async {
        let foregrounder = RecordingCodexForegrounder()
        foregrounder.isCodexFrontmost = true
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        let coordinator = makeAppCoordinator(codexForegrounder: foregrounder, runtimeFactory: { _ in runtime })
        coordinator.connectionState = .dashboardMounted
        coordinator.compatibilityReport = CompatibilityReport(checks: [warning])
        await coordinator.recoverDashboardIfNeeded()
        XCTAssertEqual(runtime.restartCallCount, 0)
    }

    func testRunningChatDetectedDuringPreflightPreventsRestart() async {
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        let catalog = StubCatalogProvider(catalog: ThreadCatalog(
            threads: [.fixture(id: "running", runState: .running)], totalThreadCount: 1
        ))
        let coordinator = makeAppCoordinator(catalogProvider: catalog, runtimeFactory: { _ in runtime })
        await coordinator.recoverDashboardIfNeeded()
        XCTAssertEqual(runtime.restartCallCount, 0)
        XCTAssertEqual(coordinator.automaticRestartAttempts, 0)
    }

    func testCodexBecomingForegroundDuringPreflightPreventsRestart() async {
        let foregrounder = RecordingCodexForegrounder()
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        runtime.onWaitForReviewOperations = { foregrounder.isCodexFrontmost = true }
        let coordinator = makeAppCoordinator(codexForegrounder: foregrounder, runtimeFactory: { _ in runtime })
        await coordinator.recoverDashboardIfNeeded()
        XCTAssertEqual(runtime.restartCallCount, 0)
    }

    func testBlockingCompatibilityPreventsRestart() async {
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        coordinator.compatibilityReport = CompatibilityReport(checks: [CompatibilityCheck(
            id: "blocked", title: "Blocked", status: .incompatible, detail: "Contract changed"
        )])
        await coordinator.recoverDashboardIfNeeded()
        XCTAssertEqual(runtime.restartCallCount, 0)
    }

    func testActivityMustBeCheckableBeforeRestart() async {
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        let coordinator = makeAppCoordinator(catalogProvider: FailingRecoveryCatalogProvider(), runtimeFactory: { _ in runtime })
        await coordinator.recoverDashboardIfNeeded()
        XCTAssertEqual(runtime.restartCallCount, 0)
        XCTAssertNotNil(coordinator.connectionError)
    }

    func testClosedCodexDisabledIntegrationAndSpeechInputPreventRecovery() async {
        let runtime = StubDashboardRuntime(codexIsRunning: false, maintainsDashboard: true)
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        await coordinator.recoverDashboardIfNeeded()
        runtime.codexIsRunning = true
        runtime.maintainsDashboard = false
        await coordinator.recoverDashboardIfNeeded()
        runtime.maintainsDashboard = true
        runtime.speechInputIsActive = true
        await coordinator.recoverDashboardIfNeeded()
        XCTAssertEqual(runtime.restartCallCount, 0)
    }

    func testManualRestartResetsExhaustedBudgetAndActivatesCodex() async {
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true)
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        coordinator.automaticRestartAttempts = 3
        await coordinator.restartCodexAndEnableDashboard()
        XCTAssertEqual(runtime.restartActivations, [true])
        XCTAssertEqual(coordinator.automaticRestartAttempts, 0)
    }
}

private struct FailingRecoveryCatalogProvider: ThreadCatalogProviding {
    func loadCatalog(codexLaunchDate: Date?, requiredThreadIDs: Set<String>) async throws -> ThreadCatalog {
        throw DashboardError.mountFailed("Cannot read chat activity")
    }
}
