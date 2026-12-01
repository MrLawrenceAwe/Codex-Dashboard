import XCTest
@testable import CodexDashboard

private final class ThreadRecordingCredentialVault: AccountCredentialVault, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: Data] = [:]
    private var mainThreadCalls: [Bool] = []

    func credential(for id: UUID) -> Data? {
        lock.withLock {
            mainThreadCalls.append(Thread.isMainThread)
            return values[id]
        }
    }
    func credentialWithoutUserInteraction(for id: UUID) -> Data? { credential(for: id) }
    func store(_ data: Data, for id: UUID) {
        lock.withLock {
            mainThreadCalls.append(Thread.isMainThread)
            values[id] = data
        }
    }
    func storeWithoutUserInteraction(_ data: Data, for id: UUID) { store(data, for: id) }
    func deleteCredential(for id: UUID) { lock.withLock { values[id] = nil } }
    func resetCalls() { lock.withLock { mainThreadCalls = [] } }
    var calls: [Bool] { lock.withLock { mainThreadCalls } }
}

private actor CachedAccountUsageProvider: AccountUsageProviding {
    private var current: CodexAccountUsage
    private var cached: CodexAccountUsage?

    init(_ current: CodexAccountUsage) { self.current = current }
    func changeAccountUsage(to usage: CodexAccountUsage) { current = usage }
    func usage() -> CodexAccountUsage {
        if let cached { return cached }
        cached = current
        return current
    }
    func usage(using credential: Data) -> SavedAccountUsageResult {
        SavedAccountUsageResult(usage: current, credential: credential)
    }
    func reset() { cached = nil }
}

@MainActor
private final class AccountChangingUsageProvider: AccountUsageProviding {
    var onFetch: (() async throws -> Void)?
    private(set) var requestCount = 0

    func usage() async throws -> CodexAccountUsage {
        CodexAccountUsage(fiveHour: nil, weekly: nil)
    }

    func usage(using credential: Data) async throws -> SavedAccountUsageResult {
        requestCount += 1
        try await onFetch?()
        return SavedAccountUsageResult(usage: try await usage(), credential: credential)
    }

    func reset() async {}
}

private struct InteractiveOnlyCredentialVault: AccountCredentialVault {
    let storage = CoordinatorMemoryCredentialVault()

    func credential(for accountID: UUID) throws -> Data? { storage.credential(for: accountID) }
    func store(_ credential: Data, for accountID: UUID) throws { storage.store(credential, for: accountID) }
    func deleteCredential(for accountID: UUID) throws { storage.deleteCredential(for: accountID) }
    func credentialWithoutUserInteraction(for accountID: UUID) throws -> Data? {
        throw CodexAccountError.keychainAuthorizationRequired
    }
    func storeWithoutUserInteraction(_ credential: Data, for accountID: UUID) throws {
        throw CodexAccountError.keychainAuthorizationRequired
    }
}

private struct ExpiredAccountUsageProvider: AccountUsageProviding {
    func usage() async throws -> CodexAccountUsage {
        CodexAccountUsage(fiveHour: nil, weekly: nil)
    }

    func usage(using credential: Data) async throws -> SavedAccountUsageResult {
        throw CodexAccountUsageError.authenticationExpired
    }

    func reset() async {}
}

@MainActor
final class AccountCoordinatorTests: XCTestCase {
    func testUsageRefreshReadsAndWritesKeychainOffMainThread() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = directory.appendingPathComponent("auth.json")
        let vault = ThreadRecordingCredentialVault()
        let manager = CodexAccountManager(metadataURL: directory.appendingPathComponent("accounts.json"),
                                          authenticationURL: auth, vault: vault)
        try testAccountCredential(accountID: "inactive", name: "Inactive").write(to: auth)
        let account = try manager.saveCurrentAccount()
        try testAccountCredential(accountID: "active", name: "Active").write(to: auth)
        _ = try manager.saveCurrentAccount()
        let coordinator = AccountCoordinator(manager: manager, usageProvider: StubAccountUsageProvider())
        vault.resetCalls()

        _ = await coordinator.refreshInactiveAccountUsage(account.id, interactionAllowed: true)

        XCTAssertEqual(vault.calls, [false, false])
        XCTAssertNotNil(coordinator.usageByAccountID[account.id])

        vault.resetCalls()
        let saved = await coordinator.saveCurrentAccount()
        XCTAssertTrue(saved)
        XCTAssertEqual(vault.calls, [false])
    }

    func testExpiredInactiveAccountRequiresSignInInsteadOfCredentialSwitch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = directory.appendingPathComponent("auth.json")
        let vault = CoordinatorMemoryCredentialVault()
        let manager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("accounts.json"),
            authenticationURL: auth,
            vault: vault
        )
        try testAccountCredential(accountID: "expired", name: "Expired").write(to: auth)
        let expired = try manager.saveCurrentAccount()
        try testAccountCredential(accountID: "active", name: "Active").write(to: auth)
        _ = try manager.saveCurrentAccount()
        let coordinator = AccountCoordinator(
            manager: manager,
            usageProvider: ExpiredAccountUsageProvider()
        )

        _ = await coordinator.refreshInactiveAccountUsage(
            expired.id,
            interactionAllowed: true
        )

        let item = try XCTUnwrap(
            coordinator.popoverSnapshot(isBusy: false).accounts.first { $0.id == expired.id }
        )
        XCTAssertTrue(item.requiresSignIn)
        XCTAssertEqual(
            item.errorMessage,
            "Sign-in expired. Select Restart to sign in… to authenticate this account again, then choose Save current account."
        )

        var refreshedCredentialObject = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: testAccountCredential(accountID: "expired", name: "Expired")
            ) as? [String: Any]
        )
        refreshedCredentialObject["last_refresh"] = "fresh"
        let refreshedCredential = try JSONSerialization.data(
            withJSONObject: refreshedCredentialObject
        )
        try refreshedCredential.write(to: auth)
        await coordinator.refreshState()

        let synchronized = await coordinator.synchronizeActiveCredentialAfterFileChange()
        XCTAssertTrue(synchronized)
        let refreshedItem = try XCTUnwrap(
            coordinator.popoverSnapshot(isBusy: false).accounts.first { $0.id == expired.id }
        )
        XCTAssertFalse(refreshedItem.requiresSignIn)
        XCTAssertNil(refreshedItem.errorMessage)
        XCTAssertEqual(vault.credential(for: expired.id), refreshedCredential)
        XCTAssertEqual(
            coordinator.statusMessage,
            "Signed in as Expired. Saved the refreshed credential securely in Keychain."
        )
    }

    func testInteractiveBatchRefreshCanReadProtectedAccountsAndPersistsOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = directory.appendingPathComponent("auth.json")
        let manager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("accounts.json"),
            authenticationURL: auth,
            vault: InteractiveOnlyCredentialVault()
        )
        var saved: [SavedAccount] = []
        for name in ["First", "Second", "Active"] {
            try testAccountCredential(accountID: name, name: name).write(to: auth)
            saved.append(try manager.saveCurrentAccount())
        }
        let cache = RecordingUsageCache()
        let coordinator = AccountCoordinator(
            manager: manager, usageProvider: StubAccountUsageProvider(), usageCacheStore: cache
        )
        await coordinator.refreshInactiveUsage()
        XCTAssertTrue(coordinator.usageByAccountID.isEmpty)
        XCTAssertNil(coordinator.statusMessage)
        let previousWrites = cache.saveCount

        await coordinator.refreshInactiveUsage(interactionAllowed: true)

        XCTAssertEqual(cache.saveCount, previousWrites + 1)
        XCTAssertEqual(Set(cache.savedSnapshots.keys), Set(saved.dropLast().map(\.id)))
        XCTAssertEqual(coordinator.activeSavedAccountID, saved.last?.id)
        XCTAssertTrue(coordinator.refreshingUsageAccountIDs.isEmpty)
    }

    func testBatchStopsWhenAccountIdentityChangesDuringRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = directory.appendingPathComponent("auth.json")
        let manager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("accounts.json"),
            authenticationURL: auth,
            vault: CoordinatorMemoryCredentialVault()
        )
        for name in ["First", "Second", "Active"] {
            try testAccountCredential(accountID: name, name: name).write(to: auth)
            _ = try manager.saveCurrentAccount()
        }
        let provider = AccountChangingUsageProvider()
        let coordinator = AccountCoordinator(manager: manager, usageProvider: provider)
        provider.onFetch = { [weak coordinator] in
            try testAccountCredential(accountID: "New", name: "New").write(to: auth)
            await coordinator?.refreshState()
        }

        await coordinator.refreshInactiveUsage(interactionAllowed: true)

        XCTAssertEqual(provider.requestCount, 1)
        XCTAssertTrue(coordinator.usageByAccountID.isEmpty)
        XCTAssertTrue(coordinator.refreshingUsageAccountIDs.isEmpty)
    }

    func testExternalAccountChangeDoesNotKeepPreviousAccountsUsage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = directory.appendingPathComponent("auth.json")
        let manager = CodexAccountManager(metadataURL: directory.appendingPathComponent("accounts.json"), authenticationURL: auth, vault: CoordinatorMemoryCredentialVault())
        let credentialA = testAccountCredential(accountID: "A", name: "A")
        let credentialB = testAccountCredential(accountID: "B", name: "B")
        try credentialA.write(to: auth)
        _ = try manager.saveCurrentAccount()
        try credentialB.write(to: auth)
        let accountB = try manager.saveCurrentAccount()
        try credentialA.write(to: auth)
        let usageA = CodexAccountUsage(fiveHour: CodexUsageWindow(usedPercent: 80, resetsAt: nil), weekly: nil)
        let provider = CachedAccountUsageProvider(usageA)
        let coordinator = AccountCoordinator(manager: manager, usageProvider: provider)
        await coordinator.refreshActiveUsage(codexIsRunning: true)
        let usageB = CodexAccountUsage(fiveHour: CodexUsageWindow(usedPercent: 10, resetsAt: nil), weekly: nil)
        await provider.changeAccountUsage(to: usageB)
        try credentialB.write(to: auth)
        await coordinator.refreshState()
        XCTAssertEqual(coordinator.activeSavedAccountID, accountB.id)
        XCTAssertNil(coordinator.activeUsageStatus.snapshot, "Account B has never had usage fetched; must not show A's usage")
        await coordinator.refreshActiveUsage(codexIsRunning: true)
        XCTAssertEqual(coordinator.activeUsageStatus.snapshot?.usage, usageB)
        XCTAssertEqual(coordinator.usageByAccountID[accountB.id]?.usage, usageB)

        // Also reconcile when refresh runs before the filesystem notification arrives.
        await provider.changeAccountUsage(to: usageA)
        try credentialA.write(to: auth)
        await coordinator.refreshActiveUsage(codexIsRunning: true)
        XCTAssertEqual(coordinator.activeUsageStatus.snapshot?.usage, usageA)
    }

    func testRemovingSavedActiveAccountDoesNotAutomaticallySaveItAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = directory.appendingPathComponent("auth.json")
        let manager = CodexAccountManager(
            metadataURL: directory.appendingPathComponent("accounts.json"),
            authenticationURL: auth,
            vault: CoordinatorMemoryCredentialVault()
        )
        try testAccountCredential(accountID: "active", name: "Active").write(to: auth)
        let account = try manager.saveCurrentAccount()
        let coordinator = AccountCoordinator(manager: manager, usageProvider: StubAccountUsageProvider())

        await coordinator.removeSavedAccount(account.id)
        let synchronized = await coordinator.synchronizeActiveCredentialAfterFileChange()
        XCTAssertFalse(synchronized)
        XCTAssertTrue(try manager.loadState().document.accounts.isEmpty)
        XCTAssertNil(coordinator.activeSavedAccountID)

        let saved = await coordinator.saveCurrentAccount()
        XCTAssertTrue(saved)
        XCTAssertEqual(try manager.loadState().document.accounts.count, 1)
    }
}
