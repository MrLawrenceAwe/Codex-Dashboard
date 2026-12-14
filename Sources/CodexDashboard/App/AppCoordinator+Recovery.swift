import Foundation

extension AppCoordinator {
    static let automaticRecoveryLimitMessage =
        "Automatic recovery stopped after 3 restart attempts. Use Restart & Enable to try again."

    var dashboardHasRestartableCompatibilityWarning: Bool {
        compatibilityReport?.attentionChecks.contains {
            $0.id != RendererCompatibilityChecker.modelSettingsID
                && $0.id != GitControlsBridge.toolbarID
                && ($0.status == .warning || $0.status == .unavailable)
        } ?? false
    }

    /// Keep the restart budget while an issue that can trigger recovery remains.
    func recordSuccessfulDashboardMount() async {
        updatePublished(\.connectionState, to: .dashboardMounted)
        updatePublished(\.connectionError, to: nil)
        updatePublished(\.connectionNotice, to: nil)
        if !dashboardHasRestartableCompatibilityWarning, compatibilityReport?.blockingCount ?? 0 == 0 {
            automaticRestartAttempts = 0
        }
        if accounts.clearReconnectAfterSwitch() {
            await publishAccountPopoverSnapshot()
        }
    }

    /// Run outside the synchronization coalescer: restart drains that coalescer.
    func recoverDashboardIfNeeded() async {
        guard !Task.isCancelled,
              !isPerformingAction,
              !isCheckingCompatibility,
              let dashboardRuntime,
              dashboardRuntime.codexIsRunning,
              dashboardRuntime.maintainsDashboard,
              !codexForegrounder.isCodexFrontmost,
              !connectionState.dashboardIsMounted || connectionNotice != nil || dashboardHasRestartableCompatibilityWarning,
              catalogWarning == nil,
              !threads.contains(where: { $0.runState == .running }),
              compatibilityReport?.blockingCount ?? 0 == 0 else { return }
        guard automaticRestartAttempts < 3 else {
            connectionNotice = Self.automaticRecoveryLimitMessage
            return
        }
        await restartCodexAndEnableDashboard(automatically: true)
        if automaticRestartAttempts == 3 {
            connectionNotice = Self.automaticRecoveryLimitMessage
        }
    }
}
