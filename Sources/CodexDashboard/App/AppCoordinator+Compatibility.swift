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

    func retryModelSettingsWarning(using runtime: any DashboardRuntime, in target: DevToolsTarget) async {
        guard !isCheckingCompatibility, !keyboardActivityDetector.hasRecentKeyboardActivity,
              let previous = compatibilityReport?.checks.first(where: { $0.id == RendererCompatibilityChecker.modelSettingsID }),
              previous.status == .warning || previous.status == .unavailable
        else { return }

        let now = ContinuousClock.now
        if let nextModelSettingsRetry, now < nextModelSettingsRetry { return }
        // The probe may briefly open the picker. Avoid repeating it on every catalog refresh.
        nextModelSettingsRetry = now + .seconds(30)
        let fullCheckDate = lastCompatibilityCheck
        let result = await runtime.checkModelSettings(in: target)
        guard !Task.isCancelled, !isPerformingAction, runtime.maintainsDashboard,
              !isCheckingCompatibility, lastCompatibilityCheck == fullCheckDate,
              result.status == .compatible,
              let checks = compatibilityReport?.checks, checks.contains(previous)
        else { return }

        nextModelSettingsRetry = nil
        compatibilityReport = CompatibilityReport(checks: checks.map { $0.id == result.id ? result : $0 })
    }

    private func performCompatibilityCheck() async {
        let report = await compatibilityMonitor.check(runtime: dashboardRuntime)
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
