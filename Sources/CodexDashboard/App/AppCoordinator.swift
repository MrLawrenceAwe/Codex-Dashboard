import AppKit
import Combine
import Foundation

@MainActor
final class AppCoordinator: ObservableObject {
    // Keep the persisted key so a rename does not reset the saved preference.
    static let automaticallyOpenCompletedChatsKey = "foregroundOnTaskCompletion"
    static let automaticallyOpenQuestionChatsKey = "automaticallyOpenQuestionChats"
    private static let maximumLiveMonitoredProjectCount = 60
    @Published var connectionState: DashboardConnectionState = .checking
    @Published var connectionError: String?
    @Published var connectionNotice: String?
    @Published var isPerformingAction = false
    @Published var threadDataWarning: String?
    @Published var threads: [ThreadSummary] = []
    var blockedProjectPaths: Set<String> = []
    var savedProjectNames: [String: String] = [:]
    var savedProjectGitStatuses: [String: ProjectGitStatus] = [:]
    @Published var totalThreadCount = 0
    @Published var compatibilityReport: CompatibilityReport?
    @Published var isCheckingCompatibility = false
    var lastSuccessfulRefresh: Date?
    @Published var lastCompatibilityCheck: Date?
    @Published var lastErrorDate: Date?
    @Published var rendererTargetCount = 0
    @Published var compatibilityWasTriggeredByUpdate = false
    @Published var promptLibraryStatusMessage: String?
    @Published var phoneNotificationStatusMessage: String?
    @Published var automaticallyOpenCompletedChats: Bool {
        didSet { userDefaults.set(automaticallyOpenCompletedChats, forKey: Self.automaticallyOpenCompletedChatsKey) }
    }

    @Published var automaticallyOpenQuestionChats: Bool {
        didSet { userDefaults.set(automaticallyOpenQuestionChats, forKey: Self.automaticallyOpenQuestionChatsKey) }
    }

    let threadSnapshotService: ThreadSnapshotService
    let compatibilityMonitor: CompatibilityMonitor
    let refreshScheduler: RefreshScheduler
    let accountPopoverActionPoller = AccountPopoverActionPoller()
    private let userDefaults: UserDefaults
    let codexForegrounder: any CodexForegrounding
    let keyboardActivityDetector: any KeyboardActivityDetecting
    let promptLibraryStore: PromptLibraryFileStore
    let accountWindows = AccountWindowLauncher()
    let accounts: AccountCoordinator
    let notificationUsageRefresher: NotificationUsageRefresher
    let compatibilityIssueNotifier: any CompatibilityIssueNotifying
    let desktopUsageNotifier: any DesktopUsageNotifying
    let phoneUsageNotifier: any PhoneUsageNotifying
    let synchronizationCoalescer = SynchronizationCoalescer()
    var compatibilityCheckTask: Task<Void, Never>?
    var nextComposerCheckRetry: ContinuousClock.Instant?
    private(set) var dashboardRuntime: (any DashboardRuntime)?
    var refreshGeneration = 0
    var automaticRestartAttempts = 0
    var catalogWarning: String?
    var unreadStateWarning: String?
    private var activationObserver: NSObjectProtocol?
    private var codexActivationObserver: NSObjectProtocol?
    private var accountStateObserver: AnyCancellable?
    private var threadQuestionTracker = ThreadQuestionTracker()
    private var threadCompletionTracker = ThreadCompletionTracker()
    var didNotifyAboutDetectedUpdate = false
    var statusPresentation: (title: String, detail: String) {
        connectionState.presentation(
            hasError: connectionError != nil,
            mountedSummary: connectionSummary
        )
    }

    var dashboardActions: DashboardActionPresentation {
        DashboardActionPresentation(
            connectionState: connectionState,
            isPerformingAction: isPerformingAction,
            isCheckingCompatibility: isCheckingCompatibility
        )
    }

    init(
        catalogProvider: any ThreadCatalogProviding = CodexThreadCatalogProvider(),
        projectGitStatusProvider: any ProjectGitStatusProviding = ProjectGitStatusProvider(),
        unreadThreadIDProvider: any UnreadThreadIDProviding = CodexUnreadThreadIDProvider(),
        compatibilityChecker: any LocalCompatibilityChecking = LocalCodexCompatibilityChecker(),
        userDefaults: UserDefaults = .standard,
        observeFileChanges: Bool = true,
        codexHome: URL = CodexConfiguration.codexDirectory,
        pollInactiveAccountUsage: Bool = true,
        windowMode: AccountWindowMode = .main,
        installedCodexVersion: @escaping () -> String? = { CodexConfiguration.installedVersion },
        codexForegrounder: any CodexForegrounding = CodexApplicationForegroundController(),
        keyboardActivityDetector: any KeyboardActivityDetecting = SystemKeyboardActivityDetector(),
        promptLibraryStore: PromptLibraryFileStore = PromptLibraryFileStore(),
        accountManager: CodexAccountManager = CodexAccountManager(),
        accountUsageProvider: any AccountUsageProviding = AppServerUsageProvider(),
        accountUsageCacheStore: (any UsageCaching)? = nil,
        compatibilityIssueNotifier: any CompatibilityIssueNotifying = NoopCompatibilityIssueNotifier(),
        desktopUsageNotifier: any DesktopUsageNotifying = NoopDesktopUsageNotifier(),
        phoneUsageNotifier: any PhoneUsageNotifying = NoopPhoneUsageNotifier(),
        runtimeFactory: (PromptLibraryFileStore) throws -> any DashboardRuntime = {
            try CodexDashboardRuntime(promptLibraryStore: $0)
        }
    ) {
        threadSnapshotService = ThreadSnapshotService(
            catalogProvider: catalogProvider,
            projectGitStatusProvider: projectGitStatusProvider,
            unreadThreadIDProvider: unreadThreadIDProvider
        )
        self.userDefaults = userDefaults
        self.codexForegrounder = codexForegrounder
        self.keyboardActivityDetector = keyboardActivityDetector
        self.promptLibraryStore = promptLibraryStore
        self.compatibilityIssueNotifier = compatibilityIssueNotifier
        self.desktopUsageNotifier = desktopUsageNotifier
        self.phoneUsageNotifier = phoneUsageNotifier
        accounts = AccountCoordinator(
            manager: accountManager,
            usageProvider: accountUsageProvider,
            usageCacheStore: accountUsageCacheStore,
            windowMode: windowMode
        )
        notificationUsageRefresher = NotificationUsageRefresher(accounts: accounts)
        automaticallyOpenCompletedChats = userDefaults.object(forKey: Self.automaticallyOpenCompletedChatsKey) as? Bool ?? true
        automaticallyOpenQuestionChats = userDefaults.object(forKey: Self.automaticallyOpenQuestionChatsKey) as? Bool ?? true
        refreshScheduler = RefreshScheduler(observeFileChanges: observeFileChanges, codexHome: codexHome,
                                            pollInactiveAccounts: pollInactiveAccountUsage)
        compatibilityMonitor = CompatibilityMonitor(
            localChecker: compatibilityChecker,
            userDefaults: userDefaults,
            installedVersion: installedCodexVersion
        )
        do {
            dashboardRuntime = try runtimeFactory(promptLibraryStore)
        } catch {
            setFailure(error, lastKnownState: .codexClosed)
        }
        accountStateObserver = accounts.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
    }

    func startMonitoring() {
        ReviewWorkspaceReservations.shared.monitorChats(from: self) { [weak self] in
            guard let self, dashboardRuntime?.codexIsRunning == true else { return [] }
            return threads
        }
        let deadlineUsageRefresh: DeadlineUsageRefreshHandler = { [weak self] accountID in
            await self?.refreshUsageForScheduledNotification(accountID)
        }
        desktopUsageNotifier.setDeadlineUsageRefreshHandler(deadlineUsageRefresh)
        phoneUsageNotifier.setDeadlineUsageRefreshHandler(deadlineUsageRefresh)
        compatibilityWasTriggeredByUpdate = compatibilityMonitor.updateWasDetected
        refreshScheduler.start(
            synchronizeDashboard: { [weak self] in await self?.synchronizeDashboard() },
            updateProjectGitStatuses: { [weak self] paths in
                await self?.updateProjectGitStatuses(projectPaths: paths)
            },
            updateUnreadState: { [weak self] in await self?.refreshUnreadState() },
            refreshAccountUsage: { [weak self] in await self?.refreshAccountUsage() },
            refreshInactiveAccountUsage: {
                [weak self] in await self?.refreshInactiveAccountUsage()
            },
            refreshAccountState: { [weak self] in
                await self?.refreshAccountStateAfterFileChange()
            }
        )
        accountPopoverActionPoller.start { [weak self] in
            await self?.handleAccountPopoverAction() ?? .unavailable
        }
        Task {
            await refreshAccountState()
            await updateAccountUsageNotifications()
        }
        if activationObserver == nil {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in await self?.refreshAfterActivation() }
            }
        }
        if codexActivationObserver == nil {
            codexActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication,
                      application.bundleIdentifier == CodexConfiguration.bundleIdentifier
                else { return }
                Task { @MainActor in await self?.refreshAfterActivation() }
            }
        }
        Task { await checkCompatibility() }
    }

    func disconnectRuntime() async {
        await cancelSynchronization()
        await dashboardRuntime?.disconnect()
    }

    func stopMonitoring() {
        ReviewWorkspaceReservations.shared.stopMonitoringChats(from: self)
        refreshGeneration += 1
        accounts.persistUsageCache(force: true)
        refreshScheduler.stop()
        accountPopoverActionPoller.stop()
        synchronizationCoalescer.cancel()
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        if let codexActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(codexActivationObserver)
            self.codexActivationObserver = nil
        }
    }

    func synchronizeDashboard() async {
        guard !isPerformingAction else { return }
        await synchronizationCoalescer.perform { [weak self] in await self?.synchronizeRuntime() }
        await recoverDashboardIfNeeded()
    }

    func restartCodexAndEnableDashboard() async {
        guard !isPerformingAction else { return }
        automaticRestartAttempts = 0
        await restartCodexAndEnableDashboard(automatically: false)
    }

    func restartCodexAndEnableDashboard(automatically: Bool) async {
        guard !isPerformingAction, let dashboardRuntime else { return }
        // Reserve the action before preflight can suspend. Drain synchronization
        // before checking chats so it cannot launch work after the idle check.
        isPerformingAction = true
        refreshGeneration += 1
        defer { isPerformingAction = false }
        await cancelSynchronization()
        var requiresRemount = !connectionState.dashboardIsMounted
            || connectionError != nil || connectionNotice != nil
        connectionNotice = nil
        guard await checkForIdleChatsBeforeRestart() else { return }
        await checkCompatibility()
        if automatically, requiresRemount, !Task.isCancelled,
           compatibilityReport?.blockingCount ?? 0 == 0,
           dashboardRuntime.codexIsRunning, dashboardRuntime.maintainsDashboard,
           !codexForegrounder.isCodexFrontmost,
           await retryDashboardMount(using: dashboardRuntime) {
            requiresRemount = false
            await checkCompatibility()
            guard !Task.isCancelled else { return }
            await recordSuccessfulDashboardMount()
        }
        guard compatibilityReport?.blockingCount ?? 0 == 0 else {
            connectionError = Self.incompatibleContractMessage
            return
        }
        guard !Task.isCancelled else { return }
        if automatically {
            // Rechecking may clear a stale warning without restarting a healthy mount.
            guard requiresRemount || dashboardHasRestartableCompatibilityWarning else {
                automaticRestartAttempts = 0
                return
            }
            guard dashboardRuntime.codexIsRunning,
                  dashboardRuntime.maintainsDashboard,
                  !codexForegrounder.isCodexFrontmost,
                  await dashboardRuntime.hasActiveSpeechInput() == false,
                  await checkForIdleChatsBeforeRestart(),
                  !codexForegrounder.isCodexFrontmost,
                  !Task.isCancelled else { return }
            automaticRestartAttempts += 1
        }
        dashboardRuntime.prepareForRestart()
        connectionState = .checking
        connectionError = nil
        connectionNotice = nil
        var rendererAvailable = false

        do {
            let targets = try await dashboardRuntime.restartCodex(activate: !automatically)
            rendererAvailable = true
            _ = try await refreshThreadState()
            try await dashboardRuntime.synchronizeDashboard(
                with: dashboardSnapshotPayload(),
                on: targets,
                forceRemount: true
            )
            // Inspect the new renderer, not the checks captured before relaunch.
            await checkCompatibility()
            await recordSuccessfulDashboardMount()
        } catch {
            setFailure(
                error,
                lastKnownState: rendererAvailable ? .rendererAvailable : .codexClosed
            )
        }
    }

    private func checkForIdleChatsBeforeRestart() async -> Bool {
        do {
            _ = try await refreshThreadState()
        } catch {
            connectionError =
                "Codex was not restarted because active chats could not be checked. "
                    + error.localizedDescription
            return false
        }
        guard !Task.isCancelled else { return false }
        guard !threads.contains(where: { $0.runState == .running }) else {
            connectionNotice = "Finish or cancel active Codex chats before restarting."
            return false
        }
        return true
    }

    func disableIntegration() async {
        guard !isPerformingAction, let dashboardRuntime else { return }
        isPerformingAction = true
        refreshGeneration += 1
        defer { isPerformingAction = false }
        await cancelSynchronization()

        do {
            switch try await dashboardRuntime.disableIntegration() {
            case .rendererUnavailable:
                connectionState = dashboardRuntime.codexIsRunning ? .codexRunningWithoutRenderer : .codexClosed
            case .disabled:
                connectionState = .rendererAvailable
            }
            connectionError = nil
        } catch {
            setFailure(error, lastKnownState: .dashboardMounted)
        }
    }

    func openChatOverview() async {
        await dashboardRuntime?.openChatOverview()
    }

    func cancelSynchronization() async {
        await synchronizationCoalescer.cancelAndWait()
        await dashboardRuntime?.waitForReviewOperations()
    }

    func setFailure(_ error: Error, lastKnownState: DashboardConnectionState) {
        updatePublished(\.connectionState, to: lastKnownState)
        if lastKnownState.dashboardIsMounted {
            updatePublished(\.connectionError, to: nil)
            updatePublished(\.connectionNotice, to: error.localizedDescription)
        } else {
            updatePublished(\.connectionNotice, to: nil)
            updatePublished(\.connectionError, to: error.localizedDescription)
        }
        lastErrorDate = .now
    }

    func updatePublished<Value: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<AppCoordinator, Value>,
        to value: Value
    ) {
        guard self[keyPath: keyPath] != value else { return }
        self[keyPath: keyPath] = value
    }

    func applyThreadSnapshot(
        _ updatedThreads: [ThreadSummary],
        totalCount: Int? = nil,
        refreshedAt: Date? = nil,
        newlySavedPaths: Set<String> = []
    ) {
        let previousProjectPaths = Self.liveMonitoredProjectPaths(in: threads)
        let updatedProjectPaths = Self.liveMonitoredProjectPaths(in: updatedThreads)
        let pathsToRefresh = updatedProjectPaths.subtracting(previousProjectPaths).union(newlySavedPaths)
        let freeSlots = max(0, Self.maximumLiveMonitoredProjectCount - updatedProjectPaths.count)
        let additionalPaths = Set(savedProjectNames.keys).subtracting(updatedProjectPaths).sorted().prefix(freeSlots)
        refreshScheduler.updateProjectPaths(updatedProjectPaths.union(additionalPaths))
        if threads != updatedThreads { threads = updatedThreads }
        if let totalCount, totalThreadCount != totalCount { totalThreadCount = totalCount }
        if let refreshedAt { lastSuccessfulRefresh = refreshedAt }
        if !pathsToRefresh.isEmpty {
            Task { @MainActor [weak self] in
                await self?.updateProjectGitStatuses(projectPaths: pathsToRefresh)
            }
        }
    }

    static func liveMonitoredProjectPaths(in threads: [ThreadSummary]) -> Set<String> {
        let prioritizedThreads = threads.sorted { left, right in
            let leftIsPriority = left.runState == .running || left.isUnread
            let rightIsPriority = right.runState == .running || right.isUnread
            if leftIsPriority != rightIsPriority { return leftIsPriority }
            if left.recencyEpochMillis == right.recencyEpochMillis { return left.id < right.id }
            return left.recencyEpochMillis > right.recencyEpochMillis
        }
        var paths: Set<String> = []
        for thread in prioritizedThreads where paths.count < Self.maximumLiveMonitoredProjectCount {
            if let path = thread.projectGroupPath { paths.insert(path) }
        }
        return paths
    }

    func observeThreadActivity(in threads: [ThreadSummary]) -> ThreadActivityObservation {
        let reviewLoopThreadIDs = dashboardRuntime?.reviewLoopThreadIDs ?? []
        let completion = threadCompletionTracker.observeCompletions(
            in: threads,
            excluding: reviewLoopThreadIDs
        )
        let questionThreadIDToOpen = threadQuestionTracker.observeQuestions(
            in: threads, excluding: reviewLoopThreadIDs
        )
        return ThreadActivityObservation(completion: completion, questionThreadIDToOpen: questionThreadIDToOpen)
    }

    static let incompatibleContractMessage =
        "The dashboard was not mounted because a required Codex contract is incompatible. Review Compatibility details."

}
