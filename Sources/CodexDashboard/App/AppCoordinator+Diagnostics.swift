import AppKit
import Foundation

extension AppCoordinator {
    private func recheckGitToolbarWarning() async {
        guard let warning = compatibilityReport?.checks.first(where: {
            $0.id == GitControlsBridge.toolbarID && $0.status == .warning
        }), let runtime = dashboardRuntime, runtime.maintainsDashboard, !isPerformingAction,
            let current = await runtime.checkGitToolbar(), current.status == .compatible,
            runtime.maintainsDashboard, !isPerformingAction, !Task.isCancelled,
            let checks = compatibilityReport?.checks, checks.contains(warning)
        else { return }

        // Synchronization can update other checks while the renderer responds.
        compatibilityReport = CompatibilityReport(checks: checks.map { $0 == warning ? current : $0 })
    }

    func copyDiagnostics(to pasteboard: NSPasteboard = .general) async {
        await recheckGitToolbarWarning()
        let diagnostics = DashboardDiagnostics(
            dashboardVersion: DashboardDiagnostics.versionDescription(),
            codexVersion: CodexConfiguration.installedVersion ?? "not found",
            status: statusPresentation.title,
            rendererTargetCount: rendererTargetCount,
            loadedThreadCount: threads.count,
            totalThreadCount: totalThreadCount,
            lastRefresh: lastSuccessfulRefresh,
            lastCompatibilityCheck: lastCompatibilityCheck,
            compatibilitySummary: compatibilityReport?.summary ?? "not checked",
            compatibilityDetails: compatibilityReport?.diagnosticLines ?? [],
            connectionError: connectionError,
            connectionNotice: connectionNotice,
            threadWarning: threadDataWarning
        )
        pasteboard.clearContents()
        pasteboard.setString(diagnostics.text, forType: .string)
    }
}
