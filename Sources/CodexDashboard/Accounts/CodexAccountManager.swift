import Foundation

struct AccountTransition: Sendable {
    fileprivate let previousCredential: Data?
    fileprivate let previousDocument: SavedAccountsDocument?
}

final class CodexAccountManager: @unchecked Sendable {
    private let vault: any AccountCredentialVault
    private let activeCredentialFile: ActiveCodexCredentialFile
    private let documentStore: SavedAccountDocumentStore
    private let now: () -> Date
    // All per-window managers share the saved-account registry and vault. Serialize
    // whole transactions across managers, not just calls within one window.
    private static let registryLock = NSLock()
    private var lock: NSLock { Self.registryLock }
    let usageCacheStore: any UsageCaching

    init(
        metadataURL: URL = CodexConfiguration.accountMetadataURL,
        authenticationURL: URL = CodexConfiguration.authenticationURL,
        vault: any AccountCredentialVault = KeychainAccountCredentialVault(),
        fileManager: FileManager = .default,
        usageCacheStore: (any UsageCaching)? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.vault = vault
        let activeCredentialFile = ActiveCodexCredentialFile(
            url: authenticationURL,
            fileManager: fileManager
        )
        self.activeCredentialFile = activeCredentialFile
        documentStore = SavedAccountDocumentStore(
            metadataURL: metadataURL,
            vault: vault,
            fileManager: fileManager
        )
        self.usageCacheStore = usageCacheStore ?? AccountUsageFileCache(
            cacheURL: metadataURL.deletingLastPathComponent()
                .appendingPathComponent("account-usage.json"),
            fileManager: fileManager
        )
        self.now = now
    }

    func loadState() throws -> SavedAccountState {
        try lock.withLock {
            let identity = try activeCredentialFile.read().flatMap(AccountIdentityDecoder.identity(in:))
            let document = try documentStore.load(activeIdentity: identity)
            return SavedAccountState(
                document: document,
                activeAccountID: identity.flatMap { active in
                    document.accounts.first { $0.codexAccountID == active.identifier }?.id
                },
                activeAccountIdentifier: identity?.identifier
            )
        }
    }

    private func loadDocument() throws -> SavedAccountsDocument {
        try documentStore.load(activeIdentity: (try? activeCredentialFile.read()).flatMap(AccountIdentityDecoder.identity(in:)))
    }

    func savedCredential(
        for accountID: UUID,
        interactionAllowed: Bool
    ) throws -> Data {
        try lock.withLock {
            let document = try loadDocument()
            guard let account = document.accounts.first(where: { $0.id == accountID }) else {
                throw CodexAccountError.accountNotFound
            }
            let credential = try interactionAllowed
                ? vault.credential(for: accountID)
                : vault.credentialWithoutUserInteraction(for: accountID)
            guard let credential else {
                throw CodexAccountError.missingCredential(account.name)
            }
            return credential
        }
    }

    func updateSavedCredential(
        _ credential: Data,
        for accountID: UUID,
        interactionAllowed: Bool
    ) throws {
        try lock.withLock {
            let document = try loadDocument()
            guard let account = document.accounts.first(where: { $0.id == accountID }) else {
                throw CodexAccountError.accountNotFound
            }
            guard
                let expectedIdentifier = account.codexAccountID,
                let returnedIdentifier = AccountIdentityDecoder.identity(in: credential)?.identifier,
                returnedIdentifier == expectedIdentifier
            else {
                throw CodexAccountError.credentialAccountMismatch
            }
            if interactionAllowed {
                try vault.store(credential, for: accountID)
            } else {
                try vault.storeWithoutUserInteraction(credential, for: accountID)
            }
        }
    }

    @discardableResult
    func saveCurrentAccount() throws -> SavedAccount {
        try lock.withLock {
            guard let credential = try activeCredentialFile.read() else {
                throw CodexAccountError.noActiveCredential
            }
            guard let identity = AccountIdentityDecoder.identity(in: credential) else {
                throw CodexAccountError.accountIdentityUnavailable
            }
            var document = try documentStore.load(activeIdentity: identity)
            let timestamp = now()
            let account: SavedAccount
            if
                let index = document.accounts.firstIndex(where: {
                    $0.codexAccountID == identity.identifier
                })
            {
                document.accounts[index].name = identity.accountName
                document.accounts[index].lastUsedAt = timestamp
                document.accounts[index].codexAccountID = identity.identifier
                account = document.accounts[index]
            } else {
                account = SavedAccount(
                    id: UUID(),
                    name: identity.accountName,
                    createdAt: timestamp,
                    lastUsedAt: timestamp,
                    codexAccountID: identity.identifier
                )
                document.accounts.append(account)
            }
            try vault.store(credential, for: account.id)
            try documentStore.save(document)
            return account
        }
    }

    func activate(accountID: UUID, expectedAccountIdentifier: String? = nil) throws -> AccountTransition {
        try lock.withLock {
            var document = try loadDocument()
            guard let index = document.accounts.firstIndex(where: { $0.id == accountID }) else {
                throw CodexAccountError.accountNotFound
            }
            guard let targetCredential = try vault.credential(for: accountID) else {
                throw CodexAccountError.missingCredential(document.accounts[index].name)
            }
            let targetIdentifier = AccountIdentityDecoder.identity(in: targetCredential)?.identifier
            if let expectedAccountIdentifier, targetIdentifier != expectedAccountIdentifier {
                throw CodexAccountError.credentialAccountMismatch
            }
            let previousCredential = try activeCredentialFile.read()
            let previousIdentity = previousCredential.flatMap(AccountIdentityDecoder.identity(in:))
            let transaction = AccountTransition(
                previousCredential: previousCredential, previousDocument: document
            )
            do {
                try saveActiveCredentialIfKnown(previousCredential, identity: previousIdentity, in: document)
                try activeCredentialFile.write(targetCredential)
                document.accounts[index].lastUsedAt = now()
                document.accounts[index].codexAccountID = targetIdentifier
                try documentStore.save(document)
                return transaction
            } catch {
                try recover(transaction, after: error)
                throw error
            }
        }
    }

    func prepareForSignIn() throws -> AccountTransition {
        try lock.withLock {
            let previousCredential = try activeCredentialFile.read()
            let identity = previousCredential.flatMap(AccountIdentityDecoder.identity(in:))
            let document = try documentStore.load(activeIdentity: identity)
            let transaction = AccountTransition(previousCredential: previousCredential, previousDocument: nil)
            do {
                try saveActiveCredentialIfKnown(previousCredential, identity: identity, in: document)
                try activeCredentialFile.remove()
                return transaction
            } catch {
                try recover(transaction, after: error)
                throw error
            }
        }
    }

    func rollback(_ transaction: AccountTransition) throws {
        try lock.withLock {
            let currentCredential = try activeCredentialFile.read()
            let currentDocument = try transaction.previousDocument.map { _ in try loadDocument() }
            do {
                try activeCredentialFile.restore(transaction.previousCredential)
                if let previousDocument = transaction.previousDocument { try documentStore.save(previousDocument) }
            } catch {
                let rollbackError = error
                do {
                    try activeCredentialFile.restore(currentCredential)
                    if let currentDocument { try documentStore.save(currentDocument) }
                } catch {
                    throw CodexAccountError.recoveryFailed(
                        "Rollback failed: \(rollbackError.localizedDescription) "
                            + "Restoring the switched state also failed: \(error.localizedDescription)"
                    )
                }
                throw rollbackError
            }
        }
    }

    func removeSavedAccount(_ accountID: UUID) throws {
        try lock.withLock {
            var document = try loadDocument()
            let previousDocument = document
            document.accounts.removeAll { $0.id == accountID }
            try documentStore.save(document)
            do {
                try vault.deleteCredential(for: accountID)
            } catch {
                let deletionError = error
                do {
                    try documentStore.save(previousDocument)
                } catch {
                    throw CodexAccountError.recoveryFailed(
                        "Deleting the Keychain credential failed: \(deletionError.localizedDescription) "
                            + "Restoring the saved account list also failed: \(error.localizedDescription)"
                    )
                }
                throw deletionError
            }
        }
    }

    private func saveActiveCredentialIfKnown(
        _ credential: Data?, identity: AccountIdentity?, in document: SavedAccountsDocument
    ) throws {
        guard
            let credential, let identity,
            let account = document.accounts.first(where: { $0.codexAccountID == identity.identifier })
        else { return }
        try vault.store(credential, for: account.id)
    }

    private func recover(_ transaction: AccountTransition, after transitionError: Error) throws {
        do {
            try activeCredentialFile.restore(transaction.previousCredential)
            if let previousDocument = transaction.previousDocument { try documentStore.save(previousDocument) }
        } catch {
            throw CodexAccountError.recoveryFailed(
                "The original operation failed: \(transitionError.localizedDescription) "
                    + "Restoring the previous state also failed: \(error.localizedDescription)"
            )
        }
    }

}
