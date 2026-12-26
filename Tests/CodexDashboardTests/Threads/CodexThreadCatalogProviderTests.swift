import XCTest

@testable import CodexDashboard

final class CodexThreadCatalogProviderTests: XCTestCase {
    func testGitCheckpointSurvivesStartingAndAbortingANewResponse() async throws {
        let now: Int64 = 2_000_000_000
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-checkpoint-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let git = try await Subprocess.run(executableURL: GitExecutable.url,
            arguments: ["init", root.path], timeout: 3)
        XCTAssertEqual(git.terminationStatus, 0)
        let file = root.appendingPathComponent("notes.txt")
        try Data("completed edits".utf8).write(to: file)
        let database = try CodexTestFixtures.makeStateDatabase(now: now, runningWorkspacePath: root.path,
            runningLifecycleEvents: ["task_complete"], testCase: self)
        let query = try await Subprocess.run(executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [database.path, "SELECT rollout_path FROM threads WHERE id = 'running';"], timeout: 3)
        let rollout = URL(fileURLWithPath: String(decoding: query.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        let provider = CodexThreadCatalogProvider(stateDatabaseURL: database)
        let launch = Date(timeIntervalSince1970: TimeInterval(now))
        func thread() async throws -> ThreadSummary {
            let catalog = try await provider.loadCatalog(codexLaunchDate: launch, requiredThreadIDs: [])
            return try XCTUnwrap(catalog.threads.first { $0.id == "running" })
        }
        func append(_ type: String, at time: Int64) throws {
            let timestamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(time)))
            let line = "{\"timestamp\":\"\(timestamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"\(type)\"}}\n"
            let handle = try FileHandle(forWritingTo: rollout)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
        }
        var current = try await thread()
        XCTAssertNil(current.latestLifecycleEvent, "Old events remain excluded from completion notifications")
        XCTAssertFalse(current.gitActionsBlockedUntilCompletion, "The raw pre-launch completion still establishes a Git checkpoint")
        try append("task_started", at: now + 1)
        current = try await thread()
        XCTAssertEqual(current.runState, .running)
        XCTAssertFalse(RendererThread(current).gitActionsBlockedUntilCompletion)
        try Data("new response edits".utf8).write(to: file)
        current = try await thread()
        XCTAssertTrue(RendererThread(current).gitActionsBlockedUntilCompletion)
        try append("turn_aborted", at: now + 2)
        current = try await thread()
        XCTAssertEqual(current.runState, .idle)
        XCTAssertTrue(current.gitActionsBlockedUntilCompletion)
        try append("task_complete", at: now + 3)
        current = try await thread()
        XCTAssertFalse(current.gitActionsBlockedUntilCompletion)
    }

    func testBlockedNestedProjectAlsoBlocksSavedParentButNotIndependentRepository() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let subfolder = root.appendingPathComponent("src")
        let independent = root.appendingPathComponent("independent")
        for directory in [subfolder, independent] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for repo in [root, independent] {
            _ = try await ReviewGitCommand.output(["init"], at: repo.path)
        }
        let db = try CodexTestFixtures.makeStateDatabase(now: 2_000_000_000, runningWorkspacePath: subfolder.path,
                                                         runningLifecycleEvents: ["task_started"], testCase: self)
        let setup = """
        INSERT INTO projects (id, name) VALUES ('parent', 'Parent'), ('independent', 'Independent');
        INSERT INTO project_roots (project_id, path) VALUES ('parent', \(sqlStringLiteral(root.path))),
            ('independent', \(sqlStringLiteral(independent.path)));
        """
        let result = try await Subprocess.run(executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [db.path, setup], timeout: 3)
        XCTAssertEqual(result.terminationStatus, 0)
        let catalog = try await CodexThreadCatalogProvider(stateDatabaseURL: db)
            .loadCatalog(codexLaunchDate: .distantPast, requiredThreadIDs: [])
        XCTAssertEqual(catalog.blockedProjectPaths, Set([root.path, subfolder.path].map(FileSystemPath.canonicalPath)))
    }

    func testToolWorkBlocksSavedRepositoryWithoutLoadedChatsUntilCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = root.appendingPathComponent("origin")
        let target = root.appendingPathComponent("target")
        for repo in [origin, target] {
            _ = try await ReviewGitCommand.output(["init", repo.path], at: root.deletingLastPathComponent().path)
        }
        let db = try CodexTestFixtures.makeStateDatabase(now: 2_000_000_000, runningWorkspacePath: origin.path,
            runningLifecycleEvents: ["task_started"], testCase: self)
        let setup = """
        INSERT INTO projects (id, name) VALUES ('target', 'Target');
        INSERT INTO project_roots (project_id, path) VALUES ('target', \(sqlStringLiteral(target.path)));
        SELECT rollout_path FROM threads WHERE id = 'running';
        """
        let result = try await Subprocess.run(executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [db.path, setup], timeout: 3)
        XCTAssertEqual(result.terminationStatus, 0)
        let path = String(decoding: result.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        let provider = CodexThreadCatalogProvider(stateDatabaseURL: db)
        let key = FileSystemPath.canonicalPath(target.path)
        func blocked() async throws -> Bool {
            let catalog = try await provider.loadCatalog(codexLaunchDate: .distantPast, requiredThreadIDs: [])
            return catalog.blockedProjectPaths.contains(key)
        }
        var locked = try await blocked()
        XCTAssertFalse(locked)
        try Data("edited".utf8).write(to: target.appendingPathComponent("notes.txt"))
        let patch = #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"apply_patch","input":"*** Begin Patch\n*** Update File: \#(target.path)/notes.txt\n*** End Patch"}}"#
        try handle.write(contentsOf: Data((patch + "\n").utf8))
        locked = try await blocked()
        XCTAssertTrue(locked)
        let completion = #"{"timestamp":"2034-01-01T00:00:00Z","type":"event_msg","payload":{"type":"task_complete"}}"#
        try handle.write(contentsOf: Data((completion + "\n").utf8))
        locked = try await blocked()
        XCTAssertFalse(locked)
    }

    func testPreloadedToolHistoriesKeepIndependentPendingTurnsAcrossAppends() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = (0..<9).map { directory.appendingPathComponent(String($0)) }
        let start = #"{"timestamp":"2026-01-01T00:00:00Z","type":"event_msg","payload":{"type":"task_started"}}"#
        let end = #"{"timestamp":"2026-01-01T00:01:00Z","type":"event_msg","payload":{"type":"task_complete"}}"#
        for (index, file) in files.enumerated() {
            let tool = #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"workdir\":\"/tmp/repo\#(index)\"}"}}"#
            try Data("\(start)\n\(tool)\n".utf8).write(to: file)
        }
        var reader = RolloutGitActivityReader()
        reader.preload(files.map(\.path))
        for (index, file) in files.enumerated() {
            if index.isMultiple(of: 2) {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.seekToEnd()
                // Push the start beyond the history limit. Only a preloaded reader
                // can still associate this completion with the original checkout.
                try handle.write(contentsOf: Data(repeating: 32, count: 1_100_000))
                try handle.write(contentsOf: Data(("\n" + end + "\n").utf8))
            }
            let events = reader.activity(at: file.path, startedSince: .distantPast)
            XCTAssertEqual(events.count, 1)
            XCTAssertEqual(events["/tmp/repo\(index)"]?.kind, index.isMultiple(of: 2) ? .completed : .started)
        }
    }

    func testLargeToolOutputPreservesCheckoutUntilCompletion() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let start = """
        {"timestamp":"2026-01-01T00:00:00Z","type":"event_msg","payload":{"type":"task_started"}}
        {"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\\"workdir\\":\\"/tmp/other\\"}"}}
        """
        try Data((start + "\n").utf8).write(to: url)
        var reader = RolloutGitActivityReader()
        XCTAssertEqual(reader.activity(at: url.path, startedSince: .distantPast)["/tmp/other"]?.kind, .started)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let output = """
        {"type":"response_item","payload":{"type":"function_call_output","output":"\(String(repeating: "x", count: 1_100_000))"}}
        {"timestamp":"2026-01-01T00:01:00Z","type":"event_msg","payload":{"type":"task_complete"}}
        """
        try handle.write(contentsOf: Data((output + "\n").utf8))
        XCTAssertEqual(reader.activity(at: url.path, startedSince: .distantPast)["/tmp/other"]?.kind, .completed)
    }

    func testProjectlessToolWorkUnlocksOnlyItsCheckoutAfterSuccessfulCompletion() async throws {
        try await checkToolWork(fromRepository: false)
    }

    func testCrossRepositoryToolWorkUnlocksTargetAfterSuccessfulCompletion() async throws {
        try await checkToolWork(fromRepository: true)
    }

    private func checkToolWork(fromRepository: Bool) async throws {
        let now: Int64 = 2_000_000_000
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        let project = workspace.appendingPathComponent("Tab Tidy")
        let other = workspace.appendingPathComponent("Other Project")
        let outside = workspace.appendingPathComponent("Projectless")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        if fromRepository {
            _ = try await ReviewGitCommand.output(["init"], at: outside.path)
            XCTAssertNotNil(FileSystemPath.gitRepositoryRoot(outside.path))
        }
        for root in [project, other] {
            let git = try await Subprocess.run(executableURL: GitExecutable.url,
                arguments: ["init", root.path], timeout: 3)
            XCTAssertEqual(git.terminationStatus, 0)
            try Data("initial".utf8).write(to: root.appendingPathComponent("notes.txt"))
        }
        let db = try CodexTestFixtures.makeStateDatabase(now: now, runningWorkspacePath: project.path,
            runningLifecycleEvents: ["task_complete"], testCase: self)
        let setup = """
        UPDATE threads SET rollout_path = rollout_path || '-unique' WHERE id = 'updated';
        UPDATE threads SET cwd = \(sqlStringLiteral(outside.path)), project_id = NULL WHERE id = 'updated';
        UPDATE threads SET cwd = \(sqlStringLiteral(other.path)), project_id = 'other' WHERE id = 'idle';
        INSERT INTO projects (id, name) VALUES ('other', 'Other Project');
        INSERT INTO project_roots (project_id, path) VALUES ('other', \(sqlStringLiteral(other.path)));
        SELECT rollout_path FROM threads WHERE id = 'updated';
        """
        let query = try await Subprocess.run(executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [db.path, setup], timeout: 3)
        XCTAssertEqual(query.terminationStatus, 0, String(decoding: query.standardError, as: UTF8.self))
        let rollout = URL(fileURLWithPath: String(decoding: query.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        // The standard fixture reuses this rollout for an unrelated empty chat.
        try Data().write(to: rollout)
        let provider = CodexThreadCatalogProvider(stateDatabaseURL: db)
        func append(_ payload: [String: String], type: String = "event_msg", at time: Int64) throws {
            let timestamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(time)))
            var line = try JSONSerialization.data(withJSONObject: ["timestamp": timestamp, "type": type, "payload": payload])
            line.append(10)
            let handle = try FileHandle(forWritingTo: rollout)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        }
        func blocked() async throws -> [Bool] {
            let catalog = try await provider.loadCatalog(codexLaunchDate: Date(timeIntervalSince1970: TimeInterval(now)),
                requiredThreadIDs: [])
            return try ["running", "idle"].map { id in
                try XCTUnwrap(catalog.threads.first { $0.id == id }).gitActionsBlockedUntilCompletion
            }
        }
        var state = try await blocked()
        XCTAssertEqual(state, [false, false])
        try append(["type": "task_started"], at: now + 1)
        try append(["type": "custom_tool_call", "name": "exec",
                    "input": #"text(await tools.exec_command({cmd: "edit", workdir: "\#(project.path)"}))"#],
                   type: "response_item", at: now + 2)
        for root in [project, other] {
            try Data("edited".utf8).write(to: root.appendingPathComponent("notes.txt"))
        }
        state = try await blocked()
        let deadline = ContinuousClock.now + .seconds(5)
        while state != [true, true], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            state = try await blocked()
        }
        XCTAssertEqual(state, [true, true])
        try append(["type": "turn_aborted"], at: now + 3)
        try append(["type": "task_started"], at: now + 4)
        try append(["type": "task_complete"], at: now + 5)
        state = try await blocked()
        XCTAssertEqual(state, [true, true], "An unrelated completed turn cannot release either checkout")

        try append(["type": "task_started"], at: now + 6)
        try append(["type": "custom_tool_call", "name": "apply_patch",
                    "input": "*** Begin Patch\n*** Update File: \(project.path)/notes.txt\n*** End Patch"],
                   type: "response_item", at: now + 7)
        try append(["type": "task_complete"], at: now + 8)
        state = try await blocked()
        XCTAssertEqual(state, [false, true], "A tool completion unlocks only the checkout used by its tools")
    }

    private func sqlStringLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    func testProjectlessAutomationKeepsNilMembershipBesideAssignedRepositoryChat() async throws {
        let url = try CodexTestFixtures.makeStateDatabase(now: 2_000_000_000, testCase: self)
        let project = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: project) }
        let git = try await Subprocess.run(executableURL: GitExecutable.url,
            arguments: ["init", project.path], timeout: 3)
        XCTAssertEqual(git.terminationStatus, 0)
        let path = sqlStringLiteral(project.path)
        let setup = """
        DELETE FROM project_roots;
        DELETE FROM projects;
        INSERT INTO projects (id, name) VALUES ('companion', 'Job Search Companion');
        INSERT INTO project_roots (project_id, path) VALUES ('companion', \(path));
        UPDATE threads SET cwd = \(path), project_id = NULL;
        UPDATE threads SET thread_source = 'automation' WHERE id = 'running';
        UPDATE threads SET project_id = 'companion' WHERE id = 'updated';
        """
        let result = try await Subprocess.run(executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [url.path, setup], timeout: 3)
        XCTAssertEqual(result.terminationStatus, 0)
        let catalog = try await CodexThreadCatalogProvider(stateDatabaseURL: url)
            .loadCatalog(codexLaunchDate: nil, requiredThreadIDs: [])
        let automation = try XCTUnwrap(catalog.threads.first { $0.id == "running" })
        let assigned = try XCTUnwrap(catalog.threads.first { $0.id == "updated" })
        XCTAssertEqual(automation.projectGroupPath, assigned.projectGroupPath)
        XCTAssertTrue(automation.sharesGroupRepository && assigned.sharesGroupRepository)
        XCTAssertNil(RendererThread(automation).projectID)
        XCTAssertEqual(RendererThread(assigned).projectID, "companion")
    }

    func testReadsAutomationOriginFromMetadataRatherThanTitle() async throws {
        let url = try CodexTestFixtures.makeStateDatabase(now: 2_000_000_000, testCase: self)
        let result = try await Subprocess.run(executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [url.path, "UPDATE threads SET thread_source = 'automation', title = 'Ordinary title' WHERE id = 'running'; UPDATE threads SET title = 'Automation: Indeed feed suggestions' WHERE id = 'idle';"], timeout: 3)
        XCTAssertEqual(result.terminationStatus, 0)
        let catalog = try await CodexThreadCatalogProvider(stateDatabaseURL: url)
            .loadCatalog(codexLaunchDate: nil, requiredThreadIDs: [])
        XCTAssertEqual(catalog.threads.first { $0.id == "running" }?.isScheduledAutomation, true)
        XCTAssertEqual(catalog.threads.first { $0.id == "idle" }?.isScheduledAutomation, false)
    }

    func testCrossProjectCheckoutUsesActualFolderForGitGroupName() async throws {
        let url = try CodexTestFixtures.makeStateDatabase(now: 2_000_000_000, testCase: self)
        let workspace = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let advisor = workspace.appendingPathComponent("CV Fit Advisor")
        let jobs = workspace.appendingPathComponent("Job Hunting")
        let nested = jobs.appendingPathComponent("applications")
        for folder in [advisor, nested] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let git = try await Subprocess.run(executableURL: GitExecutable.url,
            arguments: ["init", jobs.path], timeout: 3)
        XCTAssertEqual(git.terminationStatus, 0)
        try Data("application".utf8).write(to: jobs.appendingPathComponent("notes.txt"))
        let setup = """
        DELETE FROM project_roots;
        DELETE FROM projects;
        INSERT INTO projects (id, name) VALUES ('advisor', 'CV Fit Advisor'), ('jobs', 'Job Hunting');
        INSERT INTO project_roots (project_id, path) VALUES ('advisor', \(sqlStringLiteral(advisor.path))), ('advisor', \(sqlStringLiteral(jobs.path))), ('jobs', \(sqlStringLiteral(jobs.path)));
        UPDATE threads SET project_id = 'advisor';
        UPDATE threads SET cwd = \(sqlStringLiteral(advisor.path)) WHERE id = 'running';
        UPDATE threads SET cwd = \(sqlStringLiteral(nested.path)) WHERE id = 'updated';
        UPDATE threads SET cwd = \(sqlStringLiteral(jobs.path)), project_id = 'jobs' WHERE id = 'idle';
        """
        let result = try await Subprocess.run(executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [url.path, setup], timeout: 3)
        XCTAssertEqual(result.terminationStatus, 0)
        let catalog = try await CodexThreadCatalogProvider(stateDatabaseURL: url)
            .loadCatalog(codexLaunchDate: nil, requiredThreadIDs: [])
        let crossProject = try XCTUnwrap(catalog.threads.first { $0.id == "updated" })
        XCTAssertEqual(crossProject.projectID, "advisor", "Preserve actual chat membership")
        XCTAssertEqual(crossProject.projectName, "Job Hunting")
        XCTAssertEqual(crossProject.projectGroupPath, jobs.path)
        XCTAssertTrue(crossProject.sharesGroupRepository)
        XCTAssertEqual(catalog.threads.first { $0.id == "idle" }?.projectName, crossProject.projectName)
        let statuses = await ProjectGitStatusProvider().loadStatuses(
            for: Set(catalog.threads.compactMap(\.projectGroupPath)), policy: .refresh)
        XCTAssertEqual(statuses[advisor.path], .notRepository)
        XCTAssertEqual(statuses[jobs.path], .uncommittedChanges)
    }

    func testGitActionEligibilityUsesRepositoryIdentityWithinProjectGroups() async throws {
        let url = try CodexTestFixtures.makeStateDatabase(now: 2_000_000_000, testCase: self)
        let workspace = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let project = workspace.appendingPathComponent("project")
        let subfolder = project.appendingPathComponent("src")
        let nested = project.appendingPathComponent("nested")
        let alias = workspace.appendingPathComponent("alias")
        for directory in [subfolder, nested] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for repository in [project, nested] {
            let result = try await Subprocess.run(executableURL: GitExecutable.url,
                arguments: ["init", repository.path], timeout: 3)
            XCTAssertEqual(result.terminationStatus, 0)
        }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: project)
        let setup = """
        DELETE FROM project_roots;
        DELETE FROM projects;
        INSERT INTO projects (id, name) VALUES ('project', 'Project');
        INSERT INTO project_roots (project_id, path) VALUES ('project', \(sqlStringLiteral(project.path)));
        UPDATE threads SET project_id = 'project';
        UPDATE threads SET cwd = \(sqlStringLiteral(alias.path)) WHERE id = 'running';
        UPDATE threads SET cwd = \(sqlStringLiteral(subfolder.path)) WHERE id = 'updated';
        UPDATE threads SET cwd = \(sqlStringLiteral(nested.path)) WHERE id = 'idle';
        """
        let result = try await Subprocess.run(executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [url.path, setup], timeout: 3)
        XCTAssertEqual(result.terminationStatus, 0)
        let provider = CodexThreadCatalogProvider(stateDatabaseURL: url)
        let catalog = try await provider.loadCatalog(codexLaunchDate: nil, requiredThreadIDs: [])
        XCTAssertEqual(Set(catalog.threads.compactMap(\.projectGroupPath)), [project.path])
        XCTAssertEqual(catalog.threads.first { $0.id == "running" }?.sharesGroupRepository, true)
        XCTAssertEqual(catalog.threads.first { $0.id == "updated" }?.sharesGroupRepository, true)
        let nestedThread = try XCTUnwrap(catalog.threads.first { $0.id == "idle" })
        XCTAssertFalse(nestedThread.sharesGroupRepository)
        XCTAssertFalse(RendererThread(nestedThread).sharesGroupRepository)

        // Repository boundaries can change without a Codex database write.
        try FileManager.default.removeItem(at: nested.appendingPathComponent(".git"))
        let refreshed = try await provider.loadCatalog(codexLaunchDate: nil, requiredThreadIDs: [])
        XCTAssertEqual(refreshed.threads.first { $0.id == "idle" }?.sharesGroupRepository, true)

        // Submodules and linked worktrees use a .git file and remain separate checkouts.
        try Data("gitdir: ../.git/modules/nested\n".utf8).write(to: nested.appendingPathComponent(".git"))
        let linked = try await provider.loadCatalog(codexLaunchDate: nil, requiredThreadIDs: [])
        XCTAssertEqual(linked.threads.first { $0.id == "idle" }?.sharesGroupRepository, false)
        XCTAssertNil(FileSystemPath.gitRepositoryRoot(workspace.appendingPathComponent("missing").path))
    }

    func testSavedProjectsGroupAliasesAndRemovalDoesNotHideChats() async throws {
        let url = try CodexTestFixtures.makeStateDatabase(now: 2_000_000_000, testCase: self)
        let workspace = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let project = workspace.appendingPathComponent("Mail-Verify")
        let alias = workspace.appendingPathComponent("Yahoo-Code-Fill")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: project)
        let setup = """
        DELETE FROM project_roots;
        DELETE FROM projects;
        INSERT INTO projects (id, name) VALUES ('mail', 'Mail Verify');
        INSERT INTO project_roots (project_id, path) VALUES ('mail', \(sqlStringLiteral(alias.path)));
        UPDATE threads SET cwd = \(sqlStringLiteral(alias.path)) WHERE id = 'running';
        UPDATE threads SET cwd = \(sqlStringLiteral(project.path)) WHERE id = 'updated';
        """
        let result = try await Subprocess.run(executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [url.path, setup], timeout: 3)
        XCTAssertEqual(result.terminationStatus, 0)
        let provider = CodexThreadCatalogProvider(stateDatabaseURL: url)
        let initial = try await provider.loadCatalog(codexLaunchDate: .distantPast, requiredThreadIDs: [])
        let grouped = initial.threads.filter { ["running", "updated"].contains($0.id) }
        XCTAssertEqual(grouped.map(\.projectName), ["Mail Verify", "Mail Verify"])
        XCTAssertTrue(grouped.allSatisfy { $0.projectID == nil }, "Folder grouping must not assign projectless chats to a project")
        XCTAssertEqual(Set(grouped.compactMap(\.projectGroupPath)), [project.resolvingSymlinksInPath().path])
        XCTAssertEqual(initial.threads.first { $0.id == "running" }?.checkoutPath, alias.path, "Keep the original chat checkout for review-loop isolation")
        XCTAssertNil(initial.threads.first { $0.id == "idle" }?.projectGroupPath)
        let orphaning = try await Subprocess.run(executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [url.path, "UPDATE threads SET project_id = 'removed' WHERE id = 'running';"], timeout: 3)
        XCTAssertEqual(orphaning.terminationStatus, 0)
        let withOrphan = try await provider.loadCatalog(codexLaunchDate: .distantPast, requiredThreadIDs: [])
        let orphan = try XCTUnwrap(withOrphan.threads.first { $0.id == "running" })
        XCTAssertNil(orphan.projectID)
        XCTAssertNil(orphan.projectGroupPath)
        XCTAssertEqual(orphan.projectName, "Other chats")
        XCTAssertEqual(withOrphan.threads.first { $0.id == "updated" }?.projectName, "Mail Verify")
        let removal = try await Subprocess.run(executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [url.path, "DELETE FROM projects; DELETE FROM project_roots;"], timeout: 3)
        XCTAssertEqual(removal.terminationStatus, 0)
        let removed = try await provider.loadCatalog(codexLaunchDate: .distantPast, requiredThreadIDs: [])
        XCTAssertEqual(removed.threads.map(\.id), initial.threads.map(\.id))
        XCTAssertTrue(removed.threads.allSatisfy { $0.projectID == nil && $0.projectGroupPath == nil && $0.projectName == "Other chats" })
    }

    func testEmptyCatalogReturnsEmptySnapshotAfterArchivingAllThreads() async throws {
        let url = try CodexTestFixtures.makeStateDatabase(now: 2_000_000_000, testCase: self)
        let provider = CodexThreadCatalogProvider(stateDatabaseURL: url)
        let initial = try await provider.loadCatalog(codexLaunchDate: .distantPast, requiredThreadIDs: [])
        XCTAssertFalse(initial.threads.isEmpty)

        for sql in ["UPDATE threads SET archived = 1;", "DELETE FROM threads;"] {
            let result = try await Subprocess.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
                arguments: [url.path, sql], timeout: 3
            )
            XCTAssertEqual(result.terminationStatus, 0)
            let catalog = try await provider.loadCatalog(codexLaunchDate: .distantPast, requiredThreadIDs: [])
            XCTAssertEqual(catalog.threads.count, 0)
            XCTAssertEqual(catalog.totalThreadCount, 0)
        }
    }

    func testRunningThreadSurvivesInspectionAndCatalogLimits() async throws {
        let now: Int64 = 2_000_000_000
        let url = try CodexTestFixtures.makeStateDatabase(now: now, additionalThreadCount: 81, testCase: self)
        let result = try await Subprocess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [url.path, "UPDATE threads SET recency_at_ms = 2000000000000 WHERE id LIKE 'extra-%';"],
            timeout: 3
        )
        XCTAssertEqual(result.terminationStatus, 0)
        let provider = CodexThreadCatalogProvider(stateDatabaseURL: url, loadedThreadLimit: 25)
        let bounded = try await provider.loadCatalog(codexLaunchDate: nil, requiredThreadIDs: [])
        XCTAssertEqual(bounded.threads.count, 25)

        // A launch-date change must invalidate the cached query, even without a database write.
        let catalog = try await provider.loadCatalog(codexLaunchDate: .distantPast, requiredThreadIDs: [])
        XCTAssertEqual(catalog.threads.first { $0.id == "running" }?.runState, .running)
        let afterRestart = try await provider.loadCatalog(
            codexLaunchDate: Date(timeIntervalSince1970: TimeInterval(now + 1)), requiredThreadIDs: []
        )
        XCTAssertEqual(afterRestart.threads.count, 25)
    }

    func testRunningTaskWithoutPreviewIsIncludedDuringCurrentLaunch() async throws {
        let now: Int64 = 2_000_000_000
        let url = try CodexTestFixtures.makeStateDatabase(
            now: now, runningFinalResponseAtUnixSeconds: now - 40, testCase: self
        )
        let update = try await Subprocess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [url.path, "UPDATE threads SET preview = '' WHERE id IN ('running', 'idle');"],
            timeout: 3
        )
        XCTAssertEqual(update.terminationStatus, 0)

        let provider = CodexThreadCatalogProvider(stateDatabaseURL: url)
        let launchDate = Date(timeIntervalSince1970: TimeInterval(now - 60))
        let catalog = try await provider.loadCatalog(
            codexLaunchDate: launchDate, requiredThreadIDs: []
        )

        XCTAssertEqual(catalog.threads.map(\.id), ["running", "updated"])
        XCTAssertEqual(catalog.totalThreadCount, 2)
        XCTAssertEqual(catalog.threads.first?.runState, .running)
        XCTAssertEqual(catalog.threads.first?.title, "Running thread")

        let bounded = try await CodexThreadCatalogProvider(
            stateDatabaseURL: url, loadedThreadLimit: 1
        ).loadCatalog(codexLaunchDate: launchDate, requiredThreadIDs: [])
        XCTAssertEqual(bounded.threads.map(\.id), ["running", "updated"])

        let historical = try await provider.loadCatalog(
            codexLaunchDate: nil, requiredThreadIDs: []
        )
        XCTAssertEqual(historical.threads.map(\.id), ["updated"])
    }

    func testLiveCatalogWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["CODEX_DASHBOARD_LIVE_TEST"] == "1" else {
            throw XCTSkip("Set CODEX_DASHBOARD_LIVE_TEST=1 to read the local Codex thread catalog.")
        }

        let catalog = try await CodexThreadCatalogProvider().loadCatalog(
            codexLaunchDate: Date().addingTimeInterval(-24 * 60 * 60),
            requiredThreadIDs: []
        )
        XCTAssertFalse(catalog.threads.isEmpty)
        XCTAssertGreaterThanOrEqual(catalog.totalThreadCount, catalog.threads.count)
        XCTAssertTrue(catalog.threads.contains { $0.runState == .running })
    }

    func testLoadsAndClassifiesThreads() async throws {
        let now = Int64(Date().timeIntervalSince1970)
        let stateDatabaseURL = try CodexTestFixtures.makeStateDatabase(now: now, testCase: self)
        let catalog = try await CodexThreadCatalogProvider(
            stateDatabaseURL: stateDatabaseURL
        ).loadCatalog(codexLaunchDate: .distantPast, requiredThreadIDs: [])

        XCTAssertEqual(catalog.totalThreadCount, 3)
        XCTAssertEqual(catalog.threads.map(\.id), ["running", "updated", "idle"])
        XCTAssertEqual(catalog.threads.map(\.runState), [.running, .idle, .idle])
        XCTAssertEqual(catalog.threads.map { $0.latestLifecycleEvent?.kind }, [.started, .completed, .completed])
        XCTAssertEqual(catalog.threads.first?.title, "Running thread")
        XCTAssertEqual(catalog.threads.first?.projectName, "running")
        XCTAssertEqual(catalog.threads.first?.checkoutPath, "/tmp/running")
        XCTAssertEqual(catalog.threads.first?.recencyEpochMillis, (now - 30) * 1_000)
        XCTAssertEqual(catalog.threads.first?.projectGitStatus, .notRepository)
        XCTAssertTrue(catalog.threads.first?.isPinned == true)
        XCTAssertEqual(catalog.threads[1].title, "Renamed thread")
        XCTAssertEqual(catalog.threads[1].recencyEpochMillis, (now - 600) * 1_000)
    }

    func testUsageLimitReachedMarkerSurvivesApplicationRestart() async throws {
        let now = Int64(Date().timeIntervalSince1970)
        let stateDatabaseURL = try CodexTestFixtures.makeStateDatabase(
            now: now,
            runningLifecycleEvents: ["task_started", "task_complete"],
            runningTaskCompletionErrorCode: "usage_limit_exceeded",
            testCase: self
        )
        let alignRecencyWithHalt = try await Subprocess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [stateDatabaseURL.path, "UPDATE threads SET recency_at_ms = \((now - 300) * 1_000) WHERE id = 'running';"],
            timeout: 3
        )
        XCTAssertEqual(alignRecencyWithHalt.terminationStatus, 0)
        let catalog = try await CodexThreadCatalogProvider(
            stateDatabaseURL: stateDatabaseURL
        ).loadCatalog(
            codexLaunchDate: Date(timeIntervalSince1970: TimeInterval(now + 60)),
            requiredThreadIDs: []
        )

        let haltedThread = try XCTUnwrap(catalog.threads.first { $0.id == "running" })
        XCTAssertEqual(haltedThread.runState, .idle)
        XCTAssertEqual(haltedThread.latestLifecycleEvent?.kind, .usageLimitReached)
    }

    func testUsageLimitReachedMarkerClearsAfterThreadIsContinued() async throws {
        let now = Int64(Date().timeIntervalSince1970)
        let stateDatabaseURL = try CodexTestFixtures.makeStateDatabase(
            now: now,
            runningLifecycleEvents: ["task_started", "task_complete"],
            runningTaskCompletionErrorCode: "usage_limit_exceeded",
            testCase: self
        )
        let continuedThread = try await Subprocess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [stateDatabaseURL.path, "UPDATE threads SET recency_at_ms = \((now + 60) * 1_000) WHERE id = 'running';"],
            timeout: 3
        )
        XCTAssertEqual(continuedThread.terminationStatus, 0)

        let catalog = try await CodexThreadCatalogProvider(
            stateDatabaseURL: stateDatabaseURL
        ).loadCatalog(
            codexLaunchDate: Date(timeIntervalSince1970: TimeInterval(now + 120)),
            requiredThreadIDs: []
        )

        let continued = try XCTUnwrap(catalog.threads.first { $0.id == "running" })
        XCTAssertNil(continued.latestLifecycleEvent)
    }

    func testOlderTaskShowsUsageLimitWithoutDatabaseChangeOrRestart() async throws {
        let now = Int64(Date().timeIntervalSince1970)
        let stateDatabaseURL = try CodexTestFixtures.makeStateDatabase(
            now: now,
            additionalThreadCount: 25,
            testCase: self
        )
        let provider = CodexThreadCatalogProvider(stateDatabaseURL: stateDatabaseURL)
        let launchDate = Date(timeIntervalSince1970: TimeInterval(now - 3_600))
        let initial = try await provider.loadCatalog(
            codexLaunchDate: launchDate,
            requiredThreadIDs: []
        )
        XCTAssertNil(initial.threads.first { $0.id == "idle" }?.latestLifecycleEvent)

        let pathResult = try await Subprocess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: ["-readonly", stateDatabaseURL.path, "SELECT rollout_path FROM threads WHERE id = 'idle';"],
            timeout: 3
        )
        XCTAssertEqual(pathResult.terminationStatus, 0)
        let path = String(decoding: pathResult.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        let timestamp = ISO8601DateFormatter().string(
            from: Date(timeIntervalSince1970: TimeInterval(now))
        )
        try handle.write(contentsOf: Data(
            #"{"timestamp":"\#(timestamp)","type":"event_msg","payload":{"type":"task_complete","error":{"codex_error_info":"usage_limit_exceeded"}}}"#.utf8
        ))
        try handle.write(contentsOf: Data("\n".utf8))
        try handle.close()

        let refreshed = try await provider.loadCatalog(
            codexLaunchDate: launchDate,
            requiredThreadIDs: []
        )
        XCTAssertEqual(refreshed.threads.first { $0.id == "idle" }?.latestLifecycleEvent?.kind, .usageLimitReached)
    }

    func testOrdersThreadsByIndexedDatabaseRecencyWithoutScanningHistoricalResponses() async throws {
        let now = Int64(Date().timeIntervalSince1970)
        let stateDatabaseURL = try CodexTestFixtures.makeStateDatabase(
            now: now,
            runningFinalResponseAtUnixSeconds: now - 1_200,
            testCase: self
        )
        let catalog = try await CodexThreadCatalogProvider(
            stateDatabaseURL: stateDatabaseURL
        ).loadCatalog(codexLaunchDate: .distantPast, requiredThreadIDs: [])

        XCTAssertEqual(catalog.threads.map(\.id), ["running", "updated", "idle"])
        XCTAssertEqual(catalog.threads[0].runState, .running)
        XCTAssertEqual(catalog.threads[0].recencyEpochMillis, (now - 30) * 1_000)
    }

    func testPreservesMillisecondRecencyWhenThreadsShareASecond() async throws {
        let now = Int64(Date().timeIntervalSince1970)
        let stateDatabaseURL = try CodexTestFixtures.makeStateDatabase(now: now, testCase: self)
        let update = try await Subprocess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [
                stateDatabaseURL.path,
                "UPDATE threads SET recency_at_ms = CASE id WHEN 'running' THEN \(now * 1_000 + 100) WHEN 'updated' THEN \(now * 1_000 + 900) ELSE recency_at_ms END;",
            ],
            timeout: 3
        )
        XCTAssertEqual(update.terminationStatus, 0)

        let catalog = try await CodexThreadCatalogProvider(
            stateDatabaseURL: stateDatabaseURL
        ).loadCatalog(codexLaunchDate: .distantPast, requiredThreadIDs: [])

        XCTAssertEqual(Array(catalog.threads.prefix(2).map(\.id)), ["updated", "running"])
        XCTAssertEqual(catalog.threads.first?.recencyEpochMillis, now * 1_000 + 900)
    }

    func testLoadsCompleteCatalogForClientSidePagingAndSearch() async throws {
        let now = Int64(Date().timeIntervalSince1970)
        let stateDatabaseURL = try CodexTestFixtures.makeStateDatabase(
            now: now,
            additionalThreadCount: 60,
            testCase: self
        )
        let catalog = try await CodexThreadCatalogProvider(
            stateDatabaseURL: stateDatabaseURL
        ).loadCatalog(codexLaunchDate: .distantPast, requiredThreadIDs: [])

        XCTAssertEqual(catalog.threads.count, 63)
        XCTAssertEqual(catalog.totalThreadCount, 63)
    }

    func testBoundsLoadedCatalogWhilePreservingTotalCount() async throws {
        let now = Int64(Date().timeIntervalSince1970)
        let stateDatabaseURL = try CodexTestFixtures.makeStateDatabase(
            now: now,
            additionalThreadCount: 60,
            testCase: self
        )
        let catalog = try await CodexThreadCatalogProvider(
            stateDatabaseURL: stateDatabaseURL,
            loadedThreadLimit: 25
        ).loadCatalog(codexLaunchDate: nil, requiredThreadIDs: [])

        XCTAssertEqual(catalog.threads.count, 25)
        XCTAssertEqual(catalog.totalThreadCount, 63)
    }

    func testIncludesRequiredThreadOutsideLoadedCatalogLimit() async throws {
        let now = Int64(Date().timeIntervalSince1970)
        let stateDatabaseURL = try CodexTestFixtures.makeStateDatabase(
            now: now,
            additionalThreadCount: 60,
            testCase: self
        )
        let provider = CodexThreadCatalogProvider(
            stateDatabaseURL: stateDatabaseURL,
            loadedThreadLimit: 25
        )

        let bounded = try await provider.loadCatalog(
            codexLaunchDate: nil,
            requiredThreadIDs: []
        )
        XCTAssertFalse(bounded.threads.contains { $0.id == "idle" })

        let includingRequired = try await provider.loadCatalog(
            codexLaunchDate: nil,
            requiredThreadIDs: ["idle"]
        )
        XCTAssertEqual(includingRequired.threads.count, 26)
        XCTAssertTrue(includingRequired.threads.contains { $0.id == "idle" })
        XCTAssertEqual(includingRequired.totalThreadCount, 63)
    }

    func testReportsMissingStateDatabase() async throws {
        let missingDatabaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-dashboard-missing-state-\(UUID().uuidString).sqlite")
        let provider = CodexThreadCatalogProvider(stateDatabaseURL: missingDatabaseURL)
        do {
            _ = try await provider.loadCatalog(
                codexLaunchDate: .distantPast,
                requiredThreadIDs: []
            )
            XCTFail("Expected the missing state database to be reported")
        } catch ThreadCatalogError.missingDatabase(let databaseURL) {
            XCTAssertEqual(databaseURL, missingDatabaseURL)
        }
    }

    func testReloadsStoredThreadsWhenDatabaseChanges() async throws {
        let now = Int64(Date().timeIntervalSince1970)
        let stateDatabaseURL = try CodexTestFixtures.makeStateDatabase(now: now, testCase: self)
        let provider = CodexThreadCatalogProvider(stateDatabaseURL: stateDatabaseURL)

        let initial = try await provider.loadCatalog(
            codexLaunchDate: .distantPast,
            requiredThreadIDs: []
        )
        XCTAssertEqual(initial.threads.first { $0.id == "updated" }?.title, "Renamed thread")

        try await Task.sleep(for: .milliseconds(10))
        let update = try await Subprocess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: [stateDatabaseURL.path, "UPDATE threads SET name = 'Fresh title' WHERE id = 'updated';"],
            timeout: 3
        )
        XCTAssertEqual(update.terminationStatus, 0)

        let refreshed = try await provider.loadCatalog(
            codexLaunchDate: .distantPast,
            requiredThreadIDs: []
        )
        XCTAssertEqual(refreshed.threads.first { $0.id == "updated" }?.title, "Fresh title")
    }
}
