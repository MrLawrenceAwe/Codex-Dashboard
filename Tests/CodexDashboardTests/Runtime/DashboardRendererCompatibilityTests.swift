import Foundation
import XCTest

@testable import CodexDashboard

@MainActor
extension DashboardRendererTests {
    func testLiveRendererCompatibilityWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["CODEX_DASHBOARD_LIVE_TEST"] == "1" else {
            throw XCTSkip(
                "Set CODEX_DASHBOARD_LIVE_TEST=1 with Codex on port \(CodexConfiguration.devToolsPort)."
            )
        }
        let devTools = DevToolsClient()
        let renderer = try DashboardRenderer(
            devTools: devTools,
            injectionBundle: InjectionBundle(version: "test", mountExpression: "true")
        )

        let checks = await renderer.compatibilityChecks()
        await devTools.disconnect()

        let modelSettings = try XCTUnwrap(checks.first { $0.id == RendererCompatibilityChecker.modelSettingsID })
        XCTAssertEqual(modelSettings.status, .compatible, modelSettings.detail)
        XCTAssertTrue(
            checks.allSatisfy { $0.status == .compatible || $0.status == .pending },
            checks.map { "\($0.title): \($0.detail)" }.joined(separator: "\n")
        )
    }

    func testCompatibilityCheckExplainsUnavailableRenderer() async throws {
        let renderer = try DashboardRenderer(
            devTools: StubRendererDevTools(targets: []),
            injectionBundle: InjectionBundle(version: "test", mountExpression: "true")
        )

        let checks = await renderer.compatibilityChecks()

        XCTAssertEqual(checks.map(\.id), ["renderer"])
        XCTAssertEqual(checks.first?.status, .unavailable)
    }

    func testCompatibilityCheckInspectsRendererCapabilities() async throws {
        let target = DevToolsTarget(
            id: "main",
            type: "page",
            url: "app://-/index.html",
            webSocketURL: "ws://127.0.0.1/main"
        )
        let devTools = StubRendererDevTools(targets: [target])
        await devTools.setEvaluationResult(true)
        await devTools.setModelPickerResult("compatible")
        let renderer = try DashboardRenderer(
            devTools: devTools,
            injectionBundle: InjectionBundle(version: "test", mountExpression: "true")
        )

        let checks = await renderer.compatibilityChecks()

        XCTAssertEqual(
            checks.map(\.id),
            [
                "renderer", "sidebar-host", "thread-navigation", "sidebar-unread", "sidebar-bulk-read",
                "profile-menu", "composer", "composer-controls", "model-picker", "git-toolbar", "disable-push-without-remote",
            ]
        )
        XCTAssertTrue(checks.dropLast(2).allSatisfy { $0.status == .compatible })
        XCTAssertEqual(checks.suffix(2).map(\.status), [.pending, .pending])
        let expressions = await devTools.expressions()
        let composerControlsExpression = try XCTUnwrap(
            expressions.first { $0.contains("Boolean(codexUIContracts.composerAddButton())") }
        )
        XCTAssertFalse(composerControlsExpression.contains("data-codex-prompt-library-button"))
        XCTAssertTrue(
            expressions.contains { $0.contains("codexUIContracts.probeModelPickerControls()") }
        )
        XCTAssertTrue(expressions.contains {
            $0.contains("codexUIContracts.profileMenuTrigger()")
        })
        XCTAssertTrue(expressions.contains {
            $0.contains("codexUIContracts.markThreadsRead([]).available")
        })
    }
    func testComposerChecksWaitForMountedComposerAndPreserveFailuresWhenMounted() async throws {
        let target = DevToolsTarget(
            id: "main", type: "page", url: "app://-/index.html", webSocketURL: "ws://127.0.0.1/main"
        )
        let devTools = StubRendererDevTools(targets: [target])
        let checker = RendererCompatibilityChecker(devTools: devTools, contractSource: "")

        let unmounted = await checker.checkComposer(in: target)
        XCTAssertEqual(unmounted.map(\.status), [.pending, .pending, .pending])
        let unmountedExpressions = await devTools.expressions()
        XCTAssertEqual(unmountedExpressions.count, 1)
        XCTAssertTrue(unmountedExpressions[0].contains("hasMountedComposer()"))

        await devTools.setEvaluationResult(true, matching: "hasMountedComposer()")
        await devTools.setModelPickerResult("missing-reasoning-slider")
        let mounted = await checker.checkComposer(in: target)
        XCTAssertEqual(mounted.map(\.status), [.warning, .warning, .warning])
        XCTAssertEqual(mounted.last?.detail, "The model picker has no reasoning slider.")

        await devTools.setModelPickerResult("pending")
        let loading = await checker.checkComposer(in: target, ids: [RendererCompatibilityChecker.modelSettingsID])
        XCTAssertEqual(loading.map(\.status), [.pending])
    }

}
