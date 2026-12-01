import CryptoKit
import Foundation
import SQLite3

protocol UnreadThreadIDProviding: Sendable {
    func loadUnreadThreadIDs() async throws -> Set<String>
}

enum UnreadThreadIDError: LocalizedError {
    case missingState(URL)
    case invalidState(URL)

    var errorDescription: String? {
        switch self {
        case .missingState(let stateURL):
            "The Codex global state is missing: \(stateURL.path)"
        case .invalidState(let stateURL):
            "Codex returned unreadable global state from \(stateURL.path)."
        }
    }
}

actor CodexUnreadThreadIDProvider: UnreadThreadIDProviding {
    struct ThreadReadState: Decodable {
        let unreadByIdentity: [String: [String: [String]]]

        func unreadThreadIDs(for identityKey: String, executionHostKey: String) -> Set<String> {
            // Local transports retain independent state even when they share thread storage.
            Set(unreadByIdentity[identityKey]?[executionHostKey] ?? [])
        }
    }

    private let databaseURL: URL
    private let executionHostKey: String
    private let identityKeyLoader: @Sendable () throws -> String?

    init(
        databaseURL: URL = CodexConfiguration.globalStateDatabaseURL,
        executionHostKey: String = CodexUnreadThreadIDProvider.localExecutionHostKey(),
        identityKeyLoader: @escaping @Sendable () throws -> String? = {
            guard FileManager.default.fileExists(atPath: CodexConfiguration.authenticationURL.path)
            else { return nil }
            return try CodexUnreadThreadIDProvider.identityKey(from: Data(contentsOf: CodexConfiguration.authenticationURL))
        }
    ) {
        self.databaseURL = databaseURL
        self.executionHostKey = executionHostKey
        self.identityKeyLoader = identityKeyLoader
    }

    func loadUnreadThreadIDs() throws -> Set<String> {
        let identityKey = try identityKeyLoader()
        let state = try Self.readState(at: databaseURL)
        guard let identityKey, let state else { return [] }
        return state.unreadThreadIDs(for: identityKey, executionHostKey: executionHostKey)
    }

    // A missing settings row is normal before Codex records any read state.
    static func readState(at databaseURL: URL) throws -> ThreadReadState? {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw UnreadThreadIDError.missingState(databaseURL)
        }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw UnreadThreadIDError.invalidState(databaseURL)
        }
        sqlite3_busy_timeout(database, 500)

        let query = "SELECT value FROM settings WHERE scope = 'global' AND key = 'electron-thread-read-state-v1'"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else {
            throw UnreadThreadIDError.invalidState(databaseURL)
        }
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW, let bytes = sqlite3_column_text(statement, 0) else {
            throw UnreadThreadIDError.invalidState(databaseURL)
        }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        guard let state = try? JSONDecoder().decode(ThreadReadState.self, from: data) else {
            throw UnreadThreadIDError.invalidState(databaseURL)
        }
        return state
    }

    // Codex hashes JSON [kind, hostId, websocketURL] for a local execution host.
    // A normal native app-server has no websocket URL.
    static func localExecutionHostKey(websocketURL: String? = nil) -> String {
        let components: [Any] = ["local", "local", websocketURL as Any? ?? NSNull()]
        let data = try! JSONSerialization.data(withJSONObject: components, options: [.withoutEscapingSlashes])
        return "local:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // Codex keys read state by SHA-256 of JSON [kind, accountId, userId].
    // Decode only the claims needed for that key; credentials never leave this process.
    static func identityKey(from credential: Data) throws -> String? {
        guard let root = try JSONSerialization.jsonObject(with: credential) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let token = tokens["access_token"] as? String
        else { return nil }
        guard let claims = try JWTClaimsDecoder.decodeUnverifiedClaims(token),
              let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              let accountID = auth["chatgpt_account_id"] as? String,
              let userID = auth["chatgpt_user_id"] as? String,
              !accountID.isEmpty, !userID.isEmpty
        else { return nil }
        let identity = try JSONSerialization.data(
            withJSONObject: ["chatgpt", accountID, userID], options: [.withoutEscapingSlashes]
        )
        return SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
    }
}
