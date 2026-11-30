import Foundation

/// Synchronizes project registrations through each window's own app-server so
/// Codex receives its normal project-change notifications and refreshes its UI.
@MainActor
final class SharedProjectSynchronizer {
    private let file: URL
    private var catalog: SharedProjectCatalog
    private var connections: [String: ProjectSyncConnection] = [:]
    private(set) var lastError: String?

    init(file: URL = CodexConfiguration.dashboardSupportDirectory().appendingPathComponent("shared-projects.json")) throws {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            catalog = try JSONDecoder().decode(SharedProjectCatalog.self, from: Data(contentsOf: file))
            guard catalog.version == 1 else { throw DashboardError.synchronizationFailed("Unsupported shared project list version.") }
        } else { catalog = SharedProjectCatalog() }
    }

    func synchronize(endpoints: [ProjectSyncConnection.Endpoint]) async {
        guard endpoints.count > 1 else {
            await disconnect()
            lastError = nil
            return
        }
        let live = Set(endpoints.map(\.id))
        for id in Array(connections.keys) where !live.contains(id) {
            if let removed = connections.removeValue(forKey: id) { await removed.disconnect() }
        }
        for endpoint in endpoints where connections[endpoint.id]?.endpoint != endpoint {
            if let previous = connections.removeValue(forKey: endpoint.id) { await previous.disconnect() }
            connections[endpoint.id] = ProjectSyncConnection(endpoint: endpoint)
        }
        do {
            var snapshots: [String: (projects: [CodexProject], presentation: ProjectListPresentation)] = [:]
            var readError: String?
            for endpoint in endpoints {
                guard let connection = connections[endpoint.id] else { continue }
                do { snapshots[endpoint.id] = try await connection.snapshotWithPresentation() }
                catch { readError = error.localizedDescription }
            }
            guard catalog.replicas["main"] != nil || snapshots["main"] != nil else {
                lastError = readError
                return
            }
            let order = snapshots.keys.sorted { ($0 == "main" ? 0 : 1, $0) < ($1 == "main" ? 0 : 1, $1) }
            for id in order {
                guard let snapshot = snapshots[id] else { continue }
                catalog.observe(replicaID: id, snapshot: snapshot.projects)
                catalog.observePinned(replicaID: id, appServerProjectIDs: snapshot.presentation.pinnedAppServerProjectIDs)
            }
            // Persist the merged intent before writes. Create requests are
            // idempotent and carry the shared ID for recovery after interruption.
            try save()
            for id in order {
                guard let connection = connections[id], let snapshot = snapshots[id] else { continue }
                do {
                    try await apply(to: connection, snapshot: snapshot.projects,
                                    observedPresentation: snapshot.presentation)
                }
                catch { readError = error.localizedDescription }
            }
            lastError = readError
        } catch { lastError = error.localizedDescription }
    }

    private func apply(to connection: ProjectSyncConnection, snapshot: [CodexProject],
                       observedPresentation: ProjectListPresentation) async throws {
        let id = connection.id
        guard let replica = catalog.replicas[id] else { return }
        // Do not overwrite edits made while other windows were being read.
        guard try await connection.snapshot() == snapshot else { return }
        var changed = false
        for project in snapshot {
            guard let sharedID = replica.links[project.id] else { continue }
            if catalog.deleted.contains(sharedID) {
                try await connection.delete(appServerProjectID: project.id)
                catalog.retire(replicaID: id, appServerProjectID: project.id)
            } else if let value = catalog.projects[sharedID],
                      value != SharedProjectCatalog.Value(project) || project.metadata[SharedProjectCatalog.marker] != sharedID {
                try await connection.update(appServerProjectID: project.id, sharedID: sharedID, value: value)
                catalog.acknowledgeProject(replicaID: id, appServerProjectID: project.id, sharedID: sharedID, value: value)
            } else {
                continue
            }
            try save()
            changed = true
        }
        let mapped = Set(snapshot.compactMap { replica.links[$0.id] })
        for sharedID in catalog.order where !mapped.contains(sharedID) {
            guard let value = catalog.projects[sharedID] else { continue }
            let appServerProjectID = try await connection.create(sharedID: sharedID, value: value)
            catalog.acknowledgeProject(replicaID: id, appServerProjectID: appServerProjectID, sharedID: sharedID, value: value)
            try save()
            changed = true
        }
        // A read after our writes can include concurrent user edits. Keep the
        // baseline tied to the operations we acknowledged.
        let actual = changed ? try await connection.snapshot() : snapshot
        let links = catalog.replicas[id]?.links ?? [:]
        var appServerIDBySharedID: [String: String] = [:]
        for project in actual {
            if let sharedID = links[project.id], appServerIDBySharedID[sharedID] == nil {
                appServerIDBySharedID[sharedID] = project.id
            }
        }
        let desired = catalog.order.compactMap { appServerIDBySharedID[$0] }
        let desiredPinned = catalog.pinned.compactMap { appServerIDBySharedID[$0] }
        let removed = catalog.replicas[id]?.retiredAppServerProjectIDs ?? []
        try await connection.refreshSidebar(snapshot: actual, removingAppServerProjectIDs: removed)
        guard try await connection.setPresentation(order: desired, pinned: desiredPinned, snapshot: actual,
                                                   removingAppServerProjectIDs: removed,
                                                   observedSidebarOrder: observedPresentation.sidebarOrderIDs,
                                                   observedSidebarPins: observedPresentation.sidebarPinnedIDs) else {
            return // Observe the edit on the next pass before acknowledging presentation.
        }
        catalog.acknowledgePresentation(replicaID: id, order: desired, pinned: desiredPinned)
        try save()
    }

    private func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(catalog)
        if (try? Data(contentsOf: file)) == data { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func disconnect() async {
        let previous = connections.values
        connections.removeAll()
        for connection in previous { await connection.disconnect() }
    }
}
