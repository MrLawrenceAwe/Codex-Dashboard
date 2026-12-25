import Foundation

@MainActor
struct RendererCompatibilityChecker {
    static let modelSettingsID = "model-picker"
    private static let modelSettingsTitle = "Model settings controls"
    private static let composerChecks = [
        (id: "composer", title: "Composer integration",
         expression: "codexUIContracts.hasComposerInsertionContract()",
         success: "A supported Codex composer and insertion contract are available for saved prompts.",
         failure: "The mounted composer does not expose a supported insertion contract."),
        (id: "composer-controls", title: "Composer controls",
         expression: "Boolean(codexUIContracts.composerAddButton())",
         success: "Codex exposes an Add button beside the active composer for prompt-library integration.",
         failure: "No compatible Add button was found beside the mounted composer.")
    ]
    static let composerCheckIDs = Set(composerChecks.map(\.id) + [modelSettingsID])

    private let devTools: any DevToolsServing
    private let contractSource: String

    init(devTools: any DevToolsServing, contractSource: String) {
        self.devTools = devTools
        self.contractSource = contractSource
    }

    func check(hasThreads: Bool = true) async -> [CompatibilityCheck] {
        let targets = await devTools.mainRendererTargets()
        guard let target = targets.first else {
            return [CompatibilityCheck(
                id: "renderer",
                title: "Renderer connection",
                status: .unavailable,
                detail: "Restart Codex from the Codex Dashboard menu to inspect renderer contracts."
            )]
        }

        var checks = [CompatibilityCheck(
            id: "renderer",
            title: "Renderer connection",
            status: .compatible,
            detail: "The main Codex renderer is available through local DevTools."
        )]
        checks.append(await inspect(
            id: "sidebar-host",
            title: "Sidebar integration",
            expression: contractExpression(
                "Boolean(codexUIContracts.sidebar() && codexUIContracts.navigation())"
            ),
            failureStatus: .incompatible,
            compatibleDetail: "The dashboard sidebar host and navigation container are available.",
            failureDetail: "The expected sidebar or navigation container was not found.",
            in: target
        ))
        checks.append(await inspect(
            id: "thread-navigation",
            title: "Thread navigation",
            expression: contractExpression("codexUIContracts.threadRows().length > 0"),
            failureStatus: hasThreads ? .warning : .pending,
            compatibleDetail: "Codex exposes sidebar thread actions used for direct navigation.",
            failureDetail: "No sidebar thread action is currently mounted; route fallback remains available.",
            in: target
        ))
        checks.append(await inspect(
            id: "sidebar-unread",
            title: "Sidebar unread sync",
            expression: contractExpression("codexUIContracts.threadUnreadStates().size > 0"),
            failureStatus: hasThreads ? .warning : .pending,
            compatibleDetail: "Codex's mounted thread rows expose the unread state used for immediate synchronization.",
            failureDetail: "The React unread-state contract was not found; persisted unread state remains available.",
            in: target
        ))
        checks.append(await inspect(
            id: "sidebar-bulk-read",
            title: "Bulk read action",
            expression: contractExpression("codexUIContracts.markThreadsRead([]).available"),
            failureStatus: hasThreads ? .warning : .pending,
            compatibleDetail: "Codex exposes its direct task read-state action.",
            failureDetail: "The direct read-state action was not found; Mark all as read is unavailable.",
            in: target
        ))
        checks.append(await inspect(
            id: "profile-menu",
            title: "Account menu integration",
            expression: contractExpression(
                "Boolean(codexUIContracts.profileMenuTrigger())"
            ),
            failureStatus: .warning,
            compatibleDetail: "Codex exposes the profile-menu entry point used for account integration.",
            failureDetail: "The compatible profile-menu entry point was not found.",
            in: target
        ))
        checks += await checkComposer(in: target)
        checks += await GitControlsBridge(devTools: devTools).synchronize(in: targets).checks
        return checks
    }

    func checkComposer(
        in target: DevToolsTarget,
        ids: Set<String> = composerCheckIDs
    ) async -> [CompatibilityCheck] {
        let checks = Self.composerChecks.filter { ids.contains($0.id) }
        let checkModelSettings = ids.contains(Self.modelSettingsID)
        guard !checks.isEmpty || checkModelSettings else { return [] }

        let readiness = await inspect(
            id: "composer-readiness",
            title: "Composer readiness",
            expression: contractExpression("codexUIContracts.hasMountedComposer()"),
            failureStatus: .pending,
            compatibleDetail: "",
            failureDetail: "Waiting for Codex to show a composer.",
            in: target
        )
        guard readiness.status == .compatible else {
            var results = checks.map {
                CompatibilityCheck(id: $0.id, title: $0.title, status: readiness.status, detail: readiness.detail)
            }
            if checkModelSettings {
                results.append(modelSettingsCheck(readiness.status, detail: readiness.detail))
            }
            return results
        }

        var results: [CompatibilityCheck] = []
        for check in checks {
            results.append(await inspect(
                id: check.id,
                title: check.title,
                expression: contractExpression(check.expression),
                failureStatus: .warning,
                compatibleDetail: check.success,
                failureDetail: check.failure,
                in: target
            ))
        }
        if checkModelSettings {
            results.append(await inspectModelSettings(in: target))
        }
        return results
    }

    private func inspectModelSettings(in target: DevToolsTarget) async -> CompatibilityCheck {
        do {
            let result = try await devTools.evaluateString(
                contractExpression("codexUIContracts.probeModelPickerControls()"), in: target
            )
            switch result {
            case "compatible":
                return modelSettingsCheck(.compatible, detail: "Codex exposes the model picker and reasoning controls used by saved prompt presets.")
            case "pending":
                return modelSettingsCheck(.pending, detail: "Waiting for Codex to make the active composer’s model picker available.")
            case "missing-trigger":
                return modelSettingsCheck(.warning, detail: "The active composer has no model picker button.")
            case "missing-menu":
                return modelSettingsCheck(.warning, detail: "The model picker button did not open a menu.")
            case "missing-view-toggle":
                return modelSettingsCheck(.warning, detail: "The model picker has no control for switching between the compact and advanced views.")
            case "missing-reasoning-slider":
                return modelSettingsCheck(.warning, detail: "The model picker has no reasoning slider.")
            case "unsupported-reasoning-effort":
                return modelSettingsCheck(.warning, detail: "The model picker did not report a supported reasoning effort for the current model.")
            default:
                return modelSettingsCheck(.unavailable, detail: "The renderer returned an unexpected model picker status.")
            }
        } catch {
            return modelSettingsCheck(.unavailable, detail: "The renderer check could not complete: \(error.localizedDescription)")
        }
    }

    private func modelSettingsCheck(_ status: CompatibilityStatus, detail: String) -> CompatibilityCheck {
        CompatibilityCheck(id: Self.modelSettingsID, title: Self.modelSettingsTitle, status: status, detail: detail)
    }

    private func contractExpression(_ expression: String) -> String {
        """
        (() => {
          \(contractSource)
          return \(expression);
        })()
        """
    }

    private func inspect(
        id: String,
        title: String,
        expression: String,
        failureStatus: CompatibilityStatus,
        compatibleDetail: String,
        failureDetail: String,
        in target: DevToolsTarget
    ) async -> CompatibilityCheck {
        do {
            let matches = try await devTools.evaluateBoolean(expression, in: target)
            return CompatibilityCheck(
                id: id,
                title: title,
                status: matches ? .compatible : failureStatus,
                detail: matches ? compatibleDetail : failureDetail
            )
        } catch {
            return CompatibilityCheck(
                id: id,
                title: title,
                status: .unavailable,
                detail: "The renderer check could not complete: \(error.localizedDescription)"
            )
        }
    }
}
