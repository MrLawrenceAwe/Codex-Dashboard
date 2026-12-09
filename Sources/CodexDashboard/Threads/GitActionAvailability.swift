import Foundation

/// A worktree edit latches the block, even if the edit is subsequently reverted.
actor GitActionAvailability {
    typealias FingerprintLoader = @Sendable (String) async -> String?

    private struct Checkpoint {
        let completion: Date
        let fingerprint: String
        var checkedAt: ContinuousClock.Instant
        var latestEvent: ThreadLifecycleEvent?
        var changeRevision: UInt64
        var blocked = false
    }

    private struct Check: Sendable {
        let path: String
        let completion: Date?
        let latestEvent: ThreadLifecycleEvent?
        let changeRevision: UInt64
    }

    private static let maximumConcurrentChecks = 4
    private var checkpoints: [String: Checkpoint] = [:]
    private var refreshID: UInt64 = 0
    private let fingerprinter = GitWorktreeFingerprint()
    private let loadFingerprint: FingerprintLoader?
    private let maximumCheckpointAge: Duration
    private var watchedWorktrees: Set<String> = []
    private var worktreeRevisions: [String: UInt64] = [:]
    private var changeMonitor: RecursiveProjectChangeMonitor?

    init(maximumCheckpointAge: Duration = .seconds(30), fingerprint: FingerprintLoader? = nil) {
        self.maximumCheckpointAge = maximumCheckpointAge
        loadFingerprint = fingerprint
    }

    func blockedWorktrees(activity: [String: [ThreadLifecycleEvent]]) async -> Set<String> {
        refreshID &+= 1
        let currentRefreshID = refreshID
        updateChangeMonitor(for: Set(activity.keys))
        let checkedAt = ContinuousClock.now
        let checks = activity.compactMap { path, events -> Check? in
            let previous = checkpoints[path]
            // A concurrent response may still be editing the same worktree.
            // An older completion cannot supersede a later abort or usage limit.
            let latest = events.max {
                if $0.timestamp == $1.timestamp { return $0.kind == .completed && $1.kind != .completed }
                return $0.timestamp < $1.timestamp
            }
            let isRunning = events.contains { $0.kind == .started }
            let changeRevision = worktreeRevisions[path, default: 0]
            let completion = latest.flatMap { event -> Date? in
                guard event.kind == .completed, !isRunning,
                      previous.map({ $0.completion < event.timestamp }) ?? true else { return nil }
                return event.timestamp
            }
            let needsRecheck = previous.map { checkpoint in
                !checkpoint.blocked && (isRunning || latest != checkpoint.latestEvent
                    || changeMonitor == nil || changeRevision != checkpoint.changeRevision
                    || checkpoint.checkedAt.duration(to: checkedAt) >= maximumCheckpointAge)
            } ?? false
            guard completion != nil || needsRecheck else { return nil }
            return Check(path: path, completion: completion, latestEvent: latest, changeRevision: changeRevision)
        }
        let fingerprinter = self.fingerprinter
        let cachedPaths = Set(activity.keys.filter { checkpoints[$0]?.blocked == false })
        await fingerprinter.retainCache(for: cachedPaths.union(checks.map(\.path)))
        guard currentRefreshID == refreshID else {
            return Set(activity.keys.filter { checkpoints[$0]?.blocked ?? true })
        }
        let loadFingerprint = self.loadFingerprint ?? { await fingerprinter.load(at: $0) }
        await withTaskGroup(of: (Check, String?).self) { group in
            let initial = checks.prefix(Self.maximumConcurrentChecks)
            var pending = checks.dropFirst(initial.count).makeIterator()
            for check in initial {
                group.addTask { (check, await loadFingerprint(check.path)) }
            }
            while let (check, current) = await group.next() {
                guard currentRefreshID == refreshID, !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                if let completion = check.completion, let current {
                    checkpoints[check.path] = Checkpoint(completion: completion, fingerprint: current,
                        checkedAt: checkedAt, latestEvent: check.latestEvent, changeRevision: check.changeRevision)
                } else if var checkpoint = checkpoints[check.path] {
                    checkpoint.blocked = current != checkpoint.fingerprint
                    checkpoint.checkedAt = checkedAt
                    checkpoint.latestEvent = check.latestEvent
                    // An event delivered while the scan was suspended leaves a
                    // newer revision pending for the next refresh.
                    checkpoint.changeRevision = check.changeRevision
                    checkpoints[check.path] = checkpoint
                }
                if let next = pending.next() {
                    group.addTask { (next, await loadFingerprint(next.path)) }
                }
            }
        }
        return Set(activity.keys.filter { checkpoints[$0]?.blocked ?? true })
    }

    private func updateChangeMonitor(for paths: Set<String>) {
        guard watchedWorktrees != paths else { return }
        changeMonitor?.stop()
        changeMonitor = nil
        watchedWorktrees = paths
        // Recheck existing checkpoints once across a watch replacement.
        worktreeRevisions = Dictionary(uniqueKeysWithValues: paths.map { path in
            (path, (worktreeRevisions[path] ?? checkpoints[path]?.changeRevision ?? 0) &+ 1)
        })
        guard !paths.isEmpty else { return }
        let monitor = RecursiveProjectChangeMonitor(projectPaths: paths) { [weak self] changedPaths in
            await self?.recordChanges(in: changedPaths)
        }
        if monitor.start() { changeMonitor = monitor }
    }

    private func recordChanges(in paths: Set<String>) {
        for path in paths.intersection(watchedWorktrees) {
            worktreeRevisions[path, default: 0] &+= 1
        }
    }
}
