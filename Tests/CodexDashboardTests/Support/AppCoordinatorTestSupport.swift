import Combine
import XCTest

@testable import CodexDashboard

struct StubCatalogProvider: ThreadCatalogProviding {
    let catalog: ThreadCatalog

    func loadCatalog(codexLaunchDate: Date?, requiredThreadIDs: Set<String>) async throws -> ThreadCatalog {
        catalog
    }
}

struct StubProjectGitStatusProvider: ProjectGitStatusProviding {
    func loadStatuses(
        for projectPaths: Set<String>,
        policy: ProjectGitStatusRefreshPolicy
    ) async -> [String: ProjectGitStatus] {
        [:]
    }
}

actor MutableProjectGitStatusProvider: ProjectGitStatusProviding {
    private var status: ProjectGitStatus
    private var policies: [ProjectGitStatusRefreshPolicy] = []

    init(status: ProjectGitStatus) {
        self.status = status
    }

    func loadStatuses(
        for projectPaths: Set<String>,
        policy: ProjectGitStatusRefreshPolicy
    ) -> [String: ProjectGitStatus] {
        policies.append(policy)
        return Dictionary(uniqueKeysWithValues: projectPaths.map { ($0, status) })
    }

    func setStatus(_ status: ProjectGitStatus) {
        self.status = status
    }

    func latestPolicy() -> ProjectGitStatusRefreshPolicy? { policies.last }
    func requestCount() -> Int { policies.count }
}

struct StubUnreadIDProvider: UnreadThreadIDProviding {
    let unreadThreadIDs: Set<String>

    func loadUnreadThreadIDs() async throws -> Set<String> {
        unreadThreadIDs
    }
}

struct FailingViewModelUnreadIDProvider: UnreadThreadIDProviding {
    func loadUnreadThreadIDs() async throws -> Set<String> {
        throw UnreadThreadIDError.invalidState(URL(fileURLWithPath: "/tmp/global-state.json"))
    }
}

actor MutableUnreadIDProvider: UnreadThreadIDProviding {
    private var unreadThreadIDs: Set<String> = []

    func loadUnreadThreadIDs() async throws -> Set<String> {
        unreadThreadIDs
    }

    func setUnreadThreadIDs(_ threadIDs: Set<String>) {
        unreadThreadIDs = threadIDs
    }
}

actor SuspendedCatalogProvider: ThreadCatalogProviding {
    private var continuations: [CheckedContinuation<ThreadCatalog, Never>] = []
    private(set) var requestCount = 0

    func loadCatalog(codexLaunchDate: Date?, requiredThreadIDs: Set<String>) async -> ThreadCatalog {
        requestCount += 1
        return await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func resumeNext() {
        guard !continuations.isEmpty else { return }
        continuations.removeFirst().resume(
            returning: ThreadCatalog(threads: [], totalThreadCount: 0)
        )
    }

    func count() -> Int {
        requestCount
    }
}

actor SequencedCatalogProvider: ThreadCatalogProviding {
    private var catalogs: [ThreadCatalog]
    private(set) var requestCount = 0

    init(catalogs: [ThreadCatalog]) {
        self.catalogs = catalogs
    }

    func loadCatalog(codexLaunchDate: Date?, requiredThreadIDs: Set<String>) async -> ThreadCatalog {
        requestCount += 1
        guard catalogs.count > 1 else {
            return catalogs.first ?? ThreadCatalog(threads: [], totalThreadCount: 0)
        }
        return catalogs.removeFirst()
    }
}

@MainActor
final class RecordingCodexForegrounder: CodexForegrounding {
    var isCodexFrontmost = false
    private(set) var callCount = 0

    func foregroundCodex() {
        guard !isCodexFrontmost else { return }
        callCount += 1
    }
}

struct StubKeyboardActivityDetector: KeyboardActivityDetecting {
    var hasRecentKeyboardActivity = false
}

struct StubCompatibilityChecker: LocalCompatibilityChecking {
    let checks: [CompatibilityCheck]

    func checkLocalContracts() async -> [CompatibilityCheck] {
        checks
    }
}

struct StubAccountUsageProvider: AccountUsageProviding {
    func usage() async throws -> CodexAccountUsage {
        CodexAccountUsage(fiveHour: nil, weekly: nil)
    }

    func usage(using credential: Data) async throws -> SavedAccountUsageResult {
        SavedAccountUsageResult(
            usage: CodexAccountUsage(fiveHour: nil, weekly: nil),
            credential: credential
        )
    }

    func reset() async {}
}

func testAccountCredential(accountID: String, name: String) -> Data {
    let claims: [String: Any] = [
        "name": name,
        "https://api.openai.com/auth": ["chatgpt_account_id": accountID],
    ]
    let payload = try! JSONSerialization.data(withJSONObject: claims)
        .base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return try! JSONSerialization.data(withJSONObject: [
        "tokens": [
            "account_id": accountID,
            "id_token": "header.\(payload).signature",
        ],
    ])
}

actor RecordingAccountUsageProvider: AccountUsageProviding {
    private(set) var requestCount = 0

    func usage() -> CodexAccountUsage {
        requestCount += 1
        return CodexAccountUsage(fiveHour: nil, weekly: nil)
    }

    func usage(using credential: Data) -> SavedAccountUsageResult {
        requestCount += 1
        return SavedAccountUsageResult(
            usage: CodexAccountUsage(fiveHour: nil, weekly: nil),
            credential: credential
        )
    }

    func reset() {}

    func count() -> Int { requestCount }
}

actor SequencedAccountUsageProvider: AccountUsageProviding {
    private var outcomes: [CodexAccountUsage?]

    init(outcomes: [CodexAccountUsage?]) {
        self.outcomes = outcomes
    }

    func usage() async throws -> CodexAccountUsage {
        guard !outcomes.isEmpty, let usage = outcomes.removeFirst() else {
            throw CodexAccountUsageError.unavailable
        }
        return usage
    }

    func usage(using credential: Data) async throws -> SavedAccountUsageResult {
        SavedAccountUsageResult(usage: try await usage(), credential: credential)
    }

    func reset() async {}
}

actor SuspendedAccountUsageProvider: AccountUsageProviding {
    private var continuation: CheckedContinuation<CodexAccountUsage, Never>?
    private(set) var requestCount = 0

    func usage() async -> CodexAccountUsage {
        requestCount += 1
        return await withCheckedContinuation { continuation = $0 }
    }

    func usage(using credential: Data) async -> SavedAccountUsageResult {
        requestCount += 1
        return SavedAccountUsageResult(
            usage: CodexAccountUsage(fiveHour: nil, weekly: nil),
            credential: credential
        )
    }

    func reset() async {}

    func resume(with usage: CodexAccountUsage) {
        continuation?.resume(returning: usage)
        continuation = nil
    }

    func count() -> Int { requestCount }
}

actor SavedAccountRecordingUsageProvider: AccountUsageProviding {
    private let usageResult: CodexAccountUsage
    private let refreshedCredential: Data?
    private(set) var receivedCredentials: [Data] = []

    init(usage: CodexAccountUsage, refreshedCredential: Data? = nil) {
        usageResult = usage
        self.refreshedCredential = refreshedCredential
    }

    func usage() -> CodexAccountUsage {
        CodexAccountUsage(fiveHour: nil, weekly: nil)
    }

    func usage(using credential: Data) -> SavedAccountUsageResult {
        receivedCredentials.append(credential)
        return SavedAccountUsageResult(
            usage: usageResult,
            credential: refreshedCredential ?? credential
        )
    }

    func reset() {}

    func credentials() -> [Data] { receivedCredentials }
}

final class RecordingUsageCache: UsageCaching, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [UUID: CodexAccountUsageSnapshot] = [:]
    private var writes = 0

    func load() -> [UUID: CodexAccountUsageSnapshot] {
        lock.withLock { snapshots }
    }

    func save(_ snapshots: [UUID: CodexAccountUsageSnapshot]) {
        lock.withLock {
            self.snapshots = snapshots
            writes += 1
        }
    }

    var saveCount: Int { lock.withLock { writes } }
    var savedSnapshots: [UUID: CodexAccountUsageSnapshot] { lock.withLock { snapshots } }
}

actor SequencedCompatibilityChecker: LocalCompatibilityChecking {
    private var results: [[CompatibilityCheck]]

    init(results: [[CompatibilityCheck]]) {
        self.results = results
    }

    func checkLocalContracts() async -> [CompatibilityCheck] {
        guard results.count > 1 else { return results.first ?? [] }
        return results.removeFirst()
    }
}

final class CoordinatorMemoryCredentialVault: AccountCredentialVault, @unchecked Sendable {
    private var values: [UUID: Data] = [:]
    private let lock = NSLock()

    func credential(for accountID: UUID) -> Data? {
        lock.withLock { values[accountID] }
    }

    func credentialWithoutUserInteraction(for accountID: UUID) -> Data? {
        lock.withLock { values[accountID] }
    }

    func store(_ credential: Data, for accountID: UUID) {
        lock.withLock { values[accountID] = credential }
    }

    func storeWithoutUserInteraction(_ credential: Data, for accountID: UUID) {
        lock.withLock { values[accountID] = credential }
    }

    func deleteCredential(for accountID: UUID) {
        _ = lock.withLock { values.removeValue(forKey: accountID) }
    }
}

@MainActor
final class StubDashboardRuntime: DashboardRuntime {
    var gitControlsCompatibilityChecks: [CompatibilityCheck] = []
    var liveGitToolbarCheck: CompatibilityCheck?
    func checkGitToolbar() async -> CompatibilityCheck? { liveGitToolbarCheck }
    var selectedGitThreadIDs: Set<String> = []
    var modelSettingsStatus: CompatibilityStatus = .warning
    var composerCheckResults: [CompatibilityCheck] = []
    private(set) var composerCheckRequests: [Set<String>] = []
    var codexIsRunning: Bool
    let codexLaunchDate: Date? = nil
    var maintainsDashboard: Bool
    let reviewLoopThreadIDs: Set<String>
    private let compatibilityChecks: [CompatibilityCheck]
    var synchronizationError: Error?
    var restartError: Error?
    private let onRestart: (() -> Void)?
    private let accountPopoverActionWaitResult: AccountPopoverActionPollResult
    private(set) var accountPopoverPollCount = 0
    private(set) var restartCallCount = 0
    private(set) var synchronizeCallCount = 0
    private(set) var lastSynchronizedSnapshot: DashboardSnapshot?
    private(set) var accountPopoverSynchronizationCount = 0
    private(set) var completedAccountRequestIDs: [String] = []
    private(set) var lastAccountPopoverSnapshot: AccountPopoverSnapshot?
    private(set) var openedThreadIDs: [String] = []
    var speechInputIsActive = false
    var onPromptLibraryFlush: (() async throws -> Void)?

    init(
        codexIsRunning: Bool = false,
        maintainsDashboard: Bool = false,
        reviewLoopThreadIDs: Set<String> = [],
        compatibilityChecks: [CompatibilityCheck] = [],
        synchronizationError: Error? = nil,
        restartError: Error? = nil,
        accountPopoverActionWaitResult: AccountPopoverActionPollResult = .unavailable,
        onRestart: (() -> Void)? = nil
    ) {
        self.codexIsRunning = codexIsRunning
        self.maintainsDashboard = maintainsDashboard
        self.reviewLoopThreadIDs = reviewLoopThreadIDs
        self.compatibilityChecks = compatibilityChecks
        self.synchronizationError = synchronizationError
        self.restartError = restartError
        self.accountPopoverActionWaitResult = accountPopoverActionWaitResult
        self.onRestart = onRestart
    }

    var targetsAreAvailable = true
    private(set) var rendererTargetRefreshes: [Bool] = []
    func rendererTargets(forceRefresh: Bool) async -> [DevToolsTarget] {
        rendererTargetRefreshes.append(forceRefresh)
        guard targetsAreAvailable, maintainsDashboard else { return [] }
        return [DevToolsTarget(
            id: "main",
            type: "page",
            url: "app://-/index.html",
            webSocketURL: "ws://127.0.0.1/main"
        )]
    }
    func useStoredPromptLibraryOnNextSync() {}
    func flushPromptLibrary() async throws {
        if let synchronizationError { throw synchronizationError }
        try await onPromptLibraryFlush?()
    }
    var onWaitForReviewOperations: (() async -> Void)?
    func waitForReviewOperations() async { await onWaitForReviewOperations?() }
    func prepareForRestart() {}
    private(set) var restartActivations: [Bool] = []
    func restartCodex(activate: Bool, beforeLaunch: (() async throws -> Void)?) async throws -> [DevToolsTarget] {
        restartCallCount += 1
        restartActivations.append(activate)
        try await beforeLaunch?()
        onRestart?()
        if let restartError { throw restartError }
        return []
    }
    func synchronizeDashboard(
        with snapshot: DashboardSnapshot,
        on targets: [DevToolsTarget],
        forceRemount: Bool
    ) async throws {
        synchronizeCallCount += 1
        lastSynchronizedSnapshot = snapshot
        if let synchronizationError { throw synchronizationError }
    }
    func disableIntegration() async throws -> DashboardDisableOutcome { .rendererUnavailable }
    func openChatOverview() async {}
    func openThread(_ threadID: String) async { openedThreadIDs.append(threadID) }
    func hasActiveSpeechInput() async -> Bool { speechInputIsActive }
    func pollAccountPopoverAction() async -> AccountPopoverActionPollResult {
        accountPopoverPollCount += 1
        return accountPopoverActionWaitResult
    }
    func synchronizeAccountPopover(_ snapshot: AccountPopoverSnapshot) async {
        accountPopoverSynchronizationCount += 1
        lastAccountPopoverSnapshot = snapshot
    }

    func completeAccountPopoverAction(_ action: AccountPopoverAction, snapshot: AccountPopoverSnapshot) async {
        completedAccountRequestIDs.append(action.requestID)
        lastAccountPopoverSnapshot = snapshot
    }

    func rendererCompatibilityChecks() async -> [CompatibilityCheck] {
        compatibilityChecks.filter { check in !gitControlsCompatibilityChecks.contains { $0.id == check.id } }
            + gitControlsCompatibilityChecks
    }

    func checkComposer(in target: DevToolsTarget, ids: Set<String>) async -> [CompatibilityCheck] {
        composerCheckRequests.append(ids)
        let modelSettings = CompatibilityCheck(
            id: RendererCompatibilityChecker.modelSettingsID,
            title: "Model settings controls",
            status: modelSettingsStatus,
            detail: "Live probe result"
        )
        return (composerCheckResults + [modelSettings]).filter { ids.contains($0.id) }
    }
}

@MainActor
extension XCTestCase {
    func makeAppCoordinator(
        catalogProvider: any ThreadCatalogProviding = StubCatalogProvider(
            catalog: ThreadCatalog(threads: [], totalThreadCount: 0)
        ),
        projectGitStatusProvider: any ProjectGitStatusProviding = StubProjectGitStatusProvider(),
        unreadThreadIDProvider: any UnreadThreadIDProviding = StubUnreadIDProvider(
            unreadThreadIDs: []
        ),
        compatibilityChecker: any LocalCompatibilityChecking = StubCompatibilityChecker(checks: []),
        userDefaults: UserDefaults = UserDefaults(suiteName: UUID().uuidString)!,
        observeFileChanges: Bool = true,
        installedCodexVersion: @escaping () -> String? = { nil },
        codexForegrounder: any CodexForegrounding = RecordingCodexForegrounder(),
        keyboardActivityDetector: any KeyboardActivityDetecting = StubKeyboardActivityDetector(),
        promptLibraryStore: PromptLibraryFileStore = PromptLibraryFileStore(),
        accountManager: CodexAccountManager? = nil,
        accountUsageProvider: any AccountUsageProviding = StubAccountUsageProvider(),
        accountUsageCacheStore: (any UsageCaching)? = nil,
        compatibilityIssueNotifier: any CompatibilityIssueNotifying = RecordingCompatibilityIssueNotifier(),
        desktopUsageNotifier: any DesktopUsageNotifying = NoopDesktopUsageNotifier(),
        phoneUsageNotifier: any PhoneUsageNotifying = NoopPhoneUsageNotifier(),
        runtimeFactory: (PromptLibraryFileStore) throws -> any DashboardRuntime = { _ in StubDashboardRuntime() }
    ) -> AppCoordinator {
        let accountDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCoordinatorAccounts-\(UUID().uuidString)")
        let isolatedAccountManager = accountManager ?? CodexAccountManager(
            metadataURL: accountDirectory.appendingPathComponent("accounts.json"),
            authenticationURL: accountDirectory.appendingPathComponent("auth.json"),
            vault: CoordinatorMemoryCredentialVault()
        )
        let coordinator = AppCoordinator(
            catalogProvider: catalogProvider,
            projectGitStatusProvider: projectGitStatusProvider,
            unreadThreadIDProvider: unreadThreadIDProvider,
            compatibilityChecker: compatibilityChecker,
            userDefaults: userDefaults,
            observeFileChanges: observeFileChanges,
            installedCodexVersion: installedCodexVersion,
            codexForegrounder: codexForegrounder,
            keyboardActivityDetector: keyboardActivityDetector,
            promptLibraryStore: promptLibraryStore,
            accountManager: isolatedAccountManager,
            accountUsageProvider: accountUsageProvider,
            accountUsageCacheStore: accountUsageCacheStore,
            compatibilityIssueNotifier: compatibilityIssueNotifier,
            desktopUsageNotifier: desktopUsageNotifier,
            phoneUsageNotifier: phoneUsageNotifier,
            runtimeFactory: runtimeFactory
        )
        addTeardownBlock {
            await MainActor.run { coordinator.stopMonitoring() }
            try? FileManager.default.removeItem(at: accountDirectory)
        }
        return coordinator
    }
}

@MainActor
final class RecordingCompatibilityIssueNotifier: CompatibilityIssueNotifying {
    private(set) var reports: [CompatibilityReport] = []

    func notify(report: CompatibilityReport) async {
        reports.append(report)
    }
}
