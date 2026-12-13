import Foundation

extension AppCoordinator {
    func checkCompatibility() async {
        if let compatibilityCheckTask {
            await compatibilityCheckTask.value
            return
        }
        isCheckingCompatibility = true
        let task = Task { await performCompatibilityCheck() }
        compatibilityCheckTask = task
        defer {
            compatibilityCheckTask = nil
            isCheckingCompatibility = false
        }
        await task.value
    }

    func retryComposerChecks(using runtime: any DashboardRuntime, in target: DevToolsTarget) async {
        guard !isCheckingCompatibility, !keyboardActivityDetector.hasRecentKeyboardActivity,
              let previousChecks = compatibilityReport?.checks else { return }
        let retryIDs = Set(previousChecks.filter {
            RendererCompatibilityChecker.composerCheckIDs.contains($0.id)
                && ($0.status == .pending || $0.status == .warning || $0.status == .unavailable)
        }.map(\.id))
        guard !retryIDs.isEmpty else { return }

        let now = ContinuousClock.now
        if let nextComposerCheckRetry, now < nextComposerCheckRetry { return }
        // The model probe may briefly open the picker. Throttle retries across catalog refreshes.
        nextComposerCheckRetry = now + .seconds(30)
        let fullCheckDate = lastCompatibilityCheck
        let results = await runtime.checkComposer(in: target, ids: retryIDs)
        guard !Task.isCancelled, !isPerformingAction, runtime.maintainsDashboard,
              !isCheckingCompatibility, lastCompatibilityCheck == fullCheckDate,
              let checks = compatibilityReport?.checks
        else { return }

        let updatedChecks = checks.map { previous in
            guard let result = results.first(where: { $0.id == previous.id }),
                  result.status != previous.status,
                  result.status == .compatible || previous.status == .pending
            else { return previous }
            return result
        }
        updatePublished(\.compatibilityReport, to: CompatibilityReport(checks: updatedChecks))
    }

    private func performCompatibilityCheck() async {
        let report = await compatibilityMonitor.check(runtime: dashboardRuntime)
        nextComposerCheckRetry = nil
        compatibilityReport = report
        lastCompatibilityCheck = .now

        guard compatibilityWasTriggeredByUpdate,
              !didNotifyAboutDetectedUpdate,
              report.blockingCount > 0 || report.nonBlockingAttentionCount > 0
        else { return }
        didNotifyAboutDetectedUpdate = true
        await compatibilityIssueNotifier.notify(report: report)
    }
}
