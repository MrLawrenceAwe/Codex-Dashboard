import WebKit
import XCTest
@testable import CodexDashboard

@MainActor
final class ProjectSyncPinTests: XCTestCase {
    func testReplacementWritesNewSidebarIDWithoutLosingPinOrOrder() async throws {
        let renderer = try await Renderer()
        defer { DashboardWebTestHarness.releaseWebViews() }
        let connection = ProjectSyncConnection(
            endpoint: .init(id: "main", home: URL(fileURLWithPath: "/tmp"), port: 0), client: renderer)
        try await renderer.setPins(["project"])
        let projects = ["replacement", "second", "third"].map {
            CodexProject(id: $0, name: $0, roots: [.init(path: "/tmp/\($0)")])
        }
        let applied = try await connection.setPresentation(
            order: projects.map(\.id), pinned: ["replacement"], snapshot: projects,
            removingAppServerProjectIDs: ["project"], observedSidebarOrder: ["project", "second", "third"],
            observedSidebarPins: ["project"])
        XCTAssertTrue(applied)
        let pins = try await connection.pinned(in: projects)
        let order = try await renderer.webView.evaluateJavaScript("window.order") as? [String]
        XCTAssertEqual(pins, ["replacement"])
        XCTAssertEqual(order, projects.map(\.id))
    }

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
        renderer.beforePinWrite = "window.pins = []"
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

    func testConcurrentReorderDefersStalePresentationWrites() async throws {
        let renderer = try await Renderer()
        defer { DashboardWebTestHarness.releaseWebViews() }
        let connection = ProjectSyncConnection(
            endpoint: .init(id: "main", home: URL(fileURLWithPath: "/tmp"), port: 0), client: renderer)
        let original = ["project", "second", "third"]
        let shared = ["second", "project", "third"]
        let user = ["third", "project", "second"]
        let projects = original.map { CodexProject(id: $0, name: $0, roots: [.init(path: "/tmp/\($0)")]) }

        _ = try await renderer.webView.evaluateJavaScript("window.order = ['third', 'project', 'second']")
        let staleObservation = try await connection.setPresentation(
            order: shared, pinned: [], snapshot: projects, observedSidebarOrder: original)
        XCTAssertFalse(staleObservation)
        let preserved = try await renderer.webView.evaluateJavaScript("window.order") as? [String]
        XCTAssertEqual(preserved, user)

        renderer.beforeOrderWrite = "window.order = ['project', 'second', 'third']"
        let staleWrite = try await connection.setPresentation(
            order: shared, pinned: [], snapshot: projects, observedSidebarOrder: user)
        XCTAssertFalse(staleWrite)
        let latest = try await renderer.webView.evaluateJavaScript("window.order") as? [String]
        XCTAssertEqual(latest, original)

        let applied = try await connection.setPresentation(
            order: shared, pinned: [], snapshot: projects, observedSidebarOrder: original)
        XCTAssertTrue(applied)
        let confirmed = try await renderer.webView.evaluateJavaScript("window.order") as? [String]
        XCTAssertEqual(confirmed, shared)
    }

    func testDeferredReorderDoesNotReplayAnAcknowledgedPin() async throws {
        let renderer = try await Renderer()
        defer { DashboardWebTestHarness.releaseWebViews() }
        let connection = ProjectSyncConnection(
            endpoint: .init(id: "secondary", home: URL(fileURLWithPath: "/tmp"), port: 0), client: renderer)
        let original = ["project", "second", "third"]
        let shared = ["second", "project", "third"]
        let projects = original.map { CodexProject(id: $0, name: $0, roots: [.init(path: "/tmp/\($0)")]) }
        var catalog = SharedProjectCatalog()
        for id in ["main", "secondary"] {
            catalog.observe(replicaID: id, snapshot: projects)
            catalog.observePinned(replicaID: id, appServerProjectIDs: [])
        }
        catalog.observePinned(replicaID: "main", appServerProjectIDs: ["project"])

        renderer.beforeOrderWrite = "window.order = ['third', 'project', 'second']"
        let applied = try await connection.setPresentation(
            order: shared, pinned: ["project"], snapshot: projects,
            observedSidebarOrder: original, observedSidebarPins: []) { order, pinned in
            catalog.acknowledgePresentation(replicaID: "secondary", order: order, pinned: pinned)
        }
        let pins = try await connection.pinned(in: projects)
        let order = try await renderer.webView.evaluateJavaScript("window.order") as? [String]
        XCTAssertFalse(applied)
        XCTAssertEqual(pins, ["project"])
        XCTAssertEqual(order, ["third", "project", "second"])

        catalog.observePinned(replicaID: "main", appServerProjectIDs: [])
        catalog.observePinned(replicaID: "secondary", appServerProjectIDs: pins)
        XCTAssertTrue(catalog.pinned.isEmpty)
    }

    @MainActor
    private final class Renderer: DevToolsServing {
        let webView: WKWebView
        let target = DevToolsTarget(id: "fixture", type: "page", url: nil, webSocketURL: nil)
        var beforePinWrite: String?
        var beforeOrderWrite: String?

        init() async throws {
            webView = DashboardWebTestHarness.makeWebView()
            webView.loadHTMLString("<html></html>", baseURL: nil)
            try await DashboardWebTestHarness.waitUntilLoaded(webView)
            _ = try await webView.evaluateJavaScript("""
                window.pins = [];
                window.order = ['project', 'second', 'third'];
                window.services = {
                  applicationState: { read: key => ({value: {
                    'project-order': window.order,
                    'pinned-project-ids': window.pins
                  }[key]}) },
                  projectCatalog: { readLocalProjects: () => ({}) },
                  projects: { setProjectOrder: order => { window.order = order; } },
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
            if expression.contains("setProjectOrder(request.ids)"), let beforeOrderWrite {
                self.beforeOrderWrite = nil
                _ = try await webView.evaluateJavaScript(beforeOrderWrite)
            }
            if expression.contains("setPinnedProjects(request.ids)"), let beforePinWrite {
                self.beforePinWrite = nil
                _ = try await webView.evaluateJavaScript(beforePinWrite)
            }
            // Supply fixture services in place of discovery from Codex's webpack runtime.
            let discovery = try XCTUnwrap(expression.range(
                of: #"(?s)const entry = .*?if \(!services\) return null;"#, options: .regularExpression))
            let script = expression.replacingCharacters(in: discovery, with: "const services = window.services;")
            return try await webView.callAsyncJavaScript("return await \(script)", arguments: [:], in: nil, contentWorld: .page) as? String
        }
    }
}
