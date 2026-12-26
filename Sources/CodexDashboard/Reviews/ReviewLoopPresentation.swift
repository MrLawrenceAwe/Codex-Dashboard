import Foundation

enum ReviewLoopPresentation {
    static func progress(for loop: ReviewLoop?) -> ReviewLoopProgress? {
        guard let loop else { return nil }
        let round = loop.rounds.last
        let unfinished = round.map { $0.result == nil } ?? false
        return ReviewLoopProgress(
            step: step(for: loop, round: round),
            current: round.map { configuredPromptPreview(for: loop, round: $0) },
            upcoming: nextPrompt(for: loop, round: round, unfinished: unfinished),
            threadID: round?.threadID
        )
    }

    private static func step(for loop: ReviewLoop, round: ReviewRound?) -> String {
        switch loop.phase {
        case .completed: "Complete"
        case .limitReached: "Round limit reached"
        case .stopped: "Stopped"
        case .stopping: "Stopping chat"
        case .blocked: "Needs attention"
        case .awaitingExtensionReload: "Waiting for extension reload"
        case .paused: "Paused"
        case .queued: "Queued"
        case .waiting: "Waiting to review"
        case .running:
            if round?.fixVerification != nil { "Reverifying fixes at current HEAD" }
            else if round?.fixReportCorrectionRevision != nil { "Checking fix report" }
            else if round?.fixRequested == true { loop.workspaceKind == .folder ? "Fixing & verifying" : "Fixing & committing" }
            else if round?.review != nil { "Preparing fixes" }
            else { "Reviewing" }
        }
    }

    /// Reconstructed from current settings; this is not a record of the submitted turn.
    private static func configuredPromptPreview(for loop: ReviewLoop, round: ReviewRound) -> ReviewPromptPreview {
        if let verification = round.fixVerification {
            return ReviewPromptPreview(
                title: "Reverify fixes · round \(round.number)",
                text: promptText(ReviewPrompts.verifyFix(for: loop, round: round, targetRevision: verification.targetRevision),
                                 kind: .review(loop.priorityLimit), loop: loop),
                note: verification.turnID == nil ? "Submission not yet confirmed." : ""
            )
        }
        if round.fixReportCorrectionRevision != nil, round.result == nil, let review = round.review {
            return ReviewPromptPreview(
                title: "Check fix report · round \(round.number)",
                text: promptText(ReviewPrompts.correctFixReport(for: loop, review: review), kind: .fix, loop: loop),
                note: "Read-only check of the report against the existing changes and verification."
            )
        }
        return ReviewPromptPreview(
            title: "\(round.fixRequested ? (loop.workspaceKind == .folder ? "Fix & verify" : "Fix & commit") : "Review") · round \(round.number)",
            text: promptText(round.fixRequested ? ReviewPrompts.fixPrompt(for: loop, round: round) : ReviewPrompts.reviewPrompt(for: loop),
                             kind: round.fixRequested ? .fix : .review(loop.priorityLimit), loop: loop),
            note: (round.fixRequested ? round.fixTurnID : round.reviewTurnID) == nil
                ? "Submission not yet confirmed." : ""
        )
    }

    private static func nextPrompt(
        for loop: ReviewLoop,
        round: ReviewRound?,
        unfinished: Bool
    ) -> UpcomingReviewPrompt {
        let noNextPrompt = "No further prompts scheduled."
        if loop.phase.isFinished || loop.phase == .stopping { return .unavailable(message: noNextPrompt) }
        if loop.phase == .awaitingExtensionReload, let round {
            let prompt: String
            let kind: ReviewTurnKind
            if let verification = round.fixVerification {
                prompt = ReviewPrompts.verifyFix(for: loop, round: round, targetRevision: verification.targetRevision)
                kind = .review(loop.priorityLimit)
            } else {
                prompt = ReviewPrompts.extensionReloadContinuation(for: loop, round: round)
                kind = round.fixRequested ? .fixContinuation : .review(loop.priorityLimit)
            }
            return .prompt(preview: ReviewPromptPreview(
                title: "Continue · round \(round.number)",
                text: promptText(prompt, kind: kind, loop: loop),
                note: "Reload the extension manually, then select Extension reloaded — continue."
            ))
        }
        if loop.phase == .blocked {
            return .unavailable(message: "Resume continues failed or interrupted work in the same chat. For a completed report that needs attention, resolve its blocker in the chat, then Resume to check the latest report and \(loop.workspaceKind == .folder ? "files" : "commit").")
        }
        if let round, unfinished, !round.fixRequested {
            return .prompt(preview: ReviewPromptPreview(
                title: "\(loop.workspaceKind == .folder ? "Fix & verify" : "Fix & commit") · round \(round.number)",
                text: promptText(ReviewPrompts.fixPrompt(for: loop, round: round), kind: .fix, loop: loop),
                note: round.review == nil
                    ? "Only if findings are found. Wording follows the finding count."
                    : "After workspace checks pass."
            ))
        }
        guard loop.completedRoundCount + (unfinished ? 1 : 0) < loop.maxRounds else {
            return .unavailable(message: "Final round in progress; no further review scheduled.")
        }
        let note: String
        if loop.phase == .queued { note = "After earlier loops for this project finish or are stopped, and the project is idle." }
        else if loop.phase == .paused { note = "After you resume and workspace checks pass." }
        else if loop.pauseRequested { note = "After this round pauses and you resume." }
        else if unfinished { note = loop.workspaceKind == .folder ? "After fixes are applied and verification passes. The next review uses the verified files." : "After fixes commit and verification passes. The next review uses the verified HEAD." }
        else { note = "After the project is idle and workspace checks pass." }
        return .prompt(preview: ReviewPromptPreview(
            title: "Review · round \(loop.rounds.count + 1)",
            text: promptText(ReviewPrompts.reviewPrompt(for: loop), kind: .review(loop.priorityLimit), loop: loop),
            note: note
        ))
    }

    private static func promptText(_ task: String, kind: ReviewTurnKind, loop: ReviewLoop) -> String {
        ReviewPrompts.withReportInstructions(task, kind: kind, workspaceKind: loop.workspaceKind ?? .git)
    }
}
