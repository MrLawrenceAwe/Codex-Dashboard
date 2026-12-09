import XCTest

@testable import CodexDashboard

private actor WorktreeIdentity {
    var value: String? = "completed files"
    private(set) var loads = 0
    func set(_ value: String?) { self.value = value }
    func load() -> String? {
        loads += 1
        return value
    }
}

final class GitActionAvailabilityTests: XCTestCase {
    func testIdleCheckpointIsReusedBetweenWorktreeEvents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("idle-checkpoint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = WorktreeIdentity()
        let availability = GitActionAvailability(fingerprint: { _ in await identity.load() })
        let activity = [root.path: [ThreadLifecycleEvent(kind: .completed, timestamp: .distantPast)]]
        for _ in 0..<3 {
            let blocked = await availability.blockedWorktrees(activity: activity)
            XCTAssertTrue(blocked.isEmpty)
        }
        let scans = await identity.loads
        XCTAssertEqual(scans, 1)
    }

    func testSubmoduleCompletionEnablesActionsAndNestedEditsLatchUntilCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("git-submodule-checkpoint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: [String], at directory: URL) async throws {
            let result = try await Subprocess.run(executableURL: GitExecutable.url,
                arguments: ["-C", directory.path] + arguments, timeout: 3)
            XCTAssertEqual(result.terminationStatus, 0, String(decoding: result.standardError, as: UTF8.self))
        }
        for directory in [root, root.appendingPathComponent("sub"), root.appendingPathComponent("sub/nested")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await git(["init", "--quiet"], at: directory)
            try await git(["config", "user.name", "Test"], at: directory)
            try await git(["config", "user.email", "test@example.com"], at: directory)
            try Data("first".utf8).write(to: directory.appendingPathComponent("notes.txt"))
        }
        let sub = root.appendingPathComponent("sub")
        let nested = sub.appendingPathComponent("nested")
        for (directory, name) in [(sub, "nested"), (root, "sub")] {
            try await git(["config", "-f", ".gitmodules", "submodule.\(name).path", name], at: directory)
            try await git(["config", "-f", ".gitmodules", "submodule.\(name).url", "../fixture"], at: directory)
        }
        for directory in [nested, sub, root] {
            try await git(["add", "."], at: directory)
            try await git(["commit", "--quiet", "-m", "Checkpoint"], at: directory)
        }
        try await git(["submodule", "absorbgitdirs"], at: root)
        let availability = GitActionAvailability()
        let completion = ThreadLifecycleEvent(kind: .completed, timestamp: .distantPast)
        var result = await availability.blockedWorktrees(activity: [root.path: [completion]])
        XCTAssertFalse(result.contains(root.path))
        let fingerprinter = GitWorktreeFingerprint()
        let original = await fingerprinter.load(at: root.path)
        XCTAssertNotNil(original)
        let file = nested.appendingPathComponent("notes.txt")
        try Data("edited".utf8).write(to: file)
        let deadline = ContinuousClock.now + .seconds(5)
        while !result.contains(root.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            result = await availability.blockedWorktrees(activity: [root.path: [completion]])
        }
        XCTAssertTrue(result.contains(root.path))
        try Data("first".utf8).write(to: file)
        result = await availability.blockedWorktrees(activity: [root.path: [completion]])
        XCTAssertTrue(result.contains(root.path))
        result = await availability.blockedWorktrees(activity: [root.path: [.init(kind: .completed, timestamp: .now)]])
        XCTAssertFalse(result.contains(root.path))
        let restored = await fingerprinter.load(at: root.path)
        XCTAssertEqual(original, restored)

        let untracked = nested.appendingPathComponent("new.txt")
        try Data("new".utf8).write(to: untracked)
        let added = await fingerprinter.load(at: root.path)
        XCTAssertNotNil(added)
        XCTAssertNotEqual(original, added)
        try await git(["add", "."], at: nested)
        let staged = await fingerprinter.load(at: root.path)
        XCTAssertEqual(added, staged)
        try await git(["commit", "--quiet", "-m", "Nested change"], at: nested)
        let committed = await fingerprinter.load(at: root.path)
        XCTAssertNotNil(committed)
        XCTAssertNotEqual(staged, committed, "The checked-out gitlink revision is part of the parent's content")
        try await git(["add", "nested"], at: sub)
        let stagedLink = await fingerprinter.load(at: root.path)
        XCTAssertEqual(committed, stagedLink, "Staging the gitlink does not change checked-out content")

        // An unpopulated submodule still has a stable identity from its gitlink.
        try FileManager.default.removeItem(at: sub)
        let missing = await fingerprinter.load(at: root.path)
        XCTAssertNotNil(missing)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let empty = await fingerprinter.load(at: root.path)
        XCTAssertEqual(missing, empty)
    }

    func testEditsLatchAcrossAbortRevertAndUsageLimitUntilNormalCompletion() async {
        let identity = WorktreeIdentity()
        let availability = GitActionAvailability(fingerprint: { _ in await identity.load() })
        func blocked(_ kind: ThreadLifecycleEventKind, _ time: TimeInterval) async -> Bool {
            let result = await availability.blockedWorktrees(activity: ["/tmp/project": [.init(kind: kind, timestamp: Date(timeIntervalSince1970: time))]])
            return result.contains("/tmp/project")
        }
        var value = await blocked(.completed, 1)
        XCTAssertFalse(value)
        value = await blocked(.started, 2)
        XCTAssertFalse(value, "A running response that has not edited files keeps the checkpoint available")
        await identity.set("new edits in an already dirty file")
        value = await blocked(.started, 2)
        XCTAssertTrue(value)
        await identity.set("completed files")
        value = await blocked(.aborted, 3)
        XCTAssertTrue(value, "Reverting and stopping must not clear the latch")
        value = await blocked(.started, 4)
        XCTAssertTrue(value)
        value = await blocked(.usageLimitReached, 5)
        XCTAssertTrue(value)
        value = await blocked(.completed, 6)
        XCTAssertFalse(value)
        value = await blocked(.started, 7)
        XCTAssertFalse(value)
    }

    func testConcurrentResponseKeepsChangedCheckoutBlockedAfterAnotherResponseCompletes() async {
        let identity = WorktreeIdentity()
        let availability = GitActionAvailability(fingerprint: { _ in await identity.load() })
        let path = "/tmp/project"
        func event(_ kind: ThreadLifecycleEventKind, _ time: TimeInterval) -> ThreadLifecycleEvent {
            ThreadLifecycleEvent(kind: kind, timestamp: Date(timeIntervalSince1970: time))
        }
        _ = await availability.blockedWorktrees(activity: [path: [event(.completed, 1)]])
        await identity.set("concurrent edits")
        let completed = event(.completed, 3)
        var blocked = await availability.blockedWorktrees(activity: [path: [event(.started, 2), completed]])
        XCTAssertTrue(blocked.contains(path))
        blocked = await availability.blockedWorktrees(activity: [path: [event(.aborted, 4), completed]])
        XCTAssertTrue(blocked.contains(path))
        blocked = await availability.blockedWorktrees(activity: [path: [event(.completed, 5), completed]])
        XCTAssertFalse(blocked.contains(path))
    }

    func testAbortChecksForWritesBetweenTheLastRunningPollAndTheStop() async {
        let identity = WorktreeIdentity()
        let availability = GitActionAvailability(fingerprint: { _ in await identity.load() })
        let path = "/tmp/project"
        _ = await availability.blockedWorktrees(activity: [path: [.init(kind: .completed, timestamp: .distantPast)]])
        await identity.set("late edit")
        let result = await availability.blockedWorktrees(activity: [path: [.init(kind: .aborted, timestamp: .now)]])
        XCTAssertTrue(result.contains(path))
    }

    func testPeriodicRecheckDetectsEditsWithoutAWorktreeEvent() async {
        let identity = WorktreeIdentity()
        let availability = GitActionAvailability(maximumCheckpointAge: .zero, fingerprint: { _ in await identity.load() })
        let path = FileManager.default.temporaryDirectory.path
        let event = ThreadLifecycleEvent(kind: .completed, timestamp: .distantPast)
        _ = await availability.blockedWorktrees(activity: [path: [event]])
        await identity.set("edit after completion")
        let result = await availability.blockedWorktrees(activity: [path: [event]])
        XCTAssertTrue(result.contains(path))
    }

    func testMissingCheckpointAndReadFailuresWaitForACompletedCheckpoint() async {
        let identity = WorktreeIdentity()
        let availability = GitActionAvailability(fingerprint: { _ in await identity.load() })
        let path = "/tmp/project"
        var result = await availability.blockedWorktrees(activity: [path: [.init(kind: .started, timestamp: .distantPast)]])
        XCTAssertTrue(result.contains(path))
        await identity.set(nil)
        let completed = ThreadLifecycleEvent(kind: .completed, timestamp: .now)
        result = await availability.blockedWorktrees(activity: [path: [completed]])
        XCTAssertTrue(result.contains(path))
        await identity.set("available again")
        result = await availability.blockedWorktrees(activity: [path: [completed]])
        XCTAssertFalse(result.contains(path))
    }

    func testFingerprintDetectsDirtyToDirtyEditsButIgnoresStagingAndCommits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("git-checkpoint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: [String]) async throws {
            let result = try await Subprocess.run(executableURL: GitExecutable.url,
                arguments: ["-C", root.path] + arguments, timeout: 3)
            XCTAssertEqual(result.terminationStatus, 0, String(decoding: result.standardError, as: UTF8.self))
        }
        try await git(["init", "--quiet"])
        try await git(["config", "user.name", "Test"])
        try await git(["config", "user.email", "test@example.com"])
        let file = root.appendingPathComponent("notes.txt")
        try Data("first".utf8).write(to: file)
        let fingerprinter = GitWorktreeFingerprint()
        let first = await fingerprinter.load(at: root.path)
        XCTAssertNotNil(first)
        let modificationDate = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        )
        try Data("other".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: modificationDate], ofItemAtPath: file.path)
        let edited = await fingerprinter.load(at: root.path)
        XCTAssertNotEqual(first, edited, "A same-size edit with a restored modification date invalidates the digest")
        try await git(["add", "."])
        var current = await fingerprinter.load(at: root.path)
        XCTAssertEqual(current, edited)
        try await git(["commit", "--quiet", "-m", "Checkpoint"])
        current = await fingerprinter.load(at: root.path)
        XCTAssertEqual(current, edited)
        try FileManager.default.removeItem(at: file)
        let deleted = await fingerprinter.load(at: root.path)
        XCTAssertNotNil(deleted)
        XCTAssertNotEqual(deleted, edited)
        try await git(["add", "-u"])
        current = await fingerprinter.load(at: root.path)
        XCTAssertEqual(current, deleted)
        try await git(["commit", "--quiet", "-m", "Remove file"])
        current = await fingerprinter.load(at: root.path)
        XCTAssertEqual(current, deleted)
    }
}
