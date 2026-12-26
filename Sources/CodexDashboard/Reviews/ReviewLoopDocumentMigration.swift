import Foundation

/// Converts earlier versioned, single-loop, and array formats into current loop models.
enum ReviewLoopDocumentMigration {
    static func decode(_ data: Data) throws -> [ReviewLoop] {
        let value = try JSONSerialization.jsonObject(with: data)
        if let document = value as? [String: Any], let version = document["version"] as? Int {
            guard (1...ReviewLoopsDocument.currentVersion).contains(version) else {
                throw ReviewLoopError("Unsupported review-loop document version \(version).")
            }
            if version == ReviewLoopsDocument.currentVersion {
                return try JSONDecoder().decode(ReviewLoopsDocument.self, from: data).loops
            }
            guard let saved = document["loops"] as? [[String: Any]] else { throw ReviewLoopError("Invalid review-loop document.") }
            return try JSONDecoder().decode([ReviewLoop].self, from: JSONSerialization.data(withJSONObject: saved.map { loop in
                if version >= 8 {
                    return migrateSettings(loop)
                }
                return migrate(loop)
            }))
        }
        let savedLoops = value as? [[String: Any]] ?? (value as? [String: Any]).map { [$0] }
        guard let savedLoops else { throw ReviewLoopError("Invalid review-loop document.") }
        let migrated = savedLoops.map(migrate)
        return try JSONDecoder().decode([ReviewLoop].self, from: JSONSerialization.data(withJSONObject: migrated))
    }

    private static func migrateSettings(_ saved: [String: Any]) -> [String: Any] {
        var loop = saved
        if let context = loop.removeValue(forKey: "promptContext") { loop["projectContext"] = context }
        // Preserve existing saved Git checkpoints while moving to workspace revisions.
        if let value = loop.removeValue(forKey: "expectedCommit") { loop["expectedRevision"] = value }
        if loop["workspaceKind"] == nil, loop["checkoutRoot"] != nil { loop["workspaceKind"] = "git" }
        if let root = loop.removeValue(forKey: "checkoutRoot") { loop["workspaceRoot"] = root }
        if let previousType = loop.removeValue(forKey: "focus") {
            loop["reviewType"] = previousType
        }
        if let rounds = loop["rounds"] as? [[String: Any]] {
            var message = loop["message"] as? String ?? ""
            loop["rounds"] = rounds.map { savedRound in
                var round = savedRound
                if let value = round.removeValue(forKey: "baseCommit") { round["baseRevision"] = value }
                if let result = round["result"] as? [String: Any], result["outcome"] as? String == "blocked" {
                    if let summary = result["summary"] as? String, !summary.isEmpty, !message.contains(summary) {
                        message = message.isEmpty ? summary : message + "\n\n" + summary
                    }
                    round.removeValue(forKey: "result")
                } else if var result = round["result"] as? [String: Any] {
                    if let value = result.removeValue(forKey: "verifiedCommit") { result["verifiedRevision"] = value }
                    // Earlier results also stored the unchanged HEAD as a "commit".
                    // Preserve that revision without claiming a fix was committed.
                    if let commit = result.removeValue(forKey: "commit") as? String,
                       !commit.isEmpty, commit != "none" {
                        if result["outcome"] as? String == "fixed" {
                            result["fixCommit"] = commit
                        } else if result["verifiedRevision"] == nil {
                            result["verifiedRevision"] = commit
                        }
                    }
                    round["result"] = result
                }
                let previousFollowUpPermission = round.removeValue(forKey: "continuationRequested") as? Bool
                let previousReloadRequest = round.removeValue(forKey: "reloadContinuationRequested") as? Bool
                round["allowsFollowUpTurns"] = round["allowsFollowUpTurns"] as? Bool ?? previousFollowUpPermission ?? false
                round["extensionReloadContinuationPending"] = round["extensionReloadContinuationPending"] as? Bool ?? previousReloadRequest ?? false
                if var verification = round["fixVerification"] as? [String: Any] {
                    if let value = verification.removeValue(forKey: "targetCommit") { verification["targetRevision"] = value }
                    if let target = verification.removeValue(forKey: "commit") {
                        verification["targetRevision"] = target
                    }
                    round["fixVerification"] = verification
                }
                return round
            }
            if !message.isEmpty { loop["message"] = message }
        }
        loop["preserveUICopy"] = loop["preserveUICopy"] ?? false
        let previousMutePreference = loop.removeValue(forKey: "muteMedia")
        loop["muteTestPlayback"] = loop["muteTestPlayback"] ?? previousMutePreference ?? false
        return loop
    }

    private static func migrate(_ saved: [String: Any]) -> [String: Any] {
        var loop = migrateSettings(saved)
        // Earlier readers marked Stop finished before interruption succeeded.
        // Preserve workspace ownership for those unfinished saved requests.
        if loop["phase"] as? String == "stopped", let message = loop["message"] as? String,
           message == "Stopped loop. Stopping its running chat." ||
            message.hasPrefix("Stopped loop, but could not stop its chat.") {
            loop["phase"] = "stopping"
        }
        if let rounds = loop["rounds"] as? [[String: Any]] {
            loop["rounds"] = rounds.map { savedRound in
                var round = savedRound
                if var result = round["result"] as? [String: Any] {
                    result["addressedFindingCount"] = result.removeValue(forKey: "findings")
                        ?? result["addressedFindingCount"]
                    round["result"] = result
                }
                return round
            }
        }
        if loop["reviewType"] as? String == "naming" { loop["reviewType"] = "organisationAndNaming" }
        loop["reloadExtensionBeforeTesting"] = loop.removeValue(forKey: "isExtension")
            ?? loop["reloadExtensionBeforeTesting"] ?? false
        if loop["liveTesting"] == nil { loop["liveTesting"] = false }
        if loop["pushToRemote"] == nil { loop["pushToRemote"] = false }
        if loop["projectContext"] == nil {
            if let context = loop["projectType"] {
                loop["projectContext"] = context
            } else if let instructions = loop["instructions"] as? String {
                let kind: String
                switch instructions {
                case "": kind = "general"
                case "(this is a project for personal use)": kind = "personal"
                default: kind = "savedContext"
                }
                loop["projectContext"] = kind == "savedContext"
                    ? ["kind": kind, "context": instructions] : ["kind": kind]
            }
        }
        loop.removeValue(forKey: "projectType")
        loop.removeValue(forKey: "instructions")

        let previousSelection = loop["selection"] as? [String: Any]
        for key in ["reviewSelection", "fixSelection"] {
            if let selection = (loop[key] as? [String: Any]) ?? previousSelection {
                var current = selection
                if current["modelID"] == nil { current["modelID"] = current["model"] }
                if current["reasoningEffort"] == nil { current["reasoningEffort"] = current["effort"] }
                current.removeValue(forKey: "model")
                current.removeValue(forKey: "effort")
                loop[key] = current
            }
        }
        loop.removeValue(forKey: "selection")
        if loop["reviewType"] == nil { loop["reviewType"] = "bugs" }
        if loop["speed"] == nil { loop["speed"] = "standard" }
        if loop["priorityLimit"] == nil && ["bugs", "performance"].contains(loop["reviewType"] as? String ?? "") {
            loop["priorityLimit"] = "P2"
        }
        return loop
    }
}
