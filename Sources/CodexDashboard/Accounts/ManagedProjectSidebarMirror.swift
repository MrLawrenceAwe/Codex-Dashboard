import Foundation

/// Mirrors the live presentation of a single managed project catalog across its windows.
@MainActor
final class ManagedProjectSidebarMirror {
    struct Endpoint {
        let id: String
        let home: URL
        let port: Int
    }

    private var connections: [String: (connection: ProjectSyncConnection, port: Int)] = [:]
    private(set) var lastError: String?

    func synchronize(endpoints: [Endpoint]) async {
        let live = Set(endpoints.map(\.id))
        for id in Array(connections.keys) where !live.contains(id) {
            if let entry = connections.removeValue(forKey: id) { await entry.connection.disconnect() }
        }
        for endpoint in endpoints {
            if let existing = connections[endpoint.id] {
                if existing.port == endpoint.port, existing.connection.home == endpoint.home { continue }
                connections.removeValue(forKey: endpoint.id)
                await existing.connection.disconnect()
            }
            let port = endpoint.port
            let connection = ProjectSyncConnection(id: endpoint.id, home: endpoint.home, port: { port })
            connections[endpoint.id] = (connection, port)
        }
        guard let sourceID = endpoints.first?.id, let source = connections[sourceID]?.connection else {
            lastError = nil
            return
        }
        do {
            let projects = try await source.snapshot()
            let pinned = try await source.pinned(in: projects)
            for endpoint in endpoints {
                guard let connection = connections[endpoint.id]?.connection, try await source.snapshot() == projects else { continue }
                try await connection.refreshSidebar(snapshot: projects, removingAppServerProjectIDs: [])
                try await connection.setPresentation(order: projects.map(\.id), pinned: pinned, snapshot: projects)
            }
            lastError = nil
        } catch { lastError = error.localizedDescription }
    }

    func disconnect() async {
        await synchronize(endpoints: [])
    }
}
