import Foundation

/// A worktree edit latches the block, even if the edit is subsequently reverted.
actor GitActionAvailability {
    typealias FingerprintLoader = @Sendable (String) async -> String?

    private struct Checkpoint {
        let completion: Date
        let fingerprint: String
        var blocked = false
    }

    private var checkpoints: [String: Checkpoint] = [:]
    private var refreshID: UInt64 = 0
    private let fingerprint: FingerprintLoader

    init(fingerprint: @escaping FingerprintLoader = { await GitWorktreeFingerprint.load(at: $0) }) {
        self.fingerprint = fingerprint
    }

    func blockedWorktrees(activity: [String: [ThreadLifecycleEvent]]) async -> Set<String> {
        refreshID &+= 1
        let currentRefreshID = refreshID
        for (path, events) in activity {
            let previous = checkpoints[path]
            // A concurrent response may still be editing the same worktree.
            // An older completion cannot supersede a later abort or usage limit.
            let latest = events.max {
                if $0.timestamp == $1.timestamp { return $0.kind == .completed && $1.kind != .completed }
                return $0.timestamp < $1.timestamp
            }
            let completion = latest.flatMap { event -> Date? in
                guard event.kind == .completed, !events.contains(where: { $0.kind == .started }),
                      previous.map({ $0.completion < event.timestamp }) ?? true else { return nil }
                return event.timestamp
            }
            guard completion != nil || previous?.blocked == false else { continue }
            let current = await fingerprint(path)
            guard currentRefreshID == refreshID else { break }
            if let completion, let current {
                checkpoints[path] = Checkpoint(completion: completion, fingerprint: current)
            } else if var checkpoint = previous {
                checkpoint.blocked = current != checkpoint.fingerprint
                checkpoints[path] = checkpoint
            }
        }
        return Set(activity.keys.filter { checkpoints[$0]?.blocked ?? true })
    }
}
