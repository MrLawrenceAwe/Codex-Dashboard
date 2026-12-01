import Foundation

enum AccountDocumentMigration {
    struct Result {
        let document: SavedAccountsDocument
        let requiresNameFallback: Bool
        let requiresIdentitySynchronization: Bool
        let requiresRewrite: Bool
    }

    static func decode(
        _ data: Data,
        version: Int
    ) throws -> Result {
        switch version {
        case SavedAccountsDocument.currentVersion:
            return Result(
                document: try JSONDecoder().decode(SavedAccountsDocument.self, from: data),
                requiresNameFallback: false,
                requiresIdentitySynchronization: false,
                requiresRewrite: false
            )
        case 5, 6:
            var document = try JSONDecoder().decode(SavedAccountsDocument.self, from: data)
            document.version = SavedAccountsDocument.currentVersion
            return Result(
                document: document,
                requiresNameFallback: false,
                requiresIdentitySynchronization: version == 5,
                requiresRewrite: true
            )
        case 4:
            return Result(
                document: try currentDocument(from: data),
                requiresNameFallback: false,
                requiresIdentitySynchronization: false,
                requiresRewrite: true
            )
        case 3:
            return Result(
                document: try currentDocument(from: data),
                requiresNameFallback: false,
                requiresIdentitySynchronization: true,
                requiresRewrite: true
            )
        case 1, 2:
            return Result(
                document: try currentDocument(from: data),
                requiresNameFallback: true,
                requiresIdentitySynchronization: true,
                requiresRewrite: true
            )
        default:
            throw CodexAccountError.unsupportedMetadataVersion(version)
        }
    }

    private static func currentDocument(from data: Data) throws -> SavedAccountsDocument {
        let legacy = try JSONDecoder().decode(LegacySavedAccountsDocument.self, from: data)
        return SavedAccountsDocument(
            accounts: legacy.accounts.map { account in
                SavedAccount(
                    id: account.id,
                    name: account.name,
                    createdAt: account.createdAt,
                    lastUsedAt: account.lastUsedAt,
                    codexAccountID: account.codexAccountID
                )
            }
        )
    }
}

private struct LegacySavedAccount: Decodable {
    let id: UUID
    let name: String
    let createdAt: Date
    let lastUsedAt: Date
    let codexAccountID: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, createdAt, lastUsedAt
        case codexAccountID = "accountIdentifier"
    }
}

private struct LegacySavedAccountsDocument: Decodable {
    let accounts: [LegacySavedAccount]

    private enum CodingKeys: String, CodingKey {
        case accounts = "profiles"
    }
}
