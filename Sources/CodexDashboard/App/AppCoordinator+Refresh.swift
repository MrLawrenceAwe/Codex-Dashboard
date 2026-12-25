import Foundation

extension AppCoordinator {
    func synchronizeRuntime() async {
        do {
            if let activity = try await refreshThreadState() {
                await handleThreadActivity(activity)
            }
        } catch {
            catalogWarning = "Thread data could not be refreshed. Showing the last successful snapshot. \(error.localizedDescription)"
            refreshThreadDataWarning()
        }

        guard !Task.isCancelled, !isPerformingAction, let dashboardRuntime else { return }
        let codexIsRunning = dashboardRuntime.codexIsRunning
        let targets = await dashboardRuntime.rendererTargets(forceRefresh: false)
        updatePublished(\.rendererTargetCount, to: targets.count)
        guard !Task.isCancelled, !isPerformingAction else { return }

        if compatibilityWasTriggeredByUpdate && isCheckingCompatibility {
            updatePublished(
                \.connectionState,
                to: targets.isEmpty ? .codexRunningWithoutRenderer : .rendererAvailable
            )
            return
        }
        if let compatibilityReport, compatibilityReport.blockingCount > 0 {
            updatePublished(
                \.connectionState,
                to: targets.isEmpty ? .codexRunningWithoutRenderer : .rendererAvailable
            )
            updatePublished(\.connectionError, to: Self.incompatibleContractMessage)
            return
        }
        if dashboardRuntime.maintainsDashboard, let target = targets.first {
            do {
                try await publishSnapshot(to: targets, using: dashboardRuntime)
                guard !Task.isCancelled, !isPerformingAction, dashboardRuntime.maintainsDashboard else { return }
                await retryComposerChecks(using: dashboardRuntime, in: target)
                guard !Task.isCancelled, !isPerformingAction, dashboardRuntime.maintainsDashboard else { return }
                await recordSuccessfulDashboardMount()
            } catch {
                guard !Task.isCancelled, dashboardRuntime.maintainsDashboard else { return }
                setFailure(
                    error,
                    lastKnownState: connectionState.dashboardIsMounted ? .dashboardMounted : .rendererAvailable
                )
            }
            return
        }
        updatePublished(
            \.connectionState,
            to: !targets.isEmpty
                ? .rendererAvailable
                : (codexIsRunning ? .codexRunningWithoutRenderer : .codexClosed)
        )
        updatePublished(\.connectionError, to: nil)
    }

    func refreshUnreadState() async {
        guard !isPerformingAction else { return }
        let generation = refreshGeneration
        let refresh = await threadSnapshotService.updateUnreadState()
        guard !isPerformingAction, generation == refreshGeneration else { return }
        unreadStateWarning = refresh.warning
        refreshThreadDataWarning()
        guard let unreadThreadIDs = refresh.unreadThreadIDs else { return }
        applyThreadSnapshot(threads.map { thread in
            var updatedThread = thread
            updatedThread.isUnread = unreadThreadIDs.contains(updatedThread.id)
            return updatedThread
        })
        // A newly unread chat may be outside the loaded history. Include it now
        // rather than waiting for the next catalog poll.
        let loadedIDs = Set(threads.map(\.id))
        if !unreadThreadIDs.isSubset(of: loadedIDs) {
            await synchronizeDashboard()
        } else {
            await publishSnapshotIfMaintained()
        }
    }

    func refreshAfterActivation() async {
        await refreshUnreadState()
        await synchronizeDashboard()
        await refreshAccountUsage()
        if !refreshScheduler.isFileChangeMonitoringConfigured {
            await updateProjectGitStatuses()
        }
    }

    func updateProjectGitStatuses(
        projectPaths: Set<String>? = nil
    ) async {
        guard !isPerformingAction else { return }
        if threads.isEmpty && savedProjectNames.isEmpty { await synchronizeDashboard() }
        let generation = refreshGeneration
        guard let statusByProjectPath = await threadSnapshotService.updateProjectGitStatuses(
            in: threads, projectPaths: projectPaths
        ) else { return }
        guard !isPerformingAction, generation == refreshGeneration else { return }
        for (path, status) in statusByProjectPath where savedProjectNames[path] != nil {
            savedProjectGitStatuses[path] = status
        }
        applyThreadSnapshot(threads.map { thread in
            var updatedThread = thread
            if let status = statusByProjectPath[updatedThread.projectGroupPath ?? ""] {
                updatedThread.projectGitStatus = status
            }
            return updatedThread
        })
        await publishSnapshotIfMaintained()
    }

    func refreshThreadState() async throws -> ThreadActivityObservation? {
        let snapshot = try await threadSnapshotService.loadSnapshot(
            codexLaunchDate: dashboardRuntime?.codexLaunchDate,
            selectedGitThreadIDs: dashboardRuntime?.selectedGitThreadIDs ?? []
        )
        guard !Task.isCancelled else { return nil }
        let newPaths = Set(snapshot.catalog.savedProjectNames.keys).subtracting(savedProjectNames.keys)
        savedProjectNames = snapshot.catalog.savedProjectNames
        blockedProjectPaths = snapshot.catalog.blockedProjectPaths
        savedProjectGitStatuses = savedProjectGitStatuses.filter { savedProjectNames[$0.key] != nil }
        savedProjectGitStatuses.merge(snapshot.savedProjectGitStatuses) { current, _ in current }
        let activity = observeThreadActivity(in: snapshot.catalog.threads)
        applyThreadSnapshot(
            snapshot.catalog.threads,
            totalCount: snapshot.catalog.totalThreadCount,
            refreshedAt: .now
        )
        catalogWarning = nil
        unreadStateWarning = snapshot.unreadStateWarning
        refreshThreadDataWarning()
        if !newPaths.isEmpty {
            Task { @MainActor [weak self] in
                await self?.updateProjectGitStatuses(projectPaths: newPaths)
            }
        }
        return activity
    }

    func handleThreadActivity(_ activity: ThreadActivityObservation) async {
        if activity.completion.hasCompletion {
            Task { await self.refreshAccountUsage() }
        }
        if automaticallyOpenQuestionChats, let threadID = activity.questionThreadIDToOpen {
            await automaticallyOpenThreadIfInputIsIdle(threadID)
            return
        }
        if automaticallyOpenCompletedChats, let threadID = activity.completion.threadIDToOpen {
            await automaticallyOpenThreadIfInputIsIdle(threadID)
        }
    }

    private func automaticallyOpenThreadIfInputIsIdle(_ threadID: String) async {
        guard !keyboardActivityDetector.hasRecentKeyboardActivity,
              await dashboardRuntime?.hasActiveSpeechInput() != true,
              !Task.isCancelled,
              !keyboardActivityDetector.hasRecentKeyboardActivity else { return }
        codexForegrounder.foregroundCodex()
        await dashboardRuntime?.openThread(threadID)
    }

    func publishSnapshotIfMaintained() async {
        guard !Task.isCancelled, !isPerformingAction, let dashboardRuntime, dashboardRuntime.maintainsDashboard else { return }
        let targets = await dashboardRuntime.rendererTargets(forceRefresh: false)
        guard !Task.isCancelled, !isPerformingAction, !targets.isEmpty else { return }
        try? await publishSnapshot(to: targets, using: dashboardRuntime)
    }

    func retryDashboardMount(using runtime: any DashboardRuntime) async -> Bool {
        let targets = await runtime.rendererTargets(forceRefresh: true)
        guard !Task.isCancelled else { return false }
        updatePublished(\.rendererTargetCount, to: targets.count)
        guard !targets.isEmpty else { return false }

        do {
            try await publishSnapshot(to: targets, using: runtime)
            return !Task.isCancelled
        } catch {
            if !Task.isCancelled {
                setFailure(
                    error,
                    lastKnownState: connectionState.dashboardIsMounted ? .dashboardMounted : .rendererAvailable
                )
            }
            return false
        }
    }

    private func publishSnapshot(
        to targets: [DevToolsTarget],
        using runtime: any DashboardRuntime
    ) async throws {
        try await runtime.synchronizeDashboard(
            with: dashboardSnapshotPayload(), on: targets, forceRemount: false
        )
        let updatedChecks = runtime.gitControlsCompatibilityChecks
        if !updatedChecks.isEmpty {
            let checks = (compatibilityReport?.checks ?? []).filter { !GitControlsBridge.checkIDs.contains($0.id) }
            updatePublished(\.compatibilityReport, to: CompatibilityReport(checks: checks + updatedChecks))
        }
    }

    private func refreshThreadDataWarning() {
        let warnings = [catalogWarning, unreadStateWarning].compactMap { $0 }
        let warning = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
        updatePublished(\.threadDataWarning, to: warning)
    }

    var connectionSummary: String {
        let runningCount = threads.count { $0.runState == .running }
        return "\(runningCount) running · \(totalThreadCount) available chats"
    }
}
