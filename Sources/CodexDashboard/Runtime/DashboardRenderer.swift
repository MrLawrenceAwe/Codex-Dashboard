import Foundation

@MainActor
final class DashboardRenderer {
    private struct PendingSynchronization {
        var snapshot: DashboardSnapshot
        var targets: [DevToolsTarget]
        var forceRemount: Bool
        var waiters: [CheckedContinuation<Void, any Error>]
    }

    private let devTools: any DevToolsServing
    private let injectionBundle: InjectionBundle
    private let rendererContractSource: String
    private let compatibilityChecker: RendererCompatibilityChecker
    private let reviewLoopBridge: ReviewLoopBridge?
    private let accountPopoverBridge: AccountPopoverBridge
    private let promptLibraryBridge: PromptLibraryBridge?
    private var mountedTargetIDs: Set<String> = []
    private var lastSnapshot: DashboardSnapshot?
    private var requiresFullThreadSnapshot = false
    private var synchronizationWaiters: [CheckedContinuation<Void, Never>] = []
    private var synchronizationInProgress = false
    private var pendingSynchronization: PendingSynchronization?
    private var lastHealthCheckByTargetID: [String: Date] = [:]
    private var cachedTargets: [DevToolsTarget] = []
    private var lastTargetRefresh: Date?
    private var lastPromptLibrarySynchronization: Date?
    private let healthCheckInterval: TimeInterval
    private let promptLibrarySynchronizationInterval: TimeInterval
    private let now: () -> Date

    private(set) var gitControlsCompatibilityChecks: [CompatibilityCheck] = []
    private(set) var selectedGitThreadIDs: Set<String> = []
    private(set) var maintainsDashboard = true
    var reviewLoopThreadIDs: Set<String> { reviewLoopBridge?.threadIDs ?? [] }

    init(
        devTools: any DevToolsServing = DevToolsClient(),
        injectionBundle: InjectionBundle? = nil,
        promptLibraryStore: PromptLibraryFileStore? = nil,
        reviewLoopStore: (any ReviewLoopStoring)? = nil,
        reviewStateDatabaseURL: URL = CodexConfiguration.stateDatabaseURL,
        healthCheckInterval: TimeInterval = 30,
        promptLibrarySynchronizationInterval: TimeInterval = 10,
        now: @escaping () -> Date = Date.init
    ) throws {
        self.devTools = devTools
        accountPopoverBridge = AccountPopoverBridge(devTools: devTools)
        self.injectionBundle = try injectionBundle ?? InjectionBundle.load()
        promptLibraryBridge = promptLibraryStore.map {
            PromptLibraryBridge(devTools: devTools, store: $0)
        }
        reviewLoopBridge = reviewLoopStore.map {
            ReviewLoopBridge(devTools: devTools, store: $0, stateDatabaseURL: reviewStateDatabaseURL)
        }
        self.healthCheckInterval = healthCheckInterval
        self.promptLibrarySynchronizationInterval = promptLibrarySynchronizationInterval
        self.now = now
        rendererContractSource = try InjectionBundle.loadRendererContractSource()
        compatibilityChecker = RendererCompatibilityChecker(
            devTools: devTools,
            contractSource: rendererContractSource
        )
    }

    func disconnect() async {
        clearMountState()
        await devTools.disconnect()
    }

    func targets(forceRefresh: Bool = false) async -> [DevToolsTarget] {
        if
            !forceRefresh,
            let lastTargetRefresh,
            now().timeIntervalSince(lastTargetRefresh) < healthCheckInterval
        {
            return cachedTargets
        }
        let targets = await devTools.mainRendererTargets()
        cachedTargets = targets
        lastTargetRefresh = now()
        return targets
    }

    func waitForReviewOperations() async {
        await waitForSynchronizationsToFinish()
        await reviewLoopBridge?.waitForOperations()
    }

    func prepareForRestart() {
        maintainsDashboard = true
        clearMountState()
    }

    func synchronize(
        _ snapshot: DashboardSnapshot,
        on targets: [DevToolsTarget],
        forceRemount: Bool = false
    ) async throws {
        if synchronizationInProgress {
            try await withCheckedThrowingContinuation { continuation in
                if var pendingSynchronization {
                    pendingSynchronization.snapshot = snapshot
                    pendingSynchronization.targets = targets
                    pendingSynchronization.forceRemount = pendingSynchronization.forceRemount || forceRemount
                    pendingSynchronization.waiters.append(continuation)
                    self.pendingSynchronization = pendingSynchronization
                } else {
                    pendingSynchronization = PendingSynchronization(
                        snapshot: snapshot,
                        targets: targets,
                        forceRemount: forceRemount,
                        waiters: [continuation]
                    )
                }
            }
            return
        }

        synchronizationInProgress = true
        defer {
            synchronizationInProgress = false
            synchronizationFinished()
        }

        var current = PendingSynchronization(
            snapshot: snapshot,
            targets: targets,
            forceRemount: forceRemount,
            waiters: []
        )
        var initialResult: Result<Void, any Error>?

        while true {
            let result: Result<Void, any Error>
            do {
                try await performSynchronization(
                    current.snapshot,
                    on: current.targets,
                    forceRemount: current.forceRemount
                )
                result = .success(())
            } catch {
                invalidateTargetCache()
                result = .failure(error)
            }

            if initialResult == nil {
                initialResult = result
            }
            for waiter in current.waiters {
                switch result {
                case .success:
                    waiter.resume()
                case .failure(let error):
                    waiter.resume(throwing: error)
                }
            }

            guard let pendingSynchronization else { break }
            self.pendingSynchronization = nil
            current = pendingSynchronization
        }

        try initialResult?.get()
    }

    private func performSynchronization(
        _ snapshot: DashboardSnapshot,
        on targets: [DevToolsTarget],
        forceRemount: Bool
    ) async throws {
        try Task.checkCancellation()

        let targetIDs = Set(targets.map(\.id))
        let snapshotChanged = snapshot != lastSnapshot || targetIDs != mountedTargetIDs
        var newlyMountedTargets: [DevToolsTarget] = []
        var previouslyHealthyTargets: [DevToolsTarget] = []

        for target in targets {
            try Task.checkCancellation()
            guard maintainsDashboard else { return }
            let canCheckHealth = !forceRemount && mountedTargetIDs.contains(target.id)
            let isHealthy: Bool
            if canCheckHealth && !snapshotChanged && !healthCheckIsDue(for: target.id) {
                isHealthy = true
            } else if canCheckHealth {
                isHealthy = (try? await devTools.evaluateBoolean(
                    injectionBundle.healthCheckExpression,
                    in: target
                )) == true
                lastHealthCheckByTargetID[target.id] = isHealthy ? now() : nil
            } else {
                isHealthy = false
            }
            guard !Task.isCancelled, maintainsDashboard else { return }
            if !isHealthy {
                guard try await devTools.evaluateBoolean(injectionBundle.mountExpression, in: target) else {
                    throw DashboardError.mountFailed(
                        "The dashboard injection did not mount in the Codex renderer."
                    )
                }
                guard !Task.isCancelled, maintainsDashboard else { return }
                newlyMountedTargets.append(target)
                lastHealthCheckByTargetID[target.id] = now()
            } else {
                previouslyHealthyTargets.append(target)
            }
        }

        guard !Task.isCancelled, maintainsDashboard else { return }
        let didMountAnyTarget = !newlyMountedTargets.isEmpty
        if didMountAnyTarget || promptLibrarySynchronizationIsDue() {
            try await promptLibraryBridge?.synchronize(
                targets: targets,
                previouslyHealthyTargets: previouslyHealthyTargets,
                didMountAnyTarget: didMountAnyTarget
            )
            lastPromptLibrarySynchronization = now()
        }
        let accountPopoverChanged = snapshot.accountPopover != lastSnapshot?.accountPopover
        if !targets.isEmpty {
            let previousThreads = requiresFullThreadSnapshot ? nil : lastSnapshot?.threads
            let fullSnapshotTargets = previousThreads == nil ? targets : newlyMountedTargets
            if !fullSnapshotTargets.isEmpty {
                requiresFullThreadSnapshot = true
                try await deliver(RendererScript.deliverThreads(snapshot.threads), to: fullSnapshotTargets, subject: "thread data")
            }
            if let previousThreads, snapshot.threads != previousThreads, !previouslyHealthyTargets.isEmpty {
                // A failed delivery may already have updated some windows. Repair
                // them with a full snapshot before computing another delta.
                requiresFullThreadSnapshot = true
                let expression = try RendererScript.deliverThreadChanges(snapshot.threads, since: previousThreads)
                try await deliver(expression, to: previouslyHealthyTargets, subject: "thread changes")
            }
        }
        if snapshot.projects != (lastSnapshot?.projects ?? []) || (didMountAnyTarget && !snapshot.projects.isEmpty) {
            try await deliver(RendererScript.deliverProjects(snapshot.projects), to: targets, subject: "project Git status")
        }
        if didMountAnyTarget || accountPopoverChanged {
            try await deliverAccountPopover(snapshot.accountPopover, to: targets)
        }
        if didMountAnyTarget || snapshotChanged {
            guard !Task.isCancelled, maintainsDashboard else { return }
            lastSnapshot = snapshot
        }
        if !targets.isEmpty { requiresFullThreadSnapshot = false }
        try await reviewLoopBridge?.synchronize(targets: targets, threads: snapshot.threads)
        let gitControls = await GitControlsBridge(devTools: devTools).synchronize(in: targets)
        gitControlsCompatibilityChecks = gitControls.checks
        selectedGitThreadIDs = gitControls.selectedThreadIDs
        mountedTargetIDs = targetIDs
        lastHealthCheckByTargetID = lastHealthCheckByTargetID.filter { targetIDs.contains($0.key) }
    }

    func disable() async throws -> DashboardDisableOutcome {
        let wasMaintainingDashboard = maintainsDashboard
        maintainsDashboard = false
        await waitForSynchronizationsToFinish()
        await waitForReviewOperations()

        do {
            let targets = await targets(forceRefresh: true)
            guard !targets.isEmpty else {
                clearMountState()
                return .rendererUnavailable
            }

            for target in targets {
                let disabled = try await devTools.evaluateBoolean(RendererScript.destroy, in: target)
                guard disabled else {
                    throw DashboardError.disableFailed("The renderer still reports an active dashboard.")
                }
            }
            clearMountState()
            return .disabled
        } catch {
            maintainsDashboard = wasMaintainingDashboard
            throw error
        }
    }

    func openChatOverview() async {
        for target in await targets(forceRefresh: true) {
            _ = try? await devTools.evaluateBoolean(RendererScript.openChatOverview, in: target)
        }
    }

    func hasActiveSpeechInput() async -> Bool {
        for target in await targets(forceRefresh: true) {
            // If a renderer cannot be inspected, avoid automatic focus changes.
            do {
                if try await devTools.evaluateBoolean(RendererScript.hasActiveSpeechInput(contractSource: rendererContractSource), in: target) {
                    return true
                }
            } catch {
                return true
            }
        }
        return false
    }

    func openThread(_ threadID: String) async {
        guard let expression = RendererScript.openThread(threadID) else { return }
        for target in await targets(forceRefresh: true) {
            _ = try? await devTools.evaluateBoolean(expression, in: target)
        }
    }

    func pollAccountPopoverAction() async -> AccountPopoverActionPollResult {
        guard maintainsDashboard else { return .unavailable }
        let result = await accountPopoverBridge.poll(in: await targets(), isEnabled: { maintainsDashboard })
        if result == .unavailable {
            // Rediscover closed/replaced windows on the next poll.
            lastTargetRefresh = nil
        }
        return result
    }

    func synchronizeAccountPopover(_ snapshot: AccountPopoverSnapshot) async {
        let targets = await targets()
        guard !targets.isEmpty else { return }
        try? await deliverAccountPopover(snapshot, to: targets)
    }

    func completeAccountPopoverAction(_ action: AccountPopoverAction, snapshot: AccountPopoverSnapshot) async {
        await accountPopoverBridge.complete(action, snapshot: snapshot, targets: { await targets() })
    }

    func useStoredPromptLibraryOnNextSync() {
        promptLibraryBridge?.useStoredLibrary()
        lastPromptLibrarySynchronization = nil
    }

    func flushPromptLibrary() async throws {
        await waitForSynchronizationsToFinish()
        guard let promptLibraryBridge else {
            throw DashboardError.synchronizationFailed("Prompt library storage is unavailable.")
        }
        let targets = await targets(forceRefresh: true)
        try await promptLibraryBridge.synchronize(
            targets: targets,
            previouslyHealthyTargets: targets.filter { mountedTargetIDs.contains($0.id) },
            didMountAnyTarget: false,
            requiresRendererRead: true
        )
        lastPromptLibrarySynchronization = now()
    }

    func checkGitToolbar() async -> CompatibilityCheck? {
        let targets = await targets(forceRefresh: true)
        guard maintainsDashboard, !targets.isEmpty else { return nil }
        let observation = await GitControlsBridge(devTools: devTools).synchronize(in: targets)
        return observation.checks.first { $0.id == GitControlsBridge.toolbarID }
    }

    func compatibilityChecks() async -> [CompatibilityCheck] {
        await compatibilityChecker.check(hasThreads: lastSnapshot.map { !$0.threads.isEmpty } ?? true)
    }

    func checkComposer(in target: DevToolsTarget, ids: Set<String>) async -> [CompatibilityCheck] {
        await compatibilityChecker.checkComposer(in: target, ids: ids)
    }

    private func deliverAccountPopover(
        _ snapshot: AccountPopoverSnapshot?,
        to targets: [DevToolsTarget]
    ) async throws {
        try await deliver(RendererScript.deliverAccountPopover(snapshot), to: targets, subject: "account data")
    }

    private func deliver(_ expression: String, to targets: [DevToolsTarget], subject: String) async throws {
        for target in targets {
            guard try await devTools.evaluateBoolean(expression, in: target) else {
                throw DashboardError.synchronizationFailed(
                    "The dashboard was unavailable while \(subject) was being delivered."
                )
            }
        }
    }

    private func clearMountState() {
        gitControlsCompatibilityChecks = []
        selectedGitThreadIDs = []
        mountedTargetIDs = []
        lastSnapshot = nil
        requiresFullThreadSnapshot = false
        promptLibraryBridge?.reset()
        lastPromptLibrarySynchronization = nil
        lastHealthCheckByTargetID = [:]
        invalidateTargetCache()
    }

    private func invalidateTargetCache() {
        cachedTargets = []
        lastTargetRefresh = nil
    }

    private func healthCheckIsDue(for targetID: String) -> Bool {
        guard let lastHealthCheck = lastHealthCheckByTargetID[targetID] else { return true }
        return now().timeIntervalSince(lastHealthCheck) >= healthCheckInterval
    }

    private func promptLibrarySynchronizationIsDue() -> Bool {
        guard let lastPromptLibrarySynchronization else { return true }
        return now().timeIntervalSince(lastPromptLibrarySynchronization)
            >= promptLibrarySynchronizationInterval
    }

    private func synchronizationFinished() {
        let waiters = synchronizationWaiters
        synchronizationWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func waitForSynchronizationsToFinish() async {
        guard synchronizationInProgress else { return }
        await withCheckedContinuation { continuation in
            synchronizationWaiters.append(continuation)
        }
    }
}
