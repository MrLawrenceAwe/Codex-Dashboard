import Foundation

@MainActor
final class ProjectSyncConnection {
    struct Endpoint: Equatable {
        let id: String
        let home: URL
        let port: Int
    }

    let endpoint: Endpoint
    var id: String { endpoint.id }
    let client: any DevToolsServing
    init(endpoint: Endpoint, client: (any DevToolsServing)? = nil) {
        self.endpoint = endpoint
        let port = endpoint.port
        self.client = client ?? DevToolsClient(portProvider: { port })
    }
    func disconnect() async { await client.disconnect() }

    func request(_ method: String, _ params: [String: Any]) async throws -> Data {
        guard let target = await client.mainRendererTargets().first else { throw DashboardError.rendererTimedOut }
        let script = try RendererScript.appServerRequest(method: method, params: params)
        guard let response = try await client.evaluateString(script, in: target, timeout: .seconds(23)) else {
            throw DashboardError.synchronizationFailed("The project connection is not ready.")
        }
        let data = Data(response.utf8)
        if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], let error = object["error"] as? [String: Any] {
            throw DashboardError.synchronizationFailed(error["message"] as? String ?? "Project request failed.")
        }
        return data
    }

    func snapshot() async throws -> [CodexProject] {
        try await snapshotWithPresentation().projects
    }

    func snapshotWithPresentation() async throws -> (projects: [CodexProject], presentation: ProjectListPresentation) {
        struct Page: Decodable {
            struct Result: Decodable { let data: [CodexProject]; let nextCursor: String? }
            let result: Result
        }
        var projects: [CodexProject] = [], cursor: String?
        repeat {
            var params: [String: Any] = ["limit": 100, "sortKey": "position"]
            if let cursor { params["cursor"] = cursor }
            let page = try JSONDecoder().decode(Page.self, from: await request("project/list", params))
            projects += page.result.data; cursor = page.result.nextCursor
        } while cursor != nil
        // Account-bound remote projects are not part of the shared local list.
        let local = projects.filter { !$0.roots.isEmpty && $0.roots.allSatisfy { $0.path.hasPrefix("/") } }
        let presentation = try await presentation(projects: local)
        let byID = Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) })
        let known = Set(presentation.orderedAppServerProjectIDs)
        let ordered = presentation.orderedAppServerProjectIDs.compactMap { byID[$0] } + local.filter { !known.contains($0.id) }
        return (ordered, presentation)
    }

    func pinned(in snapshot: [CodexProject]) async throws -> [String] {
        try await presentation(projects: snapshot).pinnedAppServerProjectIDs
    }

    @discardableResult
    func setPresentation(order: [String], pinned: [String], snapshot: [CodexProject],
                         removingAppServerProjectIDs: Set<String> = [],
                         observedSidebarOrder: [String]? = nil,
                         observedSidebarPins: [String]? = nil,
                         acknowledge: (_ order: [String]?, _ pinned: [String]?) throws -> Void = { _, _ in }) async throws -> Bool {
        let current = try await presentation(projects: snapshot)
        if let observedSidebarOrder, current.sidebarOrderIDs != observedSidebarOrder { return false }
        if let observedSidebarPins, current.sidebarPinnedIDs != observedSidebarPins { return false }
        let sidebarOrderIDs = current.merging(appServerProjectIDs: order, into: current.sidebarOrderIDs, removingAppServerProjectIDs: removingAppServerProjectIDs)
        let sidebarPinnedIDs = current.merging(appServerProjectIDs: pinned, into: current.sidebarPinnedIDs, removingAppServerProjectIDs: removingAppServerProjectIDs)
        guard try await setPresentationField("pinned-project-ids", setter: "services.projectPresentation?.setPinnedProjects",
                                             ids: sidebarPinnedIDs, observed: current.sidebarPinnedIDs, snapshot: snapshot,
                                             read: \.sidebarPinnedIDs) else { return false }
        // Record each confirmed field before trying the next. A concurrent
        // reorder must not turn this pin write into a new user edit next pass.
        try acknowledge(nil, pinned)
        guard try await setPresentationField("project-order", setter: "services.projects?.setProjectOrder",
                                             ids: sidebarOrderIDs, observed: current.sidebarOrderIDs, snapshot: snapshot,
                                             read: \.sidebarOrderIDs) else { return false }
        try acknowledge(order, nil)
        return true
    }

    private func setPresentationField(_ key: String, setter: String, ids: [String], observed: [String],
                                      snapshot: [CodexProject], read: KeyPath<ProjectListPresentation, [String]>) async throws -> Bool {
        guard ids != observed else { return true }
        let data = try JSONSerialization.data(withJSONObject: ["key": key, "ids": ids, "observed": observed])
        let result = try await useNativeProjectServices(input: data, body: """
          if (typeof \(setter) !== 'function') return null;
          const current = (await services.applicationState.read(request.key))?.value ?? [];
          if (JSON.stringify(current) !== JSON.stringify(request.observed)) return 'deferred';
          await \(setter)(request.ids);
          return 'applied';
        """)
        if result == "deferred" { return false }
        guard result == "applied" else {
            throw DashboardError.synchronizationFailed("Codex’s native project controls are unavailable.")
        }
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            let saved = try await presentation(projects: snapshot)
            if saved[keyPath: read] == ids { return true }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        throw DashboardError.synchronizationFailed("Codex did not confirm the shared project sidebar update.")
    }

    func refreshSidebar(snapshot: [CodexProject], removingAppServerProjectIDs: Set<String>) async throws {
        let presentation = try await presentation(projects: snapshot)
        let removedSidebarIDs = removingAppServerProjectIDs.reduce(into: presentation.duplicateSidebarIDs.union(removingAppServerProjectIDs)) {
            $0.formUnion(presentation.inactiveAliasesByAppServerProjectID[$1] ?? [])
        }
        let projects: [[String: Any]] = snapshot.map { project in
            let sidebarProjectID = presentation.sidebarProjectID(for: project.id)
            let folders = project.roots.map(\.path)
            return ["id": sidebarProjectID, "name": project.name, "rootPaths": folders]
        }
        guard !projects.isEmpty || !removedSidebarIDs.isEmpty else { return }
        let data = try JSONSerialization.data(withJSONObject: ["projects": projects, "removed": Array(removedSidebarIDs)])
        let result = try await useNativeProjectServices(input: data, body: """
          if (typeof services.applicationState?.write !== 'function' ||
              typeof services.projectCatalog?.readLocalProjects !== 'function') return null;
          const current = await services.projectCatalog.readLocalProjects() ?? {};
          const next = { ...current };
          let changed = false;
          for (const id of request.removed) {
            if (next[id] === undefined) continue;
            delete next[id];
            changed = true;
          }
          for (const project of request.projects) {
            const existing = current[project.id];
            if (existing?.name === project.name &&
                JSON.stringify(existing.rootPaths) === JSON.stringify(project.rootPaths)) continue;
            changed = true;
            next[project.id] = {
              ...existing, ...project, createdAt: existing?.createdAt ?? Date.now(), updatedAt: Date.now()
            };
          }
          if (!changed) return 'applied';
          const result = await services.applicationState.write('local-projects', next);
          return result?.success === true ? 'applied' : null;
        """)
        guard result == "applied" else {
            throw DashboardError.synchronizationFailed("Codex’s native project controls are unavailable.")
        }
    }

    private func presentation(projects: [CodexProject]) async throws -> ProjectListPresentation {
        let input = try JSONSerialization.data(withJSONObject: ["project-order", "pinned-project-ids", "app-server-project-id-by-legacy-project-id-by-host"])
        let raw = try await useNativeProjectServices(input: input, timeout: .seconds(10), body: """
          const values = await Promise.all(request.map(key => services.applicationState.read(key)));
          const state = Object.fromEntries(request.map((key, i) => [key, values[i]?.value]));
          state['local-projects'] = await services.projectCatalog.readLocalProjects() ?? {};
          return JSON.stringify(state);
        """)
        guard let raw,
              let state = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
            throw DashboardError.synchronizationFailed("Codex’s live project presentation is unavailable.")
        }
        return ProjectListPresentation.read(state: state, projects: projects, hostID: ProjectListPresentation.hostID(home: endpoint.home))
    }

    private func useNativeProjectServices(input: Data, timeout: Duration = .seconds(4), body: String) async throws -> String? {
        guard let target = await client.mainRendererTargets().first else { throw DashboardError.rendererTimedOut }
        let script = Self.nativeProjectServicesExpression(input: input, body: body)
        return try await client.evaluateString(script, in: target, timeout: timeout)
    }

    private static func nativeProjectServicesExpression(input: Data, body: String) -> String {
        """
        (async () => {
          const request = \(String(decoding: input, as: UTF8.self));
          // Use the already loaded renderer runtime. Codex hashes the entry
          // script and uses different module IDs across desktop builds.
          const entry = [...document.scripts].reverse().find(script =>
            script.type === 'module' && script.src.startsWith(location.origin + '/assets/'));
          if (!entry) return null;
          const runtime = (await import(entry.src)).__webpack_require__;
          if (!runtime?.m) return null;
          const moduleID = Object.keys(runtime.m).find(id => {
            const factory = String(runtime.m[id]);
            return factory.includes('setAppServices:') && factory.includes('appServices:');
          });
          const services = moduleID && runtime(moduleID).appServices;
          if (!services) return null;
          \(body)
        })()
        """
    }

    func create(sharedID: String, value: SharedProjectCatalog.Value) async throws -> String {
        var metadata = value.metadata; metadata[SharedProjectCatalog.marker] = sharedID
        let data = try await request("project/create", ["idempotencyKey": "dashboard-shared-\(sharedID)",
            "name": value.name, "roots": value.roots.map { ["path": $0.path] }, "metadata": metadata])
        struct Response: Decodable { struct Result: Decodable { let project: CodexProject }; let result: Result }
        return try JSONDecoder().decode(Response.self, from: data).result.project.id
    }

    func update(appServerProjectID: String, sharedID: String, value: SharedProjectCatalog.Value) async throws {
        var metadata = value.metadata; metadata[SharedProjectCatalog.marker] = sharedID
        _ = try await request("project/update", ["projectId": appServerProjectID, "name": value.name,
            "roots": value.roots.map { ["path": $0.path] }, "metadata": metadata])
    }
    func delete(appServerProjectID: String) async throws { _ = try await request("project/delete", ["projectId": appServerProjectID]) }
}
