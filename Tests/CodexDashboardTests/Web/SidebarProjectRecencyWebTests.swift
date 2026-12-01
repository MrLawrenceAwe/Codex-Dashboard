import WebKit
import XCTest

@testable import CodexDashboard

@MainActor
final class SidebarProjectRecencyWebTests: SerializedDashboardWebTestCase {
    func testLatestChatReordersTheFullProjectsListAndLeavesPinnedItemsAlone() async throws {
        let webView = try await DashboardWebTestHarness.mountedWebView(html: """
        <html><body><aside><button>New chat</button>
          <section id="pinned">
            <div data-app-action-sidebar-project-row data-app-action-sidebar-project-id="pinned"></div>
          </section>
          <section id="projects">
            <div data-app-action-sidebar-project-row data-app-action-sidebar-project-id="older"></div>
          </section>
        </aside><main></main></body></html>
        """, baseURL: URL(string: "https://project-recency.codex-dashboard.test"))
        _ = try await webView.evaluateJavaScript("""
        window.projectReorders = [];
        window.pinnedReorders = 0;
        const fiber = (id, props) => {
          document.querySelector(`#${id} [data-app-action-sidebar-project-row]`).__reactFiber$test = {
            memoizedProps: {}, return: { memoizedProps: props, return: null },
          };
        };
        fiber('pinned', {
          threadContainerId: 'pinned', mode: 'project',
          keys: ['codex:project:pinned', 'codex:project:other'],
          onOrderChange() { window.pinnedReorders++; },
        });
        const projects = {
          threadContainerId: 'projects', mode: 'project',
          keys: ['codex:project:older', 'chatgpt:project:work', 'codex:project:empty', 'codex:project:recent'],
          projectByKey: new Map([
            ['codex:project:recent', { group: { threadKeys: ['local:recent-chat'] } }],
            ['codex:project:empty', { group: { projectUpdatedAt: 1000, threadKeys: [] } }],
          ]),
          onOrderChange(next) { window.projectReorders.push(next); projects.keys = next; },
        };
        fiber('projects', projects);
        const threads = [
          { id: 'older-chat', projectID: 'older', recencyEpochMillis: 10 },
          { id: 'recent-chat', projectID: 'server-project-id', recencyEpochMillis: 20 },
          { id: 'previous-chat', projectID: 'older', recencyEpochMillis: 5 },
          { id: 'pinned-chat', projectID: 'pinned', recencyEpochMillis: 100 },
        ];
        window.__codexDashboard.applyThreads(threads);
        window.__codexDashboard.applyThreads(threads);
        window.__codexDashboard.applyThreads([
          ...threads, { id: 'new-chat', projectID: 'older', recencyEpochMillis: 30 },
        ]);
        """)

        let orders = try await webView.evaluateJavaScript("window.projectReorders") as? [[String]]
        XCTAssertEqual(orders, [
            ["codex:project:recent", "chatgpt:project:work", "codex:project:older", "codex:project:empty"],
            ["codex:project:older", "chatgpt:project:work", "codex:project:recent", "codex:project:empty"],
        ])
        let pinnedReorders = try await webView.evaluateJavaScript("window.pinnedReorders") as? Int
        XCTAssertEqual(pinnedReorders, 0)
    }
}
