import Foundation

protocol ReviewGitPublishing: Sendable {
    func reconcileAndPublishFix(_ commit: String, at path: String, expectedWorkspace: ReviewWorkspaceState,
                                reconciledRevision: String?,
                                checkActive: @escaping @MainActor @Sendable () throws -> Void) async throws -> ReviewPublicationOutcome
}

enum ReviewPublicationOutcome: Equatable, Sendable {
    case published
    case verificationRequired(ReviewWorkspaceState)
}

/// Owns remote synchronization and publication, including merge and upstream writes.
struct ReviewGitPublisher: ReviewGitPublishing {
    private let workspaceCheckpoint: any ReviewWorkspaceChecking

    private struct RemoteTarget {
        let reference: String
        let environment: [String: String]

        static func resolvedURL(_ url: String, options: [(key: String, value: String)]) -> Self {
            // Git rewrites a URL argument again. Map a fresh alias to the
            // already-resolved destination so lookup and push get the same URL.
            let name = "dashboard-review-\(UUID().uuidString)"
            let alias = "\(name)://destination"
            let settings = [
                ("remote.\(name).url", alias),
                ("url.\(url).insteadOf", alias),
                ("url.\(url).pushInsteadOf", alias),
            ] + options.map { ("remote.\(name).\($0.key)", $0.value) }
            let offset = Int(ProcessInfo.processInfo.environment["GIT_CONFIG_COUNT"] ?? "") ?? 0
            var environment = ["GIT_CONFIG_COUNT": String(offset + settings.count)]
            for (index, (key, value)) in settings.enumerated() {
                environment["GIT_CONFIG_KEY_\(offset + index)"] = key
                environment["GIT_CONFIG_VALUE_\(offset + index)"] = value
            }
            return Self(reference: name, environment: environment)
        }
    }

    init(workspaceCheckpoint: any ReviewWorkspaceChecking = ReviewWorkspaceCheckpoint()) {
        self.workspaceCheckpoint = workspaceCheckpoint
    }

    func reconcileAndPublishFix(_ commit: String, at path: String, expectedWorkspace: ReviewWorkspaceState,
                                reconciledRevision: String? = nil,
                                checkActive: @escaping @MainActor @Sendable () throws -> Void = {}) async throws -> ReviewPublicationOutcome {
        guard let git = expectedWorkspace.git, git.isClean,
              try await workspaceCheckpoint.workspace(at: path) == expectedWorkspace else {
            throw ReviewLoopError("The checkout changed before pushing. Inspect it before resuming.")
        }
        guard try await workspaceCheckpoint.resolveCommit(commit, at: path) == commit,
              try await workspaceCheckpoint.isAncestor(commit, of: expectedWorkspace.revision, at: path) else {
            throw ReviewLoopError("The reported fix commit is not in the current checkout history. Inspect it before pushing.")
        }
        let branch = git.branch
        let (remote, destination, needsUpstream) = try await Self.pushBranch(for: branch, at: path)
        // Push only the verified commit to one branch, regardless of push.default,
        // followTags, mirror, or force settings.
        do {
            let verifiedCommit = expectedWorkspace.revision
            let canPublishVerifiedHead = verifiedCommit == commit || verifiedCommit == reconciledRevision
            let inspectLaterCommits = ReviewLoopError("The reported fix commit differs from the verified checkout. Review the later commits, push the verified HEAD if intended, then resume.")
            let verifiedTree = try await tree(of: verifiedCommit, at: path)
            let fixTree = commit == verifiedCommit ? verifiedTree : try await tree(of: commit, at: path)
            let fetchURL = try await Self.remoteURLs(["remote", "get-url", "--", remote], at: path).first
            let pushURLs = try await Self.remoteURLs(["remote", "get-url", "--push", "--all", "--", remote], at: path)
            guard !pushURLs.isEmpty else { throw ReviewLoopError("The remote has no push destination.") }
            let options = try await remoteOptions(remote, at: path)
            var updates: [(target: RemoteTarget, revision: String, remoteCommit: String?)] = []
            var remoteRequiresVerifiedHead = false
            for url in pushURLs {
                try await checkActive()
                let tracksDestination = url == fetchURL || pushURLs.count == 1
                let resolved = RemoteTarget.resolvedURL(url, options: options.filter { tracksDestination || $0.key != "fetch" })
                var revision = commit
                let remoteCommit = try await remoteRevision(destination, from: resolved, at: path,
                                                            updateTrackingRefs: url == fetchURL, checkActive: checkActive)
                if let remoteCommit {
                    if try await workspaceCheckpoint.isAncestor(commit, of: remoteCommit, at: path),
                       try await tree(of: remoteCommit, at: path) == verifiedTree {
                        // A previous attempt may already have updated this destination.
                        if fixTree != verifiedTree,
                           try await workspaceCheckpoint.isAncestor(verifiedCommit, of: remoteCommit, at: path) {
                            remoteRequiresVerifiedHead = true
                        }
                        continue
                    }
                    if !(try await workspaceCheckpoint.isAncestor(remoteCommit, of: commit, at: path)) {
                        guard try await workspaceCheckpoint.isAncestor(remoteCommit, of: verifiedCommit, at: path) else {
                            guard canPublishVerifiedHead else { throw inspectLaterCommits }
                            guard try await workspaceCheckpoint.workspace(at: path) == expectedWorkspace else {
                                throw ReviewLoopError("The checkout changed during remote synchronization.")
                            }
                            try await mergeRemote(remoteCommit, at: expectedWorkspace.root, checkActive: checkActive)
                            let merged = try await workspaceCheckpoint.workspace(at: path)
                            guard merged.root == expectedWorkspace.root, merged.git == git else {
                                throw ReviewLoopError("The checkout changed during remote synchronization.")
                            }
                            if merged.revision != remoteCommit {
                                let history = try await ReviewGitCommand.output(["rev-list", "--parents", "-n", "1", merged.revision], at: path)
                                guard history.split(separator: " ").map(String.init) == [merged.revision, verifiedCommit, remoteCommit] else {
                                    throw ReviewLoopError("HEAD changed after merging remote changes. Inspect the checkout before resuming.")
                                }
                            }
                            return .verificationRequired(merged)
                        }
                        remoteRequiresVerifiedHead = true
                        revision = verifiedCommit
                    }
                }
                updates.append((resolved, revision, remoteCommit))
            }
            if !updates.isEmpty, fixTree != verifiedTree, !canPublishVerifiedHead || !remoteRequiresVerifiedHead {
                throw inspectLaterCommits
            }
            if !canPublishVerifiedHead, updates.contains(where: { $0.revision != commit }) {
                throw inspectLaterCommits
            }
            let hooks = updates.isEmpty ? nil : try await preparePushHooks(at: path)
            defer {
                if let hooks { try? FileManager.default.removeItem(at: hooks.relayDirectory) }
            }
            for update in updates {
                guard try await workspaceCheckpoint.workspace(at: path) == expectedWorkspace else {
                    throw ReviewLoopError("The checkout changed during remote synchronization.")
                }
                let revision = fixTree == verifiedTree ? update.revision : verifiedCommit
                // An explicit lease protects the fetched ref (or confirms it is still absent).
                // Verify ancestry separately because a matching lease can allow rewrites.
                if let remoteCommit = update.remoteCommit,
                   !(try await workspaceCheckpoint.isAncestor(remoteCommit, of: revision, at: path)) {
                    throw ReviewLoopError("The verified revision cannot fast-forward the remote branch.")
                }
                let lease = "--force-with-lease=\(destination):\(update.remoteCommit ?? "")"
                var environment = update.target.environment
                var configuration = [String]()
                if let hooks {
                    configuration = ["-c", "core.hooksPath=\(hooks.relayDirectory.path)"]
                    environment["CODEX_DASHBOARD_HOOK_DIRECTORY"] = hooks.originalDirectory.path
                    environment["CODEX_DASHBOARD_HOOK_REMOTE"] = remote
                    environment["CODEX_DASHBOARD_HOOK_CONFIG_COUNT"] = ProcessInfo.processInfo.environment["GIT_CONFIG_COUNT"] ?? "0"
                    environment["CODEX_DASHBOARD_HOOK_CONFIG_PARAMETERS"] = ProcessInfo.processInfo.environment["GIT_CONFIG_PARAMETERS"] ?? ""
                }
                let result = try await runMutation(
                    configuration + ["push", "--no-force", lease, "--no-mirror", "--no-follow-tags", "--recurse-submodules=no",
                     "--", update.target.reference, revision + ":" + destination],
                    at: path, timeout: 60, environment: environment, checkActive: checkActive)
                guard result.terminationStatus == 0 else {
                    throw ReviewLoopError(String(decoding: result.standardError, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ReviewLoopError("Remote publication failed: \(error.localizedDescription) Inspect the remote and resume to retry.")
        }
        if needsUpstream {
            try await checkActive()
            _ = try await ReviewGitCommand.output(["config", "branch.\(branch).remote", remote], at: path)
            _ = try await ReviewGitCommand.output(["config", "branch.\(branch).merge", destination], at: path)
        }
        return .published
    }

    private func preparePushHooks(at path: String) async throws -> (relayDirectory: URL, originalDirectory: URL)? {
        let manager = FileManager.default
        let hookPath = try await ReviewGitCommand.output(["rev-parse", "--path-format=absolute", "--git-path", "hooks/pre-push"], at: path)
        guard manager.isExecutableFile(atPath: hookPath) else { return nil }
        let original = URL(fileURLWithPath: hookPath).deletingLastPathComponent()
        let directory = manager.temporaryDirectory.appendingPathComponent("dashboard-push-hooks-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            // Git still negotiates the push and feeds the hook the exact refs on stdin.
            // Relay only the remote name and restore the Git settings seen by hook subprocesses.
            let relay = directory.appendingPathComponent("pre-push")
            try """
                #!/bin/sh
                hook=${0##*/}
                original=$CODEX_DASHBOARD_HOOK_DIRECTORY/$hook
                export GIT_CONFIG_COUNT="$CODEX_DASHBOARD_HOOK_CONFIG_COUNT"
                export GIT_CONFIG_PARAMETERS="$CODEX_DASHBOARD_HOOK_CONFIG_PARAMETERS"
                if [ "$hook" = pre-push ]; then
                    set -- "$CODEX_DASHBOARD_HOOK_REMOTE" "$2"
                fi
                unset CODEX_DASHBOARD_HOOK_DIRECTORY CODEX_DASHBOARD_HOOK_REMOTE
                unset CODEX_DASHBOARD_HOOK_CONFIG_COUNT CODEX_DASHBOARD_HOOK_CONFIG_PARAMETERS
                exec "$original" "$@"
                """.write(to: relay, atomically: true, encoding: .utf8)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: relay.path)
            for hook in try manager.contentsOfDirectory(atPath: original.path) where hook != "pre-push" {
                guard manager.isExecutableFile(atPath: original.appendingPathComponent(hook).path) else { continue }
                try manager.createSymbolicLink(at: directory.appendingPathComponent(hook), withDestinationURL: relay)
            }
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
        return (directory, original)
    }

    private func tree(of revision: String, at path: String) async throws -> String {
        try await ReviewGitCommand.output(["rev-parse", "\(revision)^{tree}"], at: path)
    }

    static func hasPushDestination(at path: String) async -> Bool {
        let branchPrefix = "refs/heads/"
        guard let ref = try? await ReviewGitCommand.output(["symbolic-ref", "--quiet", "HEAD"], at: path),
              ref.hasPrefix(branchPrefix),
              let target = try? await pushBranch(for: String(ref.dropFirst(branchPrefix.count)), at: path),
              let urls = try? await remoteURLs(["remote", "get-url", "--push", "--all", "--", target.remote], at: path)
        else { return false }
        return !urls.isEmpty
    }

    private static func pushBranch(for branch: String, at path: String) async throws
        -> (remote: String, destination: String, needsUpstream: Bool) {
        let remotes = try await ReviewGitCommand.output(["remote"], at: path).split(separator: "\n").map(String.init)
        let configuredRemote = try await configuration("branch.\(branch).remote", at: path)
        let configuredMerge = try await configuration("branch.\(branch).merge", at: path)
        if let remote = configuredRemote, let destination = configuredMerge {
            guard remotes.contains(remote), destination.hasPrefix("refs/heads/") else {
                throw ReviewLoopError("Push needs a configured remote branch upstream. Inspect the branch settings before resuming.")
            }
            return (remote, destination, false)
        }
        guard let remote = remotes.contains("origin") ? "origin" : remotes.count == 1 ? remotes.first : nil else {
            throw ReviewLoopError("Push needs a remote: configure a branch upstream, origin, or a single remote, then resume the loop.")
        }
        return (remote, "refs/heads/" + branch, true)
    }

    private static func remoteURLs(_ arguments: [String], at path: String) async throws -> [String] {
        let result = try await ReviewGitCommand.run(arguments, at: path)
        guard result.terminationStatus == 0 else {
            throw ReviewLoopError("Could not resolve the configured Git remote.")
        }
        return String(decoding: result.standardOutput, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    private func remoteOptions(_ remote: String, at path: String) async throws -> [(key: String, value: String)] {
        // Retain transport and tracking settings without inheriting another URL,
        // implicit refspec for pushing, or mirror mode.
        let prefix = "remote.\(remote)."
        let pattern = "^" + NSRegularExpression.escapedPattern(for: prefix)
            + "(fetch|proxy|proxyauthmethod|receivepack|uploadpack|serveroption|vcs)$"
        let result = try await ReviewGitCommand.run(["config", "--null", "--get-regexp", pattern], at: path)
        if result.terminationStatus == 1 { return [] }
        guard result.terminationStatus == 0 else { throw ReviewLoopError("Could not read the remote's Git settings.") }
        return String(decoding: result.standardOutput, as: UTF8.self).split(separator: "\0").compactMap { entry in
            let parts = entry.dropFirst(prefix.count).split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            return (String(parts[0]), String(parts[1]))
        }
    }

    private func remoteRevision(_ ref: String, from target: RemoteTarget, at path: String, updateTrackingRefs: Bool,
                                checkActive: @MainActor @Sendable () throws -> Void) async throws -> String? {
        let advertised = try await runRemoteCommand(["ls-remote", "--exit-code", "--refs", "--", target.reference, ref],
                                                     at: path, timeout: 60, environment: target.environment)
        if advertised.terminationStatus == 2 { return nil }
        guard advertised.terminationStatus == 0 else {
            throw ReviewLoopError(String(decoding: advertised.standardError, as: UTF8.self))
        }
        // FETCH_HEAD can change when another fetch runs in this checkout.
        let fetchedRef = "refs/worktree/codex-dashboard/review-fetch/\(UUID().uuidString)"
        let arguments = ["fetch", "--no-write-fetch-head", "--no-tags", "--no-recurse-submodules"]
            + (updateTrackingRefs ? [] : ["--refmap="])
        let revision: Result<String, any Error>
        do {
            let fetched = try await runMutation(arguments + ["--", target.reference, ref + ":" + fetchedRef],
                                                 at: path, timeout: 60, environment: target.environment, checkActive: checkActive)
            guard fetched.terminationStatus == 0 else {
                throw ReviewLoopError(String(decoding: fetched.standardError, as: UTF8.self))
            }
            revision = .success(try await ReviewGitCommand.output(["rev-parse", fetchedRef + "^{commit}"], at: path))
        } catch {
            revision = .failure(error)
        }
        // Cleanup must run even when the publication task was cancelled.
        let cleanup = await Task.detached {
            _ = try await ReviewGitCommand.output(["update-ref", "-d", fetchedRef], at: path)
        }.result
        let commit = try revision.get()
        try cleanup.get()
        return commit
    }

    private func requireSafeDirectoryMoves(_ commit: String, at root: String) async throws {
        // A three-way merge can write a path present in neither tip, even on
        // conflict. Aborting then deletes any ignored file it replaced.
        let bases = try await ReviewGitCommand.output(["merge-base", "--all", "HEAD", commit], at: root)
        guard !bases.contains("\n") else {
            throw ReviewLoopError("Multiple merge bases prevent checking inferred paths for ignored files. Merge manually.")
        }
        func changes(_ tip: String) async throws -> (removed: Set<Substring>, addedUnder: Set<Substring>) {
            // -t includes removed directories. Treat renames as delete/add so
            // this check does not depend on Git's similarity thresholds.
            let fields = try await ReviewGitCommand.output(
                ["diff-tree", "-r", "-t", "--no-renames", "--diff-filter=AD", "--name-status", "-z", bases, tip, "--"],
                at: root).split(separator: "\0")
            var removed = Set<Substring>()
            var addedUnder = Set<Substring>()
            var entries = fields.makeIterator()
            while let status = entries.next(), let path = entries.next() {
                if status == "D" {
                    removed.insert(path)
                } else {
                    for slash in path.indices where path[slash] == "/" {
                        addedUnder.insert(path[..<slash])
                    }
                }
            }
            return (removed, addedUnder)
        }
        let local = try await changes("HEAD")
        let remote = try await changes(commit)
        if !local.removed.isDisjoint(with: remote.addedUnder) || !remote.removed.isDisjoint(with: local.addedUnder) {
            throw ReviewLoopError("A file was added inside a directory removed on the other branch. Merge manually to protect ignored files.")
        }
    }

    private func requireSafeMergePaths(_ commit: String, at root: String) async throws {
        // Some Git versions still overwrite ignored files in a three-way merge
        // with --no-overwrite-ignore. Check additions, including rename targets.
        let additions = try await ReviewGitCommand.output(
            ["diff", "--no-ext-diff", "--no-relative", "--no-renames", "--name-only", "--diff-filter=A", "-z", "HEAD", commit, "--"], at: root)
        for relative in additions.split(separator: "\0") {
            var path = root
            for component in relative.split(separator: "/") {
                path += "/" + component
                var info = stat()
                if lstat(path, &info) != 0 {
                    if errno == ENOENT { break }
                    throw ReviewLoopError("Could not check the incoming Git path \(relative). Inspect it before resuming.")
                }
                if component.endIndex == relative.endIndex || info.st_mode & S_IFMT != S_IFDIR {
                    throw ReviewLoopError("Remote changes may overwrite local or ignored files at \(path). Inspect the path before resuming.")
                }
            }
        }
    }

    private func mergeRemote(_ commit: String, at path: String,
                             checkActive: @MainActor @Sendable () throws -> Void) async throws {
        // A clean index can still belong to an unfinished merge or rebase.
        // Never abort or continue an operation initiated by somebody else.
        try await ReviewGitCommand.requireNoOperation(at: path)
        try await requireSafeMergePaths(commit, at: path)
        try await requireSafeDirectoryMoves(commit, at: path)
        do {
            let merge = try await runMutation(["merge", "--no-edit", "--ff", "--no-autostash", "--no-overwrite-ignore", commit],
                                             at: path, timeout: 60, checkActive: checkActive)
            guard merge.terminationStatus == 0 else {
                throw ReviewLoopError("Remote changes could not be merged automatically. Resolve the histories, explicitly push the resolved branch, then resume. "
                    + String(decoding: merge.standardOutput + merge.standardError, as: UTF8.self))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Abort only our own failed merge, including one interrupted by a timeout.
            let mergePath = try await ReviewGitCommand.output(["rev-parse", "--path-format=absolute", "--git-path", "MERGE_HEAD"], at: path)
            if FileManager.default.fileExists(atPath: mergePath) {
                _ = try await ReviewGitCommand.output(["merge", "--abort"], at: path)
            }
            throw error
        }
    }

    @MainActor
    private func runMutation(_ arguments: [String], at path: String, timeout: TimeInterval,
                             environment: [String: String] = [:],
                             checkActive: @MainActor @Sendable () throws -> Void) async throws -> SubprocessOutput {
        try checkActive()
        // Start Git on the same actor as the stop action, before suspending to await its result.
        return try await runRemoteCommand(arguments, at: path, timeout: timeout,
                                          environment: environment, isolation: #isolation)
    }

    private func runRemoteCommand(_ arguments: [String], at path: String, timeout: TimeInterval,
                                  environment: [String: String], isolation: isolated (any Actor)? = nil) async throws -> SubprocessOutput {
        try await Subprocess.run(executableURL: GitExecutable.url,
            arguments: ["--no-optional-locks", "-C", path] + arguments,
            timeout: timeout, environment: environment.merging(["GIT_TERMINAL_PROMPT": "0"]) { _, value in value },
            isolation: #isolation)
    }

    private static func configuration(_ key: String, at path: String) async throws -> String? {
        let result = try await ReviewGitCommand.run(["config", "--get", key], at: path)
        if result.terminationStatus == 1 { return nil }
        guard result.terminationStatus == 0 else { throw ReviewLoopError("Could not read the branch push configuration.") }
        return String(decoding: result.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

}
