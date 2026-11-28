import Foundation

/// Mirrors the live presentation of a single managed project catalog across its windows.
@MainActor
final class ManagedProjectSidebarMirror {
    private var connections: [String: ProjectSyncConnection] = [:]
    private(set) var lastError: String?

    func synchronize(endpoints: [ProjectSyncConnection.Endpoint]) async {
        let live = Set(endpoints.map(\.id))
        for id in Array(connections.keys) where !live.contains(id) {
            if let connection = connections.removeValue(forKey: id) { await connection.disconnect() }
        }
        for endpoint in endpoints where connections[endpoint.id]?.endpoint != endpoint {
            if let previous = connections.removeValue(forKey: endpoint.id) { await previous.disconnect() }
            connections[endpoint.id] = ProjectSyncConnection(endpoint: endpoint)
        }
        guard let sourceID = endpoints.first?.id, let source = connections[sourceID] else {
            lastError = nil
            return
        }
        do {
            let projects = try await source.snapshot()
            let pinned = try await source.pinned(in: projects)
            for endpoint in endpoints {
                guard let connection = connections[endpoint.id], try await source.snapshot() == projects else { continue }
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
