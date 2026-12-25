import Foundation
import XCTest
@testable import CodexDashboard

final class ReviewRemotePushTests: XCTestCase {
    private func git(_ arguments: [String], at path: String) async throws -> String {
        let result = try await Subprocess.run(executableURL: GitExecutable.url,
            arguments: ["-C", path] + arguments, timeout: 5)
        guard result.terminationStatus == 0 else {
            throw ReviewLoopError(String(decoding: result.standardError, as: UTF8.self))
        }
        return String(decoding: result.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func fixture() async throws -> (checkout: String, remote: String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-remote-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let checkout = root.appendingPathComponent("checkout").path
        let remote = root.appendingPathComponent("remote.git").path
        _ = try await git(["init", "--bare", remote], at: root.path)
        _ = try await git(["init", "-b", "main", checkout], at: root.path)
        _ = try await git(["config", "user.name", "Test"], at: checkout)
        _ = try await git(["config", "user.email", "test@example.test"], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Initial"], at: checkout)
        _ = try await git(["remote", "add", "origin", remote], at: checkout)
        return (checkout, remote)
    }

    func testPushCreatesUpstreamAndOverviewTracksPendingAndDirtyStates() async throws {
        let (checkout, remote) = try await fixture()
        let provider = ProjectGitStatusProvider()
        var statuses = await provider.loadStatuses(for: [checkout], policy: .refresh)
        XCTAssertEqual(statuses[checkout], .unpushedCommits, "A branch without an upstream still has unpublished commits")
        let checkpoint = ReviewWorkspaceCheckpoint()
        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        let initial = try await checkpoint.workspace(at: checkout)
        _ = try await publisher.reconcileAndPublishFix(initial.revision, at: checkout, expectedWorkspace: initial)
        let remoteHead = try await git(["rev-parse", "refs/heads/main"], at: remote)
        XCTAssertEqual(remoteHead, initial.revision)
        let upstream = try await git(["rev-parse", "--abbrev-ref", "@{upstream}"], at: checkout)
        XCTAssertEqual(upstream, "origin/main")
        statuses = await provider.loadStatuses(for: [checkout], policy: .refresh)
        XCTAssertEqual(statuses[checkout], .clean)
        _ = try await git(["commit", "--allow-empty", "-m", "Fix"], at: checkout)
        statuses = await provider.loadStatuses(for: [checkout], policy: .refresh)
        XCTAssertEqual(statuses[checkout], .unpushedCommits)
        let note = URL(fileURLWithPath: checkout).appendingPathComponent("notes.txt")
        try Data("Unrelated work".utf8).write(to: note)
        statuses = await provider.loadStatuses(for: [checkout], policy: .refresh)
        XCTAssertEqual(statuses[checkout], .uncommittedChangesAndUnpushedCommits)
        try FileManager.default.removeItem(at: note)
        let fixed = try await checkpoint.workspace(at: checkout)
        _ = try await publisher.reconcileAndPublishFix(fixed.revision, at: checkout, expectedWorkspace: fixed)
        statuses = await provider.loadStatuses(for: [checkout], policy: .refresh)
        XCTAssertEqual(statuses[checkout], .clean)
    }

    func testSetupDetectsConfiguredPushDestinations() async throws {
        let (checkout, remote) = try await fixture()
        let cases: [([String], Bool)] = [
            (["remote", "add", "backup", remote], true),
            (["remote", "rename", "origin", "team"], false),
            (["remote", "remove", "backup"], true),
            (["remote", "add", "backup", remote], false),
            (["push", "--set-upstream", "team", "main"], true),
            (["remote", "remove", "backup"], true),
            (["remote", "remove", "team"], false),
        ]
        for (command, expected) in cases {
            _ = try await git(command, at: checkout)
            let canPush = await ReviewGitPublisher.hasPushDestination(at: checkout)
            XCTAssertEqual(canPush, expected, command.joined(separator: " "))
        }
    }

    func testPublicationChecksStopAgainAfterFetching() async throws {
        let (checkout, remote) = try await fixture()
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        let previous = try await git(["rev-parse", "HEAD"], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Fix"], at: checkout)
        let fix = try await ReviewWorkspaceCheckpoint().workspace(at: checkout)
        let trackingRef = try await removeTrackingRef(at: checkout)
        do {
            _ = try await ReviewGitPublisher().reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: fix) {
                if FileManager.default.fileExists(atPath: trackingRef) { throw CancellationError() }
            }
            XCTFail("Stop after fetching must prevent a new push")
        } catch is CancellationError {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: trackingRef))
        let published = try await git(["rev-parse", "refs/heads/main"], at: remote)
        let reviewRefs = try await git(["for-each-ref", "refs/worktree/codex-dashboard/review-fetch"], at: checkout)
        XCTAssertEqual(published, previous)
        XCTAssertTrue(reviewRefs.isEmpty)
    }

    func testPushRunsHooksWithTheConfiguredRemoteAndVerifiedDestination() async throws {
        let (checkout, remote) = try await fixture()
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        let before = try await git(["rev-parse", "HEAD"], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Fix"], at: checkout)
        let workspace = try await ReviewWorkspaceCheckpoint().workspace(at: checkout)
        _ = try await git(["config", "core.hooksPath", ".git/custom hooks"], at: checkout)
        let hooks = URL(fileURLWithPath: checkout).appendingPathComponent(".git/custom hooks")
        let manager = FileManager.default
        try manager.createDirectory(at: hooks, withIntermediateDirectories: true)
        let prePush = hooks.appendingPathComponent("pre-push")
        try """
            #!/bin/sh
            test "$1" = origin || exit 21
            test "$2" = "$(git remote get-url origin)" || exit 22
            test "$(git config core.hooksPath)" = '.git/custom hooks' || exit 23
            cat > .git/pre-push-refs
            """.write(to: prePush, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: prePush.path)
        let receiveHook = URL(fileURLWithPath: remote).appendingPathComponent("hooks/pre-receive")
        try "#!/bin/sh\ncat > pre-receive-refs\n".write(to: receiveHook, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: receiveHook.path)

        let result = try await ReviewGitPublisher().reconcileAndPublishFix(
            workspace.revision, at: checkout, expectedWorkspace: workspace)

        XCTAssertEqual(result, .published)
        let sent = try String(contentsOfFile: checkout + "/.git/pre-push-refs", encoding: .utf8)
        XCTAssertEqual(sent, "\(workspace.revision) \(workspace.revision) refs/heads/main \(before)\n")
        let received = try String(contentsOfFile: remote + "/pre-receive-refs", encoding: .utf8)
        XCTAssertEqual(received, "\(before) \(workspace.revision) refs/heads/main\n")
    }

    func testPushKeepsVerifiedDestinationWhenRemoteChangesAfterFetch() async throws {
        let (checkout, remote) = try await fixture()
        let other = URL(fileURLWithPath: remote).deletingLastPathComponent().appendingPathComponent("other.git").path
        _ = try await git(["init", "--bare", other], at: checkout)
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Fix"], at: checkout)
        let workspace = try await ReviewWorkspaceCheckpoint().workspace(at: checkout)
        let trackingRef = try await removeTrackingRef(at: checkout)

        let publication = try await ReviewGitPublisher().reconcileAndPublishFix(
            workspace.revision, at: checkout, expectedWorkspace: workspace
        ) {
            guard FileManager.default.fileExists(atPath: trackingRef) else { return }
            let change = Process()
            change.executableURL = GitExecutable.url
            change.arguments = ["-C", checkout, "remote", "set-url", "--push", "origin", other]
            try change.run()
            change.waitUntilExit()
            guard change.terminationStatus == 0 else { throw ReviewLoopError("Could not change the test remote.") }
        }
        let configuredPushURL = try await git(["remote", "get-url", "--push", "origin"], at: checkout)
        XCTAssertEqual(configuredPushURL, other)
        XCTAssertEqual(publication, .published)
        let published = try await git(["rev-parse", "refs/heads/main"], at: remote)
        let unexpected = try await git(["for-each-ref", "refs/heads"], at: other)
        XCTAssertEqual(published, workspace.revision)
        XCTAssertTrue(unexpected.isEmpty)
    }

    func testPushRejectsBranchDeletedAfterFetch() async throws {
        let (checkout, remote) = try await fixture()
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Fix"], at: checkout)
        let workspace = try await ReviewWorkspaceCheckpoint().workspace(at: checkout)
        let trackingRef = try await removeTrackingRef(at: checkout)
        do {
            _ = try await ReviewGitPublisher().reconcileAndPublishFix(
                workspace.revision, at: checkout, expectedWorkspace: workspace
            ) {
                guard FileManager.default.fileExists(atPath: trackingRef) else { return }
                let deletion = Process()
                deletion.executableURL = GitExecutable.url
                deletion.arguments = ["-C", remote, "update-ref", "-d", "refs/heads/main"]
                try deletion.run()
                deletion.waitUntilExit()
                guard deletion.terminationStatus == 0 else { throw ReviewLoopError("Could not delete the test branch.") }
            }
            XCTFail("Publication must reject a branch that was deleted after fetch")
        } catch let error as ReviewLoopError {
            XCTAssertTrue(error.message.contains("Remote publication failed"))
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: trackingRef))
        let remoteRefs = try await git(["for-each-ref", "refs/heads"], at: remote)
        XCTAssertTrue(remoteRefs.isEmpty)
    }

    private func removeTrackingRef(at checkout: String) async throws -> String {
        let ref = "refs/remotes/origin/main"
        _ = try await git(["update-ref", "-d", ref], at: checkout)
        let path = try await git(["rev-parse", "--path-format=absolute", "--git-path", ref], at: checkout)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        return path
    }

    func testPublicationPreservesFetchHeadFromAnotherRemote() async throws {
        let (checkout, remote) = try await fixture()
        let other = URL(fileURLWithPath: remote).deletingLastPathComponent().appendingPathComponent("other.git").path
        _ = try await git(["init", "--bare", other], at: checkout)
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        _ = try await git(["switch", "-c", "unrelated"], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Unrelated"], at: checkout)
        _ = try await git(["push", other, "HEAD:refs/heads/main"], at: checkout)
        _ = try await git(["switch", "main"], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Fix"], at: checkout)
        _ = try await git(["fetch", other, "main"], at: checkout)
        let fetchHeadPath = try await git(["rev-parse", "--path-format=absolute", "--git-path", "FETCH_HEAD"], at: checkout)
        let fetchHead = URL(fileURLWithPath: fetchHeadPath)
        let previousFetch = try Data(contentsOf: fetchHead)
        let checkpoint = ReviewWorkspaceCheckpoint()
        let workspace = try await checkpoint.workspace(at: checkout)

        let publication = try await ReviewGitPublisher().reconcileAndPublishFix(
            workspace.revision, at: checkout, expectedWorkspace: workspace)

        let published = try await git(["rev-parse", "refs/heads/main"], at: remote)
        let reviewRefs = try await git(["for-each-ref", "refs/worktree/codex-dashboard/review-fetch"], at: checkout)
        XCTAssertEqual(publication, .published)
        XCTAssertEqual(published, workspace.revision)
        XCTAssertEqual(try Data(contentsOf: fetchHead), previousFetch)
        XCTAssertTrue(reviewRefs.isEmpty)
    }

    func testPushUsesConfiguredUpstreamWhenTagSharesBranchName() async throws {
        let (checkout, remote) = try await fixture()
        _ = try await git(["push", "-u", "origin", "refs/heads/main:refs/heads/published"], at: checkout)
        _ = try await git(["tag", "main"], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Fix"], at: checkout)
        let fix = try await ReviewWorkspaceCheckpoint().workspace(at: checkout)

        XCTAssertEqual(fix.git?.branch, "main")
        let publication = try await ReviewGitPublisher().reconcileAndPublishFix(
            fix.revision, at: checkout, expectedWorkspace: fix)
        XCTAssertEqual(publication, .published)
        let published = try await git(["rev-parse", "refs/heads/published"], at: remote)
        let refs = try await git(["for-each-ref", "--format=%(refname)", "refs/heads"], at: remote)
        XCTAssertEqual(published, fix.revision)
        XCTAssertEqual(refs, "refs/heads/published")
    }

    func testPushPublishesReportedFixWhenVerifiedTreeIsIdentical() async throws {
        let (checkout, remote) = try await fixture()
        let checkpoint = ReviewWorkspaceCheckpoint()
        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        _ = try await git(["commit", "--allow-empty", "-m", "Fix"], at: checkout)
        let fix = try await checkpoint.workspace(at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Later work"], at: checkout)
        let current = try await checkpoint.workspace(at: checkout)
        _ = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: current)
        let pushed = try await git(["rev-parse", "refs/heads/main"], at: remote)
        XCTAssertEqual(pushed, fix.revision)
        let local = try await checkpoint.workspace(at: checkout)
        XCTAssertEqual(local, current)
    }

    func testPushBlocksUnverifiedFixTreeAndAcceptsManuallyPublishedVerifiedHead() async throws {
        let (checkout, remote) = try await fixture()
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        let remoteBefore = try await git(["rev-parse", "refs/heads/main"], at: remote)
        let file = URL(fileURLWithPath: checkout).appendingPathComponent("behavior.txt")
        let checkpoint = ReviewWorkspaceCheckpoint()
        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        try Data("still broken\n".utf8).write(to: file)
        _ = try await git(["add", "behavior.txt"], at: checkout)
        _ = try await git(["commit", "-m", "Incomplete fix"], at: checkout)
        let fix = try await checkpoint.workspace(at: checkout)
        try Data("fixed\n".utf8).write(to: file)
        _ = try await git(["commit", "-am", "Complete fix"], at: checkout)
        let verified = try await checkpoint.workspace(at: checkout)

        for alreadyPublished in [false, true] {
            do {
                _ = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: verified)
                XCTFail("The reported fix does not contain the verified tree")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("differs from the verified checkout"))
            }
            let published = try await git(["rev-parse", "refs/heads/main"], at: remote)
            XCTAssertEqual(published, alreadyPublished ? fix.revision : remoteBefore)
            if !alreadyPublished {
                _ = try await git(["push", "origin", "\(fix.revision):refs/heads/main"], at: checkout)
            }
        }

        _ = try await git(["push", "origin", "HEAD:refs/heads/main"], at: checkout)
        let outcome = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: verified)
        let published = try await git(["rev-parse", "refs/heads/main"], at: remote)
        let contents = try await git(["show", "refs/heads/main:behavior.txt"], at: remote)
        XCTAssertEqual(outcome, .published)
        XCTAssertEqual(published, verified.revision)
        XCTAssertEqual(contents, "fixed")
    }

    func testPushRecognizesFixAlreadyPublishedInLaterRemoteHistory() async throws {
        let (checkout, remote) = try await fixture()
        let checkpoint = ReviewWorkspaceCheckpoint()
        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        let fix = try await checkpoint.workspace(at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Later published work"], at: checkout)
        let current = try await checkpoint.workspace(at: checkout)
        _ = try await publisher.reconcileAndPublishFix(current.revision, at: checkout, expectedWorkspace: current)
        _ = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: current)
        let pushed = try await git(["rev-parse", "refs/heads/main"], at: remote)
        XCTAssertEqual(pushed, current.revision)
    }

    func testPushPublishesToSeparatePushURLWhenFetchRemoteAlreadyHasFix() async throws {
        let (checkout, remote) = try await fixture()
        let pushURL = URL(fileURLWithPath: remote).deletingLastPathComponent().appendingPathComponent("push.git").path
        _ = try await git(["init", "--bare", pushURL], at: checkout)
        _ = try await git(["push", pushURL, "main"], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Fix"], at: checkout)
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        _ = try await git(["remote", "set-url", "--push", "origin", pushURL], at: checkout)

        let workspace = try await ReviewWorkspaceCheckpoint().workspace(at: checkout)
        let publication = try await ReviewGitPublisher().reconcileAndPublishFix(
            workspace.revision, at: checkout, expectedWorkspace: workspace
        )

        XCTAssertEqual(publication, .published)
        let pushed = try await git(["rev-parse", "refs/heads/main"], at: pushURL)
        XCTAssertEqual(pushed, workspace.revision)
    }

    func testPushSkipsPublishedDestinationAndUpdatesRemainingPushURL() async throws {
        let (checkout, remote) = try await fixture()
        let other = URL(fileURLWithPath: remote).deletingLastPathComponent().appendingPathComponent("other.git").path
        _ = try await git(["init", "--bare", other], at: checkout)
        _ = try await git(["push", other, "main"], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Fix"], at: checkout)
        let fix = try await git(["rev-parse", "HEAD"], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Later work"], at: checkout)
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        _ = try await git(["remote", "set-url", "--push", "origin", remote], at: checkout)
        _ = try await git(["remote", "set-url", "--add", "--push", "origin", other], at: checkout)

        let workspace = try await ReviewWorkspaceCheckpoint().workspace(at: checkout)
        let publication = try await ReviewGitPublisher().reconcileAndPublishFix(fix, at: checkout, expectedWorkspace: workspace)

        XCTAssertEqual(publication, .published)
        let original = try await git(["rev-parse", "refs/heads/main"], at: remote)
        let pushed = try await git(["rev-parse", "refs/heads/main"], at: other)
        XCTAssertEqual(original, workspace.revision)
        XCTAssertEqual(pushed, fix)
    }

    func testMultiplePushURLsAreResolvedOnlyOnce() async throws {
        let (checkout, remote) = try await fixture()
        let root = URL(fileURLWithPath: remote).deletingLastPathComponent()
        let second = root.appendingPathComponent("second=push.git").path
        let unexpected = root.appendingPathComponent("unexpected.git").path
        let alias = "dashboard-fixture:second"
        for destination in [second, unexpected] {
            _ = try await git(["init", "--bare", destination], at: checkout)
        }
        _ = try await git(["remote", "set-url", "--push", "origin", remote], at: checkout)
        _ = try await git(["remote", "set-url", "--add", "--push", "origin", alias], at: checkout)
        _ = try await git(["config", "url.\(second).insteadOf", alias], at: checkout)
        _ = try await git(["config", "url.\(unexpected).pushInsteadOf", second], at: checkout)
        _ = try await git(["config", "url.\(unexpected).insteadOf", second], at: checkout)

        let configured = try await git(["remote", "get-url", "--push", "--all", "origin"], at: checkout)
        XCTAssertEqual(configured.components(separatedBy: "\n"), [remote, second])
        let initial = try await ReviewWorkspaceCheckpoint().workspace(at: checkout)
        let publication = try await ReviewGitPublisher().reconcileAndPublishFix(
            initial.revision, at: checkout, expectedWorkspace: initial)
        XCTAssertEqual(publication, .published)
        for destination in [remote, second] {
            let pushed = try await git(["rev-parse", "refs/heads/main"], at: destination)
            XCTAssertEqual(pushed, initial.revision)
        }
        let unintendedRefs = try await git(["for-each-ref", "refs/heads"], at: unexpected)
        XCTAssertTrue(unintendedRefs.isEmpty)

        _ = try await git(["commit", "--allow-empty", "-m", "Already published"], at: checkout)
        let newer = try await git(["rev-parse", "HEAD"], at: checkout)
        _ = try await git(["push", "origin", "HEAD:refs/heads/main"], at: checkout)
        _ = try await git(["reset", "--hard", initial.revision], at: checkout)
        let retry = try await ReviewGitPublisher().reconcileAndPublishFix(
            initial.revision, at: checkout, expectedWorkspace: initial)
        XCTAssertEqual(retry, .published)
        let stillPublished = try await git(["rev-parse", "refs/heads/main"], at: second)
        XCTAssertEqual(stillPublished, newer)
    }

    func testPushUsesConfiguredUpstreamBranchAndReverifiesDivergence() async throws {
        let (checkout, remote) = try await fixture()
        _ = try await git(["push", "-u", "origin", "main:published"], at: checkout)
        let base = try await git(["rev-parse", "HEAD"], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Review fix"], at: checkout)
        let checkpoint = ReviewWorkspaceCheckpoint()
        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        let fixed = try await checkpoint.workspace(at: checkout)
        _ = try await publisher.reconcileAndPublishFix(fixed.revision, at: checkout, expectedWorkspace: fixed)
        let pushed = try await git(["rev-parse", "refs/heads/published"], at: remote)
        XCTAssertEqual(pushed, fixed.revision)
        // Preserve both histories and require verification before publishing the merge.
        _ = try await git(["reset", "--hard", base], at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Divergent fix"], at: checkout)
        let divergent = try await checkpoint.workspace(at: checkout)
        let publication = try await publisher.reconcileAndPublishFix(divergent.revision, at: checkout, expectedWorkspace: divergent)
        if case .verificationRequired(let repository) = publication {
            XCTAssertEqual(repository.git?.isClean, true)
            let containsFix = try await checkpoint.isAncestor(divergent.revision, of: repository.revision, at: checkout)
            let containsRemote = try await checkpoint.isAncestor(fixed.revision, of: repository.revision, at: checkout)
            XCTAssertTrue(containsFix)
            XCTAssertTrue(containsRemote)
        } else {
            XCTFail("A merged checkout must be reverified before publishing")
        }
        let unchanged = try await git(["rev-parse", "refs/heads/published"], at: remote)
        XCTAssertEqual(unchanged, fixed.revision)
    }

    private func otherCheckout(_ remote: String) async throws -> String {
        let other = URL(fileURLWithPath: remote).deletingLastPathComponent().appendingPathComponent("other").path
        _ = try await git(["clone", remote, other], at: URL(fileURLWithPath: remote).deletingLastPathComponent().path)
        _ = try await git(["checkout", "main"], at: other)
        _ = try await git(["config", "user.name", "Other"], at: other)
        _ = try await git(["config", "user.email", "other@example.test"], at: other)
        return other
    }

    func testFetchRecognizesFixInUnknownRemoteDescendantWithoutChangingCheckout() async throws {
        let (checkout, remote) = try await fixture()
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        let checkpoint = ReviewWorkspaceCheckpoint()
        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        let fix = try await checkpoint.workspace(at: checkout)
        let other = try await otherCheckout(remote)
        _ = try await git(["commit", "--allow-empty", "-m", "Remote work"], at: other)
        _ = try await git(["push", "origin", "main"], at: other)
        let remoteHead = try await git(["rev-parse", "HEAD"], at: other)
        _ = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: fix)
        let unchanged = try await checkpoint.workspace(at: checkout)
        XCTAssertEqual(unchanged, fix)
        let published = try await git(["rev-parse", "refs/heads/main"], at: remote)
        XCTAssertEqual(published, remoteHead)
    }

    func testRemoteRevertRequiresVerificationBeforePublication() async throws {
        let (checkout, remote) = try await fixture()
        let file = URL(fileURLWithPath: checkout).appendingPathComponent("behavior.txt")
        try Data("bug\n".utf8).write(to: file)
        _ = try await git(["add", "behavior.txt"], at: checkout)
        _ = try await git(["commit", "-m", "Reproduce bug"], at: checkout)
        try Data("fixed\n".utf8).write(to: file)
        _ = try await git(["commit", "-am", "Fix"], at: checkout)
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        let checkpoint = ReviewWorkspaceCheckpoint()
        let fix = try await checkpoint.workspace(at: checkout)
        let other = try await otherCheckout(remote)
        _ = try await git(["revert", "--no-edit", fix.revision], at: other)
        _ = try await git(["push", "origin", "main"], at: other)
        let reverted = try await git(["rev-parse", "HEAD"], at: other)

        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        let outcome = try await publisher.reconcileAndPublishFix(
            fix.revision, at: checkout, expectedWorkspace: fix
        )
        guard case .verificationRequired(let workspace) = outcome else {
            return XCTFail("An unverified remote tree must not be reported as published")
        }
        XCTAssertEqual(workspace.revision, reverted)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "bug\n")
        let beforeVerification = try await git(["rev-parse", "refs/heads/main"], at: remote)
        XCTAssertEqual(beforeVerification, reverted)

        try Data("fixed\n".utf8).write(to: file)
        _ = try await git(["commit", "-am", "Restore fix"], at: checkout)
        let restored = try await checkpoint.workspace(at: checkout)
        do {
            _ = try await publisher.reconcileAndPublishFix(
                fix.revision, at: checkout, expectedWorkspace: restored, reconciledRevision: workspace.revision)
            XCTFail("A manual restoration must be published explicitly, even if it restores the original fix tree")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("differs from the verified checkout"))
        }
        let beforeManualPush = try await git(["rev-parse", "refs/heads/main"], at: remote)
        XCTAssertEqual(beforeManualPush, reverted)
        _ = try await git(["push", "origin", "HEAD:refs/heads/main"], at: checkout)
        let publication = try await publisher.reconcileAndPublishFix(
            fix.revision, at: checkout, expectedWorkspace: restored, reconciledRevision: workspace.revision)
        XCTAssertEqual(publication, .published)
        let published = try await git(["rev-parse", "refs/heads/main"], at: remote)
        XCTAssertEqual(published, restored.revision)
    }

    func testFetchMergeThenVerifiedRetryPreservesRemoteAndOriginalFix() async throws {
        let (checkout, remote) = try await fixture()
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        let other = try await otherCheckout(remote)
        _ = try await git(["commit", "--allow-empty", "-m", "Remote work"], at: other)
        _ = try await git(["push", "origin", "main"], at: other)
        let remoteHead = try await git(["rev-parse", "HEAD"], at: other)
        _ = try await git(["commit", "--allow-empty", "-m", "Local fix"], at: checkout)
        let checkpoint = ReviewWorkspaceCheckpoint()
        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        let fix = try await checkpoint.workspace(at: checkout)
        let publication = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: fix)
        guard case .verificationRequired = publication else {
            return XCTFail("Requires verification")
        }
        let merged = try await checkpoint.workspace(at: checkout)
        let beforeVerification = try await git(["rev-parse", "refs/heads/main"], at: remote)
        XCTAssertEqual(beforeVerification, remoteHead)
        XCTAssertNotEqual(merged.revision, fix.revision)
        // The coordinator supplies this checkpoint only after read-only verification.
        _ = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: merged,
                                                       reconciledRevision: merged.revision)
        let published = try await git(["rev-parse", "refs/heads/main"], at: remote)
        XCTAssertEqual(published, merged.revision)
        let hasFix = try await checkpoint.isAncestor(fix.revision, of: published, at: checkout)
        let hasRemote = try await checkpoint.isAncestor(remoteHead, of: published, at: checkout)
        XCTAssertTrue(hasFix)
        XCTAssertTrue(hasRemote)
    }

    func testDivergenceDoesNotReconcileOrPublishUnrelatedLocalCommits() async throws {
        let (checkout, remote) = try await fixture()
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        let other = try await otherCheckout(remote)
        let remoteFile = URL(fileURLWithPath: other).appendingPathComponent("remote.txt")
        try Data("remote work".utf8).write(to: remoteFile)
        _ = try await git(["add", "remote.txt"], at: other)
        _ = try await git(["commit", "-m", "Remote work"], at: other)
        _ = try await git(["push", "origin", "main"], at: other)
        let remoteHead = try await git(["rev-parse", "HEAD"], at: other)

        let checkpoint = ReviewWorkspaceCheckpoint()
        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        _ = try await git(["commit", "--allow-empty", "-m", "Local fix"], at: checkout)
        let fix = try await checkpoint.workspace(at: checkout)
        let localFile = URL(fileURLWithPath: checkout).appendingPathComponent("local.txt")
        try Data("unrelated work".utf8).write(to: localFile)
        _ = try await git(["add", "local.txt"], at: checkout)
        _ = try await git(["commit", "-m", "Unrelated local work"], at: checkout)
        let local = try await checkpoint.workspace(at: checkout)
        do {
            _ = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: local)
            XCTFail("Divergence must not merge unrelated local work into a publication candidate")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("differs from the verified checkout"))
        }
        let unchanged = try await checkpoint.workspace(at: checkout)
        XCTAssertEqual(unchanged, local)

        // A prior version or a manual merge can leave the same history already reconciled.
        _ = try await git(["merge", "--no-edit", remoteHead], at: checkout)
        let merged = try await checkpoint.workspace(at: checkout)
        do {
            _ = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: merged)
            XCTFail("A clean verification must not authorize previously merged unrelated history")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("differs from the verified checkout"))
        }
        let published = try await git(["rev-parse", "refs/heads/main"], at: remote)
        XCTAssertEqual(published, remoteHead)
    }

    func testVerifiedRemoteMergePublishesToBothPushURLs() async throws {
        let (checkout, remote) = try await fixture()
        let root = URL(fileURLWithPath: remote).deletingLastPathComponent()
        let second = root.appendingPathComponent("second.git").path
        _ = try await git(["init", "--bare", second], at: root.path)
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        _ = try await git(["push", second, "main"], at: checkout)
        _ = try await git(["remote", "set-url", "--add", "--push", "origin", remote], at: checkout)
        _ = try await git(["remote", "set-url", "--add", "--push", "origin", second], at: checkout)
        let other = try await otherCheckout(second)
        try Data("remote".utf8).write(to: URL(fileURLWithPath: other).appendingPathComponent("remote.txt"))
        _ = try await git(["add", "remote.txt"], at: other)
        _ = try await git(["commit", "-m", "Remote work"], at: other)
        _ = try await git(["push", "origin", "main"], at: other)
        try Data("fix".utf8).write(to: URL(fileURLWithPath: checkout).appendingPathComponent("fix.txt"))
        _ = try await git(["add", "fix.txt"], at: checkout)
        _ = try await git(["commit", "-m", "Fix"], at: checkout)
        let checkpoint = ReviewWorkspaceCheckpoint()
        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        let fix = try await checkpoint.workspace(at: checkout)
        let outcome = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: fix)
        guard case let .verificationRequired(merged) = outcome else {
            return XCTFail("Expected the divergent destination to require merge verification")
        }
        let published = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: merged,
                                                                    reconciledRevision: merged.revision)
        XCTAssertEqual(published, .published)
        for destination in [remote, second] {
            let head = try await git(["rev-parse", "refs/heads/main"], at: destination)
            XCTAssertEqual(head, merged.revision)
        }
    }

    func testRemoteMergePreservesIgnoredFile() async throws {
        let (checkout, remote) = try await fixture()
        let root = URL(fileURLWithPath: checkout)
        try Data(".env\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        _ = try await git(["add", ".gitignore"], at: checkout)
        _ = try await git(["commit", "-m", "Ignore local settings"], at: checkout)
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        let other = try await otherCheckout(remote)
        try Data("remote".utf8).write(to: URL(fileURLWithPath: other).appendingPathComponent(".env"))
        _ = try await git(["add", "-f", ".env"], at: other)
        _ = try await git(["commit", "-m", "Track settings"], at: other)
        _ = try await git(["push", "origin", "main"], at: other)
        let file = root.appendingPathComponent(".env")
        try Data("personal".utf8).write(to: file)
        _ = try await git(["commit", "--allow-empty", "-m", "Local fix"], at: checkout)
        let checkpoint = ReviewWorkspaceCheckpoint()
        let fix = try await checkpoint.workspace(at: checkout)
        do {
            _ = try await ReviewGitPublisher().reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: fix)
            XCTFail("An ignored file collision must stop publication")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("ignored"), error.localizedDescription)
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "personal")
        let unchanged = try await checkpoint.workspace(at: checkout)
        XCTAssertEqual(unchanged, fix)
    }

    func testRemoteDirectoryRenamePreservesIgnoredFile() async throws {
        let (checkout, remote) = try await fixture()
        let root = URL(fileURLWithPath: checkout)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("old"), withIntermediateDirectories: false)
        try Data("base".utf8).write(to: root.appendingPathComponent("old/base"))
        try Data("new/settings\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        _ = try await git(["add", "."], at: checkout)
        _ = try await git(["commit", "-m", "Base"], at: checkout)
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        let other = try await otherCheckout(remote)
        _ = try await git(["mv", "old", "new"], at: other)
        _ = try await git(["commit", "-m", "Move directory"], at: other)
        _ = try await git(["push", "origin", "main"], at: other)
        try Data("tracked".utf8).write(to: root.appendingPathComponent("old/settings"))
        _ = try await git(["add", "."], at: checkout)
        _ = try await git(["commit", "-m", "Local fix"], at: checkout)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("new"), withIntermediateDirectories: false)
        let file = root.appendingPathComponent("new/settings")
        try Data("personal".utf8).write(to: file)
        let checkpoint = ReviewWorkspaceCheckpoint()
        let fix = try await checkpoint.workspace(at: checkout)
        for mode in ["conflict", "true"] {
            _ = try await git(["config", "merge.directoryRenames", mode], at: checkout)
            do {
                _ = try await ReviewGitPublisher().reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: fix)
                XCTFail("An inferred destination must not overwrite ignored files")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("ignored"), error.localizedDescription)
            }
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "personal")
            let unchanged = try await checkpoint.workspace(at: checkout)
            XCTAssertEqual(unchanged, fix)
        }
    }

    func testConflictingRemoteMergeAbortsAndLeavesBothBranchesUntouched() async throws {
        let (checkout, remote) = try await fixture()
        let file = URL(fileURLWithPath: checkout).appendingPathComponent("shared.txt")
        try Data("base\n".utf8).write(to: file)
        _ = try await git(["add", "."], at: checkout)
        _ = try await git(["commit", "-m", "Base"], at: checkout)
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        let other = try await otherCheckout(remote)
        try Data("remote\n".utf8).write(to: URL(fileURLWithPath: other).appendingPathComponent("shared.txt"))
        _ = try await git(["commit", "-am", "Remote change"], at: other)
        _ = try await git(["push", "origin", "main"], at: other)
        let remoteHead = try await git(["rev-parse", "HEAD"], at: other)
        try Data("local\n".utf8).write(to: file)
        _ = try await git(["commit", "-am", "Local fix"], at: checkout)
        let checkpoint = ReviewWorkspaceCheckpoint()
        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        let fix = try await checkpoint.workspace(at: checkout)
        do {
            _ = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: fix)
            XCTFail("Conflicts require attention")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("could not be merged automatically"))
        }
        let unchanged = try await checkpoint.workspace(at: checkout)
        XCTAssertEqual(unchanged, fix)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "local\n")
        let published = try await git(["rev-parse", "refs/heads/main"], at: remote)
        XCTAssertEqual(published, remoteHead)
    }

    func testRemoteRecoveryDoesNotAbortAnExistingCleanPendingMerge() async throws {
        let (checkout, remote) = try await fixture()
        _ = try await git(["push", "-u", "origin", "main"], at: checkout)
        let other = try await otherCheckout(remote)
        _ = try await git(["commit", "--allow-empty", "-m", "Remote work"], at: other)
        _ = try await git(["push", "origin", "main"], at: other)
        _ = try await git(["commit", "--allow-empty", "-m", "Local fix"], at: checkout)
        let checkpoint = ReviewWorkspaceCheckpoint()
        let fix = try await checkpoint.workspace(at: checkout)
        _ = try await git(["fetch", "origin", "main"], at: checkout)
        _ = try await git(["merge", "--no-commit", "--no-ff", "origin/main"], at: checkout)
        let pending = try await git(["rev-parse", "MERGE_HEAD"], at: checkout)
        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        let status = try await git(["status", "--porcelain=v1"], at: checkout)
        XCTAssertTrue(status.isEmpty, "An empty pending merge is invisible to porcelain status")
        do {
            _ = try await checkpoint.workspace(at: checkout)
            XCTFail("A pending merge must block review and fix launches")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("existing Git operation"))
        }
        do {
            _ = try await publisher.reconcileAndPublishFix(fix.revision, at: checkout, expectedWorkspace: fix)
            XCTFail("An existing Git operation must be left alone")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("existing Git operation"))
        }
        let preserved = try await git(["rev-parse", "MERGE_HEAD"], at: checkout)
        XCTAssertEqual(preserved, pending)
    }

    func testPushRejectsChangedCheckoutAndMissingRemote() async throws {
        let (checkout, _) = try await fixture()
        let checkpoint = ReviewWorkspaceCheckpoint()
        let publisher = ReviewGitPublisher(workspaceCheckpoint: checkpoint)
        let initial = try await checkpoint.workspace(at: checkout)
        _ = try await git(["commit", "--allow-empty", "-m", "Unexpected"], at: checkout)
        do {
            _ = try await publisher.reconcileAndPublishFix(initial.revision, at: checkout, expectedWorkspace: initial)
            XCTFail("Changed HEAD must prevent pushing")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("checkout changed"))
        }
        _ = try await git(["remote", "remove", "origin"], at: checkout)
        let current = try await checkpoint.workspace(at: checkout)
        do {
            _ = try await publisher.reconcileAndPublishFix(current.revision, at: checkout, expectedWorkspace: current)
            XCTFail("A missing remote must prevent pushing")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Push needs a remote"))
        }
        let statuses = await ProjectGitStatusProvider().loadStatuses(for: [checkout], policy: .refresh)
        XCTAssertEqual(statuses[checkout], .clean, "A local-only repository has no unpushed status")
    }
}
