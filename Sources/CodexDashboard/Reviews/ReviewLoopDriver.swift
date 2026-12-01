import Foundation

/// Uses the desktop app's existing local app-server connection. No composer mutation,
/// CLI-owned background session, inherited conversation, or permission override.
@MainActor
final class ReviewLoopDriver: ReviewLoopDriving {
    private let devTools: any DevToolsServing
    private let target: DevToolsTarget
    private let workspaceCheckpoint: any ReviewWorkspaceChecking
    private let gitPublisher: any ReviewGitPublishing
    private let stateDatabaseURL: URL
    init(devTools: any DevToolsServing, target: DevToolsTarget,
         workspaceCheckpoint: any ReviewWorkspaceChecking = ReviewWorkspaceCheckpoint(),
         gitPublisher: any ReviewGitPublishing = ReviewGitPublisher(),
         stateDatabaseURL: URL = CodexConfiguration.stateDatabaseURL) {
        self.devTools = devTools
        self.target = target
        self.workspaceCheckpoint = workspaceCheckpoint
        self.gitPublisher = gitPublisher
        self.stateDatabaseURL = stateDatabaseURL
    }

    func projects() async throws -> [ReviewProject] {
        var projects: [ReviewProject] = []
        for row in try await listedRows(method: "project/list", description: "project") {
            guard let id = row["id"] as? String, let name = row["name"] as? String,
                  let roots = row["roots"] as? [[String: Any]], roots.count == 1,
                  let path = roots.first?["path"] as? String, path.hasPrefix("/") else { continue }
            projects.append(ReviewProject(id: id, name: name, path: path))
        }
        return projects.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func models() async throws -> [ReviewModel] {
        var models: [ReviewModel] = []
        for row in try await listedRows(method: "model/list", description: "model") where row["hidden"] as? Bool != true {
            guard let model = row["model"] as? String, let name = row["displayName"] as? String,
                  let efforts = row["supportedReasoningEfforts"] as? [[String: Any]] else { continue }
            models.append(ReviewModel(modelID: model, displayName: name, supportedReasoningEfforts: efforts.compactMap { $0["reasoningEffort"] as? String }))
        }
        return models
    }

    private func listedRows(method: String, description: String) async throws -> [[String: Any]] {
        var rows: [[String: Any]] = []
        var cursor: String?
        repeat {
            var params: [String: Any] = ["limit": 100]
            if let cursor { params["cursor"] = cursor }
            let response = try await request(method, params)
            guard let page = response["data"] as? [[String: Any]] else {
                throw ReviewLoopError("Codex returned an invalid \(description) list.")
            }
            rows.append(contentsOf: page)
            let next = response["nextCursor"] as? String
            guard next == nil || next != cursor else {
                throw ReviewLoopError("Codex repeated its \(description) cursor.")
            }
            cursor = next
        } while cursor != nil
        return rows
    }

    func workspace(at path: String) async throws -> ReviewWorkspaceState {
        try await workspaceCheckpoint.workspace(at: path)
    }

    func reconcileAndPublishFix(_ commit: String, at path: String, expectedWorkspace: ReviewWorkspaceState,
                                reconciledRevision: String?,
                                checkActive: @escaping @MainActor @Sendable () throws -> Void) async throws -> ReviewPublicationOutcome {
        try await gitPublisher.reconcileAndPublishFix(commit, at: path, expectedWorkspace: expectedWorkspace,
                                                      reconciledRevision: reconciledRevision, checkActive: checkActive)
    }

    func resolveCommit(_ commit: String, at path: String) async throws -> String {
        try await workspaceCheckpoint.resolveCommit(commit, at: path)
    }

    func isAncestor(_ commit: String, of head: String, at path: String) async throws -> Bool {
        try await workspaceCheckpoint.isAncestor(commit, of: head, at: path)
    }

    func createThread(project: ReviewProject, title: String, speed: ReviewSpeed) async throws -> String {
        let response = try await request("thread/start", [
            "cwd": project.path, "projectId": project.id,
            "serviceTier": speed.serviceTier,
            "experimentalRawEvents": false, "ephemeral": false,
        ])
        guard let thread = response["thread"] as? [String: Any], let id = thread["id"] as? String else {
            throw ReviewLoopError("Codex did not return the new review chat ID.")
        }
        // A title is cosmetic; its failure must not turn a known launch into an unknown one.
        _ = try? await request("thread/name/set", ["threadId": id, "name": title])
        return id
    }

    func startTurn(threadID: String, projectPath: String, expectedWorkspace: ReviewWorkspaceState, prompt: String,
                   kind: ReviewTurnKind, selection: ReviewModelSelection?, speed: ReviewSpeed,
                   checkActive: @MainActor () throws -> Void) async throws -> String {
        var params: [String: Any] = [
            "threadId": threadID,
            "serviceTierForTurn": speed.serviceTier,
            "input": [["type": "text", "text": ReviewPrompts.withReportInstructions(prompt, kind: kind, workspaceKind: expectedWorkspace.kind), "text_elements": []]],
        ]
        if let selection {
            params["model"] = selection.modelID
            if let effort = selection.reasoningEffort { params["effort"] = effort }
        }
        // This is the last local checkpoint before the renderer can start a turn.
        // It also covers the time spent creating and naming a new review thread.
        let current = try await workspaceCheckpoint.workspace(at: projectPath)
        let permitsUnfinishedFixes: Bool
        if case .fixContinuation = kind { permitsUnfinishedFixes = true } else { permitsUnfinishedFixes = false }
        guard (current.git?.isClean != false || permitsUnfinishedFixes), current == expectedWorkspace else {
            throw ReviewLoopError("The workspace changed before this turn could start. Inspect the changes before continuing.")
        }
        try checkActive()
        let response = try await request("turn/start", params)
        guard let turn = response["turn"] as? [String: Any], let id = turn["id"] as? String else {
            throw ReviewLoopError("Codex did not acknowledge the turn. It will not be resubmitted automatically.")
        }
        return id
    }

    func interruptLatestTurn(_ threadID: String) async throws {
        // Read only the latest turn metadata so stopping also works while the chat
        // is waiting for approval or input, without loading its report.
        if let turn = try await latestTurn(threadID), turn.status == .inProgress {
            _ = try await request("turn/interrupt", ["threadId": threadID, "turnId": turn.id])
            if let latest = try await latestTurn(threadID), latest.status == .inProgress {
                throw ReviewLoopError("The chat is still stopping. Its workspace stays reserved until the turn is inactive.")
            }
        }
    }

    private func latestTurn(_ threadID: String) async throws -> (id: String, status: ReviewTurnStatus)? {
        let page: [String: Any]
        do {
            page = try await request("thread/turns/list", [
                "threadId": threadID, "limit": 1, "sortDirection": "desc", "itemsView": "notLoaded",
            ])
        } catch let error as ReviewLoopError where error.message == "thread not loaded: \(threadID)" {
            // The app-server cannot read deleted or unloaded chats. Confirm
            // absence in the local catalog; unloading alone must not release it.
            guard try await chatIsMissingFromCatalog(threadID) else { throw error }
            throw ReviewChatMissingError()
        }
        guard let turns = page["data"] as? [[String: Any]] else {
            throw ReviewLoopError("Codex returned invalid review turn metadata.")
        }
        guard let turn = turns.first else { return nil }
        guard let id = turn["id"] as? String, let rawStatus = turn["status"] as? String,
              let status = ReviewTurnStatus(rawValue: rawStatus) else {
            throw ReviewLoopError("Codex returned an invalid review turn.")
        }
        return (id, status)
    }

    private func chatIsMissingFromCatalog(_ threadID: String) async throws -> Bool {
        let literal = threadID.replacingOccurrences(of: "'", with: "''")
        let result = try await Subprocess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: ["-readonly", stateDatabaseURL.path,
                        "SELECT EXISTS(SELECT 1 FROM threads WHERE id = '\(literal)');"],
            timeout: 5
        )
        let output = String(data: result.standardOutput, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.terminationStatus == 0, output == "0" || output == "1" else {
            throw ReviewLoopError("Could not verify whether the review chat still exists. Retry Stop when the local chat catalog is available.")
        }
        return output == "0"
    }

    func readThread(_ threadID: String, reportTurnIDs: Set<String>) async throws -> ReviewThreadState {
        let response = try await readOrLoadThreadMetadata(threadID)
        guard var thread = response["thread"] as? [String: Any] else { throw ReviewLoopError("Codex returned no review chat.") }
        // Bounded metadata reads avoid hydrating a long tool transcript on every poll.
        let page = try await request("thread/turns/list", ["threadId": threadID, "limit": 100, "sortDirection": "asc", "itemsView": "notLoaded"])
        guard var turns = page["data"] as? [[String: Any]], turns.count <= 100,
              page["nextCursor"] == nil || page["nextCursor"] is NSNull else {
            throw ReviewLoopError("The review chat history exceeds the supported inspection limit.")
        }
        // Continuations and verification can leave a required report in the middle
        // of the history. Load saved checkpoint turns as well as the endpoints.
        let reportIndexes = Set([turns.startIndex, turns.count - 1]).union(
            turns.indices.filter { index in
                (turns[index]["id"] as? String).map(reportTurnIDs.contains) == true
            })
        for index in reportIndexes.sorted() where turns.indices.contains(index) && turns[index]["status"] as? String == "completed" {
            guard let turnID = turns[index]["id"] as? String else { throw ReviewLoopError("Missing review turn ID.") }
            var cursor: String?
            for _ in 0..<20 {
                var params: [String: Any] = ["threadId": threadID, "turnId": turnID, "limit": 1, "sortDirection": "desc"]
                if let cursor { params["cursor"] = cursor }
                let items = try await request("thread/items/list", params)
                guard let entries = items["data"] as? [[String: Any]] else { throw ReviewLoopError("Codex returned invalid review items.") }
                if let item = entries.compactMap({ $0["item"] as? [String: Any] }).first(where: {
                    $0["type"] as? String == "agentMessage" && $0["phase"] as? String != "commentary"
                }) {
                    turns[index]["items"] = [item]
                    break
                }
                guard let next = items["nextCursor"] as? String, next != cursor else { break }
                cursor = next
            }
        }
        thread["turns"] = turns
        return try Self.threadState(["thread": thread])
    }

    private func readOrLoadThreadMetadata(_ threadID: String) async throws -> [String: Any] {
        do {
            let response = try await request("thread/read", ["threadId": threadID, "includeTurns": false])
            let thread = response["thread"] as? [String: Any]
            let status = thread?["status"] as? [String: Any]
            if status?["type"] as? String != "notLoaded" { return response }
        } catch let error as ReviewLoopError where [
            "thread not loaded: \(threadID)", "thread not found: \(threadID)", "thread not found",
        ].contains(error.message) {
            // The current app-server session may not have loaded the saved chat yet.
        }
        return try await request("thread/resume", ["threadId": threadID, "excludeTurns": true])
    }

    static func threadState(_ response: [String: Any]) throws -> ReviewThreadState {
        guard let thread = response["thread"] as? [String: Any], let cwd = thread["cwd"] as? String,
              let turns = thread["turns"] as? [[String: Any]], turns.count <= 100 else {
            throw ReviewLoopError("The review chat changed or its history could not be verified.")
        }
        let threadStatus = thread["status"] as? [String: Any]
        let statusType = threadStatus?["type"] as? String
        let activeFlags = threadStatus?["activeFlags"] as? [String] ?? []
        if activeFlags.contains("waitingOnApproval") || activeFlags.contains("waitingOnUserInput") {
            throw ReviewLoopError("The review chat needs your approval or input. Open its chat; the loop will not continue automatically.")
        }
        let states = try turns.map { turn -> ReviewTurnState in
            guard let id = turn["id"] as? String, let rawStatus = turn["status"] as? String,
                  let status = ReviewTurnStatus(rawValue: rawStatus) else {
                throw ReviewLoopError("Codex returned an invalid review turn.")
            }
            if status == .inProgress, statusType != "active" {
                throw ReviewLoopError("The review chat is no longer active. Open its chat before restarting the loop.")
            }
            let items = turn["items"] as? [[String: Any]] ?? []
            let final = items.last { $0["type"] as? String == "agentMessage" && $0["phase"] as? String != "commentary" }
            return ReviewTurnState(id: id, status: status, finalMessage: final?["text"] as? String)
        }
        return ReviewThreadState(cwd: cwd, turns: states)
    }

    private func request(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        let expression = try RendererScript.appServerRequest(method: method, params: params)
        guard let text = try await devTools.evaluateString(expression, in: target, timeout: .seconds(25)),
              let data = text.data(using: .utf8),
              let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReviewLoopError("The Codex review connection returned an unreadable response.")
        }
        if let error = envelope["error"] as? [String: Any] {
            throw ReviewLoopError(error["message"] as? String ?? "Codex rejected the review request.")
        }
        guard let result = envelope["result"] as? [String: Any] else { throw ReviewLoopError("Codex returned no review result.") }
        return result
    }
}
