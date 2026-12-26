import Foundation

/// A readable Markdown contract. Review totals come from parsed finding sections.
/// Missing or inconsistent required fields stop the loop;
/// prose alone must never be mistaken for a clean review or a committed fix.
enum ReviewReportContract {
    struct FixReport {
        enum Status { case fixed, withdrawn, blocked }

        let status: Status
        let addressedFindingCount: Int
        let withdrawn: [Int]
        let reportedCommit: String?
        let summary: String
    }

    static func instructions(for kind: ReviewTurnKind, workspaceKind: ReviewWorkspaceKind = .git) -> String {
        let format: String
        switch kind {
        case .review(let limit):
            let findingHeading = limit == nil ? "Short title" : "[P?] Short title"
            let findingGuidance: String
            if let limit {
                let allowedPriorities = ReviewFinding.Priority.allCases
                    .filter { $0.rank <= limit.rank }.map(\.rawValue).joined(separator: ", ")
                findingGuidance = "Report only priorities \(allowedPriorities). Omit lower-priority findings."
            } else {
                findingGuidance = "Report all actionable findings without priority labels or rankings."
            }
            format = """
            # Review complete

            ## Summary
            Brief summary.

            ## \(findingHeading)
            Impact and linked file location.

            \(findingGuidance) The dashboard counts finding sections automatically; do not include a findings total. If there are no findings, omit finding sections and say so in Summary. If blocked, use # Review blocked and explain why in Summary.
            """
        case _ where workspaceKind == .folder:
            format = """
            # Fixes applied
            Findings addressed: N
            Findings withdrawn: none or comma-separated review numbers

            ## Summary
            Brief description of changes and verification.

            N is the number fixed. List invalid findings by their 1-based position in the review, or use none. If every finding is invalid, use # Findings withdrawn and Findings addressed: 0. If blocked, use # Fixes blocked and explain why in Summary. Do not include a Commit field. This is an ordinary folder; do not initialise Git, create commits, or push.
            """
        case .fix, .fixContinuation:
            format = """
            # Fixes committed
            Findings addressed: N
            Findings withdrawn: none or comma-separated review numbers
            Commit: `FULL_COMMIT_ID`

            ## Summary
            Brief description of changes.

            N is the number fixed. List invalid findings by their 1-based position in the review, or use none. If every finding is invalid, use # Findings withdrawn, Findings addressed: 0, and Commit: `none`. If blocked, use # Fixes blocked, Commit: `none`, and explain why in Summary.
            """
        }
        return """
        Apply this format only to your final response, after completing the work. Use Markdown in this structure:
        \(format)
        Keep fixed headings and labels; replace placeholders. No code fences or other level-one or level-two headings.
        """
    }

    static let extensionReloadInstructions = """
        If a browser extension cannot be reloaded automatically and you need the user to reload it, stop work and use this alternative final response instead of the review or fix report:
        # Extension reload required

        ## Summary
        Explain which browser and extension to reload, the manual steps, and why automatic reload failed.

        Review Loop will show these instructions and wait for the user to confirm the reload before continuing this same task. Preserve unfinished work; do not claim that review, verification, or fixes are complete. Use this report whenever manual extension reload is necessary, including during fix verification.
        """

    static func extensionReloadRequest(_ text: String?) throws -> String? {
        guard text?.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("# Extension reload required") == true else { return nil }
        let parts = try sections(text)
        guard parts.count == 2, lines(parts[0]) == ["# Extension reload required"] else {
            throw invalid("Use '# Extension reload required' followed by a single '## Summary' section.")
        }
        return try summaryBody(parts[1])
    }

    static func review(_ text: String?, priorityLimit: ReviewFinding.Priority?) throws -> ReviewReport {
        let sections = try sections(text)
        let header = lines(sections[0])
        guard header.count == 1,
              let outcome = ["# Review complete": ReviewReport.Outcome.reviewed, "# Review blocked": .blocked][header[0]] else {
            throw invalid("Expected only '# Review complete' or '# Review blocked' before '## Summary'. The dashboard counts finding sections automatically; omit the findings total.")
        }
        let summary = try summaryBody(sections[1])
        let findings = try sections.dropFirst(2).enumerated().map { index, section -> ReviewFinding in
            guard let newline = section.firstIndex(of: "\n") else {
                throw invalid("Finding \(index + 1) needs a title and a description.")
            }
            let titleLine = String(section[..<newline])
            let priority: ReviewFinding.Priority?
            let title: String
            if priorityLimit != nil {
                guard titleLine.count > 5, titleLine.hasPrefix("["),
                      titleLine.dropFirst(3).hasPrefix("] "),
                      let parsed = ReviewFinding.Priority(rawValue: String(titleLine.dropFirst().prefix(2))) else {
                    throw invalid("Finding \(index + 1) needs a [P0], [P1], [P2], or [P3] priority before its title.")
                }
                priority = parsed
                title = String(titleLine.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            } else {
                guard !titleLine.isEmpty, !titleLine.hasPrefix("[P0] "),
                      !titleLine.hasPrefix("[P1] "), !titleLine.hasPrefix("[P2] "),
                      !titleLine.hasPrefix("[P3] ") else {
                    throw invalid("Finding \(index + 1) needs a title without a priority label for this review type.")
                }
                priority = nil
                title = titleLine.trimmingCharacters(in: .whitespaces)
            }
            let body = String(section[section.index(after: newline)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !body.isEmpty else {
                throw invalid("Finding \(index + 1) needs a title and a description.")
            }
            return ReviewFinding(priority: priority, title: title, body: body)
        }
        return ReviewReport(outcome: outcome, findings: findings, summary: summary)
    }

    static func fix(_ text: String?, workspaceKind: ReviewWorkspaceKind = .git) throws -> FixReport {
        let sections = try sections(text)
        var fields = lines(sections[0])[...]
        let folder = workspaceKind == .folder
        let fixedHeading = folder ? "# Fixes applied" : "# Fixes committed"
        guard sections.count == 2 else { throw invalid("End the fix report with a single '## Summary' section.") }
        guard let heading = fields.popFirst(),
              let status = [fixedHeading: FixReport.Status.fixed,
                            "# Findings withdrawn": .withdrawn,
                            "# Fixes blocked": .blocked][heading] else {
            throw invalid("Use '\(fixedHeading)', '# Findings withdrawn', or '# Fixes blocked' as the status heading.")
        }
        guard let addressedLine = fields.popFirst(),
              let addressedCount = count(addressedLine, prefix: "Findings addressed: ") else {
            throw invalid("Set 'Findings addressed' to a non-negative whole number.")
        }
        if status == .fixed && addressedCount == 0 {
            throw invalid("Set 'Findings addressed' above zero for a successful fix.")
        }
        if status == .withdrawn && addressedCount != 0 {
            throw invalid("Set 'Findings addressed' to 0 when all findings were withdrawn.")
        }
        let withdrawnPrefix = "Findings withdrawn: "
        let withdrawnCorrection = "Set 'Findings withdrawn' to 'none' or a comma-separated list of distinct positive finding numbers."
        guard let withdrawnLine = fields.popFirst(), withdrawnLine.hasPrefix(withdrawnPrefix) else {
            throw invalid(withdrawnCorrection)
        }
        let withdrawnValue = String(withdrawnLine.dropFirst(withdrawnPrefix.count))
        let withdrawn: [Int]
        if withdrawnValue == "none" {
            withdrawn = []
        } else {
            withdrawn = try withdrawnValue.split(separator: ",", omittingEmptySubsequences: false).map { number in
                let trimmed = number.trimmingCharacters(in: .whitespaces)
                guard let value = decimalInteger(trimmed[...]), value > 0 else { throw invalid(withdrawnCorrection) }
                return value
            }
        }
        guard Set(withdrawn).count == withdrawn.count else { throw invalid(withdrawnCorrection) }
        if status == .withdrawn && withdrawn.isEmpty {
            throw invalid("List the withdrawn finding numbers when using '# Findings withdrawn'.")
        }
        var reportedCommit: String?
        if !folder {
            let commitPrefix = "Commit: `"
            let commitCorrection = status == .fixed
                ? "Set 'Commit' to the fix commit ID in backticks."
                : "Set 'Commit' to `none` for a blocked or withdrawn report."
            guard let commitLine = fields.popFirst(), commitLine.hasPrefix(commitPrefix), commitLine.hasSuffix("`") else {
                throw invalid(commitCorrection)
            }
            let value = String(commitLine.dropFirst(commitPrefix.count).dropLast())
            guard status == .fixed ? (!value.isEmpty && value != "none" && !value.contains("`")) : value == "none" else {
                throw invalid(commitCorrection)
            }
            if status == .fixed { reportedCommit = value }
        }
        guard fields.isEmpty else {
            throw invalid(folder ? "Remove extra fields before '## Summary'. Folder fix reports omit 'Commit'."
                                 : "Remove extra fields between 'Commit' and '## Summary'.")
        }
        return FixReport(status: status, addressedFindingCount: addressedCount, withdrawn: withdrawn,
                         reportedCommit: reportedCommit,
                         summary: try summaryBody(sections[1]))
    }

    private static func sections(_ text: String?) throws -> [String] {
        guard let text else { throw invalid("The completed turn has no final response.") }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            .replacing(#/\n {0,3}(#{1,2})[ \t]+/#) { "\n" + $0.output.1 + " " }
        guard !normalized.contains("```"), !normalized.contains("~~~"),
              !normalized.contains("\n# ") else {
            throw invalid("Use one level-one status heading and no code fences.")
        }
        let sections = normalized.components(separatedBy: "\n## ")
        guard sections.count >= 2 else { throw invalid("The report needs a '## Summary' section.") }
        return sections
    }

    private static func lines(_ text: String) -> [String] {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func count(_ text: String, prefix: String) -> Int? {
        guard text.hasPrefix(prefix) else { return nil }
        return decimalInteger(text.dropFirst(prefix.count))
    }

    private static func decimalInteger(_ value: Substring) -> Int? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(value)
    }

    private static func summaryBody(_ section: String) throws -> String {
        let lines = section.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard lines.first == "Summary" else {
            throw invalid("The first section must be '## Summary'.")
        }
        let body = lines.dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !body.isEmpty else { throw invalid("The '## Summary' section is empty.") }
        return body
    }

    private static func invalid(_ reason: String) -> ReviewLoopError {
        ReviewLoopError("Invalid review-loop report: \(reason) Ask the chat to return the corrected report, then Resume.")
    }
}
