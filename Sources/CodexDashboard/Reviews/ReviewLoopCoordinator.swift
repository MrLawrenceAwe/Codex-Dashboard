import Foundation

private struct ReviewInspectionError: Error {
    let reason: String
}

/// Single native owner: renderer windows only submit actions and display snapshots.
@MainActor
final class ReviewLoopCoordinator {
    private let store: any ReviewLoopStoring
    private(set) var loops: [ReviewLoop] = []
    private(set) var error: String?
    private var storageFailed = false
    private var advancingIDs: Set<UUID> = []
    private var stoppingIDs: Set<UUID> = []
    private var resumeRequestedIDs: Set<UUID> = []
    private let workspaceReservations: ReviewWorkspaceReservations

    var threadIDs: Set<String> {
        Set(loops.flatMap { $0.rounds.compactMap(\.threadID) })
    }

    init(store: any ReviewLoopStoring, workspaceReservations: ReviewWorkspaceReservations = ReviewWorkspaceReservations()) {
        self.store = store
        self.workspaceReservations = workspaceReservations
        do {
            loops = try store.load()
            for index in loops.indices {
                let previous = loops[index]
                if loops[index].phase == .paused,
                   loops[index].completedRoundCount >= loops[index].maxRounds,
                   loops[index].rounds.last?.result?.outcome == .fixed {
                    loops[index].phase = .limitReached
                }
                if [.running, .waiting].contains(loops[index].phase) {
                    loops[index].phase = .paused
                    loops[index].message = "Dashboard restarted. Resume to reconcile the last round before continuing."
                }
                if loops[index] != previous {
                    loops[index].updatedAt = Date.now.timeIntervalSince1970
                }
            }
            for loop in loops where !loop.phase.isFinished {
                if let root = loop.workspaceRoot { workspaceReservations.hold(root, for: loop) }
            }
            try store.save(loops)
        } catch {
            self.error = "Review loop storage could not be initialized: \(error.localizedDescription)"
            storageFailed = true
        }
    }

    func apply(_ action: ReviewLoopAction, projects: [ReviewProject]) throws {
        guard !storageFailed else { throw ReviewLoopError(error ?? "Review loop storage is unavailable.") }
        switch action.kind {
        case .start, .queue:
            guard try startLoop(action, projects: projects) else { return }
        case .repeatLoop:
            guard let start = try repeatedStartAction(for: action, projects: projects),
                  try startLoop(start, projects: projects) else { return }
        case .setMuteTestPlayback:
            try setMuteTestPlayback(action)
        case .pause, .resume, .stop:
            guard try applyControlAction(action) else { return }
        case .openFile:
            throw ReviewLoopError("A file link must be opened from its review card.")
        case .moveToHistory:
            try moveToHistory(action)
        case .delete, .deleteOlder, .deleteAll:
            try deleteHistory(action)
        }
        error = nil
    }

    func stopRunningTask(for id: UUID, using driver: any ReviewLoopDriving) async throws {
        guard !advancingIDs.contains(id), !stoppingIDs.contains(id),
              let loop = matchingLoop(id), loop.phase == .stopping else { return }
        stoppingIDs.insert(id)
        defer { stoppingIDs.remove(id) }
        var chatMissing = false
        do {
            // No prompt is submitted until the created thread ID is saved.
            // After advancement finishes, an unknown creation has no running turn.
            if let threadID = loop.rounds.last?.threadID {
                try await driver.interruptLatestTurn(threadID)
            }
        } catch is ReviewChatMissingError {
            chatMissing = true
        } catch {
            if var updated = matchingLoop(id), updated.phase == .stopping {
                updated.message = "Stopping loop, but could not stop its chat. The workspace remains reserved; retry Stop or open its chat: \(error.localizedDescription)"
                try persist(updated)
            }
            throw error
        }
        guard var updated = matchingLoop(id), updated.phase == .stopping else { return }
        updated.phase = .stopped
        updated.message = chatMissing ? "Stopped loop. Its review chat was deleted or is no longer available." : "Stopped loop and its running chat."
        try persist(updated)
    }

    func prepareAdvances() -> [UUID] {
        guard !storageFailed else { return [] }
        // Persist promotion before launching. Array order is the durable queue order.
        do {
            for index in loops.indices where loops[index].phase == .queued {
                let candidate = loops[index]
                let hasPredecessor = loops.enumerated().contains { offset, other in
                    other.id != candidate.id && !other.phase.isFinished &&
                    other.project.matches(candidate.project) &&
                    (other.phase != .queued || offset < index)
                }
                if !hasPredecessor {
                    var ready = candidate
                    ready.phase = .waiting
                    ready.message = "Waiting for the project to be idle."
                    try persist(ready)
                }
            }
        } catch { return [] }
        return loops.filter { [.waiting, .running, .stopping].contains($0.phase) }.map(\.id)
    }

    func advance(id: UUID, using driver: any ReviewLoopDriving, threads: [RendererThread]) async {
        guard !advancingIDs.contains(id), !storageFailed else { return }
        advancingIDs.insert(id)
        await advanceRound(id: id, using: driver, threads: threads)
        advancingIDs.remove(id)
        // A stop requested during creation/submission must wait until its IDs
        // are saved. Otherwise a late turn can start after the workspace is released.
        do { try await stopRunningTask(for: id, using: driver) }
        catch { /* The stopping loop retains its workspace and its retry message. */ }
    }

    private func advanceRound(id: UUID, using driver: any ReviewLoopDriving, threads: [RendererThread]) async {
        guard let current = activeLoop(matching: id) else { return }
        do {
            if current.phase == .waiting {
                try await launch(id: id, using: driver, threads: threads)
            } else {
                if let root = current.workspaceRoot { try workspaceReservations.check(root, for: id) }
                try await reconcile(id: id, using: driver, threads: threads)
            }
        } catch let inspectionError as ReviewInspectionError {
            guard !storageFailed, var updated = activeLoop(matching: current.id) else { return }
            updated.phase = .paused
            updated.message = "Could not inspect the review state. Resume to retry: \(inspectionError.reason)"
            do { try persist(updated) } catch { self.error = error.localizedDescription }
        } catch {
            guard !storageFailed, var updated = activeLoop(matching: current.id) else { return }
            updated.phase = .blocked
            updated.message = error.localizedDescription
            do { try persist(updated) } catch { self.error = error.localizedDescription }
        }
    }

    private func launch(id: UUID, using driver: any ReviewLoopDriving, threads: [RendererThread]) async throws {
        guard var updated = matchingLoop(id) else { return }
        let projectPath = FileSystemPath.canonicalPath(updated.project.path)
        try workspaceReservations.check(projectPath, for: id)
        // Folder checkpoints read every file. Defer inspection when the selected
        // path is already busy, then recheck the resolved workspace root below.
        if hasOtherRunningTask(threads, root: projectPath, excluding: nil) { return }
        let workspace = try await inspect { try await driver.workspace(at: updated.project.path) }
        guard let current = activeLoop(matching: updated.id, phase: .waiting) else { return }
        updated = current
        let root = FileSystemPath.canonicalPath(workspace.root)
        if let originalRoot = updated.workspaceRoot, root != originalRoot {
            throw ReviewLoopError("The project now resolves to a different workspace. Restore the original workspace or start a new loop.")
        }
        try workspaceReservations.check(root, for: id)
        if hasOtherRunningTask(threads, root: workspace.root, excluding: nil) { return }
        guard workspace.git?.isClean != false else { throw ReviewLoopError("Commit or set aside existing changes before starting a review. The loop will not commit unrelated work.") }
        if workspace.kind == .folder, updated.pushToRemote {
            throw ReviewLoopError("Remote push requires Git. Stop this loop and start a folder loop with remote push off.")
        }
        if let kind = updated.workspaceKind, kind != workspace.kind {
            throw ReviewLoopError("The project changed between Git and folder mode. Start a new loop for its current files.")
        }
        guard workspace.git?.branch.isEmpty != true else { throw ReviewLoopError("Check out a branch before starting a review loop.") }
        if let git = workspace.git, let branch = updated.branch, branch != git.branch { throw ReviewLoopError("The checkout changed branch. Start a new loop for the new branch.") }
        // A fresh Git review adopts committed work made after the previous round
        // completed. In-flight rounds keep their original checkpoint in reconcile.
        if let head = updated.expectedRevision, head != workspace.revision,
           !(workspace.kind == .git && updated.rounds.last?.result?.outcome == .fixed) {
            throw ReviewLoopError("The project changed outside the review loop. Inspect the changes before starting a new loop.")
        }
        guard updated.completedRoundCount < updated.maxRounds else {
            updated.phase = .limitReached
            updated.message = "All configured review rounds completed."
            try persist(updated)
            return
        }
        updated.workspaceKind = workspace.kind
        updated.workspaceRoot = root
        updated.branch = workspace.git?.branch
        updated.expectedRevision = workspace.revision
        let round = ReviewRound(number: updated.rounds.count + 1, baseRevision: workspace.revision)
        updated.rounds.append(round)
        updated.phase = .running
        updated.message = "Starting review \(round.number). \(updated.completedRoundCount) of \(updated.maxRounds) rounds completed."
        // Record intent before any remote side effect. A crash here must not launch twice.
        try persist(updated)
        workspaceReservations.hold(root, for: updated)
        let threadID = try await driver.createThread(project: updated.project, title: "Review loop · round \(round.number)", speed: updated.speed)
        guard let current = matchingLoop(updated.id) else { return }
        updated = current
        updated.rounds[updated.rounds.count - 1].threadID = threadID
        updated.rounds[updated.rounds.count - 1].reviewSubmissionPending = true
        try persist(updated)
        try await submitReview(loop: updated, round: round, workspace: workspace, using: driver, threadID: threadID)
    }

    private func submitReview(loop: ReviewLoop, round: ReviewRound, workspace: ReviewWorkspaceState,
                              using driver: any ReviewLoopDriving, threadID: String) async throws {
        guard activeLoop(matching: loop.id, phase: .running) != nil else { return }
        let turnID = try await driver.startTurn(threadID: threadID, projectPath: loop.project.path,
                                               expectedWorkspace: workspace, prompt: ReviewPrompts.reviewPrompt(for: loop),
                                               kind: .review(loop.priorityLimit), selection: loop.reviewSelection,
                                               speed: loop.speed) {
            var current = try self.checkBeforeTurn(loop.id, at: workspace.root, threadID: threadID)
            current.rounds[current.rounds.count - 1].reviewSubmissionPending = nil
            try self.persist(current)
        }
        guard var updated = matchingLoop(loop.id) else { return }
        updated.rounds[updated.rounds.count - 1].reviewTurnID = turnID
        if updated.phase == .running {
            updated.message = "Review \(round.number) is running in a fresh chat."
        }
        try persist(updated)
    }

    private func reconcile(id: UUID, using driver: any ReviewLoopDriving, threads: [RendererThread]) async throws {
        guard var updated = matchingLoop(id), var round = updated.rounds.last else { throw ReviewLoopError("Missing review round.") }
        guard let threadID = round.threadID else { throw ReviewLoopError("A previous launch was interrupted before its chat ID was saved. Inspect recent chats before starting a new loop; it will not be sent twice.") }
        let reportTurnIDs = Set([round.reviewTurnID, round.fixTurnID,
                                 round.fixVerification?.sourceFixTurnID].compactMap { $0 })
        let thread = try await inspect { try await driver.readThread(threadID, reportTurnIDs: reportTurnIDs) }
        guard let current = activeLoop(matching: updated.id, phase: .running) else { return }
        updated = current
        guard let currentRound = updated.rounds.last else { return }
        round = currentRound
        guard FileSystemPath.canonicalPath(thread.cwd) == FileSystemPath.canonicalPath(updated.project.path) else { throw ReviewLoopError("The review chat moved to a different project folder.") }
        let wasResumed = resumeRequestedIDs.remove(id) != nil
        if round.reviewSubmissionPending == true {
            guard thread.turns.isEmpty else {
                throw ReviewLoopError("The review chat has an unexpected turn. Inspect it before starting a new loop.")
            }
            let workspace = try await validateWorkspace(using: driver, loop: updated, threads: threads, threadID: threadID,
                                                        policy: .unchangedReview(baseRevision: round.baseRevision))
            try await submitReview(loop: updated, round: round, workspace: workspace, using: driver, threadID: threadID)
            return
        }
        guard let latest = thread.turns.last,
              round.reviewTurnID == nil || thread.turns.contains(where: { $0.id == round.reviewTurnID }),
              round.allowsFollowUpTurns || thread.turns.count <= (round.fixRequested ? 2 : 1) else {
            throw ReviewLoopError("The review chat has an unexpected turn. Inspect it before starting a new loop.")
        }
        if wasResumed, [.interrupted, .failed].contains(latest.status) {
            if let verification = round.fixVerification {
                guard verification.turnID != nil else {
                    throw ReviewLoopError("The verification launch was not acknowledged. Inspect the chat; it will not be sent twice.")
                }
                let workspace = try await validateWorkspace(using: driver, loop: updated, threads: threads, threadID: threadID)
                try await submitFixVerification(loop: updated, round: round, sourceFixTurnID: verification.sourceFixTurnID,
                                                workspace: workspace, using: driver, threadID: threadID)
                return
            }
            if round.fixReportCorrectionRevision != nil, round.fixTurnID == nil || round.fixTurnID == latest.id {
                throw ReviewLoopError("The automatic fix report correction did not complete. Ask the chat to reconcile the report, then Resume.")
            }
            try await continueInterruptedTurn(loop: updated, round: round, using: driver, threads: threads, threadID: threadID)
            return
        }
        if wasResumed, let verification = round.fixVerification, verification.turnID != nil,
           latest.status == .completed, latest.id != verification.turnID {
            // Resume explicitly reconciles a corrected verification report from the same chat.
            round.fixVerification?.turnID = latest.id
            updated.rounds[updated.rounds.count - 1] = round
            try persist(updated)
        }
        if round.extensionReloadContinuationPending {
            try await continueAfterExtensionReload(loop: updated, round: round, thread: thread, using: driver, threads: threads, threadID: threadID)
            return
        }
        if round.fixRequested {
            try await reconcileFixResult(thread: thread, loop: updated, round: round,
                                         using: driver, threads: threads, threadID: threadID)
        } else if round.review == nil || latest.id != round.reviewTurnID {
            // A follow-up can supersede the accepted report before the first fix starts.
            try await acceptReviewReport(latest, loop: updated, round: round,
                                         using: driver, threads: threads, threadID: threadID)
        } else {
            try await submitFixTurn(loop: updated, round: round,
                                    using: driver, threads: threads, threadID: threadID)
        }
    }

    private func acceptReviewReport(
        _ reviewTurn: ReviewTurnState, loop: ReviewLoop, round: ReviewRound,
        using driver: any ReviewLoopDriving, threads: [RendererThread], threadID: String
    ) async throws {
        var updated = loop
        var round = round
        if reviewTurn.status == .inProgress { return }
        try requireCompleted(reviewTurn)
        if try await waitForExtensionReload(reviewTurn, loop: updated, using: driver, threads: threads, threadID: threadID) { return }
        let report = try ReviewReportContract.review(reviewTurn.finalMessage, priorityLimit: updated.priorityLimit)
        guard report.outcome == .reviewed else { throw ReviewLoopError("Review needs attention: \(report.summary)") }
        let workspace = try await validateWorkspace(using: driver, loop: updated, threads: threads, threadID: threadID, policy: .unchangedReview(baseRevision: round.baseRevision))
        guard let current = activeLoop(matching: updated.id, phase: .running) else { return }
        updated = current
        let findings = report.numberedFindings(upTo: updated.priorityLimit)
        let priority = updated.priorityLimit.map { "\($0.rangeLabel) " } ?? ""
        round.reviewTurnID = reviewTurn.id
        round.review = report
        if findings.isEmpty {
            round.result = ReviewRoundResult(outcome: .clean, addressedFindingCount: 0,
                                             fixCommit: nil, summary: report.summary, verifiedRevision: workspace.revision)
            updated.phase = .completed
            updated.message = "Review \(round.number) found no \(priority)findings. No fix prompt was sent."
        } else {
            let noun = findings.count == 1 ? "finding" : "findings"
            updated.message = "Review \(round.number) found \(findings.count) \(priority)\(noun). Preparing the fix prompt."
        }
        updated.rounds[updated.rounds.count - 1] = round
        try persist(updated)
    }

    private func submitFixTurn(
        loop: ReviewLoop, round: ReviewRound,
        using driver: any ReviewLoopDriving, threads: [RendererThread], threadID: String
    ) async throws {
        guard let report = round.review, !report.numberedFindings(upTo: loop.priorityLimit).isEmpty else {
            throw ReviewLoopError("The review has no findings to fix.")
        }
        let workspace = try await validateWorkspace(using: driver, loop: loop, threads: threads, threadID: threadID)
        guard let updated = activeLoop(matching: loop.id, phase: .running) else { return }
        guard workspace.revision == round.baseRevision else { throw ReviewLoopError("The project changed after the review. Start a new review of the current files.") }
        let id = try await driver.startTurn(threadID: threadID, projectPath: updated.project.path,
                                            expectedWorkspace: workspace,
                                            prompt: ReviewPrompts.fixPrompt(for: updated, round: round),
                                            kind: .fix, selection: updated.fixSelection, speed: updated.speed) {
            var current = try self.checkBeforeTurn(loop.id, at: workspace.root, threadID: threadID)
            current.rounds[current.rounds.count - 1].fixRequested = true
            current.message = "Addressing the \(current.priorityLimit.map { "\($0.rangeLabel) " } ?? "")findings in review \(round.number)" + (workspace.kind == .folder ? ", then verifying the files." : ", then committing.")
            try self.persist(current)
        }
        guard var current = matchingLoop(updated.id) else { return }
        current.rounds[current.rounds.count - 1].fixTurnID = id
        try persist(current)
    }

    private func reconcileFixResult(
        thread: ReviewThreadState, loop: ReviewLoop, round: ReviewRound,
        using driver: any ReviewLoopDriving, threads: [RendererThread], threadID: String
    ) async throws {
        var updated = loop
        guard let report = round.review, !report.numberedFindings(upTo: updated.priorityLimit).isEmpty else {
            throw ReviewLoopError("The review has no findings to fix.")
        }
        let sourceFixTurn = round.fixVerification.flatMap { verification in
            thread.turns.first { $0.id == verification.sourceFixTurnID }
        } ?? (round.fixVerification == nil ? thread.turns.last : nil)
        guard let fixTurn = sourceFixTurn,
              round.fixVerification != nil || (round.allowsFollowUpTurns && thread.turns.count >= 2) ||
                (thread.turns.count == 2 && (round.fixTurnID == nil || round.fixTurnID == fixTurn.id)) else {
            throw ReviewLoopError("The fix prompt was not acknowledged. Inspect the chat; it will not be sent twice.")
        }
        if fixTurn.status == .inProgress { return }
        try requireCompleted(fixTurn)
        let correctionRevision = round.fixVerification == nil && (round.fixTurnID == nil || round.fixTurnID == fixTurn.id)
            ? round.fixReportCorrectionRevision : nil
        if correctionRevision == nil,
           try await waitForExtensionReload(fixTurn, loop: updated, using: driver, threads: threads, threadID: threadID) { return }
        let fixReport = try ReviewReportContract.fix(fixTurn.finalMessage, workspaceKind: updated.workspaceKind ?? .git)
        guard fixReport.status != .blocked else { throw ReviewLoopError("Fixes need attention: \(fixReport.summary)") }
        let fixesReported = fixReport.status == .fixed
        do {
            try ReviewFixCheckpoint.validateFindings(fixReport, against: report, priorityLimit: updated.priorityLimit)
        } catch let mismatch as ReviewFixCheckpoint.CountMismatch where round.fixReportCorrectionRevision == nil && round.fixVerification == nil {
            try await requestFixReportCorrection(mismatch, review: report, loop: updated, using: driver,
                                                 threads: threads, threadID: threadID)
            return
        }
        if updated.workspaceKind == .folder {
            let workspace = try await validateWorkspace(using: driver, loop: updated, threads: threads, threadID: threadID)
            try ReviewFixCheckpoint.validateCorrection(workspace, expectedRevision: correctionRevision)
            if !fixesReported {
                guard workspace.revision == round.baseRevision else {
                    throw ReviewLoopError("Files changed although all findings were withdrawn. Inspect the changes before resuming.")
                }
            } else {
                guard workspace.revision != round.baseRevision else {
                    throw ReviewLoopError("The fix report claims changes, but the folder files are unchanged.")
                }
            }
            try finalizeRound(loopID: updated.id, fixReport: fixReport, fixCommit: nil,
                            workspace: workspace, fixTurnID: fixTurn.id)
            return
        }
        let reportedCommit: String
        if fixesReported {
            guard let fixCommit = fixReport.reportedCommit else { throw ReviewLoopError("The fix report is missing its commit.") }
            reportedCommit = try await inspectGitProcess { try await driver.resolveCommit(fixCommit, at: updated.project.path) }
        } else {
            reportedCommit = round.baseRevision
        }
        guard let current = activeLoop(matching: updated.id, phase: .running) else { return }
        updated = current
        let workspace = try await validateWorkspace(using: driver, loop: updated, threads: threads, threadID: threadID)
        try ReviewFixCheckpoint.validateCorrection(workspace, expectedRevision: correctionRevision)
        guard let current = activeLoop(matching: updated.id, phase: .running) else { return }
        updated = current
        try await inspectGitProcess {
            try await ReviewFixCheckpoint.validateCommit(
                reportedCommit, requiresFixCommit: fixesReported, baseRevision: round.baseRevision,
                workspace: workspace, at: updated.project.path, using: driver)
        }
        if workspace.revision != reportedCommit || round.fixVerification != nil {
            guard try await verifyAdvancedCheckout(thread: thread, loop: updated, round: round, sourceFixTurnID: fixTurn.id,
                                                  workspace: workspace, using: driver, threads: threads, threadID: threadID) == .readyToFinalize else { return }
        }
        guard let current = activeLoop(matching: updated.id, phase: .running) else { return }
        updated = current
        if fixesReported, updated.pushToRemote {
            guard try await publishFix(
                loop: updated, round: round, reportedCommit: reportedCommit, sourceFixTurnID: fixTurn.id,
                workspace: workspace, using: driver, threadID: threadID
            ) == .readyToFinalize else { return }
        }
        try finalizeRound(loopID: updated.id, fixReport: fixReport,
                        fixCommit: fixesReported ? reportedCommit : nil,
                        workspace: workspace, fixTurnID: fixTurn.id)
    }

    private func requestFixReportCorrection(
        _ mismatch: ReviewFixCheckpoint.CountMismatch, review: ReviewReport, loop: ReviewLoop,
        using driver: any ReviewLoopDriving, threads: [RendererThread], threadID: String
    ) async throws {
        let workspace = try await validateWorkspace(using: driver, loop: loop, threads: threads, threadID: threadID)
        let turnID = try await driver.startTurn(
            threadID: threadID, projectPath: loop.project.path, expectedWorkspace: workspace,
            prompt: mismatch.summary + "\n\n" + ReviewPrompts.correctFixReport(for: loop, review: review),
            kind: .fix, selection: loop.fixSelection, speed: loop.speed
        ) {
            var current = try self.checkBeforeTurn(loop.id, at: workspace.root, threadID: threadID)
            let index = current.rounds.count - 1
            current.rounds[index].fixReportCorrectionRevision = workspace.revision
            current.rounds[index].fixTurnID = nil
            current.rounds[index].allowsFollowUpTurns = true
            current.message = "Checking the fix report in the same chat. \(mismatch.summary)"
            try self.persist(current)
        }
        guard var current = matchingLoop(loop.id) else { return }
        current.rounds[current.rounds.count - 1].fixTurnID = turnID
        try persist(current)
    }

    private enum RoundCompletionReadiness { case readyToFinalize, deferFinalization }

    /// Persists publication intent and schedules verification if reconciliation advances HEAD.
    private func publishFix(
        loop: ReviewLoop, round: ReviewRound, reportedCommit: String,
        sourceFixTurnID: String, workspace: ReviewWorkspaceState,
        using driver: any ReviewLoopDriving, threadID: String
    ) async throws -> RoundCompletionReadiness {
        var updated = loop
        updated.message = "Fixes committed. Reconciling remote changes and publishing the verified fixes."
        try persist(updated)
        let publication = try await driver.reconcileAndPublishFix(
            reportedCommit, at: updated.project.path, expectedWorkspace: workspace,
            reconciledRevision: round.reconciledRevision
        ) {
            _ = try self.checkActive(loop.id, at: workspace.root)
        }
        if case .verificationRequired(let workspace) = publication {
            try await submitFixVerification(loop: updated, round: round, sourceFixTurnID: sourceFixTurnID,
                                            workspace: workspace, using: driver, threadID: threadID,
                                            afterRemoteReconciliation: true)
            return .deferFinalization
        }
        return .readyToFinalize
    }

    private func finalizeRound(
        loopID: UUID, fixReport: ReviewReportContract.FixReport, fixCommit: String?,
        workspace: ReviewWorkspaceState, fixTurnID: String
    ) throws {
        guard var updated = activeLoop(matching: loopID, phase: .running) else { return }
        let completion = workspace.kind == .folder ? "Fixes applied and verified." : "Fixes committed."
        if fixReport.status == .withdrawn {
            updated.phase = .completed
            updated.message = workspace.kind == .folder ? "All review findings were withdrawn. Files were left unchanged." : "All review findings were withdrawn. No fix commit was needed."
        } else if updated.completedRoundCount + 1 >= updated.maxRounds {
            updated.phase = .limitReached
            updated.message = "All configured review rounds completed."
        } else if updated.pauseRequested {
            updated.phase = .paused
            updated.message = completion + " Paused before the next review."
        } else {
            updated.phase = .waiting
            updated.message = completion + " Ready for a fresh review."
        }
        if fixReport.status == .fixed, updated.pushToRemote { updated.message += " Fixes pushed to remote." }
        if let fixCommit, workspace.revision != fixCommit {
            updated.message += " The fixes were reverified at the current HEAD."
        }
        updated.rounds[updated.rounds.count - 1].fixTurnID = fixTurnID
        updated.rounds[updated.rounds.count - 1].result = ReviewRoundResult(
            outcome: fixReport.status == .fixed ? .fixed : .withdrawn,
            addressedFindingCount: fixReport.addressedFindingCount,
            fixCommit: fixCommit,
            summary: fixReport.summary, verifiedRevision: workspace.revision)
        updated.expectedRevision = workspace.revision
        try persist(updated)
    }

    private func verifyAdvancedCheckout(
        thread: ReviewThreadState, loop: ReviewLoop, round: ReviewRound, sourceFixTurnID: String,
        workspace: ReviewWorkspaceState, using driver: any ReviewLoopDriving,
        threads: [RendererThread], threadID: String
    ) async throws -> RoundCompletionReadiness {
        let currentWorkspace = try await validateWorkspace(using: driver, loop: loop, threads: threads, threadID: threadID)
        guard currentWorkspace == workspace else { return .deferFinalization }
        if let verification = round.fixVerification {
            guard let turnID = verification.turnID, let turn = thread.turns.last, turn.id == turnID else {
                throw ReviewLoopError("The fix verification turn was not acknowledged or the chat changed. Inspect its chat before resuming; it will not be sent twice.")
            }
            if turn.status == .inProgress { return .deferFinalization }
            try requireCompleted(turn)
            if try await waitForExtensionReload(turn, loop: loop, using: driver, threads: threads, threadID: threadID) { return .deferFinalization }
            if verification.targetRevision == workspace.revision {
                let report = try ReviewReportContract.review(turn.finalMessage, priorityLimit: loop.priorityLimit)
                let findings = report.numberedFindings(upTo: loop.priorityLimit)
                guard report.outcome == .reviewed, findings.isEmpty else {
                    throw ReviewLoopError("Fix verification needs attention at the current revision: \(report.summary) "
                        + findings.map { "\($0.finding.title): \($0.finding.body)" }.joined(separator: "\n"))
                }
                return .readyToFinalize
            }
        }
        try await submitFixVerification(loop: loop, round: round, sourceFixTurnID: sourceFixTurnID,
                                        workspace: workspace, using: driver, threadID: threadID)
        return .deferFinalization
    }

    private func submitFixVerification(
        loop: ReviewLoop, round: ReviewRound, sourceFixTurnID: String, workspace: ReviewWorkspaceState,
        using driver: any ReviewLoopDriving, threadID: String, afterRemoteReconciliation: Bool = false
    ) async throws {
        guard var updated = activeLoop(matching: loop.id, phase: .running) else { return }
        if afterRemoteReconciliation {
            // Git already changed HEAD. Keep its provenance even if the turn must wait.
            updated.rounds[updated.rounds.count - 1].reconciledRevision = workspace.revision
            try persist(updated)
        }
        let turnID = try await driver.startTurn(
            threadID: threadID, projectPath: updated.project.path, expectedWorkspace: workspace,
            prompt: ReviewPrompts.verifyFix(for: updated, round: round, targetRevision: workspace.revision),
            kind: .review(updated.priorityLimit), selection: updated.reviewSelection, speed: updated.speed) {
            var current = try self.checkBeforeTurn(loop.id, at: workspace.root, threadID: threadID)
            let index = current.rounds.count - 1
            current.rounds[index].fixVerification = ReviewFixVerification(
                sourceFixTurnID: sourceFixTurnID, targetRevision: workspace.revision)
            current.rounds[index].allowsFollowUpTurns = true
            current.rounds[index].extensionReloadContinuationPending = false
            current.message = "The branch advanced after the fix. Verifying the original findings at the current HEAD before completing this round."
            try self.persist(current)
        }
        guard var current = matchingLoop(loop.id) else { return }
        current.rounds[current.rounds.count - 1].fixVerification?.turnID = turnID
        try persist(current)
    }

    private func waitForExtensionReload(
        _ turn: ReviewTurnState, loop: ReviewLoop, using driver: any ReviewLoopDriving,
        threads: [RendererThread], threadID: String
    ) async throws -> Bool {
        guard let instructions = try ReviewReportContract.extensionReloadRequest(turn.finalMessage) else { return false }
        guard loop.allowsExtensionReload else {
            throw ReviewLoopError("Extension reload is disabled for this loop. Ask the chat for a report within the configured review scope, then Resume.")
        }
        guard let round = loop.rounds.last else { throw ReviewLoopError("Missing review round.") }
        _ = try await validateWorkspace(using: driver, loop: loop, threads: threads, threadID: threadID,
                                       policy: continuationWorkspacePolicy(for: round))
        guard var updated = activeLoop(matching: loop.id, phase: .running) else { return true }
        updated.phase = .awaitingExtensionReload
        updated.message = instructions
        try persist(updated)
        return true
    }

    private func continueInterruptedTurn(
        loop: ReviewLoop, round: ReviewRound,
        using driver: any ReviewLoopDriving, threads: [RendererThread], threadID: String
    ) async throws {
        let workspace = try await validateWorkspace(using: driver, loop: loop, threads: threads, threadID: threadID,
                                              policy: continuationWorkspacePolicy(for: round))
        try await submitContinuation(loop: loop, round: round, workspace: workspace,
                                     reason: .interrupted, using: driver, threadID: threadID)
    }

    private func continueAfterExtensionReload(
        loop: ReviewLoop, round: ReviewRound, thread: ReviewThreadState,
        using driver: any ReviewLoopDriving, threads: [RendererThread], threadID: String
    ) async throws {
        guard let latest = thread.turns.last, latest.status == .completed,
              try ReviewReportContract.extensionReloadRequest(latest.finalMessage) != nil else {
            throw ReviewLoopError("The chat changed while waiting for extension reload. Inspect its chat before resuming.")
        }
        if let verification = round.fixVerification {
            let workspace = try await validateWorkspace(using: driver, loop: loop, threads: threads, threadID: threadID)
            try await submitFixVerification(loop: loop, round: round, sourceFixTurnID: verification.sourceFixTurnID,
                                            workspace: workspace, using: driver, threadID: threadID)
            return
        }
        let workspace = try await validateWorkspace(using: driver, loop: loop, threads: threads, threadID: threadID,
                                              policy: continuationWorkspacePolicy(for: round))
        try await submitContinuation(loop: loop, round: round, workspace: workspace,
                                     reason: .extensionReload, using: driver, threadID: threadID)
    }

    private enum ContinuationReason { case interrupted, extensionReload }

    private func submitContinuation(
        loop: ReviewLoop, round: ReviewRound, workspace: ReviewWorkspaceState,
        reason: ContinuationReason, using driver: any ReviewLoopDriving, threadID: String
    ) async throws {
        guard let updated = activeLoop(matching: loop.id, phase: .running) else { return }
        let prompt: String
        let message: String
        switch reason {
        case .interrupted:
            message = "Continuing the interrupted \(round.fixRequested ? "fix task" : "review") in its existing chat."
            prompt = ReviewPrompts.interruptedContinuation(for: updated, round: round)
        case .extensionReload:
            message = "Continuing after the manual extension reload."
            prompt = ReviewPrompts.extensionReloadContinuation(for: updated, round: round)
        }
        let turnID = try await driver.startTurn(
            threadID: threadID, projectPath: updated.project.path, expectedWorkspace: workspace,
            prompt: prompt,
            kind: round.fixRequested ? .fixContinuation : .review(updated.priorityLimit),
            selection: round.fixRequested ? updated.fixSelection : updated.reviewSelection, speed: updated.speed) {
            var current = try self.checkBeforeTurn(loop.id, at: workspace.root, threadID: threadID)
            let index = current.rounds.count - 1
            if reason == .extensionReload { current.rounds[index].extensionReloadContinuationPending = false }
            if !round.fixRequested { current.rounds[index].review = nil }
            current.rounds[index].allowsFollowUpTurns = true
            current.message = message
            try self.persist(current)
        }
        guard var current = matchingLoop(loop.id) else { return }
        if round.fixRequested { current.rounds[current.rounds.count - 1].fixTurnID = turnID }
        else { current.rounds[current.rounds.count - 1].reviewTurnID = turnID }
        try persist(current)
    }

    private enum WorkspacePolicy {
        case clean
        case unchangedReview(baseRevision: String)
        case unfinishedFix
    }

    private func continuationWorkspacePolicy(for round: ReviewRound) -> WorkspacePolicy {
        if round.fixVerification != nil { return .clean }
        return round.fixRequested ? .unfinishedFix : .unchangedReview(baseRevision: round.baseRevision)
    }

    private func validateWorkspace(
        using driver: any ReviewLoopDriving, loop: ReviewLoop,
        threads: [RendererThread], threadID: String, policy: WorkspacePolicy = .clean
    ) async throws -> ReviewWorkspaceState {
        let workspace = try await inspect { try await driver.workspace(at: loop.project.path) }
        guard !hasOtherRunningTask(threads, root: workspace.root, excluding: threadID) else {
            throw competingChatError
        }
        guard workspace.kind == loop.workspaceKind,
              workspace.git == nil || workspace.git?.branch == loop.branch,
              FileSystemPath.canonicalPath(workspace.root) == loop.workspaceRoot else {
            throw ReviewLoopError(workspace.kind == .git && loop.workspaceKind == .git
                ? "The Git checkout changed. Restore the original checkout and branch before continuing."
                : "The workspace changed. Restore the original project folder and review mode before continuing.")
        }
        try workspaceReservations.check(workspace.root, for: loop.id)
        switch policy {
        case .clean:
            guard workspace.git?.isClean != false else {
                throw ReviewLoopError("Commit checkpoint failed: the checkout must be clean and on the original branch.")
            }
        case .unchangedReview(let baseRevision):
            guard workspace.git?.isClean != false else {
                throw ReviewLoopError("Uncommitted changes appeared during the review. The review must leave files unchanged. Inspect the changes in its chat before resuming; no fix prompt or push was sent.")
            }
            guard workspace.revision == baseRevision else {
                throw ReviewLoopError("The project changed during the read-only review. Reviews must leave files unchanged before fixes are requested.")
            }
        case .unfinishedFix:
            break // Preserve partial edits and commits while continuing the fix.
        }
        return workspace
    }

    private func requireCompleted(_ turn: ReviewTurnState) throws {
        guard turn.status == .completed else {
            throw ReviewLoopError("The chat was interrupted or failed. Select Resume to continue in the same chat once the issue is resolved.")
        }
    }

    private func inspect<T>(_ read: () async throws -> T) async throws -> T {
        do { return try await read() }
        catch { throw ReviewInspectionError(reason: error.localizedDescription) }
    }

    private func inspectGitProcess<T>(_ read: () async throws -> T) async throws -> T {
        do { return try await read() }
        catch let error as ReviewLoopError { throw error }
        catch { throw ReviewInspectionError(reason: error.localizedDescription) }
    }

    func requestResume(for id: UUID) {
        resumeRequestedIDs.insert(id)
    }

    func persist(_ updated: ReviewLoop) throws {
        var next = loops
        if let index = next.firstIndex(where: { $0.id == updated.id }) { next[index] = updated }
        else { next.append(updated) }
        try persistAll(next)
    }

    func persistAll(_ next: [ReviewLoop]) throws {
        let now = Date.now.timeIntervalSince1970
        let next = next.map { loop in
            var updated = loop
            if matchingLoop(loop.id) != loop { updated.updatedAt = now }
            return updated
        }
        do {
            try store.save(next)
            for loop in next where loop.phase.isFinished && matchingLoop(loop.id)?.phase.isFinished == false {
                workspaceReservations.release(loop.id)
            }
            loops = next
        } catch {
            storageFailed = true
            self.error = "Review loop stopped because its state could not be saved. \(error.localizedDescription)"
            throw ReviewLoopError(self.error!)
        }
    }

    func matchingLoop(_ id: UUID) -> ReviewLoop? {
        loops.first { $0.id == id }
    }

    private func activeLoop(matching id: UUID, phase: ReviewLoopPhase? = nil) -> ReviewLoop? {
        guard let loop = matchingLoop(id),
              phase.map({ loop.phase == $0 }) ?? [.waiting, .running].contains(loop.phase)
        else { return nil }
        return loop
    }

    private func checkActive(_ id: UUID, at root: String) throws -> ReviewLoop {
        guard !storageFailed, let loop = activeLoop(matching: id, phase: .running) else { throw CancellationError() }
        try workspaceReservations.check(root, for: id)
        return loop
    }

    private var competingChatError: ReviewLoopError {
        ReviewLoopError("Another chat is running in this workspace. Inspect its changes before continuing.")
    }

    // The driver calls this after its final workspace inspection. Record submission
    // intent only after the fresh activity check, before sending the request.
    private func checkBeforeTurn(_ id: UUID, at root: String, threadID: String) throws -> ReviewLoop {
        let loop = try checkActive(id, at: root)
        guard !workspaceReservations.hasRunningChat(in: FileSystemPath.canonicalPath(root), excluding: threadID) else {
            throw competingChatError
        }
        return loop
    }

    func projectChoices(for projects: [ReviewProject], pushableProjectIDs: Set<String>) -> [ReviewProjectChoice] {
        projects.map { project in
            ReviewProjectChoice(project, requiresQueue: loops.contains {
                !$0.phase.isFinished && $0.project.matches(project)
            }, canPush: pushableProjectIDs.contains(project.id))
        }
    }

    private func hasOtherRunningTask(_ threads: [RendererThread], root: String, excluding: String?) -> Bool {
        let root = FileSystemPath.canonicalPath(root)
        return threads.contains { thread in
            thread.id != excluding && thread.runState == .running
                && FileSystemPath.overlaps(FileSystemPath.canonicalPath(thread.checkoutPath), root)
        } || workspaceReservations.hasRunningChat(in: root, excluding: excluding)
    }
}
