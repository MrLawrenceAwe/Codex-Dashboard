import Foundation

enum ReviewPrompts {
    static func withReportInstructions(_ task: String, kind: ReviewTurnKind, workspaceKind: ReviewWorkspaceKind) -> String {
        task + "\n\n" + ReviewReportContract.instructions(for: kind, workspaceKind: workspaceKind)
    }

    static func verifyFix(for loop: ReviewLoop, round: ReviewRound, targetRevision: String) -> String {
        let findings = round.review?.numberedFindings(upTo: loop.priorityLimit).map { number, finding in
            "Finding \(number): \(finding.title)\n\(finding.body)"
        }.joined(separator: "\n\n") ?? ""
        return """
        Reverify the original findings at current HEAD `\(targetRevision)`. The branch advanced after the fix report; Git ancestry alone does not establish that the fixes still work.

        This is a read-only verification. Inspect the actual current code and changes since the reported fix, and run focused checks that exercise each original failure. Check that later commits have not reverted or broken the fixes. Recheck the reasoning for withdrawn findings. Do not edit files, create commits, or push. If HEAD changes during verification, report the verification as blocked.

        Return a review report. Report any original finding still present or any fix regression as a finding. A report with no findings must explain the evidence and checks confirming the fixes at this HEAD. If verification cannot be completed, return a blocked review report.

        Original findings:
        \(findings)
        """ + fixVerificationInstruction(for: loop)
            + extensionReloadInstruction(for: loop, verifyingFixes: true) + testPlaybackInstruction(for: loop)
    }

    private static func fixVerificationInstruction(for loop: ReviewLoop) -> String {
        if loop.reviewType.isStructureReview {
            return structureReviewInstruction(for: loop, verifyingFixes: true)
        }
        guard loop.liveTesting && loop.reviewType.supportsLiveTesting else { return "" }
        if loop.reviewType == .performance {
            return "\n\nVerify fixes for findings discovered through live testing using live testing."
        }
        return "\n\nFor findings discovered through code review, use live testing to verify bugs and their fixes only when necessary. Verify fixes for findings discovered through live testing using live testing. Connect DevTools, launch test UI, or reload extensions for verification only when live testing is needed."
    }

    private static func preserveUICopyInstruction(for loop: ReviewLoop) -> String {
        guard loop.reviewType.supportsPreservingUICopy && loop.preserveUICopy else { return "" }
        return "\n\nKeep UI copy unchanged. Exclude user-visible wording and UI names from review findings and fixes, including labels, buttons, headings, messages, tooltips, placeholders, and translations. Internal code, symbol, file, and folder refactors may proceed, but must preserve all displayed text exactly. Apply this constraint throughout review, fixes, and verification."
    }

    private static func structureReviewInstruction(for loop: ReviewLoop, verifyingFixes: Bool = false) -> String {
        guard loop.reviewType.isStructureReview else { return "" }
        let verification = verifyingFixes
            ? "Inspect source, call sites, tests, docs, and manifests; run relevant builds, type checks, and automated checks without launching a browser or app UI."
            : "Statically inspect source, call sites, tests, docs, and manifests."
        return "\n\n\(verification) No live or UI testing, Computer Use, or extension reloads unless explicitly requested for this task." + preserveUICopyInstruction(for: loop)
    }

    private static func extensionReloadInstruction(for loop: ReviewLoop, verifyingFixes: Bool = false) -> String {
        guard loop.allowsExtensionReload else { return "" }
        let timing = verifyingFixes
            ? "After changes, run any required build and reload the same extension before live verification."
            : "Reload the browser extension before live testing to establish the current behaviour."
        let condition = verifyingFixes && (loop.reviewType == .bugs || loop.reviewType == .bugsAndPerformance)
            ? "\n\nFollow these extension reload instructions only when live verification is needed." : ""
        return condition + "\n\n" + """
        Use the globally configured chrome-devtools MCP server for read-only extension inventory and development debugging that requires DevTools. Identify the installed extension ID, source folder, and profile before reloading. For the everyday Chrome profile, use Chrome Computer Use on chrome://extensions and the extension card's Reload button; do not use reload_extension, install_extension, or CDP Extensions.loadUnpacked. Use those tools only in an explicitly temporary test profile where removal on restart is intended. \(timing)

        Verify the original extension ID and enabled state after reloading, refresh affected test pages, and reopen the popup or side panel as needed. For persistent installation, verify that creation_flags does not contain INSTALLED_VIA_CDP (bit 32768). If persistent registration needs restoring, back up the existing registration and extension storage, preserve the original source folder/key, and use Load unpacked. Do not edit live Chrome preferences or restart Chrome solely to test persistence.

        Clean up DevTools debugging connections when testing finishes, including on failure or cancellation, without closing Chrome or the user's tabs. Disconnect only this task's session and verify its debugging socket is closed; confirm the automation banner disappears when no other debugging sessions remain. If no disconnect tool exists, stop only a server process verified to belong to this task and connect to Chrome's debugging port. Never stop another task's connection or the shared Codex host. If safe disconnection is unavailable, explain the remaining connection and how to disconnect it.

        If the required reload cannot be completed, explain the reason and return # Extension reload required using the required report format; do not claim verification is complete. If MCP tools are unavailable, explain whether the chat needs to reconnect or restart and whether Chrome requires approval for the debugging connection.
        """ + "\n\n" + ReviewReportContract.extensionReloadInstructions
    }

    private static func testPlaybackInstruction(for loop: ReviewLoop) -> String {
        loop.liveTesting && loop.reviewType.supportsLiveTesting && loop.muteTestPlayback
            ? "\n\nMute only media playback that you start or cause to start for live testing, including autoplay in test tabs you open. Mute that specific test tab or player before playback and keep it muted after navigation or extension reloads. Leave the user’s existing playback and mute/volume settings untouched, including TikTok picture-in-picture. Never mute the entire browser or system audio. Use separate test tabs when needed and verify that only your test playback is muted."
            : ""
    }

    static func interruptedContinuation(for loop: ReviewLoop, round: ReviewRound) -> String {
        let task = round.fixRequested
            ? "Continue the unfinished fix and verification task from where you stopped. Inspect and preserve existing changes and any commit already made; do not repeat completed work. Finish addressing the accepted findings, then return the final fix report with the resulting commit."
            : "Continue the unfinished read-only review from where you stopped, then return the final review report. Leave the workspace unchanged. Dashboard validates the report and automatically starts a fix turn if qualifying findings remain."
        let continuation = loop.workspaceKind == .folder && round.fixRequested
            ? "Continue the unfinished fix and verification task. Preserve existing changes, finish addressing accepted findings, and return the final folder fix report. Do not initialise Git, commit, or push."
            : task
        return continuation
            + (round.fixRequested ? fixVerificationInstruction(for: loop) : structureReviewInstruction(for: loop))
            + extensionReloadInstruction(for: loop, verifyingFixes: round.fixRequested)
            + testPlaybackInstruction(for: loop)
    }

    static func extensionReloadContinuation(for loop: ReviewLoop, round: ReviewRound) -> String {
        guard loop.allowsExtensionReload else { return interruptedContinuation(for: loop, round: round) }
        return "The user confirmed that the browser extension has been manually reloaded. Continue the unfinished "
            + (round.fixRequested ? "fix and verification task. Preserve existing changes, finish verification, and return the final fix report." : "read-only review and return the final review report.")
            + " If another manual reload is needed, return the extension reload request again."
            + "\n\n" + ReviewReportContract.extensionReloadInstructions
            + (round.fixRequested ? fixVerificationInstruction(for: loop) : "")
            + testPlaybackInstruction(for: loop)
    }

    static func reviewPrompt(for loop: ReviewLoop) -> String {
        let context = loop.reviewType.supportsProjectContext ? loop.promptContext.promptSuffix : ""
        let task: String
        switch loop.reviewType {
        case .bugs:
            task = "Review project for bugs and issues\(context)."
        case .bugsAndPerformance:
            task = "Review project for bugs, issues, performance and responsiveness\(context)."
        case .organisation:
            task = "Review code and content for simplification and organisation\(context)."
        case .organisationAndNaming:
            task = "Review code and content for simplification, organisation, and unclear, verbose, over-abbreviated, or misleading names\(context)."
        case .performance:
            task = "Review project for performance and responsiveness\(context)."
        case .content:
            task = "Review project for content accuracy, clarity, wording, consistency, completeness, presentation, and effectiveness for its intended purpose\(context)."
        }
        let liveTesting: String
        if loop.liveTesting && loop.reviewType.supportsLiveTesting {
            liveTesting = switch loop.reviewType {
            case .performance: "\n\nUse code review and live testing to find performance and responsiveness issues. Measure relevant behaviour to support findings."
            case .bugsAndPerformance: "\n\nUse code review and live testing to find bugs, issues, and performance and responsiveness problems. Measure relevant behaviour to support performance findings."
            default: "\n\nUse code review and live testing to find bugs and issues."
            }
        } else {
            liveTesting = ""
        }
        let folderInstruction = loop.workspaceKind == .folder
            ? "\n\nThis is an ordinary folder. Review its actual files and content, including documents when relevant. Stay within the project folder and do not follow symlinks outside it. Leave files unchanged. Do not initialise Git, commit, or push."
            : ""
        return task + "\n\nRead-only review. Dashboard validates the report and automatically starts a fix turn if qualifying findings remain." + folderInstruction + structureReviewInstruction(for: loop) + liveTesting + extensionReloadInstruction(for: loop) + testPlaybackInstruction(for: loop)
    }

    static func fixPrompt(for loop: ReviewLoop, round: ReviewRound) -> String {
        let accepted = round.review?.numberedFindings(upTo: loop.priorityLimit) ?? []
        let findings: String
        switch accepted.count {
        case 1: findings = "the finding"
        case 2: findings = "both findings"
        default: findings = "all findings"
        }
        let task: String
        switch loop.reviewType {
        case .bugs, .bugsAndPerformance:
            task = "Fix \(findings) and commit"
        case .organisation, .organisationAndNaming, .content, .performance:
            task = "Address \(findings) and commit"
        }
        var prompt = loop.workspaceKind == .folder
            ? "Address \(findings) in this ordinary folder. Verify each finding first. Preserve unrelated files and edits. Mark invalid findings as withdrawn. Do not initialise Git, create commits, or push. Verify the changes and return the folder fix report."
            : task + ". Verify each finding first. Mark invalid findings as withdrawn; if all are invalid, make no commit."
        if loop.reviewType.isStructureReview {
            prompt += "\n\nAddress findings within the original review scope and constraints."
        }
        prompt += fixVerificationInstruction(for: loop)
        prompt += extensionReloadInstruction(for: loop, verifyingFixes: true) + testPlaybackInstruction(for: loop)
        guard let review = round.review else { return prompt }
        prompt += "\n\nDashboard expects \(accepted.count) findings to be accounted for. Before submitting, check that the number addressed plus the number of withdrawn findings equals this total."
        guard accepted.count != review.findings.count else { return prompt }
        return prompt
            + "\n\nAddress only these findings from the review. Use their original numbers for withdrawn findings:\n\n"
            + numberedTitles(accepted)
    }

    static func correctFixReport(for loop: ReviewLoop, review: ReviewReport, mismatch: ReviewFixCheckpoint.CountMismatch) -> String {
        let accepted = review.numberedFindings(upTo: loop.priorityLimit)
        return """
        The completed fix report accounted for \(mismatch.accounted) of \(mismatch.expected) findings. Reconcile the report against every finding below and the work already completed. Count only verified fixes as addressed and use original numbers for invalid findings that were withdrawn. The addressed count plus the number withdrawn must equal \(mismatch.expected). If any finding still needs work or you cannot verify the result from the existing files and checks, return a blocked fix report and name the unresolved findings.

        This is a read-only report correction. Preserve the current workspace and any fix commit already made. Do not edit files, create commits, push, run live tests, or reload extensions. Return the full corrected fix report in the required format.

        Findings to account for:
        \(numberedTitles(accepted))
        """
    }

    private static func numberedTitles(_ findings: [(number: Int, finding: ReviewFinding)]) -> String {
        findings.map { number, finding in
            let priority = finding.priority.map { "[\($0.rawValue)] " } ?? ""
            return "- Finding \(number): \(priority)\(finding.title)"
        }.joined(separator: "\n")
    }
}
