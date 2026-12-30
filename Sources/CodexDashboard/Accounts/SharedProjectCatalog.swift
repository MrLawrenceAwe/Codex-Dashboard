import Foundation

/// A three-way merge baseline for the shared folder list. Chats never enter it.
struct SharedProjectCatalog: Codable, Equatable {
    static let marker = "codex-dashboard-shared-project-id"
    struct Value: Codable, Equatable {
        var name: String
        var roots: [CodexProject.Root]
        var metadata: [String: String]
        init(_ project: CodexProject) {
            name = project.name; roots = project.roots; metadata = project.metadata
            metadata.removeValue(forKey: SharedProjectCatalog.marker)
        }
        func project(id: String) -> CodexProject {
            .init(id: id, name: name, roots: roots, metadata: metadata)
        }
    }
    struct Replica: Codable, Equatable {
        var links: [String: String] = [:]
        var observed: [String: Value] = [:]
        var order: [String] = []
        var pinned: [String]?
        // Retain the previous identity until the sidebar has caught up, even across restarts.
        var replacedLinks: [String: String]?
        var retiredAppServerProjectIDs = Set<String>()

        private enum CodingKeys: String, CodingKey {
            case links, observed, order, pinned, replacedLinks
            case retiredAppServerProjectIDs = "retiredLocalIDs"
        }
    }
    var version = 1
    var projects: [String: Value] = [:]
    var order: [String] = []
    var pinned: [String] = []
    var deleted = Set<String>()
    var replicas: [String: Replica] = [:]

    mutating func observe(replicaID: String, snapshot: [CodexProject], presentation: ProjectListPresentation? = nil) {
        let fresh = replicas[replicaID] == nil
        var replica = replicas[replicaID] ?? Replica()
        let present = Set(snapshot.map(\.id))
        // A replacement registration can carry the same shared ID. Keep its
        // previous values for merging edits until all markers have been matched.
        var missing: [String: Value] = [:]
        for (appServerProjectID, sharedID) in replica.links where !present.contains(appServerProjectID) {
            guard let base = replica.observed[appServerProjectID] else { continue }
            replica.retiredAppServerProjectIDs.insert(appServerProjectID)
            missing[sharedID] = base
        }
        var claimed = Set(replica.links.filter { present.contains($0.key) }.map(\.value))
        var added = Set<String>()
        for project in snapshot {
            let value = Value(project)
            var sharedID = replica.links[project.id]
            if sharedID == nil, let marker = project.metadata[Self.marker], !claimed.contains(marker),
               projects[marker] != nil || deleted.contains(marker) {
                sharedID = marker
            }
            if sharedID == nil, fresh {
                // Adopt identical imports once. A folder can belong to multiple
                // groups with different names or metadata.
                sharedID = order.first { !claimed.contains($0) && projects[$0] == value }
            }
            if sharedID == nil {
                let id = UUID().uuidString
                sharedID = id
                projects[id] = value
                if fresh { order.append(id) }
                else { added.insert(id) }
            }
            guard let id = sharedID else { continue }
            claimed.insert(id)
            replica.links[project.id] = id
            if let base = replica.observed[project.id] ?? missing[id], var merged = projects[id] {
                if value.name != base.name { merged.name = value.name }
                if value.roots != base.roots { merged.roots = value.roots }
                for key in Set(base.metadata.keys).union(value.metadata.keys) where base.metadata[key] != value.metadata[key] {
                    merged.metadata[key] = value.metadata[key]
                }
                projects[id] = merged
            }
        }
        for sharedID in missing.keys where !claimed.contains(sharedID) {
            projects.removeValue(forKey: sharedID)
            order.removeAll { $0 == sharedID }
            deleted.insert(sharedID)
            pinned.removeAll { $0 == sharedID }
        }
        var currentOrder = snapshot.compactMap { replica.links[$0.id] }.filter { projects[$0] != nil }
        var pins = presentation?.pinnedAppServerProjectIDs
        if let presentation, !missing.isEmpty || replica.replacedLinks != nil {
            // Only carry a retired ID while the sidebar still uses it for a live replacement.
            var currentIDs: [String: String] = [:]
            for project in snapshot {
                if let id = replica.links[project.id] { currentIDs[id] = project.id }
            }
            let referenced = presentation.referencedProjectIDs
            let links = replica.links.merging(replica.replacedLinks ?? [:]) { current, _ in current }
            let replaced = links.filter { key, id in
                !present.contains(key) && referenced.contains(key) && currentIDs[id] != nil
            }
            replica.replacedLinks = replaced.isEmpty ? nil : replaced
            if !replaced.isEmpty {
                let replacements = replaced.compactMapValues { currentIDs[$0] }
                let ordered = presentation.resolve(presentation.sidebarOrderIDs, replacements: replacements)
                    .compactMap { replica.links[$0] }.filter { projects[$0] != nil }
                let known = Set(ordered)
                currentOrder = ordered + currentOrder.filter { !known.contains($0) }
                pins = presentation.resolve(presentation.sidebarPinnedIDs, replacements: replacements)
            }
        }
        let common = Set(currentOrder).intersection(replica.order)
        let observedOrder = currentOrder.filter { common.contains($0) }
        if replica.order.filter({ common.contains($0) }) != observedOrder {
            // Reorder the known projects in their existing slots, preserving projects
            // that were added in another window and are not yet in this snapshot.
            var reordered = observedOrder.makeIterator()
            order = order.map { common.contains($0) ? reordered.next() ?? $0 : $0 }
        }
        if !added.isEmpty {
            // Use the visible projects' positions in the merged order so an
            // insertion keeps its place even when those projects trade places.
            let visible = Set(currentOrder).subtracting(added)
            var positions = order.indices.reversed().filter { visible.contains(order[$0]) }.makeIterator()
            var insertionIndex = order.endIndex
            for id in currentOrder.reversed() {
                if added.contains(id) {
                    order.insert(id, at: insertionIndex)
                } else if let position = positions.next() {
                    insertionIndex = position
                }
            }
        }
        replica.links = replica.links.filter { present.contains($0.key) }
        replica.observed = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.id, Value($0)) })
        replica.order = currentOrder
        replicas[replicaID] = replica
        if let pins { observePinned(replicaID: replicaID, appServerProjectIDs: pins) }
    }

    mutating func observePinned(replicaID: String, appServerProjectIDs: [String]) {
        guard var replica = replicas[replicaID] else { return }
        let current = appServerProjectIDs.compactMap { replica.links[$0] }.filter { projects[$0] != nil }
        let previous = Set(replica.pinned ?? [])
        let removed = previous.subtracting(current)
        pinned.removeAll { removed.contains($0) }
        for id in current where !previous.contains(id) && !pinned.contains(id) {
            pinned.append(id)
        }
        replica.pinned = current
        replicas[replicaID] = replica
    }

    mutating func retire(replicaID: String, appServerProjectID: String) {
        replicas[replicaID]?.retiredAppServerProjectIDs.insert(appServerProjectID)
        replicas[replicaID]?.links.removeValue(forKey: appServerProjectID)
        replicas[replicaID]?.observed.removeValue(forKey: appServerProjectID)
    }

    mutating func acknowledgeProject(replicaID: String, appServerProjectID: String, sharedID: String, value: Value) {
        replicas[replicaID]?.links[appServerProjectID] = sharedID
        replicas[replicaID]?.observed[appServerProjectID] = value
    }

    mutating func acknowledgePresentation(replicaID: String, order: [String]?, pinned: [String]?) {
        guard var replica = replicas[replicaID] else { return }
        if let order { replica.order = order.compactMap { replica.links[$0] } }
        if let pinned { replica.pinned = pinned.compactMap { replica.links[$0] } }
        replicas[replicaID] = replica
    }
}
