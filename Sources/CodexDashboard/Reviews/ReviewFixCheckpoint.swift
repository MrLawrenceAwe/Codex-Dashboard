import Foundation

/// Validates a completed fix report without changing loop state or publishing commits.
enum ReviewFixCheckpoint {
    struct CountMismatch: LocalizedError {
        let accounted: Int
        let expected: Int

        var summary: String { "Reported total: \(accounted). Expected total: \(expected)." }
        var errorDescription: String? { "Fix checkpoint failed. \(summary)" }
    }

    static func validateCorrection(_ workspace: ReviewWorkspaceState, expectedRevision: String?) throws {
        if let expectedRevision, workspace.revision != expectedRevision {
            throw ReviewLoopError("The workspace changed during the read-only fix report correction. Inspect the changes and the report before resuming.")
        }
    }

    static func validateFindings(
        _ fixReport: ReviewReportContract.FixReport,
        against review: ReviewReport,
        priorityLimit: ReviewFinding.Priority?
    ) throws {
        let findings = review.numberedFindings(upTo: priorityLimit)
        let acceptedNumbers = Set(findings.map(\.number))
        guard fixReport.withdrawn.allSatisfy({ acceptedNumbers.contains($0) }) else {
            throw ReviewLoopError("Fix checkpoint failed: the fix report withdrew findings outside the review scope.")
        }
        let (accountedCount, overflow) = fixReport.addressedFindingCount.addingReportingOverflow(fixReport.withdrawn.count)
        guard !overflow else { throw ReviewLoopError("Fix checkpoint failed: the fix report count is too large.") }
        guard accountedCount == findings.count else {
            throw CountMismatch(accounted: accountedCount, expected: findings.count)
        }
    }

    @MainActor
    static func validateCommit(
        _ reportedCommit: String, requiresFixCommit: Bool, baseRevision: String,
        workspace: ReviewWorkspaceState, at path: String, using driver: any ReviewLoopDriving
    ) async throws {
        if requiresFixCommit {
            guard reportedCommit != baseRevision else {
                throw ReviewLoopError("Commit checkpoint failed: no new fix commit was created.")
            }
            guard try await driver.isAncestor(baseRevision, of: reportedCommit, at: path) else {
                throw ReviewLoopError("Commit checkpoint failed: the fix commit is not a descendant of the starting commit.")
            }
        }
        if workspace.revision != reportedCommit {
            guard requiresFixCommit,
                  try await driver.isAncestor(reportedCommit, of: workspace.revision, at: path) else {
                throw ReviewLoopError("Commit checkpoint failed: the current branch no longer contains the reported fix commit. Restore its history or inspect the changes in the review chat before resuming.")
            }
        }
    }
}
