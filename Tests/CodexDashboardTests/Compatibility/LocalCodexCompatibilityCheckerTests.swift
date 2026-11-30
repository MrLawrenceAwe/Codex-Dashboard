import Foundation
import XCTest

@testable import CodexDashboard

final class LocalCodexCompatibilityCheckerTests: XCTestCase {
    func testFreshProfileDoesNotTreatMissingUnreadMarkersAsDrift() async throws {
        let database = try CodexTestFixtures.makeDatabase(
            schema: "CREATE TABLE threads (id TEXT, rollout_path TEXT, recency_at_ms INTEGER);", testCase: self)
        let global = try CodexTestFixtures.makeGlobalStateDatabase(testCase: self)
        let checker = LocalCodexCompatibilityChecker(applicationURL: URL(fileURLWithPath: "/missing/Codex.app"),
                                                     stateDatabaseURL: database, globalStateDatabaseURL: global)
        let checks = await checker.checkLocalContracts()
        XCTAssertEqual(status("unread-state", in: checks), .pending)
        XCTAssertEqual(status("rollout-events", in: checks), .pending)
        XCTAssertNil(try CodexUnreadThreadIDProvider.readState(at: global, identityKey: "new-account"))
    }

    func testLiveLocalContractsWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["CODEX_DASHBOARD_LIVE_TEST"] == "1" else {
            throw XCTSkip("Set CODEX_DASHBOARD_LIVE_TEST=1 to inspect local Codex contracts.")
        }

        let checks = await LocalCodexCompatibilityChecker().checkLocalContracts()

        XCTAssertFalse(
            checks.contains { $0.status == .incompatible },
            checks.map { "\($0.title): \($0.detail)" }.joined(separator: "\n")
        )
    }

    func testRecognizesCurrentLocalStorageContracts() async throws {
        let databaseURL = try CodexTestFixtures.makeStateDatabase(
            now: Int64(Date().timeIntervalSince1970),
            testCase: self
        )
        let globalStateDatabaseURL = try CodexTestFixtures.makeGlobalStateDatabase(
            readState: #"{"unreadByIdentity":{"identity":{"local:one":["thread-1"]}}}"#, testCase: self
        )
        let checker = LocalCodexCompatibilityChecker(
            applicationURL: URL(fileURLWithPath: "/missing/Codex.app"),
            stateDatabaseURL: databaseURL,
            globalStateDatabaseURL: globalStateDatabaseURL
        )

        let checks = await checker.checkLocalContracts()

        XCTAssertEqual(status("thread-database", in: checks), .compatible)
        XCTAssertEqual(status("unread-state", in: checks), .compatible)
        XCTAssertEqual(status("rollout-events", in: checks), .compatible)
    }

    func testReportsSchemaAndUnreadStateDriftIndependently() async throws {
        let databaseURL = try CodexTestFixtures.makeDatabase(
            schema: "CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, recency_at_ms INTEGER NOT NULL);",
            testCase: self
        )
        let globalStateDatabaseURL = try CodexTestFixtures.makeGlobalStateDatabase(readState: "{}", testCase: self)
        let checker = LocalCodexCompatibilityChecker(
            applicationURL: URL(fileURLWithPath: "/missing/Codex.app"),
            stateDatabaseURL: databaseURL,
            globalStateDatabaseURL: globalStateDatabaseURL
        )

        let checks = await checker.checkLocalContracts()

        XCTAssertEqual(status("thread-database", in: checks), .incompatible)
        XCTAssertEqual(status("unread-state", in: checks), .warning)
        XCTAssertEqual(status("rollout-events", in: checks), .pending)
    }

    func testDatabaseInspectionFailureIsNonBlocking() async throws {
        let invalidDatabaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-dashboard-invalid-database-\(UUID().uuidString).sqlite")
        try Data("not a sqlite database".utf8).write(to: invalidDatabaseURL)
        addTeardownBlock { try? FileManager.default.removeItem(at: invalidDatabaseURL) }
        let checker = LocalCodexCompatibilityChecker(
            applicationURL: URL(fileURLWithPath: "/missing/Codex.app"),
            stateDatabaseURL: invalidDatabaseURL,
            globalStateDatabaseURL: URL(fileURLWithPath: "/missing/global-state.sqlite")
        )

        let checks = await checker.checkLocalContracts()

        XCTAssertEqual(status("thread-database", in: checks), .unavailable)
    }

    func testRejectsUnreadArraysThatProductionDecoderCannotRead() async throws {
        let globalStateDatabaseURL = try CodexTestFixtures.makeGlobalStateDatabase(
            readState: #"{"unreadByIdentity":{"identity":{"local:one":[42]}}}"#, testCase: self
        )
        let checker = LocalCodexCompatibilityChecker(
            applicationURL: URL(fileURLWithPath: "/missing/Codex.app"),
            stateDatabaseURL: URL(fileURLWithPath: "/missing/state.sqlite"),
            globalStateDatabaseURL: globalStateDatabaseURL
        )

        let checks = await checker.checkLocalContracts()

        XCTAssertEqual(status("unread-state", in: checks), .warning)
    }

    func testReportSeparatesBlockingAndNonBlockingResults() {
        let report = CompatibilityReport(checks: [
            CompatibilityCheck(id: "one", title: "One", status: .incompatible, detail: "Broken"),
            CompatibilityCheck(id: "two", title: "Two", status: .warning, detail: "Changed"),
            CompatibilityCheck(id: "three", title: "Three", status: .unavailable, detail: "Closed"),
        ])

        XCTAssertEqual(report.blockingCount, 1)
        XCTAssertEqual(report.nonBlockingAttentionCount, 2)
        XCTAssertEqual(report.summary, "1 incompatible \u{00b7} 2 need attention")
    }

    func testReportDoesNotClaimCompatibilityWithoutCompleteChecks() {
        let unavailable = CompatibilityCheck(id: "renderer", title: "Renderer", status: .unavailable, detail: "Closed")
        let warning = CompatibilityCheck(id: "storage", title: "Storage", status: .warning, detail: "Not verified")
        let compatible = CompatibilityCheck(id: "catalog", title: "Catalog", status: .compatible, detail: "Verified")
        for checks in [[unavailable], [unavailable, compatible], [unavailable, warning]] {
            let report = CompatibilityReport(checks: checks)
            XCTAssertTrue(report.summary.hasPrefix("Compatibility checks incomplete"))
            XCTAssertTrue(report.summary.contains("1 unavailable"))
            XCTAssertFalse(report.summary.contains("not checked"))
            XCTAssertFalse(report.summary.contains("compatible"))
        }
        XCTAssertEqual(CompatibilityReport(checks: [warning]).summary,
                       "Compatibility checks need attention · 1 warning")
        XCTAssertEqual(CompatibilityStatus.unavailable.label, "Unavailable")
        XCTAssertEqual(CompatibilityReport(checks: []).summary, "Compatibility not checked")
        XCTAssertEqual(CompatibilityReport(checks: [compatible]).summary, "All checked contracts are compatible")
    }

    private func status(
        _ id: String,
        in checks: [CompatibilityCheck]
    ) -> CompatibilityStatus? {
        checks.first { $0.id == id }?.status
    }
}
