import Foundation

final class SavedAccountDocumentStore: @unchecked Sendable {
    private let metadataURL: URL
    private let vault: any AccountCredentialVault
    private let fileManager: FileManager

    init(
        metadataURL: URL,
        vault: any AccountCredentialVault,
        fileManager: FileManager
    ) {
        self.metadataURL = metadataURL
        self.vault = vault
        self.fileManager = fileManager
    }

    func load(activeIdentity: @autoclosure () -> AccountIdentity?) throws -> SavedAccountsDocument {
        guard fileManager.fileExists(atPath: metadataURL.path) else {
            return SavedAccountsDocument()
        }
        let data = try Data(contentsOf: metadataURL)
        let storedVersion = (try? JSONSerialization.jsonObject(with: data))
            .flatMap { $0 as? [String: Any] }?["version"] as? Int
        let migration = try AccountDocumentMigration.decode(data, version: storedVersion ?? 0)
        guard migration.requiresRewrite else { return migration.document }
        var document = migration.document
        if migration.requiresIdentitySynchronization {
            synchronizeSavedAccountIdentities(in: &document)
        }
        if migration.requiresNameFallback, let identity = activeIdentity() {
            backfillLegacyAccountIdentifier(in: &document, identity: identity)
        }
        try save(document)
        return document
    }

    private func synchronizeSavedAccountIdentities(in document: inout SavedAccountsDocument) {
        for index in document.accounts.indices {
            guard
                let credential = try? vault.credentialWithoutUserInteraction(
                    for: document.accounts[index].id
                ),
                let identity = AccountIdentityDecoder.identity(in: credential)
            else { continue }
            document.accounts[index].name = identity.accountName
            document.accounts[index].codexAccountID = identity.identifier
        }
    }

    func save(_ document: SavedAccountsDocument) throws {
        try fileManager.createDirectory(
            at: metadataURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(document).write(to: metadataURL, options: [.atomic])
    }

    private func backfillLegacyAccountIdentifier(in document: inout SavedAccountsDocument, identity: AccountIdentity) {
        guard let displayName = identity.displayName,
              !document.accounts.contains(where: { $0.codexAccountID == identity.identifier }) else { return }
        let candidates = document.accounts.indices.filter {
            document.accounts[$0].codexAccountID == nil
                && AccountIdentityDecoder.accountName(document.accounts[$0].name, matches: displayName)
        }
        if candidates.count == 1, let index = candidates.first {
            document.accounts[index].codexAccountID = identity.identifier
        }
    }
}
