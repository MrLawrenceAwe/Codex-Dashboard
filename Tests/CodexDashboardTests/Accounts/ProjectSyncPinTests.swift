import WebKit
import XCTest
@testable import CodexDashboard

@MainActor
final class ProjectSyncPinTests: XCTestCase {
    func testConcurrentPinAndUnpinDeferStalePresentationWrites() async throws {
        let renderer = try await Renderer()
        defer { DashboardWebTestHarness.releaseWebViews() }
        let connection = ProjectSyncConnection(
            endpoint: .init(id: "main", home: URL(fileURLWithPath: "/tmp"), port: 0), client: renderer)
        let projects = [
            CodexProject(id: "project", name: "Project", roots: [.init(path: "/tmp/project")]),
            CodexProject(id: "second", name: "Second", roots: [.init(path: "/tmp/second")]),
        ]
        let order = projects.map(\.id)

        // The user pins a project after the observation used to merge the replicas.
        try await renderer.setPins(["project"])
        let stalePin = try await connection.setPresentation(
            order: order, pinned: [], snapshot: projects, observedSidebarPins: [])
        XCTAssertFalse(stalePin)
        var pins = try await connection.pinned(in: projects)
        XCTAssertEqual(pins, ["project"])

        // The user then unpins it between the native read and the renderer write.
        renderer.beforePresentationWrite = "window.pins = []"
        let staleUnpin = try await connection.setPresentation(
            order: order, pinned: ["project", "second"], snapshot: projects, observedSidebarPins: ["project"])
        XCTAssertFalse(staleUnpin)
        pins = try await connection.pinned(in: projects)
        XCTAssertEqual(pins, [])

        let applied = try await connection.setPresentation(
            order: order, pinned: ["second"], snapshot: projects, observedSidebarPins: [])
        XCTAssertTrue(applied)
        pins = try await connection.pinned(in: projects)
        XCTAssertEqual(pins, ["second"])
    }

    @MainActor
    private final class Renderer: DevToolsServing {
        let webView: WKWebView
        let target = DevToolsTarget(id: "fixture", type: "page", url: nil, webSocketURL: nil)
        var beforePresentationWrite: String?

        init() async throws {
            webView = DashboardWebTestHarness.makeWebView()
            webView.loadHTMLString("<html></html>", baseURL: nil)
            try await DashboardWebTestHarness.waitUntilLoaded(webView)
            _ = try await webView.evaluateJavaScript("""
                window.pins = [];
                window.services = {
                  applicationState: { read: key => ({value: {
                    'project-order': ['project', 'second'],
                    'pinned-project-ids': window.pins
                  }[key]}) },
                  projectCatalog: { readLocalProjects: () => ({}) },
                  projectPresentation: { setPinnedProjects: pins => { window.pins = pins; } },
                };
                """)
        }

        func setPins(_ pins: [String]) async throws {
            let data = try JSONEncoder().encode(pins)
            _ = try await webView.evaluateJavaScript("window.pins = \(String(decoding: data, as: UTF8.self))")
        }

        func mainRendererTargets() async -> [DevToolsTarget] { [target] }

        func evaluateBoolean(_ expression: String, in target: DevToolsTarget) async throws -> Bool {
            XCTFail("Expected a string response")
            return false
        }

        func evaluateString(_ expression: String, in target: DevToolsTarget, timeout: Duration) async throws -> String? {
            if expression.contains("setPinnedProjects"), let beforePresentationWrite {
                self.beforePresentationWrite = nil
                _ = try await webView.evaluateJavaScript(beforePresentationWrite)
            }
            // Supply fixture services in place of discovery from Codex's webpack runtime.
            let discovery = try XCTUnwrap(expression.range(
                of: #"(?s)const entry = .*?if \(!services\) return null;"#, options: .regularExpression))
            let script = expression.replacingCharacters(in: discovery, with: "const services = window.services;")
            return try await webView.callAsyncJavaScript("return await \(script)", arguments: [:], in: nil, contentWorld: .page) as? String
        }
    }
}
