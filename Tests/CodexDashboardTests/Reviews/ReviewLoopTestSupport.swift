import XCTest
@testable import CodexDashboard

extension ReviewLoopCoordinator {
    func advance(using driver: any ReviewLoopDriving, threads: [RendererThread]) async {
        let tasks = prepareAdvances().map { id in
            Task { await advance(id: id, using: driver, threads: threads) }
        }
        for task in tasks { await task.value }
    }
}

@MainActor
class ReviewLoopTestCase: XCTestCase {
    let reviewBoundary = "\n\nRead-only review. Dashboard validates the report and automatically starts a fix turn if qualifying findings remain."
    let project = ReviewProject(id: "project", name: "Example", path: "/tmp/example")

    func startAction(id: String, kind: ReviewLoopAction.Kind, projectID: String?,
                             projectContext: ReviewProjectContext?, maxRounds: Int?, loopID: UUID?) -> ReviewLoopAction {
        var action = ReviewLoopAction(id: id, kind: kind, projectID: projectID,
                                      projectContext: projectContext, maxRounds: maxRounds, loopID: loopID)
        action.reviewSelection = ReviewModelSelection(modelID: "review-model", reasoningEffort: nil)
        action.fixSelection = ReviewModelSelection(modelID: "fix-model", reasoningEffort: nil)
        return action
    }

    func make(limit: Int = 5, reloadExtension: Bool = false) throws -> (ReviewLoopCoordinator, ReviewTestStore, ReviewTestDriver) {
        let store = ReviewTestStore()
        let coordinator = ReviewLoopCoordinator(store: store)
        var action = startAction(id: "start", kind: .start, projectID: project.id,
                                 projectContext: .general, maxRounds: limit, loopID: nil)
        action.liveTesting = reloadExtension
        action.reloadExtensionBeforeTesting = reloadExtension
        try coordinator.apply(action, projects: [project])
        return (coordinator, store, ReviewTestDriver())
    }

    func action(_ kind: ReviewLoopAction.Kind, for coordinator: ReviewLoopCoordinator) -> ReviewLoopAction {
        ReviewLoopAction(id: UUID().uuidString, kind: kind, projectID: nil, projectContext: nil, maxRounds: nil, loopID: coordinator.loops.last?.id)
    }

    func stop(_ coordinator: ReviewLoopCoordinator) {
        do { try coordinator.apply(action(.stop, for: coordinator), projects: [project]) }
        catch { XCTFail("Could not stop review loop: \(error)") }
    }
}

@MainActor
final class ReviewTestStore: ReviewLoopStoring {
    var loops: [ReviewLoop] = []
    var failSave = false
    func load() throws -> [ReviewLoop] { loops }
    func save(_ loops: [ReviewLoop]) throws {
        if failSave { throw ReviewLoopError("disk full") }
        self.loops = loops
    }
}

@MainActor
final class ReviewTestDriver: ReviewLoopDriving {
    var pushedCommits: [String] = []
    var failPush = false
    var integrateRemoteOnPush = false
    var workspaceKind: ReviewWorkspaceKind = .git
    var clean = true
    var commit = "base"
    var branch = "main"
    var ancestor = true
    var resolvedCommit: String?
    var onResolveCommit: (() -> Void)?
    var failCreate = false
    var failWorkspace = false
    var failingPath: String?
    var workspaceRoot: String?
    var failReadThread = false
    var failStopThread = false
    var stopChatMissing = false
    var interruptedTurns: [String] = []
    var createCalls = 0
    var createdThreads: [String] = []
    var prompts: [String] = []
    var selections: [ReviewModelSelection?] = []
    var speeds: [ReviewSpeed] = []
    var thread = ReviewThreadState(cwd: "/tmp/example", turns: [])
    var onWorkspace: (() -> Void)?
    var onCreateThread: (() -> Void)?
    var beforeStartTurnCheck: (() -> Void)?
    var loseStartTurnResponse = false
    var onStartTurn: (() -> Void)?
    var onStartTurnAsync: (() async -> Void)?
    var onReadThread: (() -> Void)?
    var onProjectsAsync: (() async -> Void)?
    var onModels: (() -> [ReviewModel])?
    var onWorkspaceAsync: (() async -> Void)?
    var onPublish: (() -> Void)?
    var publicationReconciledRevisions: [String?] = []
    func projects() async throws -> [ReviewProject] {
        await onProjectsAsync?()
        return []
    }
    func models() async throws -> [ReviewModel] { onModels?() ?? [] }
    func reconcileAndPublishFix(_ commit: String, at path: String, expectedWorkspace: ReviewWorkspaceState,
                                reconciledRevision: String?,
                                checkActive: @escaping @MainActor @Sendable () throws -> Void) async throws -> ReviewPublicationOutcome {
        publicationReconciledRevisions.append(reconciledRevision)
        onPublish?()
        try checkActive()
        if failPush { throw ReviewLoopError("Remote push failed") }
        if integrateRemoteOnPush {
            integrateRemoteOnPush = false
            self.commit = "merged"
            return .verificationRequired(try await workspace(at: path))
        }
        pushedCommits.append(commit)
        return .published
    }
    func workspace(at path: String) async throws -> ReviewWorkspaceState {
        await Task.yield()
        onWorkspace?()
        await onWorkspaceAsync?()
        if failWorkspace || path == failingPath { throw ReviewLoopError("Git timed out") }
        return ReviewWorkspaceState(root: workspaceRoot ?? path, revision: commit,
                                    git: workspaceKind == .git ? .init(branch: branch, isClean: clean) : nil)
    }
    func isAncestor(_ commit: String, of head: String, at path: String) async throws -> Bool { ancestor }
    func resolveCommit(_ commit: String, at path: String) async throws -> String {
        onResolveCommit?()
        return resolvedCommit ?? commit
    }
    func createThread(project: ReviewProject, title: String, speed: ReviewSpeed) async throws -> String {
        speeds.append(speed)
        createCalls += 1
        if failCreate { throw ReviewLoopError("Lost response") }
        let id = "thread-\(createdThreads.count + 1)"
        createdThreads.append(id)
        thread = ReviewThreadState(cwd: "/tmp/example", turns: [])
        onCreateThread?()
        return id
    }
    func startTurn(threadID: String, projectPath: String, expectedWorkspace: ReviewWorkspaceState,
                   prompt: String, kind: ReviewTurnKind, selection: ReviewModelSelection?, speed: ReviewSpeed,
                   checkActive: @MainActor () throws -> Void) async throws -> String {
        beforeStartTurnCheck?()
        try checkActive()
        prompts.append(prompt)
        selections.append(selection)
        speeds.append(speed)
        let id = "turn-\(prompts.count)"
        thread = ReviewThreadState(cwd: "/tmp/example", turns: thread.turns + [ReviewTurnState(id: id, status: .inProgress, finalMessage: nil)])
        onStartTurn?()
        await onStartTurnAsync?()
        if loseStartTurnResponse { throw ReviewLoopError("Lost response") }
        return id
    }
    func interruptLatestTurn(_ threadID: String) async throws {
        if stopChatMissing { throw ReviewChatMissingError() }
        if failStopThread { throw ReviewLoopError("Connection timed out") }
        guard let last = thread.turns.last, last.status == .inProgress else { return }
        interruptedTurns.append(last.id)
        thread = ReviewThreadState(cwd: thread.cwd, turns: thread.turns.dropLast() + [
            ReviewTurnState(id: last.id, status: .interrupted, finalMessage: nil)
        ])
    }
    func readThread(_ threadID: String, reportTurnIDs: Set<String>) async throws -> ReviewThreadState {
        onReadThread?()
        if failReadThread { throw ReviewLoopError("Connection timed out") }
        return thread
    }
    func review(priorities: [ReviewFinding.Priority]) {
        let findings = priorities.map { "## [\($0.rawValue)] Example issue\nEvidence and impact" }.joined(separator: "\n\n")
        finishTurn("# Review complete\n\n## Summary\nReview finished\n\n" + findings)
    }
    func reviewWithoutPriorities() {
        finishTurn("# Review complete\n\n## Summary\nReview finished\n\n## Simplify the layout\nEvidence and impact")
    }
    func finish(findings: Int, commit: String, withdrawn: [Int] = []) {
        if commit != "none" { self.commit = commit }
        let withdrawnList = withdrawn.isEmpty ? "none" : withdrawn.map(String.init).joined(separator: ", ")
        finishTurn("\(commit == "none" ? "# Findings withdrawn" : "# Fixes committed")\nFindings addressed: \(findings)\nFindings withdrawn: \(withdrawnList)\nCommit: `\(commit)`\n\n## Summary\nChanges committed")
    }
    func userFollowup() {
        thread = ReviewThreadState(cwd: thread.cwd, turns: thread.turns + [
            ReviewTurnState(id: "followup-\(thread.turns.count + 1)", status: .inProgress, finalMessage: nil)
        ])
    }
    func requestExtensionReload() {
        finishTurn("# Extension reload required\n\n## Summary\nReload Example in Chrome at chrome://extensions. Automatic reload was unavailable.")
    }
    func blockFix() {
        finishTurn("# Fixes blocked\nFindings addressed: 0\nFindings withdrawn: none\nCommit: `none`\n\n## Summary\nMissing evidence")
    }
    func finishTurn(_ report: String) {
        let last = thread.turns.last!
        thread = ReviewThreadState(cwd: thread.cwd, turns: thread.turns.dropLast() + [
            ReviewTurnState(id: last.id, status: .completed, finalMessage: report)
        ])
    }
}

extension UpcomingReviewPrompt {
    var preview: ReviewPromptPreview? {
        if case .prompt(let preview) = self { return preview }
        return nil
    }

    var message: String? {
        if case .unavailable(let message) = self { return message }
        return nil
    }
}
