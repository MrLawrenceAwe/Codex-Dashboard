import Foundation
import WebKit
import XCTest

@testable import CodexDashboard

@MainActor
final class ModelPickerCompatibilityWebTests: SerializedDashboardWebTestCase {
    func testModelPickerProbeVerifiesControlsAndRestoresTheClosedMenu() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        let contractSource = try InjectionBundle.loadRendererContractSource()
        _ = try await webView.evaluateJavaScript(
            """
            (() => {
              \(contractSource)
              const shell = document.querySelector('.composer-shell');
              const trigger = document.createElement('button');
              trigger.dataset.composerNavigationTarget = 'reasoning';
              trigger.dataset.selectedReasoningEffort = 'medium';
              trigger.setAttribute('aria-expanded', 'false');
              trigger.disabled = true;
              trigger.setAttribute('aria-busy', 'true');
              trigger.addEventListener('click', () => {
                if (trigger.getAttribute('aria-expanded') === 'true') return;
                trigger.setAttribute('aria-expanded', 'true');
                const menu = document.createElement('div');
                menu.dataset.modelPickerView = 'simple';
                const viewToggle = document.createElement('button');
                viewToggle.dataset.modelPickerViewToggle = 'true';
                const slider = document.createElement('div');
                slider.dataset.reasoningSlider = 'true';
                menu.append(viewToggle);
                document.body.append(menu);
                setTimeout(() => menu.append(slider), 50);
              });
              shell.append(trigger);
              document.body.addEventListener('keydown', (event) => {
                if (event.key === 'Escape') {
                  trigger.setAttribute('aria-expanded', 'false');
                  document.querySelector('[data-model-picker-view]')?.remove();
                }
              });
              (async () => {
                const loading = await codexUIContracts.probeModelPickerControls(300);
                const openedWhileLoading = trigger.getAttribute('aria-expanded');
                trigger.disabled = false;
                trigger.removeAttribute('aria-busy');
                const settled = await codexUIContracts.probeModelPickerControls(300);
                window.__modelPickerProbeResult = JSON.stringify([
                  loading,
                  openedWhileLoading,
                  settled,
                  trigger.getAttribute('aria-expanded'),
                  document.querySelector('[data-model-picker-view]') === null,
                ]);
              })();
              return true;
            })()
            """
        )
        try await DashboardWebTestHarness.waitForJavaScript(
            "typeof window.__modelPickerProbeResult === 'string'",
            in: webView
        )
        let serialized = try await webView.evaluateJavaScript(
            "window.__modelPickerProbeResult"
        ) as? String
        let result = try JSONSerialization.jsonObject(
            with: Data(try XCTUnwrap(serialized).utf8)
        ) as? [Any]

        XCTAssertEqual(result?[0] as? String, "pending")
        XCTAssertEqual(result?[1] as? String, "false")
        XCTAssertEqual(result?[2] as? String, "compatible")
        XCTAssertEqual(result?[3] as? String, "false")
        XCTAssertEqual(result?[4] as? Bool, true)
    }
}
