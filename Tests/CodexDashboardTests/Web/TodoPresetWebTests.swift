import WebKit
import XCTest

@testable import CodexDashboard

@MainActor
final class TodoPresetWebTests: SerializedDashboardWebTestCase {
    func testTodoComposerPresetCanBeCreatedEditedAndRemoved() async throws {
        let webView = try await DashboardWebTestHarness.todoWebView(
            html: DashboardWebTestHarness.basicHostHTML,
            baseURL: URL(string: "https://\(UUID().uuidString).codex-dashboard.test"),
            clearLocalStorage: true
        )
        let result = try await webView.evaluateAsyncJavaScript("""
        (async () => {
          window.__codexDashboard.openTodos();
          const form = document.querySelector('[data-todo-form]');
          const title = form.querySelector('[data-todo-new-title]');
          title.value = 'Review release';
          const enabled = form.querySelector('[data-todo-new-preset-enabled]');
          enabled.click();
          title.focus();
          const applyModels = models => window.__codexDashboard.applyReviewPageSnapshot({ models, projects: [], loops: [] });
          applyModels([{ modelID: 'gpt-6.3-astra', displayName: 'GPT-6.3-Astra' }]);
          const draftPreserved = document.activeElement === title && title.value === 'Review release';
          form.querySelector('[data-todo-new-preset-model]').value = 'gpt-6.3-astra';
          form.querySelector('[data-todo-new-preset-effort]').value = 'high';
          form.querySelector('[data-todo-new-preset-speed]').value = 'fast';
          form.requestSubmit();
          await window.__waitForTodoSaves();
          const read = () => JSON.parse(localStorage.getItem('codex-dashboard.todos')).items[0];
          const created = read().preset;
          const summary = document.querySelector('[data-todo-preset-details] summary').textContent;
          document.querySelector('[data-todo-preset-details] summary').click();
          applyModels([{ modelID: 'new-model', displayName: 'New Model' }]);
          const model = document.querySelector('[data-todo-item-preset-model]');
          const preservedModel = [model.value, model.selectedOptions[0].textContent,
            model.querySelector('[value="new-model"]')?.textContent];
          const effort = document.querySelector('[data-todo-item-preset-effort]');
          effort.value = 'max';
          effort.dispatchEvent(new Event('change', { bubbles: true }));
          await window.__waitForTodoSaves();
          const edited = read().preset;
          const stillOpen = document.querySelector('[data-todo-preset-details]').open;
          document.querySelector('[data-todo-preset-enabled]').click();
          await window.__waitForTodoSaves();
          return [created.model, created.reasoningEffort, created.speed,
            summary, edited.reasoningEffort, stillOpen, read().preset,
            form.querySelector('[data-todo-new-preset-enabled]').checked,
            draftPreserved, preservedModel, edited.model];
        })()
        """) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? String, "gpt-6.3-astra")
        XCTAssertEqual(values[1] as? String, "high")
        XCTAssertEqual(values[2] as? String, "fast")
        XCTAssertEqual(values[3] as? String, "GPT-6.3 Astra · High · Fast")
        XCTAssertEqual(values[4] as? String, "max")
        XCTAssertEqual(values[5] as? Bool, true)
        XCTAssertTrue(values[6] is NSNull)
        XCTAssertEqual(values[7] as? Bool, false)
        XCTAssertEqual(values[8] as? Bool, true)
        XCTAssertEqual(values[9] as? [String], ["gpt-6.3-astra", "Saved model · gpt-6.3-astra", "New Model"])
        XCTAssertEqual(values[10] as? String, "gpt-6.3-astra")
    }

    func testNewTaskKeepsTodoDraftVisibleWhenItsComposerPresetCannotBeApplied() async throws {
        let webView = try await DashboardWebTestHarness.todoWebView(
            html: """
            <!doctype html><html><body>
              <aside role="navigation">
                <button class="sidebar-item">New chat</button>
                <div data-app-action-sidebar-project-row data-app-action-sidebar-project-id="dashboard"
                  data-app-action-sidebar-project-label="Codex Dashboard"></div>
              </aside><main></main>
            </body></html>
            """,
            baseURL: URL(string: "https://\(UUID().uuidString).codex-dashboard.test"),
            clearLocalStorage: true
        )
        let result = try await webView.evaluateAsyncJavaScript("""
        (async () => {
          window.__codexDashboard.openTodos();
          const form = document.querySelector('[data-todo-form]');
          const project = form.querySelector('[data-todo-new-project]');
          project.value = 'dashboard';
          project.dispatchEvent(new Event('change', { bubbles: true }));
          form.querySelector('[data-todo-new-preset-enabled]').click();
          form.querySelector('[data-todo-new-title]').value = 'Keep this draft';
          form.requestSubmit();
          await window.__waitForTodoSaves();
          mockTodoProjectNewChat('dashboard', () => {
            const composer = document.createElement('textarea');
            composer.placeholder = 'Do anything';
            const host = document.createElement('form');
            host['__reactFiber$test'] = { memoizedProps: {
              selectedProject: { type: 'local', projectId: 'dashboard' },
            } };
            host.append(composer);
            document.body.append(host);
          });
          document.querySelector('[data-todo-new-thread]').click();
          await window.__waitForTodoTransfers();
          return [document.querySelector('textarea[placeholder="Do anything"]').value,
            document.querySelector('[data-todo-preset-warning]')?.textContent,
            document.documentElement.classList.contains('codex-todo-open')];
        })()
        """) as? [AnyHashable]
        XCTAssertEqual(result, [
            "Keep this draft",
            "Could not apply this to-do’s model settings. Check the model, reasoning effort, and speed before sending.",
            false,
        ])
    }
}
