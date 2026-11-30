import Foundation
import XCTest

@testable import CodexDashboard

enum CodexTestFixtures {
    static func makeRollout(
        lifecycleEvents: [String],
        finalResponseAtUnixSeconds: Int64,
        compactionAtUnixSeconds: Int64? = nil,
        finalResponseMessageSize: Int = 4,
        taskCompletionErrorCode: String? = nil,
        testCase: XCTestCase
    ) throws -> URL {
        let rolloutURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-dashboard-rollout-\(UUID().uuidString).jsonl")
        let timestampFormatter = ISO8601DateFormatter()
        timestampFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = timestampFormatter.string(
            from: Date(timeIntervalSince1970: TimeInterval(finalResponseAtUnixSeconds) + 0.487)
        )
        let finalResponse = try JSONSerialization.data(withJSONObject: [
            "timestamp": timestamp,
            "type": "event_msg",
            "payload": [
                "type": "agent_message",
                "phase": "final_answer",
                "message": String(repeating: "x", count: finalResponseMessageSize),
            ],
        ])
        let lifecycleLines = try lifecycleEvents.enumerated().map { index, event -> String in
            let eventTimestamp = timestampFormatter.string(
                from: Date(timeIntervalSince1970: TimeInterval(finalResponseAtUnixSeconds + Int64(index + 1)))
            )
            var payload: [String: Any] = ["type": event]
            if event == "task_complete", let taskCompletionErrorCode {
                payload["error"] = ["codex_error_info": taskCompletionErrorCode]
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "timestamp": eventTimestamp,
                "type": "event_msg",
                "payload": payload,
            ])
            return String(decoding: data, as: UTF8.self)
        }
        var lines = [String(decoding: finalResponse, as: UTF8.self)] + lifecycleLines
        if let compactionAtUnixSeconds {
            let compactionTimestamp = ISO8601DateFormatter().string(
                from: Date(timeIntervalSince1970: TimeInterval(compactionAtUnixSeconds))
            )
            let historicalFinalResponse = try JSONSerialization.jsonObject(with: finalResponse)
            let compaction = try JSONSerialization.data(withJSONObject: [
                "timestamp": compactionTimestamp,
                "type": "compacted",
                "replacement_history": [historicalFinalResponse],
            ])
            lines.append(String(decoding: compaction, as: UTF8.self))
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: rolloutURL)
        testCase.addTeardownBlock { try? FileManager.default.removeItem(at: rolloutURL) }
        return rolloutURL
    }

    static func makeDatabase(
        schema: String,
        rows: String = "",
        testCase: XCTestCase
    ) throws -> URL {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-dashboard-tests-\(UUID().uuidString).sqlite")
        let process = Process()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [databaseURL.path, schema + rows]
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(
                data: errors.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? "Unknown sqlite3 error"
            XCTFail("Could not create test database: \(message)")
            throw ThreadCatalogError.queryFailed(databaseURL, message)
        }
        testCase.addTeardownBlock { try? FileManager.default.removeItem(at: databaseURL) }
        return databaseURL
    }

    static func makeGlobalStateDatabase(readState: String? = nil, testCase: XCTestCase) throws -> URL {
        let schema = """
            CREATE TABLE settings (
                scope TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL,
                PRIMARY KEY (scope, key)
            ) WITHOUT ROWID;
            """
        let rows = readState.map {
            "INSERT INTO settings VALUES ('global', 'electron-thread-read-state-v1', '\($0.replacingOccurrences(of: "'", with: "''"))');"
        } ?? ""
        return try makeDatabase(schema: schema, rows: rows, testCase: testCase)
    }

    static func makeStateDatabase(
        now: Int64,
        additionalThreadCount: Int = 0,
        runningWorkspacePath: String = "/tmp/running",
        runningLifecycleEvents: [String] = ["task_complete", "task_started"],
        runningFinalResponseAtUnixSeconds: Int64? = nil,
        runningCompactionAtUnixSeconds: Int64? = nil,
        runningFinalResponseMessageSize: Int = 4,
        runningTaskCompletionErrorCode: String? = nil,
        testCase: XCTestCase
    ) throws -> URL {
        let runningRollout = try makeRollout(
            lifecycleEvents: runningLifecycleEvents,
            finalResponseAtUnixSeconds: runningFinalResponseAtUnixSeconds ?? now - 300,
            compactionAtUnixSeconds: runningCompactionAtUnixSeconds,
            finalResponseMessageSize: runningFinalResponseMessageSize,
            taskCompletionErrorCode: runningTaskCompletionErrorCode,
            testCase: testCase
        )
        let completedRollout = try makeRollout(
            lifecycleEvents: ["task_started", "task_complete"],
            finalResponseAtUnixSeconds: now - 600,
            testCase: testCase
        )
        let idleRollout = try makeRollout(
            lifecycleEvents: ["task_started", "task_complete"],
            finalResponseAtUnixSeconds: now - 7_200,
            testCase: testCase
        )
        let escapedRunningRollout = runningRollout.path.replacingOccurrences(of: "'", with: "''")
        let escapedCompletedRollout = completedRollout.path.replacingOccurrences(of: "'", with: "''")
        let escapedIdleRollout = idleRollout.path.replacingOccurrences(of: "'", with: "''")
        let escapedRunningWorkspacePath = runningWorkspacePath.replacingOccurrences(of: "'", with: "''")
        let additionalRows = (0..<additionalThreadCount).map { index in
            "INSERT INTO threads VALUES ('extra-\(index)', '\(escapedCompletedRollout)', NULL, 'Extra thread \(index)', "
                + "'Extra preview', '/tmp/extra-\(index)', \(now - Int64(index + 1)), "
                + "\(now - Int64(index + 1)), 0, NULL, 0, \((now - Int64(index + 1)) * 1000));"
        }.joined(separator: "\n")

        return try makeDatabase(
            schema: """
            CREATE TABLE threads (
              id TEXT PRIMARY KEY,
              rollout_path TEXT NOT NULL,
              name TEXT,
              title TEXT NOT NULL,
              preview TEXT NOT NULL DEFAULT '',
              cwd TEXT NOT NULL,
              updated_at INTEGER NOT NULL,
              created_at INTEGER NOT NULL,
              is_pinned INTEGER NOT NULL DEFAULT 0,
              model TEXT,
              archived INTEGER NOT NULL DEFAULT 0,
              recency_at_ms INTEGER NOT NULL DEFAULT 0
            );
            """,
            rows: """
            INSERT INTO threads VALUES
              ('running', '\(escapedRunningRollout)', NULL, 'Running thread', 'Running preview', '\(escapedRunningWorkspacePath)', \(now - 30), \(now - 300), 1, 'test-model', 0, \((now - 30) * 1000)),
              ('updated', '\(escapedCompletedRollout)', 'Renamed thread', 'Old title', 'Updated preview', '/tmp/updated', \(now - 600), \(now - 900), 0, NULL, 0, \((now - 600) * 1000)),
              ('idle', '\(escapedIdleRollout)', NULL, 'Idle thread', 'Idle preview', '/tmp/idle', \(now - 7200), \(now - 9000), 0, NULL, 0, \((now - 7200) * 1000)),
              ('empty', '\(escapedCompletedRollout)', NULL, 'Empty thread', '', '/tmp/empty', \(now), \(now), 0, NULL, 0, \(now * 1000)),
              ('archived', '\(escapedCompletedRollout)', NULL, 'Archived thread', 'Archived preview', '/tmp/archived', \(now), \(now), 0, NULL, 1, \(now * 1000));
            \(additionalRows)
            ALTER TABLE threads ADD COLUMN project_id TEXT;
            ALTER TABLE threads ADD COLUMN thread_source TEXT;
            CREATE TABLE projects (id TEXT PRIMARY KEY, name TEXT NOT NULL, position INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE project_roots (project_id TEXT NOT NULL, path TEXT NOT NULL, position INTEGER NOT NULL DEFAULT 0);
            INSERT INTO projects (id, name) SELECT DISTINCT cwd, 'Project' FROM threads;
            UPDATE projects SET name = 'running' WHERE id = '/tmp/running';
            INSERT INTO project_roots (project_id, path) SELECT id, id FROM projects;
            """,
            testCase: testCase
        )
    }

}
