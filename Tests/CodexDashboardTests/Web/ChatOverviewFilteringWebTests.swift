import Foundation
import XCTest

@testable import CodexDashboard

@MainActor
extension ChatOverviewWebTests {
    func testThreadChangesUpdateChatOrderAndUnreadState() async throws {
        let webView = try await DashboardWebTestHarness.chatOverviewWebView()
        let first = RendererThread(.fixture(id: "first"))
        let removed = RendererThread(.fixture(id: "removed"))
        let retained = RendererThread(.fixture(id: "retained"))
        let initial = [first, removed, retained]
        let next = [retained, RendererThread(.fixture(id: first.id, isUnread: true)), RendererThread(.fixture(id: "new"))]
        let mounted = try await webView.evaluateJavaScript(RendererScript.deliverThreads(initial)) as? Bool
        let applied = try await webView.evaluateJavaScript(RendererScript.deliverThreadChanges(next, since: initial)) as? Bool
        XCTAssertEqual(mounted, true)
        XCTAssertEqual(applied, true)
        let state = try await webView.evaluateJavaScript("""
        (() => {
          window.__codexDashboard.openChatOverview();
          return [...document.querySelectorAll('[data-thread-list] [data-open-thread]')]
            .map(row => row.dataset.openThread + ':' + row.dataset.unread);
        })()
        """) as? [String]
        XCTAssertEqual(state, ["retained:false", "first:true", "new:false"])
    }

    func testChatOverviewDoesNotSurfaceTodoControls() async throws {
        let webView = try await DashboardWebTestHarness.chatOverviewWebView()
        let payload = try DashboardWebTestHarness.snapshotPayload(for: [
            .fixture(
                id: "changed-task",
                title: "Changed task",
                projectName: "Project A",
                checkoutPath: "/tmp/project-a",
                recencyEpochMillis: 2,
                runState: .running,
                projectGitStatus: .uncommittedChanges
            ),
            .fixture(
                id: "idle-task",
                title: "Idle task",
                projectName: "Project B",
                checkoutPath: "/tmp/project-b",
                recencyEpochMillis: 1
            ),
        ])

        let result = try await webView.evaluateJavaScript(
            """
            (() => {
              window.__codexDashboard.applyThreads((\(payload)).threads);
              window.__codexDashboard.openChatOverview();
              const todoControls = () => document.querySelector(
                '[data-add-chat-to-todos], .dashboard-add-todo, .dashboard-project-chat-picker'
              ) === null;
              const filters = ['overview', 'unread', 'changedProjects'];
              return filters.map((filter) => {
                document.querySelector(`[data-filter="${filter}"]`).click();
                return todoControls();
              });
            })()
            """
        ) as? [Bool]

        XCTAssertEqual(result, [true, true, true])
    }

    func testCompleteCatalogUsesClientPaging() async throws {
        let webView = try await DashboardWebTestHarness.chatOverviewWebView()
        let threads = (0..<65).map { index in
            ThreadSummary.fixture(
                id: "thread-\(index)",
                title: "Thread \(index)",
                recencyEpochMillis: Int64(65 - index)
            )
        }
        let payload = try DashboardWebTestHarness.snapshotPayload(for: threads)
        let initial = try await webView.evaluateJavaScript(
            """
            (() => {
              window.__codexDashboard.applyThreads((\(payload)).threads);
              window.__codexDashboard.openChatOverview();
              const initialCount = document.querySelectorAll('[data-thread-list] .dashboard-thread').length;
              const loadMoreVisible = !document.querySelector('[data-load-more]').hidden;
              document.querySelector('[data-load-more]').click();
              const expandedCount = document.querySelectorAll('[data-thread-list] .dashboard-thread').length;
              return [
                initialCount,
                loadMoreVisible,
                expandedCount,
                document.querySelector('[data-thread-list] .dashboard-thread-row:last-child .dashboard-thread')?.dataset.openThread,
              ];
            })()
            """
        ) as? [Any]
        let values = try XCTUnwrap(initial)
        XCTAssertEqual(values[0] as? Int, 10)
        XCTAssertEqual(values[1] as? Bool, true)
        XCTAssertEqual(values[2] as? Int, 20)
        XCTAssertEqual(values[3] as? String, "thread-19")
    }

    func testOverviewShowsRunningThreadsFirstWithoutDuplicatingThem() async throws {
        let webView = try await DashboardWebTestHarness.mountedWebView(html:
            """
            <!doctype html>
            <html><head><meta charset="utf-8"></head><body>
              <aside role="navigation"><button class="sidebar-item">New chat</button></aside>
              <main>Conversation surface</main>
            </body></html>
            """,
        )
        let threads = [
            ThreadSummary.fixture(
                id: "project-a-running-one",
                title: "First running thread",
                preview: "Running",
                projectName: "Project A",
                checkoutPath: "/tmp/project-a",
                recencyEpochMillis: 4,
                runState: .running,
                projectGitStatus: .clean
            ),
            ThreadSummary.fixture(
                id: "project-a-running-two",
                title: "Second running thread",
                preview: "Running",
                projectName: "Project A",
                checkoutPath: "/tmp/project-a",
                recencyEpochMillis: 3,
                runState: .running,
                projectGitStatus: .clean
            ),
            ThreadSummary.fixture(
                id: "project-a-idle",
                title: "Idle thread",
                preview: "Idle",
                projectName: "Project A",
                checkoutPath: "/tmp/project-a",
                recencyEpochMillis: 2
            ),
            ThreadSummary.fixture(
                id: "project-b-running",
                title: "Other running thread",
                preview: "Running",
                projectName: "Project B",
                checkoutPath: "/tmp/project-b",
                recencyEpochMillis: 1,
                runState: .running,
                projectGitStatus: .clean
            ),
        ]
        let payload = try DashboardWebTestHarness.snapshotPayload(for: threads)

        let result = try await webView.evaluateJavaScript(
            """
            (() => {
              window.__codexDashboard.applyThreads((\(payload)).threads);
              window.__codexDashboard.openChatOverview();
              return [
                document.querySelector('[data-navigation-running-count]').textContent,
                document.querySelector('[data-navigation-running]').getAttribute('aria-label'),
                [...document.querySelectorAll('[data-thread-list] .dashboard-thread')]
                  .map((thread) => thread.dataset.openThread),
                document.querySelector('[data-filter="overview"]').classList.contains('is-active'),
                document.querySelector('[data-filter="running"]') === null,
                [...document.querySelectorAll('[data-dashboard-section]')]
                  .map((section) => [section.dataset.dashboardSection,
                    [...section.querySelectorAll('.dashboard-thread')].map((thread) => thread.dataset.openThread)]),
              ];
            })()
            """
        ) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? String, "3")
        XCTAssertEqual(values[1] as? String, "3 running chats")
        XCTAssertEqual(
            values[2] as? [String],
            ["project-a-running-one", "project-a-running-two", "project-b-running", "project-a-idle"]
        )
        XCTAssertEqual(values[3] as? Bool, true)
        XCTAssertEqual(values[4] as? Bool, true)
        let sections = try XCTUnwrap(values[5] as? [[Any]])
        XCTAssertEqual(sections[0][0] as? String, "active")
        XCTAssertEqual(sections[0][1] as? [String], ["project-a-running-one", "project-a-running-two", "project-b-running"])
        XCTAssertEqual(sections[1][0] as? String, "recent")
        XCTAssertEqual(sections[1][1] as? [String], ["project-a-idle"])
    }

    func testOverviewKeepsOlderRunningChatsVisibleWhilePagingIdleChats() async throws {
        let webView = try await DashboardWebTestHarness.chatOverviewWebView()
        let threads = (0..<12).map { index in
            ThreadSummary.fixture(id: "idle-\(index)", recencyEpochMillis: Int64(100 - index))
        } + [ThreadSummary.fixture(id: "older-running", recencyEpochMillis: 1, runState: .running)]
        let payload = try DashboardWebTestHarness.snapshotPayload(for: threads)

        let result = try await webView.evaluateJavaScript(
            """
            (() => {
              window.__codexDashboard.applyThreads((\(payload)).threads);
              window.__codexDashboard.openChatOverview();
              const initialIDs = [...document.querySelectorAll('[data-thread-list] .dashboard-thread')]
                .map((thread) => thread.dataset.openThread);
              const canLoadMore = !document.querySelector('[data-load-more]').hidden;
              document.querySelector('[data-load-more]').click();
              const expandedIDs = [...document.querySelectorAll('[data-thread-list] .dashboard-thread')]
                .map((thread) => thread.dataset.openThread);
              return [initialIDs, canLoadMore, expandedIDs,
                document.querySelector('[data-load-more]').hidden];
            })()
            """
        ) as? [Any]

        let values = try XCTUnwrap(result)
        let initialIDs = try XCTUnwrap(values[0] as? [String])
        XCTAssertEqual(initialIDs.first, "older-running")
        XCTAssertEqual(initialIDs.count, 11)
        XCTAssertEqual(values[1] as? Bool, true)
        let expandedIDs = try XCTUnwrap(values[2] as? [String])
        XCTAssertEqual(expandedIDs.count, 13)
        XCTAssertEqual(expandedIDs.filter { $0 == "older-running" }.count, 1)
        XCTAssertEqual(values[3] as? Bool, true)
    }

    func testOverviewIsDefaultAndKeepsRecentChatsInStrictRecencyOrder() async throws {
        let webView = try await DashboardWebTestHarness.chatOverviewWebView()
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let payload = try DashboardWebTestHarness.snapshotPayload(for: [
            .fixture(id: "newest", title: "Latest task", checkoutPath: "/tmp/a", recencyEpochMillis: now - 1_000),
            .fixture(id: "middle", title: "Middle task", checkoutPath: "/tmp/b", recencyEpochMillis: now - 2_000),
            .fixture(id: "oldest", title: "Earlier task", checkoutPath: "/tmp/a", recencyEpochMillis: now - 3_000),
            .fixture(id: "yesterday", title: "Yesterday's task", checkoutPath: "/tmp/a", recencyEpochMillis: now - 86_400_000),
        ])

        let result = try await webView.evaluateJavaScript(
            """
            (() => {
              window.__codexDashboard.applyThreads((\(payload)).threads);
              window.__codexDashboard.openChatOverview();
              const initialIDs = [...document.querySelectorAll('[data-thread-list] .dashboard-thread')]
                .map((thread) => thread.dataset.openThread);
              return [
                document.querySelector('[data-filter="overview"]').classList.contains('is-active'),
                document.querySelector('[data-filter="home"]') === null,
                initialIDs,
                document.querySelector('[data-filter-count="recent"]') === null,
                document.querySelector('[data-thread-list] .dashboard-project-group') === null,
                [...document.querySelectorAll('[data-dashboard-section]')].map(section => section.dataset.dashboardSection),
                document.querySelector('[data-dashboard-section="active"] .dashboard-empty')?.textContent,
                document.querySelector('[data-filter="recent"]') === null,
              ];
            })()
            """
        ) as? [Any]

        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? Bool, true)
        XCTAssertEqual(values[1] as? Bool, true)
        XCTAssertEqual(values[2] as? [String], ["newest", "middle", "oldest", "yesterday"])
        XCTAssertEqual(values[3] as? Bool, true)
        XCTAssertEqual(values[4] as? Bool, true)
        XCTAssertEqual(values[5] as? [String], ["active", "recent"])
        XCTAssertEqual(values[6] as? String, "No active chats")
        XCTAssertEqual(values[7] as? Bool, true)
    }

}
