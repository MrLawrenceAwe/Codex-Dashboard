import XCTest
@testable import CodexDashboard

@MainActor
final class ProjectSyncRPCWebTests: SerializedDashboardWebTestCase {
    func testProjectWritesUseTheWindowsOwnNativeConnection() async throws {
        let view = try await DashboardWebTestHarness.mountedWebView(
            html: DashboardWebTestHarness.basicHostHTML, mockAppServerClient: true
        )
        let result = try await view.evaluateAsyncJavaScript("""
        (async () => {
          const writes = [];
          window.appServerClient = { sendRequest(method, params) {
            writes.push([method, params.projectId]);
            return {ok: true};
          }};
          for (const method of ['project/create', 'project/update', 'project/delete']) {
            const result = JSON.parse(await window.__codexDashboard.requestAppServer({method, params: {projectId: 'local-id'}}));
            if (!result.result?.ok) return [];
          }
          return writes;
        })()
        """) as? [[String]]
        XCTAssertEqual(result, ["project/create", "project/update", "project/delete"].map {
            [$0, "local-id"]
        })
    }
}
