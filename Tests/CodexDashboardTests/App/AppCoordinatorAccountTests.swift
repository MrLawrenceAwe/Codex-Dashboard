import Foundation
import XCTest

@testable import CodexDashboard

@MainActor
extension AppCoordinatorTests {
    func testReviewSignalPublishesWithoutReloadingCatalog() async {
        let catalog = SequencedCatalogProvider(catalogs: [])
        let runtime = StubDashboardRuntime(codexIsRunning: true, maintainsDashboard: true,
                                           accountPopoverActionWaitResult: .reviewPending)
        let coordinator = makeAppCoordinator(catalogProvider: catalog, runtimeFactory: { _ in runtime })
        let outcome = await coordinator.handleAccountPopoverAction()
        XCTAssertEqual(outcome, .empty)
        XCTAssertEqual(runtime.synchronizeCallCount, 1)
        XCTAssertTrue(runtime.completedAccountRequestIDs.isEmpty)
        let reads = await catalog.requestCount
        XCTAssertEqual(reads, 0)
    }

    func testAddAccountReportsBlockedRestartAndCompletesRequest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = directory.appendingPathComponent("auth.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let credential = testAccountCredential(accountID: "current", name: "Current")
        try credential.write(to: auth)
        let action = AccountPopoverAction(kind: .restartForSignIn, accountID: nil)
        let runtime = StubDashboardRuntime(codexIsRunning: true, accountPopoverActionWaitResult: .action(action))
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(catalog: ThreadCatalog(
                threads: [.fixture(runState: .running)], totalThreadCount: 1
            )),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            accountManager: CodexAccountManager(
                metadataURL: directory.appendingPathComponent("accounts.json"),
                authenticationURL: auth, vault: CoordinatorMemoryCredentialVault()
            ),
            runtimeFactory: { _ in runtime }
        )
        let outcome = await coordinator.handleAccountPopoverAction()
        XCTAssertEqual(outcome, .handled)
        XCTAssertEqual(runtime.completedAccountRequestIDs, [action.requestID])
        XCTAssertEqual(runtime.lastAccountPopoverSnapshot?.statusMessage, CodexAccountError.activeTasks.localizedDescription)
        XCTAssertEqual(runtime.lastAccountPopoverSnapshot?.isBusy, false)
        XCTAssertEqual(runtime.restartCallCount, 0)
        XCTAssertEqual(try Data(contentsOf: auth), credential)
    }

    func testResetNoticeRefreshesUnsavedActiveAccountAndPublishesBlockage() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResetNoticeRefreshTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 100, resetsAt: nil),
            weekly: CodexUsageWindow(usedPercent: 40, resetsAt: nil)
        )
        let runtime = StubDashboardRuntime(
            codexIsRunning: true, maintainsDashboard: true,
            accountPopoverActionWaitResult: .action(AccountPopoverAction(kind: .refreshUsage, accountID: nil))
        )
        let coordinator = makeAppCoordinator(
            accountManager: CodexAccountManager(
                metadataURL: directory.appendingPathComponent("accounts.json"),
                authenticationURL: directory.appendingPathComponent("auth.json"),
                vault: CoordinatorMemoryCredentialVault()
            ),
            accountUsageProvider: SequencedAccountUsageProvider(outcomes: [usage]),
            runtimeFactory: { _ in runtime }
        )
        let outcome = await coordinator.handleAccountPopoverAction()
        XCTAssertEqual(outcome, .handled)
        let snapshot = try XCTUnwrap(runtime.lastAccountPopoverSnapshot)
        XCTAssertTrue(snapshot.accounts.isEmpty)
        XCTAssertNil(snapshot.activeAccountID)
        XCTAssertEqual(snapshot.usageBlockage?.windows.map(\.resetsAtMilliseconds), [nil])
        XCTAssertEqual(snapshot.usageBlockage?.isStale, false)
    }

    func testBusyCoordinatorDoesNotConsumeQueuedAccountRequest() async throws {
        let runtime = StubDashboardRuntime(accountPopoverActionWaitResult: .action(
            AccountPopoverAction(kind: .saveCurrentAccount, accountID: nil)
        ))
        let coordinator = makeAppCoordinator(runtimeFactory: { _ in runtime })
        coordinator.isPerformingAction = true
        let outcome = await coordinator.handleAccountPopoverAction()
        XCTAssertEqual(outcome, .unavailable)
        XCTAssertEqual(runtime.accountPopoverPollCount, 0)
    }

    func testScheduledNotificationRefreshReturnsNewActiveAccountSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorNotificationRefreshTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authenticationURL = directory.appendingPathComponent(".codex/auth.json")
        try FileManager.default.createDirectory(
            at: authenticationURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try testAccountCredential(accountID: "account-lawrence", name: "Lawrence")
            .write(to: authenticationURL)
        let accountManager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("support/accounts.json"),
            authenticationURL: authenticationURL,
            vault: CoordinatorMemoryCredentialVault()
        )
        let account = try accountManager.saveCurrentAccount()
        let usage = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 40, resetsAt: nil),
            weekly: CodexUsageWindow(usedPercent: 83, resetsAt: nil)
        )
        let coordinator = makeAppCoordinator(
            accountManager: accountManager,
            accountUsageProvider: SequencedAccountUsageProvider(outcomes: [usage]),
            runtimeFactory: { _ in StubDashboardRuntime(codexIsRunning: true) }
        )

        let snapshot = await coordinator.refreshUsageForScheduledNotification(account.id)

        XCTAssertEqual(snapshot?.usage, usage)
        XCTAssertEqual(coordinator.accounts.usageByAccountID[account.id], snapshot)
    }

    func testScheduledNotificationChannelsShareOneDeliveryTimeRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorSharedNotificationRefreshTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authenticationURL = directory.appendingPathComponent(".codex/auth.json")
        try FileManager.default.createDirectory(
            at: authenticationURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try testAccountCredential(accountID: "account-oluwatoyin", name: "Oluwatoyin")
            .write(to: authenticationURL)
        let accountManager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("support/accounts.json"),
            authenticationURL: authenticationURL,
            vault: CoordinatorMemoryCredentialVault()
        )
        let account = try accountManager.saveCurrentAccount()
        let provider = SuspendedAccountUsageProvider()
        let coordinator = makeAppCoordinator(
            accountManager: accountManager,
            accountUsageProvider: provider,
            runtimeFactory: { _ in StubDashboardRuntime(codexIsRunning: true) }
        )
        let usage = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 0, resetsAt: nil),
            weekly: CodexUsageWindow(usedPercent: 100, resetsAt: nil)
        )

        let desktop = Task { @MainActor in
            await coordinator.refreshUsageForScheduledNotification(account.id)
        }
        try await waitUntil { await provider.count() == 1 }
        let phone = Task { @MainActor in
            await coordinator.refreshUsageForScheduledNotification(account.id)
        }
        await provider.resume(with: usage)

        let desktopSnapshot = await desktop.value
        let phoneSnapshot = await phone.value
        XCTAssertEqual(desktopSnapshot, phoneSnapshot)
        XCTAssertEqual(desktopSnapshot?.usage, usage)
        let sharedRequestCount = await provider.count()
        XCTAssertEqual(sharedRequestCount, 1)

        let reused = await coordinator.refreshUsageForScheduledNotification(account.id)
        XCTAssertEqual(reused, desktopSnapshot)
        let reusedRequestCount = await provider.count()
        XCTAssertEqual(reusedRequestCount, 1)
    }

    func testPopoverUsageRefreshPublishesOnce() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorPopoverRefreshTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authenticationURL = directory.appendingPathComponent(".codex/auth.json")
        try FileManager.default.createDirectory(
            at: authenticationURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try testAccountCredential(accountID: "account-lawrence", name: "Lawrence")
            .write(to: authenticationURL)
        let accountManager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("support/accounts.json"),
            authenticationURL: authenticationURL,
            vault: CoordinatorMemoryCredentialVault()
        )
        let account = try accountManager.saveCurrentAccount()
        let usage = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 20, resetsAt: nil),
            weekly: CodexUsageWindow(usedPercent: 40, resetsAt: nil)
        )
        let runtime = StubDashboardRuntime(
            codexIsRunning: true,
            maintainsDashboard: true,
            accountPopoverActionWaitResult: .action(AccountPopoverAction(
                kind: .refreshUsage,
                accountID: account.id
            ))
        )
        let coordinator = makeAppCoordinator(
            accountManager: accountManager,
            accountUsageProvider: SequencedAccountUsageProvider(outcomes: [usage]),
            runtimeFactory: { _ in runtime }
        )

        let outcome = await coordinator.handleAccountPopoverAction()

        XCTAssertEqual(outcome, .handled)
        XCTAssertEqual(runtime.accountPopoverSynchronizationCount, 1)
    }

    func testActiveUsageRefreshPublishesUpdatedAccountPopover() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorUsagePublicationTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authenticationURL = directory.appendingPathComponent(".codex/auth.json")
        try FileManager.default.createDirectory(
            at: authenticationURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try testAccountCredential(accountID: "account-lawrence", name: "Lawrence")
            .write(to: authenticationURL)
        let accountManager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("support/accounts.json"),
            authenticationURL: authenticationURL,
            vault: CoordinatorMemoryCredentialVault()
        )
        _ = try accountManager.saveCurrentAccount()
        let usage = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 20, resetsAt: nil),
            weekly: CodexUsageWindow(usedPercent: 40, resetsAt: nil)
        )
        let runtime = StubDashboardRuntime(
            codexIsRunning: true,
            maintainsDashboard: true
        )
        let coordinator = makeAppCoordinator(
            accountManager: accountManager,
            accountUsageProvider: SequencedAccountUsageProvider(outcomes: [usage]),
            runtimeFactory: { _ in runtime }
        )

        await coordinator.refreshAccountUsage()

        XCTAssertEqual(runtime.accountPopoverSynchronizationCount, 1)
        let item = try XCTUnwrap(runtime.lastAccountPopoverSnapshot?.accounts.first)
        XCTAssertTrue(item.usageRows.contains { $0.value.contains("80% remaining") })
        XCTAssertTrue(item.usageRows.contains { $0.value.contains("60% remaining") })
    }

    func testUsageFailureMarksPreviousUnsavedAccountUsageStale() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorUsageTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 20, resetsAt: nil),
            weekly: CodexUsageWindow(usedPercent: 40, resetsAt: nil)
        )
        let provider = SequencedAccountUsageProvider(outcomes: [usage, nil])
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [], totalThreadCount: 0)
            ),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            accountManager: CodexAccountManager(
                metadataURL: directory.appendingPathComponent("accounts.json"),
                authenticationURL: directory.appendingPathComponent("auth.json"),
                vault: CoordinatorMemoryCredentialVault()
            ),
            accountUsageProvider: provider,
            runtimeFactory: { _ in StubDashboardRuntime(codexIsRunning: true) }
        )

        await coordinator.refreshAccountUsage()
        guard case .available = coordinator.accounts.activeUsageStatus else {
            return XCTFail("Expected available usage")
        }
        await coordinator.refreshAccountUsage()
        guard case .stale(let snapshot) = coordinator.accounts.activeUsageStatus else {
            return XCTFail("Expected stale usage")
        }
        XCTAssertEqual(snapshot.usage, usage)
    }

    func testConcurrentUsageRefreshesAreCoalesced() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorUsageCoalescingTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let provider = SuspendedAccountUsageProvider()
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [], totalThreadCount: 0)
            ),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            accountManager: CodexAccountManager(
                metadataURL: directory.appendingPathComponent("accounts.json"),
                authenticationURL: directory.appendingPathComponent("auth.json"),
                vault: CoordinatorMemoryCredentialVault()
            ),
            accountUsageProvider: provider,
            runtimeFactory: { _ in StubDashboardRuntime(codexIsRunning: true) }
        )

        let first = Task { @MainActor in await coordinator.refreshAccountUsage() }
        try await waitUntil { await provider.count() == 1 }
        let second = Task { @MainActor in await coordinator.refreshAccountUsage() }
        let requestCount = await provider.count()
        XCTAssertEqual(requestCount, 1)
        await provider.resume(with: CodexAccountUsage(fiveHour: nil, weekly: nil))
        await first.value
        await second.value
    }

    func testUsageRefreshIsSkippedWhileCodexIsClosed() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorClosedUsageTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let provider = SuspendedAccountUsageProvider()
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [], totalThreadCount: 0)
            ),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            accountManager: CodexAccountManager(
                metadataURL: directory.appendingPathComponent("accounts.json"),
                authenticationURL: directory.appendingPathComponent("auth.json"),
                vault: CoordinatorMemoryCredentialVault()
            ),
            accountUsageProvider: provider,
            runtimeFactory: { _ in StubDashboardRuntime(codexIsRunning: false) }
        )

        await coordinator.refreshAccountUsage()

        let requestCount = await provider.count()
        XCTAssertEqual(requestCount, 0)
        XCTAssertEqual(coordinator.accounts.activeUsageStatus, .unavailable)
    }

    func testRestoresCachedUsageForActiveAccountAfterRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorUsageRestoreTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authenticationURL = directory.appendingPathComponent(".codex/auth.json")
        try FileManager.default.createDirectory(
            at: authenticationURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try testAccountCredential(accountID: "account-lawrence", name: "Lawrence")
            .write(to: authenticationURL)
        let accountManager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("support/accounts.json"),
            authenticationURL: authenticationURL,
            vault: CoordinatorMemoryCredentialVault()
        )
        let account = try accountManager.saveCurrentAccount()
        let snapshot = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 20, resetsAt: nil),
                weekly: CodexUsageWindow(usedPercent: 40, resetsAt: nil)
            ),
            fetchedAt: Date(timeIntervalSince1970: 1_000)
        )
        try accountManager.usageCacheStore.save([account.id: snapshot])

        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [], totalThreadCount: 0)
            ),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            accountManager: accountManager,
            accountUsageProvider: StubAccountUsageProvider(),
            runtimeFactory: { _ in StubDashboardRuntime(codexIsRunning: false) }
        )

        await coordinator.refreshAccountState()
        XCTAssertEqual(coordinator.accounts.usageByAccountID[account.id], snapshot)
        XCTAssertEqual(coordinator.accounts.activeUsageStatus, .stale(snapshot))
    }

    func testSignInPreparationKeepsSignedOutStateWithoutTryingToMountDashboard() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorAccountTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authenticationURL = directory.appendingPathComponent(".codex/auth.json")
        let metadataURL = directory.appendingPathComponent("support/accounts.json")
        try FileManager.default.createDirectory(
            at: authenticationURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try testAccountCredential(accountID: "account-lawrence", name: "Lawrence")
            .write(to: authenticationURL)
        let accountManager = CodexAccountManager(
            metadataURL: metadataURL,
            authenticationURL: authenticationURL,
            vault: CoordinatorMemoryCredentialVault()
        )
        _ = try accountManager.saveCurrentAccount()
        let runtime = StubDashboardRuntime()
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [], totalThreadCount: 0)
            ),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            compatibilityChecker: StubCompatibilityChecker(checks: []),
            accountManager: accountManager,
            accountUsageProvider: StubAccountUsageProvider(),
            runtimeFactory: { _ in runtime }
        )

        await coordinator.prepareForSignIn()

        XCTAssertEqual(runtime.restartCallCount, 1)
        XCTAssertEqual(runtime.synchronizeCallCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: authenticationURL.path))
        XCTAssertNil(try accountManager.loadState().activeAccountID)
        XCTAssertEqual(coordinator.connectionState, .rendererAvailable)
        XCTAssertEqual(
            coordinator.accounts.statusMessage,
            "Sign in to the other account, then save it from Accounts."
        )
    }

    func testSuccessfulCredentialSwitchKeepsReconnectMessageUntilDashboardMounts() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorSwitchTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authenticationURL = directory.appendingPathComponent(".codex/auth.json")
        let metadataURL = directory.appendingPathComponent("support/accounts.json")
        try FileManager.default.createDirectory(
            at: authenticationURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let lawrenceCredential = testAccountCredential(
            accountID: "account-lawrence", name: "Lawrence"
        )
        try lawrenceCredential.write(to: authenticationURL)
        let accountManager = CodexAccountManager(
            metadataURL: metadataURL,
            authenticationURL: authenticationURL,
            vault: CoordinatorMemoryCredentialVault()
        )
        let lawrence = try accountManager.saveCurrentAccount()
        _ = try accountManager.prepareForSignIn()
        let mumCredential = testAccountCredential(accountID: "account-mum", name: "Mum")
        try mumCredential.write(to: authenticationURL)
        _ = try accountManager.saveCurrentAccount()
        let runtime = StubDashboardRuntime(
            maintainsDashboard: true, synchronizationError: AccountTestError.mountFailed
        )
        let catalogProvider = SequencedCatalogProvider(catalogs: [
            ThreadCatalog(threads: [], totalThreadCount: 0),
        ])
        let coordinator = makeAppCoordinator(
            catalogProvider: catalogProvider,
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            compatibilityChecker: StubCompatibilityChecker(checks: []),
            accountManager: accountManager,
            accountUsageProvider: StubAccountUsageProvider(),
            runtimeFactory: { _ in runtime }
        )

        await coordinator.switchAccount(to: lawrence.id)

        XCTAssertEqual(try accountManager.loadState().activeAccountID, lawrence.id)
        XCTAssertEqual(try Data(contentsOf: authenticationURL), lawrenceCredential)
        XCTAssertEqual(runtime.restartCallCount, 1)
        XCTAssertEqual(runtime.synchronizeCallCount, 1)
        let catalogRequestCount = await catalogProvider.requestCount
        XCTAssertEqual(catalogRequestCount, 1)
        XCTAssertEqual(coordinator.connectionState, .rendererAvailable)
        let reconnectMessage = "Switched to Lawrence. The dashboard will reconnect when Codex is ready."
        XCTAssertEqual(coordinator.accounts.statusMessage, reconnectMessage)

        await coordinator.synchronizeRuntime()

        XCTAssertEqual(coordinator.accounts.statusMessage, reconnectMessage)

        runtime.synchronizationError = nil
        await coordinator.synchronizeRuntime()

        XCTAssertEqual(coordinator.connectionState, .dashboardMounted)
        XCTAssertNil(coordinator.accounts.statusMessage)
        let popover = try XCTUnwrap(runtime.lastAccountPopoverSnapshot)
        XCTAssertNil(popover.statusMessage)

        let otherMessage = "Could not update usage."
        coordinator.accounts.setStatusMessage(otherMessage)
        await coordinator.synchronizeRuntime()

        XCTAssertEqual(coordinator.accounts.statusMessage, otherMessage)
    }

    func testAccountSwitchRefreshesTaskStateBeforeRestartingCodex() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorFreshTaskCheckTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authenticationURL = directory.appendingPathComponent(".codex/auth.json")
        try FileManager.default.createDirectory(
            at: authenticationURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let firstCredential = testAccountCredential(accountID: "account-first", name: "First")
        let secondCredential = testAccountCredential(accountID: "account-second", name: "Second")
        try firstCredential.write(to: authenticationURL)
        let accountManager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("support/accounts.json"),
            authenticationURL: authenticationURL,
            vault: CoordinatorMemoryCredentialVault()
        )
        let first = try accountManager.saveCurrentAccount()
        _ = try accountManager.prepareForSignIn()
        try secondCredential.write(to: authenticationURL)
        let second = try accountManager.saveCurrentAccount()
        let catalogProvider = SequencedCatalogProvider(catalogs: [
            ThreadCatalog(threads: [.fixture(runState: .idle)], totalThreadCount: 1),
            ThreadCatalog(threads: [.fixture(runState: .running)], totalThreadCount: 1),
        ])
        let runtime = StubDashboardRuntime(codexIsRunning: true)
        let coordinator = makeAppCoordinator(
            catalogProvider: catalogProvider,
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            accountManager: accountManager,
            accountUsageProvider: StubAccountUsageProvider(),
            runtimeFactory: { _ in runtime }
        )
        await coordinator.synchronizeDashboard()

        await coordinator.switchAccount(to: first.id)

        XCTAssertEqual(try accountManager.loadState().activeAccountID, second.id)
        XCTAssertEqual(try Data(contentsOf: authenticationURL), secondCredential)
        XCTAssertEqual(runtime.restartCallCount, 0)
        XCTAssertEqual(
            coordinator.accounts.statusMessage,
            CodexAccountError.activeTasks.localizedDescription
        )
    }

    func testBlockedAccountSwitchRestoresUsageStatusAfterCancellingRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorBlockedSwitchUsageTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authenticationURL = directory.appendingPathComponent(".codex/auth.json")
        try FileManager.default.createDirectory(
            at: authenticationURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let firstCredential = testAccountCredential(accountID: "account-first", name: "First")
        let secondCredential = testAccountCredential(accountID: "account-second", name: "Second")
        try firstCredential.write(to: authenticationURL)
        let accountManager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("support/accounts.json"),
            authenticationURL: authenticationURL,
            vault: CoordinatorMemoryCredentialVault()
        )
        let first = try accountManager.saveCurrentAccount()
        _ = try accountManager.prepareForSignIn()
        try secondCredential.write(to: authenticationURL)
        _ = try accountManager.saveCurrentAccount()
        let usageProvider = SuspendedAccountUsageProvider()
        let coordinator = makeAppCoordinator(
            catalogProvider: SequencedCatalogProvider(catalogs: [
                ThreadCatalog(threads: [.fixture(runState: .idle)], totalThreadCount: 1),
                ThreadCatalog(threads: [.fixture(runState: .running)], totalThreadCount: 1),
            ]),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            accountManager: accountManager,
            accountUsageProvider: usageProvider,
            runtimeFactory: { _ in StubDashboardRuntime(codexIsRunning: true) }
        )
        await coordinator.synchronizeDashboard()

        let refresh = Task { @MainActor in await coordinator.refreshAccountUsage() }
        try await waitUntil { await usageProvider.count() == 1 }
        await coordinator.switchAccount(to: first.id)
        await usageProvider.resume(with: CodexAccountUsage(fiveHour: nil, weekly: nil))
        await refresh.value

        XCTAssertEqual(coordinator.accounts.activeUsageStatus, .unavailable)
        XCTAssertEqual(
            coordinator.accounts.statusMessage,
            CodexAccountError.activeTasks.localizedDescription
        )
    }

    func testFailedRollbackIsReportedAndDoesNotAttemptAnotherRestart() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorRollbackTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authenticationURL = directory.appendingPathComponent(".codex/auth.json")
        let metadataURL = directory.appendingPathComponent("support/accounts.json")
        try FileManager.default.createDirectory(
            at: authenticationURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let firstCredential = testAccountCredential(accountID: "account-first", name: "First")
        try firstCredential.write(to: authenticationURL)
        let accountManager = CodexAccountManager(
            metadataURL: metadataURL,
            authenticationURL: authenticationURL,
            vault: CoordinatorMemoryCredentialVault()
        )
        let first = try accountManager.saveCurrentAccount()
        _ = try accountManager.prepareForSignIn()
        let secondCredential = testAccountCredential(accountID: "account-second", name: "Second")
        try secondCredential.write(to: authenticationURL)
        _ = try accountManager.saveCurrentAccount()
        let runtime = StubDashboardRuntime(
            restartError: AccountTestError.mountFailed,
            onRestart: {
                try? FileManager.default.removeItem(at: metadataURL)
                try? FileManager.default.createDirectory(at: metadataURL, withIntermediateDirectories: true)
            }
        )
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [], totalThreadCount: 0)
            ),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            compatibilityChecker: StubCompatibilityChecker(checks: []),
            accountManager: accountManager,
            accountUsageProvider: StubAccountUsageProvider(),
            runtimeFactory: { _ in runtime }
        )

        await coordinator.switchAccount(to: first.id)

        XCTAssertEqual(runtime.restartCallCount, 1)
        XCTAssertTrue(
            coordinator.accounts.statusMessage?.contains("could not be rolled back") == true
        )
        XCTAssertEqual(
            try Data(contentsOf: authenticationURL),
            firstCredential
        )
    }

    func testAccountUsagePollingScheduleDefersBackgroundRefreshes() {
        XCTAssertEqual(RefreshScheduler.Schedule.accountUsage(active: true), .seconds(2 * 60))
        XCTAssertEqual(RefreshScheduler.Schedule.accountUsage(active: false), .seconds(15 * 60))
    }

    func testInactiveAccountUsagePollingScheduleRefreshesEveryFiveMinutes() {
        XCTAssertEqual(RefreshScheduler.Schedule.inactiveAccountUsage, .seconds(5 * 60))
    }

    func testInactiveAccountUsageRefreshDoesNotSwitchActiveAccount() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorInactiveUsageTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authenticationURL = directory.appendingPathComponent(".codex/auth.json")
        try FileManager.default.createDirectory(
            at: authenticationURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let firstCredential = testAccountCredential(accountID: "account-first", name: "First")
        let secondCredential = testAccountCredential(accountID: "account-second", name: "Second")
        let refreshedFirstCredential = testAccountCredential(
            accountID: "account-first", name: "First Refreshed"
        )
        try firstCredential.write(to: authenticationURL)
        let vault = CoordinatorMemoryCredentialVault()
        let accountManager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("support/accounts.json"),
            authenticationURL: authenticationURL,
            vault: vault
        )
        let first = try accountManager.saveCurrentAccount()
        _ = try accountManager.prepareForSignIn()
        try secondCredential.write(to: authenticationURL)
        let second = try accountManager.saveCurrentAccount()
        let usage = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 22, resetsAt: nil),
            weekly: CodexUsageWindow(usedPercent: 44, resetsAt: nil)
        )
        let provider = SavedAccountRecordingUsageProvider(
            usage: usage,
            refreshedCredential: refreshedFirstCredential
        )
        let coordinator = makeAppCoordinator(
            catalogProvider: StubCatalogProvider(
                catalog: ThreadCatalog(threads: [], totalThreadCount: 0)
            ),
            projectGitStatusProvider: StubProjectGitStatusProvider(),
            unreadThreadIDProvider: StubUnreadIDProvider(unreadThreadIDs: []),
            accountManager: accountManager,
            accountUsageProvider: provider,
            runtimeFactory: { _ in StubDashboardRuntime(codexIsRunning: true) }
        )

        _ = await coordinator.refreshSavedAccountUsage(first.id)
        let receivedCredentials = await provider.credentials()

        XCTAssertEqual(coordinator.accounts.activeSavedAccountID, second.id)
        XCTAssertEqual(try Data(contentsOf: authenticationURL), secondCredential)
        XCTAssertEqual(receivedCredentials, [firstCredential])
        XCTAssertEqual(vault.credential(for: first.id), refreshedFirstCredential)
        XCTAssertEqual(coordinator.accounts.usageByAccountID[first.id]?.usage, usage)
        XCTAssertNil(coordinator.accounts.usageErrorsByAccountID[first.id])
    }

    func testInactiveAccountUsageBatchPersistsCacheOnce() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorInactiveUsageBatchTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let authenticationURL = directory.appendingPathComponent(".codex/auth.json")
        try FileManager.default.createDirectory(
            at: authenticationURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let credentials = [
            testAccountCredential(accountID: "account-first", name: "First"),
            testAccountCredential(accountID: "account-second", name: "Second"),
            testAccountCredential(accountID: "account-active", name: "Active"),
        ]
        let accountManager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("support/accounts.json"),
            authenticationURL: authenticationURL,
            vault: CoordinatorMemoryCredentialVault()
        )
        var accounts: [SavedAccount] = []
        for (index, credential) in credentials.enumerated() {
            if index > 0 { _ = try accountManager.prepareForSignIn() }
            try credential.write(to: authenticationURL)
            accounts.append(try accountManager.saveCurrentAccount())
        }
        let usage = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 22, resetsAt: nil),
            weekly: CodexUsageWindow(usedPercent: 44, resetsAt: nil)
        )
        let cache = RecordingUsageCache()
        let coordinator = makeAppCoordinator(
            accountManager: accountManager,
            accountUsageProvider: SavedAccountRecordingUsageProvider(
                usage: usage
            ),
            accountUsageCacheStore: cache,
            runtimeFactory: { _ in StubDashboardRuntime(codexIsRunning: true) }
        )

        await coordinator.refreshInactiveAccountUsage()

        XCTAssertEqual(cache.saveCount, 1)
        XCTAssertEqual(Set(cache.savedSnapshots.keys), Set(accounts.dropLast().map(\.id)))
        XCTAssertTrue(cache.savedSnapshots.values.allSatisfy { $0.usage == usage })
    }

}
