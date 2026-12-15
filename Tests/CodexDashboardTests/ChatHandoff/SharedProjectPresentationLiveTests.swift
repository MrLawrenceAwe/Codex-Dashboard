import XCTest
@testable import CodexDashboard

@MainActor
final class SharedProjectPresentationLiveTests: XCTestCase {
    func testLiveWindowsIgnoreStaleProfileFilesAndPreserveProjectRegistrations() async throws {
        guard let ports = ProcessInfo.processInfo.environment["CODEX_DASHBOARD_PRESENTATION_PORTS"]?
            .split(separator: ",").compactMap({ Int($0) }), !ports.isEmpty else {
            throw XCTSkip("Requires explicitly selected live Codex windows.")
        }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        // This profile deliberately disagrees with the live native presentation.
        try Data("{}".utf8).write(to: temporary.appendingPathComponent(".codex-global-state.json"))
        let mirror = ManagedProjectSidebarMirror()
        let endpoints = ports.enumerated().map { index, port in
            ProjectSyncConnection.Endpoint(id: "window-\(index)", home: temporary, port: port)
        }
        let connections = endpoints.map { ProjectSyncConnection(endpoint: $0) }
        defer { Task { for connection in connections { await connection.disconnect() }; await mirror.disconnect() } }
        let contractSource = try InjectionBundle.loadRendererContractSource()
        for connection in connections {
            let targets = await connection.client.mainRendererTargets()
            let target = try XCTUnwrap(targets.first)
            _ = try await connection.client.evaluateBoolean("""
              (() => {
                if (window.__codexDashboard?.requestAppServer) return true;
                window.__codexDashboard ??= {};
                (contractSource)
                window.__codexDashboard.requestAppServer = async ({method, params}) => {
                  try {
                    const client = await codexUIContracts.localAppServerClient();
                    return JSON.stringify({result: await client.sendRequest(method, params, {timeoutMs: 15000})});
                  } catch (error) {
                    return JSON.stringify({error: {message: error.message}});
                  }
                };
                return true;
              })()
            """, in: target)
        }
        let main = try XCTUnwrap(connections.first)
        let initial = try await main.snapshot()
        let pins = try await main.pinned(in: initial)
        XCTAssertFalse(initial.isEmpty)
        XCTAssertFalse(pins.isEmpty, "Select a fixture with native pins to exercise stale-file recovery")
        await mirror.synchronize(endpoints: endpoints)
        if let error = mirror.lastError { throw DashboardError.synchronizationFailed(error) }
        for connection in connections {
            let actual = try await connection.snapshot()
            let actualPins = try await connection.pinned(in: actual)
            XCTAssertEqual(actual, initial, "Mirroring preserves project IDs, names, roots, and order")
            XCTAssertEqual(actualPins, pins)
            let targets = await connection.client.mainRendererTargets()
            let target = try XCTUnwrap(targets.first)
            let projectNames = try JSONEncoder().encode(initial.map(\.name))
            let visible = try await connection.client.evaluateBoolean("""
                (() => {
                  const labels = [...document.querySelectorAll('[data-app-action-sidebar-project-label]')]
                    .filter(row => row.checkVisibility()).map(row => row.textContent.trim());
                  return \(String(decoding: projectNames, as: UTF8.self)).every(name => labels.includes(name));
                })()
                """, in: target)
            XCTAssertTrue(visible)
        }
    }
}
