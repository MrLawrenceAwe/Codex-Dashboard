import Foundation
import XCTest

@testable import CodexDashboard

@MainActor
final class ChangeMonitorTests: XCTestCase {
    func testFileAndProjectChangesTriggerTargetedRefreshes() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-file-monitor-\(UUID().uuidString)", isDirectory: true)
        let catalogDirectory = root.appendingPathComponent("catalog", isDirectory: true)
        let unreadDirectory = root.appendingPathComponent("unread", isDirectory: true)
        let projectDirectory = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: catalogDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unreadDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let dataMonitor = CodexDataChangeMonitor()
        let projectGitMonitor = ProjectGitChangeMonitor()
        var catalogRefreshes = 0
        var unreadRefreshes = 0
        var accountRefreshes = 0
        var projectGitRefreshes = 0
        var refreshedProjectPaths: Set<String> = []
        dataMonitor.start(
            catalogURL: catalogDirectory.appendingPathComponent("state.sqlite"),
            unreadStateURL: unreadDirectory.appendingPathComponent("state.json"),
            accountMetadataURL: root.appendingPathComponent("accounts.json"),
            authenticationURL: root.appendingPathComponent("auth.json"),
            refreshCatalog: { catalogRefreshes += 1 },
            refreshUnread: { unreadRefreshes += 1 },
            refreshAccounts: { accountRefreshes += 1 }
        )
        projectGitMonitor.start(refreshProjectGitStatuses: { paths in
                projectGitRefreshes += 1
                refreshedProjectPaths.formUnion(paths ?? [])
            }
        )
        projectGitMonitor.updateProjectPaths([projectDirectory.path])
        defer { dataMonitor.stop(); projectGitMonitor.stop() }

        try Data("catalog".utf8).write(to: catalogDirectory.appendingPathComponent("state.sqlite"))
        try Data("unread".utf8).write(to: unreadDirectory.appendingPathComponent("state.json"))
        try Data("accounts".utf8).write(to: root.appendingPathComponent("accounts.json"))
        try Data("change".utf8).write(to: projectDirectory.appendingPathComponent("new-file"))

        try await waitUntil {
            catalogRefreshes > 0 && unreadRefreshes > 0
                && accountRefreshes > 0 && projectGitRefreshes > 0
        }
        XCTAssertEqual(refreshedProjectPaths, [projectDirectory.path])
    }

    func testSharedDataDirectoryRoutesOnlyChangedFile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-data-monitor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let catalogURL = root.appendingPathComponent("state.sqlite")
        let unreadURL = root.appendingPathComponent("global.sqlite")
        try Data("initial-catalog".utf8).write(to: catalogURL)
        try Data("initial-unread".utf8).write(to: unreadURL)

        let dataMonitor = CodexDataChangeMonitor()
        var catalogRefreshes = 0
        var unreadRefreshes = 0
        dataMonitor.start(
            catalogURL: catalogURL,
            unreadStateURL: unreadURL,
            accountMetadataURL: root.appendingPathComponent("accounts.json"),
            authenticationURL: root.appendingPathComponent("auth.json"),
            refreshCatalog: { catalogRefreshes += 1 },
            refreshUnread: { unreadRefreshes += 1 },
            refreshAccounts: {}
        )
        defer { dataMonitor.stop() }

        try Data("updated-catalog".utf8).write(to: catalogURL)
        try await waitUntil { catalogRefreshes == 1 }
        XCTAssertEqual(unreadRefreshes, 0)

        try Data("updated-unread-state".utf8).write(to: unreadURL)
        try await waitUntil { unreadRefreshes == 1 }

        let unreadWAL = URL(fileURLWithPath: unreadURL.path + "-wal")
        try Data("first WAL commit".utf8).write(to: unreadWAL)
        try await waitUntil { unreadRefreshes == 2 }
        try Data("another WAL commit".utf8).write(to: unreadWAL)
        try await waitUntil { unreadRefreshes == 3 }
        XCTAssertEqual(catalogRefreshes, 1)
    }

    func testCatalogChangesWaitForInFlightRefreshAndCoalesceTrailingRefresh() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-serialized-catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let catalogURL = root.appendingPathComponent("state.sqlite")
        let unreadURL = root.appendingPathComponent("state.json")
        try Data("initial-catalog".utf8).write(to: catalogURL)
        try Data("initial-unread".utf8).write(to: unreadURL)

        let dataMonitor = CodexDataChangeMonitor()
        var refreshCount = 0
        var activeRefreshCount = 0
        var maximumActiveRefreshCount = 0
        var firstRefreshContinuation: CheckedContinuation<Void, Never>?
        dataMonitor.start(
            catalogURL: catalogURL,
            unreadStateURL: unreadURL,
            accountMetadataURL: root.appendingPathComponent("accounts.json"),
            authenticationURL: root.appendingPathComponent("auth.json"),
            refreshCatalog: {
                refreshCount += 1
                activeRefreshCount += 1
                maximumActiveRefreshCount = max(maximumActiveRefreshCount, activeRefreshCount)
                if refreshCount == 1 {
                    await withCheckedContinuation { firstRefreshContinuation = $0 }
                }
                activeRefreshCount -= 1
            },
            refreshUnread: {},
            refreshAccounts: {}
        )
        defer { dataMonitor.stop() }

        try await Task.sleep(for: .milliseconds(150))
        try Data("first-change".utf8).write(to: catalogURL)
        try await waitUntil { firstRefreshContinuation != nil }

        try Data("second-change".utf8).write(to: catalogURL)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(maximumActiveRefreshCount, 1)

        firstRefreshContinuation?.resume()
        firstRefreshContinuation = nil
        try await waitUntil { refreshCount == 2 && activeRefreshCount == 0 }
        XCTAssertEqual(maximumActiveRefreshCount, 1)
    }

    func testNestedProjectFileChangeTriggersProjectGitRefresh() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-nested-monitor-\(UUID().uuidString)", isDirectory: true)
        let projectDirectory = root.appendingPathComponent("project", isDirectory: true)
        let nestedDirectory = projectDirectory.appendingPathComponent("Sources/Feature", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDirectory, withIntermediateDirectories: true)
        _ = try await Subprocess.run(
            executableURL: GitExecutable.url,
            arguments: ["-C", projectDirectory.path, "init", "--quiet"],
            timeout: 3
        )
        let nestedFile = nestedDirectory.appendingPathComponent("Feature.swift")
        try Data("initial".utf8).write(to: nestedFile)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let projectGitMonitor = ProjectGitChangeMonitor()
        var refreshedProjectPaths: Set<String> = []
        projectGitMonitor.start(refreshProjectGitStatuses: { paths in refreshedProjectPaths.formUnion(paths ?? []) }
        )
        projectGitMonitor.updateProjectPaths([projectDirectory.path])
        defer { projectGitMonitor.stop() }

        try await Task.sleep(for: .milliseconds(150))
        try Data("updated".utf8).write(to: nestedFile)

        try await waitUntil { refreshedProjectPaths.contains(projectDirectory.path) }
    }

    func testNonRepositoryNestedFileChangeDoesNotTriggerProjectGitRefresh() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-non-repository-monitor-\(UUID().uuidString)", isDirectory: true)
        let projectDirectory = root.appendingPathComponent("project", isDirectory: true)
        let nestedDirectory = projectDirectory.appendingPathComponent("Generated/Output", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDirectory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let projectGitMonitor = ProjectGitChangeMonitor()
        var projectGitRefreshes = 0
        projectGitMonitor.start(refreshProjectGitStatuses: { _ in projectGitRefreshes += 1 }
        )
        projectGitMonitor.updateProjectPaths([projectDirectory.path])
        defer { projectGitMonitor.stop() }

        try await Task.sleep(for: .milliseconds(150))
        try Data("generated".utf8).write(to: nestedDirectory.appendingPathComponent("asset.json"))
        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(projectGitRefreshes, 0)
    }

    func testNonRepositoryWatchPromotesNewGitRepositoryToRecursiveMonitoring() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-repository-promotion-\(UUID().uuidString)", isDirectory: true)
        let projectDirectory = root.appendingPathComponent("project", isDirectory: true)
        let nestedDirectory = projectDirectory.appendingPathComponent("Sources/Feature", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDirectory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let projectGitMonitor = ProjectGitChangeMonitor()
        var refreshes: [Set<String>] = []
        projectGitMonitor.start(refreshProjectGitStatuses: { paths in refreshes.append(paths ?? []) }
        )
        projectGitMonitor.updateProjectPaths([projectDirectory.path])
        defer { projectGitMonitor.stop() }

        try await Task.sleep(for: .milliseconds(150))
        _ = try await Subprocess.run(
            executableURL: GitExecutable.url,
            arguments: ["-C", projectDirectory.path, "init", "--quiet"],
            timeout: 3
        )
        try await waitUntil { refreshes.contains([projectDirectory.path]) }

        try Data("updated".utf8).write(to: nestedDirectory.appendingPathComponent("Feature.swift"))
        try await waitUntil { refreshes.count >= 2 }
        XCTAssertEqual(refreshes.last, [projectDirectory.path])
    }

    func testProjectFileChangeRefreshesOnlyTheAffectedProject() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-targeted-project-monitor-\(UUID().uuidString)", isDirectory: true)
        let firstProject = root.appendingPathComponent("first", isDirectory: true)
        let secondProject = root.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: firstProject, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondProject, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let projectGitMonitor = ProjectGitChangeMonitor()
        var refreshes: [Set<String>] = []
        projectGitMonitor.start(refreshProjectGitStatuses: { paths in refreshes.append(paths ?? []) }
        )
        projectGitMonitor.updateProjectPaths([firstProject.path, secondProject.path])
        defer { projectGitMonitor.stop() }

        try await Task.sleep(for: .milliseconds(150))
        try Data("change".utf8).write(to: firstProject.appendingPathComponent("changed.txt"))

        try await waitUntil { !refreshes.isEmpty }
        XCTAssertEqual(refreshes.flatMap { $0 }, [firstProject.path])
    }

    func testBurstOfProjectChangesWaitsForQuietPeriodAndCoalescesRefresh() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-coalesced-project-monitor-\(UUID().uuidString)", isDirectory: true)
        let projectDirectory = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let projectGitMonitor = ProjectGitChangeMonitor()
        var refreshes: [Set<String>] = []
        projectGitMonitor.start(refreshProjectGitStatuses: { paths in refreshes.append(paths ?? []) }
        )
        projectGitMonitor.updateProjectPaths([projectDirectory.path])
        defer { projectGitMonitor.stop() }

        try await Task.sleep(for: .milliseconds(150))
        for index in 0..<5 {
            try Data("\(index)".utf8).write(
                to: projectDirectory.appendingPathComponent("change-\(index).txt")
            )
            try await Task.sleep(for: .milliseconds(100))
        }

        XCTAssertTrue(refreshes.isEmpty)
        try await waitUntil { refreshes.count == 1 }
        XCTAssertEqual(refreshes.first, [projectDirectory.path])
    }

    func testContinuousDataChangesCannotPostponeRefreshIndefinitely() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-bounded-data-refresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let catalogURL = root.appendingPathComponent("state.sqlite")
        try Data("initial".utf8).write(to: catalogURL)

        let monitor = CodexDataChangeMonitor(
            dataRefreshQuietPeriod: .milliseconds(100),
            dataRefreshMaximumDelay: .milliseconds(250)
        )
        var refreshes = 0
        monitor.start(
            catalogURL: catalogURL,
            unreadStateURL: root.appendingPathComponent("state.json"),
            accountMetadataURL: root.appendingPathComponent("accounts.json"),
            authenticationURL: root.appendingPathComponent("auth.json"),
            refreshCatalog: { refreshes += 1 },
            refreshUnread: {},
            refreshAccounts: {}
        )
        defer { monitor.stop() }

        for index in 0..<8 {
            try Data("\(index)".utf8).write(to: catalogURL)
            try await Task.sleep(for: .milliseconds(50))
        }

        XCTAssertGreaterThanOrEqual(refreshes, 1)
    }

    func testContinuousProjectChangesCannotPostponeRefreshIndefinitely() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-bounded-project-refresh-\(UUID().uuidString)", isDirectory: true)
        let projectDirectory = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let projectGitMonitor = ProjectGitChangeMonitor(
            projectRefreshQuietPeriod: .milliseconds(200),
            projectRefreshMaximumDelay: .milliseconds(500)
        )
        var refreshes: [Set<String>] = []
        projectGitMonitor.start(refreshProjectGitStatuses: { paths in refreshes.append(paths ?? []) }
        )
        projectGitMonitor.updateProjectPaths([projectDirectory.path])
        defer { projectGitMonitor.stop() }

        for index in 0..<8 {
            try Data("\(index)".utf8).write(
                to: projectDirectory.appendingPathComponent("change-\(index).txt")
            )
            try await Task.sleep(for: .milliseconds(100))
        }

        XCTAssertFalse(refreshes.isEmpty)
        XCTAssertEqual(refreshes.first, [projectDirectory.path])
    }

    func testProjectChangesWaitForInFlightRefreshBeforeStartingAnother() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-serialized-refresh-\(UUID().uuidString)", isDirectory: true)
        let projectDirectory = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let projectGitMonitor = ProjectGitChangeMonitor()
        var refreshCount = 0
        var activeRefreshCount = 0
        var maximumActiveRefreshCount = 0
        var firstRefreshContinuation: CheckedContinuation<Void, Never>?
        projectGitMonitor.start(refreshProjectGitStatuses: { _ in
                refreshCount += 1
                activeRefreshCount += 1
                maximumActiveRefreshCount = max(maximumActiveRefreshCount, activeRefreshCount)
                if refreshCount == 1 {
                    await withCheckedContinuation { firstRefreshContinuation = $0 }
                }
                activeRefreshCount -= 1
            }
        )
        projectGitMonitor.updateProjectPaths([projectDirectory.path])
        defer { projectGitMonitor.stop() }

        try await Task.sleep(for: .milliseconds(150))
        try Data("first".utf8).write(to: projectDirectory.appendingPathComponent("first.txt"))
        try await waitUntil { firstRefreshContinuation != nil }

        try Data("second".utf8).write(to: projectDirectory.appendingPathComponent("second.txt"))
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(maximumActiveRefreshCount, 1)

        firstRefreshContinuation?.resume()
        firstRefreshContinuation = nil
        try await waitUntil { refreshCount >= 2 && activeRefreshCount == 0 }
        XCTAssertEqual(maximumActiveRefreshCount, 1)
    }

    func testLinkedWorktreeResolvesActualGitMetadataDirectory() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dashboard-worktree-monitor-\(UUID().uuidString)", isDirectory: true)
        let repositoryURL = root.appendingPathComponent("repository", isDirectory: true)
        let worktreeURL = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: repositoryURL, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try await runFixtureGit(arguments: ["-C", repositoryURL.path, "init", "--quiet"])
        try Data("initial\n".utf8).write(to: repositoryURL.appendingPathComponent("tracked.txt"))
        try await runFixtureGit(arguments: [
            "-C", repositoryURL.path,
            "-c", "user.name=Codex Dashboard Tests",
            "-c", "user.email=tests@example.invalid",
            "add", "tracked.txt",
        ])
        try await runFixtureGit(arguments: [
            "-C", repositoryURL.path,
            "-c", "user.name=Codex Dashboard Tests",
            "-c", "user.email=tests@example.invalid",
            "commit", "--quiet", "-m", "Initial",
        ])
        try await runFixtureGit(arguments: ["-C", repositoryURL.path, "worktree", "add", "--quiet", worktreeURL.path])

        let metadataURL = try XCTUnwrap(GitMetadataLocator.metadataURL(for: worktreeURL))
        let pointerURL = worktreeURL.appendingPathComponent(".git")

        XCTAssertNotEqual(metadataURL, pointerURL)
        XCTAssertTrue(metadataURL.path.contains("/.git/worktrees/"))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: metadataURL.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    /// Fixture setup has a generous deadline for shared CI runners; runtime deadlines are tested separately.
    private func runFixtureGit(arguments: [String]) async throws {
        let output = try await Subprocess.run(
            executableURL: GitExecutable.url,
            arguments: ["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + arguments,
            timeout: 30
        )
        XCTAssertEqual(output.terminationStatus, 0, String(decoding: output.standardError, as: UTF8.self))
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition())
    }
}
