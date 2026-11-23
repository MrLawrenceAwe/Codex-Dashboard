import Foundation

/// Native sidebar IDs may predate app-server IDs. Translate the existing mapping
/// rather than copying account state or writing a running app's preferences file.
struct ProjectListPresentation {
    let orderedAppServerProjectIDs: [String]
    let pinnedAppServerProjectIDs: [String]
    let sidebarOrderIDs: [String]
    let sidebarPinnedIDs: [String]
    private let unresolvedSidebarIDs: Set<String>
    let inactiveAliasesByAppServerProjectID: [String: Set<String>]
    private let sidebarIDsByAppServerID: [String: String]
    let duplicateSidebarIDs: Set<String>

    static func hostID(home: URL) -> String {
        "local:" + home.standardizedFileURL.path
    }

    static func read(state: [String: Any], projects: [CodexProject], hostID: String) -> Self {
        let appServerProjectIDs = Set(projects.map(\.id))
        let hosts = state["app-server-project-id-by-legacy-project-id-by-host"] as? [String: [String: String]] ?? [:]
        let aliases = hosts[hostID] ?? [:]
        let cached = state["local-projects"] as? [String: Any] ?? [:]
        let active = Set(cached.keys)
            .union(state["project-order"] as? [String] ?? [])
            .union(state["pinned-project-ids"] as? [String] ?? [])
        var appServerIDsBySidebarAlias: [String: String] = [:]
        var sidebarIDsByAppServerID: [String: String] = [:]
        for (sidebarProjectID, appServerProjectID) in aliases.sorted(by: { $0.key < $1.key })
            where appServerProjectIDs.contains(appServerProjectID) && !appServerProjectIDs.contains(sidebarProjectID) {
            appServerIDsBySidebarAlias[sidebarProjectID] = appServerProjectID
            if let preferred = sidebarIDsByAppServerID[appServerProjectID],
               active.contains(preferred) || !active.contains(sidebarProjectID) { continue }
            sidebarIDsByAppServerID[appServerProjectID] = sidebarProjectID
        }
        // The native importer can import a duplicate when the cache also contains
        // a mapped project under its app-server ID.
        let duplicates = Set(cached.keys.filter { key in
            guard let appServerProjectID = appServerProjectIDs.contains(key) ? key : appServerIDsBySidebarAlias[key]
            else { return false }
            return key != (sidebarIDsByAppServerID[appServerProjectID] ?? appServerProjectID)
        })
        func translate(_ key: String) -> [String] {
            var seen = Set<String>()
            return (state[key] as? [String] ?? []).compactMap {
                let id = appServerProjectIDs.contains($0) ? $0 : appServerIDsBySidebarAlias[$0]
                guard let id, seen.insert(id).inserted else { return nil }
                return id
            }
        }
        let sidebarOrderIDs = state["project-order"] as? [String] ?? []
        let sidebarPinnedIDs = state["pinned-project-ids"] as? [String] ?? []
        let unresolvedSidebarIDs = Set(sidebarOrderIDs + sidebarPinnedIDs).filter {
            !appServerProjectIDs.contains($0) && appServerIDsBySidebarAlias[$0] == nil
        }
        var inactiveAliases: [String: Set<String>] = [:]
        for (sidebarProjectID, appServerProjectID) in aliases
            where appServerIDsBySidebarAlias[sidebarProjectID] == nil && !appServerProjectIDs.contains(sidebarProjectID) {
            inactiveAliases[appServerProjectID, default: []].insert(sidebarProjectID)
        }
        return .init(orderedAppServerProjectIDs: translate("project-order"),
                     pinnedAppServerProjectIDs: translate("pinned-project-ids"),
                     sidebarOrderIDs: sidebarOrderIDs, sidebarPinnedIDs: sidebarPinnedIDs, unresolvedSidebarIDs: unresolvedSidebarIDs,
                     inactiveAliasesByAppServerProjectID: inactiveAliases, sidebarIDsByAppServerID: sidebarIDsByAppServerID,
                     duplicateSidebarIDs: duplicates)
    }

    func sidebarProjectID(for appServerProjectID: String) -> String {
        sidebarIDsByAppServerID[appServerProjectID] ?? appServerProjectID
    }

    func merging(appServerProjectIDs: [String], into storedSidebarIDs: [String], removingAppServerProjectIDs: Set<String> = []) -> [String] {
        let desired = appServerProjectIDs.map { sidebarProjectID(for: $0) }
        var result: [String] = [], index = 0
        let removedSidebarIDs = removingAppServerProjectIDs.reduce(into: removingAppServerProjectIDs) {
            $0.formUnion(inactiveAliasesByAppServerProjectID[$1] ?? [])
        }
        for id in storedSidebarIDs where !removedSidebarIDs.contains(id) {
            if unresolvedSidebarIDs.contains(id) { result.append(id) }
            else if index < desired.count { result.append(desired[index]); index += 1 }
        }
        result += desired.dropFirst(index)
        return result
    }
}
