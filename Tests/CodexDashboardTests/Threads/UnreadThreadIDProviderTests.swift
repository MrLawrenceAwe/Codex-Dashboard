import Foundation
import SQLite3
import XCTest

@testable import CodexDashboard

final class UnreadThreadIDProviderTests: XCTestCase {
    func testUnreadStateUsesOnlyTheCurrentExecutionHost() throws {
        let nativeKey = CodexUnreadThreadIDProvider.localExecutionHostKey()
        let websocketKey = CodexUnreadThreadIDProvider.localExecutionHostKey(websocketURL: "ws://127.0.0.1:4500")
        XCTAssertEqual(nativeKey, "local:092af2cb59bdd804c6f7f1cd1d85464b682974e43cd517397d25510024034d1c")
        XCTAssertEqual(websocketKey, "local:52949e8f3f5cc245e7f8a2088838f327fb35569f0e4c967160746a00aa6508f0")

        let state = """
            {"unreadByIdentity":{"identity":{
                "\(nativeKey)":["current-unread"], "\(websocketKey)":["other-unread"],
                "local":["legacy-chat"], "remote:host":["remote-chat"]
            }}}
            """
        let url = try CodexTestFixtures.makeGlobalStateDatabase(readState: state, testCase: self)
        let readState = try XCTUnwrap(CodexUnreadThreadIDProvider.readState(at: url))
        XCTAssertEqual(readState.unreadThreadIDs(for: "identity", executionHostKey: nativeKey), ["current-unread"])
        XCTAssertEqual(readState.unreadThreadIDs(for: "identity", executionHostKey: websocketKey), ["other-unread"])
    }

    func testUnreadStateFollowsAccountSwitchWithoutDatabaseChange() async throws {
        let state = """
            {"unreadByIdentity":{
                "first":{"\(CodexUnreadThreadIDProvider.localExecutionHostKey())":["old-unread"]},
                "second":{"remote:host":["remote-unread"]}
            }}
            """
        let url = try CodexTestFixtures.makeGlobalStateDatabase(readState: state, testCase: self)
        let identityURL = url.appendingPathExtension("identity")
        addTeardownBlock { try? FileManager.default.removeItem(at: identityURL) }
        try Data("first".utf8).write(to: identityURL)
        let provider = CodexUnreadThreadIDProvider(databaseURL: url, identityKeyLoader: {
            try String(contentsOf: identityURL, encoding: .utf8)
        })
        let first = try await provider.loadUnreadThreadIDs()
        XCTAssertEqual(first, ["old-unread"])
        try Data("second".utf8).write(to: identityURL)
        let second = try await provider.loadUnreadThreadIDs()
        XCTAssertEqual(second, [])
    }

    func testIdentityKeyMatchesCodexPrincipalHash() throws {
        let claims = Data(#"{"https://api.openai.com/auth":{"chatgpt_account_id":"account-one","chatgpt_user_id":"user-one"}}"#.utf8)
        let payload = claims.base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let credential = try JSONSerialization.data(withJSONObject: [
            "tokens": ["access_token": "header.\(payload).signature"],
        ])
        XCTAssertEqual(try CodexUnreadThreadIDProvider.identityKey(from: credential),
                       "9125e93f0b5dcba925ea6b5b25b5b0bd4b4e4a9f4d6ea9400e4a209fe72c07a9")
        XCTAssertNil(try CodexUnreadThreadIDProvider.identityKey(from: Data("{}".utf8)))
    }

    func testReportsInvalidGlobalState() async throws {
        let url = try CodexTestFixtures.makeGlobalStateDatabase(readState: "not-json", testCase: self)
        do {
            _ = try await CodexUnreadThreadIDProvider(databaseURL: url, identityKeyLoader: { "identity" })
                .loadUnreadThreadIDs()
            XCTFail("Expected invalid global state to be reported")
        } catch UnreadThreadIDError.invalidState(let invalidURL) {
            XCTAssertEqual(invalidURL, url)
        }
    }

    func testReadsCommittedUnreadChangesFromWriteAheadLog() async throws {
        let key = CodexUnreadThreadIDProvider.localExecutionHostKey()
        let state = #"{"unreadByIdentity":{"identity":{"\#(key)":["automation-chat"]}}}"#
        let url = try CodexTestFixtures.makeGlobalStateDatabase(readState: state, testCase: self)
        let provider = CodexUnreadThreadIDProvider(databaseURL: url, identityKeyLoader: { "identity" })

        let initial = try await provider.loadUnreadThreadIDs()
        XCTAssertEqual(initial, ["automation-chat"])

        var writer: OpaquePointer?
        defer { sqlite3_close(writer) }
        let openResult = sqlite3_open_v2(url.path, &writer, SQLITE_OPEN_READWRITE, nil)
        XCTAssertEqual(openResult, SQLITE_OK)
        let databaseBeforeUpdate = try Data(contentsOf: url)
        let updatedState = #"{"unreadByIdentity":{"identity":{"\#(key)":[]}}}"#
        let sql = """
            PRAGMA journal_mode=WAL;
            UPDATE settings SET value = '\(updatedState)'
            WHERE scope = 'global' AND key = 'electron-thread-read-state-v1';
            """
        XCTAssertEqual(sqlite3_exec(writer, sql, nil, nil, nil), SQLITE_OK)
        // Allow the journal-mode header to change, while the unread data stays in the WAL.
        XCTAssertEqual(try Data(contentsOf: url).dropFirst(100), databaseBeforeUpdate.dropFirst(100))
        let updated = try await provider.loadUnreadThreadIDs()
        XCTAssertEqual(updated, [])
    }
}
