import Foundation
import XCTest

@testable import CodexDashboard

private actor RecordingNtfyPublisher: NtfyPublishing {
    struct Message: Equatable {
        let topic: String
        let title: String
        let body: String
    }

    private var messages: [Message] = []

    func publish(topic: String, title: String, message: String) {
        messages.append(Message(topic: topic, title: title, body: message))
    }

    func recordedMessages() -> [Message] { messages }
}

private actor FailOnceNtfyPublisher: NtfyPublishing {
    private var failuresRemaining = 1
    private var messages: [String] = []
    private let onDelivery: @Sendable () -> Void

    init(onDelivery: @escaping @Sendable () -> Void = {}) {
        self.onDelivery = onDelivery
    }

    func publish(topic: String, title: String, message: String) throws {
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            throw URLError(.cannotConnectToHost)
        }
        messages.append(message)
        onDelivery()
    }

    func messageCount() -> Int { messages.count }
}

private actor FailSecondNtfyPublisher: NtfyPublishing {
    private var attempts = 0
    private var titles: [String] = []

    func publish(topic: String, title: String, message: String) throws {
        attempts += 1
        if attempts == 2 { throw URLError(.cannotConnectToHost) }
        titles.append(title)
    }

    func recordedTitles() -> [String] { titles }
}

private actor SuspendedNtfyPublisher: NtfyPublishing {
    private var attemptStarted: CheckedContinuation<Void, Never>?
    private var releaseAttempt: CheckedContinuation<Void, Never>?
    private var attempts = 0
    private var messages: [String] = []

    func publish(topic: String, title: String, message: String) async {
        attempts += 1
        if attempts == 1 {
            await withCheckedContinuation { continuation in
                releaseAttempt = continuation
                attemptStarted?.resume()
                attemptStarted = nil
            }
        }
        messages.append(title)
    }

    func waitForFirstAttempt() async {
        if attempts > 0 { return }
        await withCheckedContinuation { attemptStarted = $0 }
    }

    func release() {
        releaseAttempt?.resume()
        releaseAttempt = nil
    }

    func attemptCount() -> Int { attempts }
    func messageCount() -> Int { messages.count }
}

@MainActor
private final class SuspendedUsageRefresh {
    private var started: CheckedContinuation<Void, Never>?
    private var pending: CheckedContinuation<CodexAccountUsageSnapshot?, Never>?

    func fetch() async -> CodexAccountUsageSnapshot? {
        await withCheckedContinuation { continuation in
            pending = continuation
            started?.resume()
            started = nil
        }
    }

    func waitUntilStarted() async {
        if pending != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func finish(with snapshot: CodexAccountUsageSnapshot) {
        pending?.resume(returning: snapshot)
        pending = nil
    }
}

@MainActor
final class NtfyUsageNotifierTests: XCTestCase {
    func testDueReminderSurvivesRefreshWhileFreshUsageIsPending() async throws {
        var currentDate = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        defaults.set(true, forKey: NtfyUsageNotifier.enabledKey)
        let publisher = RecordingNtfyPublisher()
        let notifier = NtfyUsageNotifier(userDefaults: defaults, publisher: publisher, now: { currentDate })
        let refresh = SuspendedUsageRefresh()
        let account = SavedAccount(
            id: UUID(), name: "Personal", createdAt: currentDate, lastUsedAt: currentDate,
            codexAccountID: nil
        )
        let usage = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: nil,
                weekly: CodexUsageWindow(
                    usedPercent: 20, resetsAt: currentDate.addingTimeInterval(3 * 60 * 60 + 0.01)
                )
            ),
            fetchedAt: currentDate
        )
        notifier.setDeadlineUsageRefreshHandler { _ in await refresh.fetch() }

        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: usage])
        await refresh.waitUntilStarted()
        currentDate.addTimeInterval(1)
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: usage])
        refresh.finish(with: usage)
        for _ in 0..<50 {
            if await publisher.recordedMessages().count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let deliveredCount = await publisher.recordedMessages().count
        XCTAssertEqual(deliveredCount, 1)
    }

    func testOverlappingUpdatesSendImmediateAlertOnlyOnce() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        defaults.set(true, forKey: NtfyUsageNotifier.enabledKey)
        let publisher = SuspendedNtfyPublisher()
        let notifier = NtfyUsageNotifier(userDefaults: defaults, publisher: publisher, now: { now })
        let account = SavedAccount(id: UUID(), name: "Personal", createdAt: now,
                                   lastUsedAt: now, codexAccountID: nil)
        let reset = now.addingTimeInterval(5 * 60 * 60)
        let previous = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 20, resetsAt: reset), weekly: nil
            ), fetchedAt: now.addingTimeInterval(-30)
        )
        let current = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 60, resetsAt: reset), weekly: nil
            ), fetchedAt: now
        )
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: previous])
        let first = Task { await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: current]) }
        await publisher.waitForFirstAttempt()
        let second = Task { await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: current]) }
        try await Task.sleep(for: .milliseconds(20))
        let attemptsBeforeRelease = await publisher.attemptCount()
        XCTAssertEqual(attemptsBeforeRelease, 1)
        await publisher.release()
        await first.value
        await second.value
        let deliveredCount = await publisher.messageCount()
        XCTAssertEqual(deliveredCount, 1)
    }

    func testDisablingDuringImmediateDeliveryStopsRemainingAlertsUntilReenabled() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        let publisher = SuspendedNtfyPublisher()
        let notifier = NtfyUsageNotifier(userDefaults: defaults, publisher: publisher, now: { now })
        notifier.setEnabled(true)
        let account = SavedAccount(id: UUID(), name: "Personal", createdAt: now,
                                   lastUsedAt: now, codexAccountID: nil)
        let reset = now.addingTimeInterval(5 * 60 * 60)
        func snapshot(_ usedPercent: Int) -> CodexAccountUsageSnapshot {
            CodexAccountUsageSnapshot(
                usage: CodexAccountUsage(
                    fiveHour: CodexUsageWindow(usedPercent: usedPercent, resetsAt: reset), weekly: nil
                ), fetchedAt: now
            )
        }
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: snapshot(19)])
        let update = Task {
            await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: snapshot(81)])
        }
        await publisher.waitForFirstAttempt()
        notifier.setEnabled(false)
        await publisher.release()
        await update.value

        let attemptsWhileDisabled = await publisher.attemptCount()
        XCTAssertEqual(attemptsWhileDisabled, 1)

        notifier.setEnabled(true)
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: snapshot(81)])
        let attemptsAfterReenabling = await publisher.attemptCount()
        let deliveredCount = await publisher.messageCount()
        XCTAssertEqual(attemptsAfterReenabling, 2)
        XCTAssertEqual(deliveredCount, 2)
    }

    func testCancelsFailedLimitRetryWhenWeeklyUsageBecomesExhausted() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        defaults.set(true, forKey: NtfyUsageNotifier.enabledKey)
        let publisher = FailOnceNtfyPublisher()
        let notifier = NtfyUsageNotifier(
            userDefaults: defaults, publisher: publisher, now: { now },
            retryDelay: { _ in .milliseconds(100) }
        )
        let account = SavedAccount(
            id: UUID(), name: "Personal", createdAt: now, lastUsedAt: now, codexAccountID: nil
        )
        let reset = now.addingTimeInterval(3 * 60 * 60 + 0.01)
        let available = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(fiveHour: nil, weekly: CodexUsageWindow(usedPercent: 20, resetsAt: reset)),
            fetchedAt: now
        )
        let exhausted = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(fiveHour: nil, weekly: CodexUsageWindow(usedPercent: 100, resetsAt: reset)),
            fetchedAt: now
        )
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: available])
        try await Task.sleep(for: .milliseconds(30))
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: exhausted])
        try await Task.sleep(for: .milliseconds(150))
        let count = await publisher.messageCount()
        XCTAssertEqual(count, 0)
    }

    func testRetriesUnavailableFreshUsageBeforeSendingReminder() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        defaults.set(true, forKey: NtfyUsageNotifier.enabledKey)
        let publisher = RecordingNtfyPublisher()
        let notifier = NtfyUsageNotifier(
            userDefaults: defaults,
            publisher: publisher,
            now: { now },
            retryDelay: { _ in .milliseconds(100) }
        )
        let account = SavedAccount(
            id: UUID(),
            name: "Personal",
            createdAt: now,
            lastUsedAt: now,
            codexAccountID: nil
        )
        let usage = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: nil,
                weekly: CodexUsageWindow(
                    usedPercent: 18,
                    resetsAt: now.addingTimeInterval(3 * 60 * 60 + 0.01)
                )
            ),
            fetchedAt: now
        )
        var refreshAttempts = 0
        notifier.setDeadlineUsageRefreshHandler { _ in
            refreshAttempts += 1
            return refreshAttempts == 1 ? nil : usage
        }

        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: usage])
        try await Task.sleep(for: .milliseconds(30))
        let beforeRetry = await publisher.recordedMessages()
        XCTAssertTrue(beforeRetry.isEmpty)
        for _ in 0..<50 {
            if await publisher.recordedMessages().count == 1 { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: usage])
        try? await Task.sleep(for: .milliseconds(20))

        let messages = await publisher.recordedMessages()
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.topic, notifier.topic)
        XCTAssertTrue(messages.first?.body.contains("Personal’s Weekly: 82% left") == true)
        XCTAssertEqual(refreshAttempts, 2)
    }

    func testRefreshesUsageImmediatelyBeforeDeliveringScheduledWarning() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        defaults.set(true, forKey: NtfyUsageNotifier.enabledKey)
        let publisher = RecordingNtfyPublisher()
        let notifier = NtfyUsageNotifier(userDefaults: defaults, publisher: publisher, now: { now })
        let account = SavedAccount(
            id: UUID(), name: "Personal", createdAt: now, lastUsedAt: now, codexAccountID: nil
        )
        let reset = now.addingTimeInterval(3 * 60 * 60 + 0.01)
        let scheduled = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: nil,
                weekly: CodexUsageWindow(usedPercent: 18, resetsAt: reset)
            ),
            fetchedAt: now
        )
        let fresh = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 40, resetsAt: now.addingTimeInterval(3 * 60 * 60)),
                weekly: CodexUsageWindow(usedPercent: 83, resetsAt: reset)
            ),
            fetchedAt: now.addingTimeInterval(1)
        )
        notifier.setDeadlineUsageRefreshHandler { requestedAccountID in
            XCTAssertEqual(requestedAccountID, account.id)
            return fresh
        }

        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: scheduled])
        for _ in 0..<50 {
            if await publisher.recordedMessages().count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let messages = await publisher.recordedMessages()
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages.first?.body.contains("Personal’s Weekly: 17% left") == true)
        XCTAssertFalse(messages.first?.body.contains("82%") == true)
    }

    func testDisabledNotifierDoesNotPublishDueReset() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        let publisher = RecordingNtfyPublisher()
        let notifier = NtfyUsageNotifier(
            userDefaults: defaults,
            publisher: publisher,
            now: { now }
        )
        let account = SavedAccount(
            id: UUID(), name: "Work", createdAt: now, lastUsedAt: now, codexAccountID: nil
        )
        let usage = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 50, resetsAt: now.addingTimeInterval(30 * 60)),
                weekly: nil
            ),
            fetchedAt: now
        )

        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: usage])
        try? await Task.sleep(for: .milliseconds(20))

        let messages = await publisher.recordedMessages()
        XCTAssertTrue(messages.isEmpty)
    }

    func testDeliversAnUnexpectedEarlyResetOnlyOnce() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        defaults.set(true, forKey: NtfyUsageNotifier.enabledKey)
        let publisher = RecordingNtfyPublisher()
        let notifier = NtfyUsageNotifier(userDefaults: defaults, publisher: publisher, now: { now })
        let account = SavedAccount(
            id: UUID(), name: "Personal", createdAt: now, lastUsedAt: now, codexAccountID: nil
        )
        let beforeReset = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 80, resetsAt: now.addingTimeInterval(2 * 60 * 60)),
                weekly: nil
            ),
            fetchedAt: now.addingTimeInterval(-30)
        )
        let afterReset = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 10, resetsAt: now.addingTimeInterval(5 * 60 * 60)),
                weekly: nil
            ),
            fetchedAt: now
        )

        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: beforeReset])
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: afterReset])
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: afterReset])

        let messages = await publisher.recordedMessages()
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.title, "Codex 5-hour usage reset early")
        XCTAssertTrue(messages.first?.body.contains("Personal’s 5-hour: 20% → 90% early") == true)
    }

    func testDeliversACompletedResetOnlyOnce() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        defaults.set(true, forKey: NtfyUsageNotifier.enabledKey)
        let publisher = RecordingNtfyPublisher()
        let notifier = NtfyUsageNotifier(userDefaults: defaults, publisher: publisher, now: { now })
        let account = SavedAccount(
            id: UUID(), name: "Personal", createdAt: now, lastUsedAt: now, codexAccountID: nil
        )
        let beforeReset = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 80, resetsAt: now.addingTimeInterval(-30)),
                weekly: nil
            ),
            fetchedAt: now.addingTimeInterval(-60)
        )
        let afterReset = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 10, resetsAt: now.addingTimeInterval(5 * 60 * 60)),
                weekly: CodexUsageWindow(usedPercent: 50, resetsAt: now.addingTimeInterval(5 * 24 * 60 * 60)),
                bankedResets: CodexBankedResetSummary(
                    availableCount: 2,
                    nextExpiration: now.addingTimeInterval(24 * 60 * 60)
                )
            ),
            fetchedAt: now
        )

        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: beforeReset])
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: afterReset])
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: afterReset])

        let messages = await publisher.recordedMessages()
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.title, "Codex 5-hour usage reset")
        XCTAssertTrue(messages.first?.body.contains("Personal’s 5-hour reset: 90% left") == true)
        XCTAssertTrue(messages.first?.body.contains("\n📅 Weekly 50% · 🎟 Banked 2") == true)
    }

    func testDeliversNewBankedResetOnceAndKeepsPhoneHistoryAcrossRelaunch() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        defaults.set(true, forKey: NtfyUsageNotifier.enabledKey)
        let publisher = RecordingNtfyPublisher()
        let account = SavedAccount(
            id: UUID(), name: "Personal", createdAt: now, lastUsedAt: now, codexAccountID: nil
        )
        func snapshot(_ count: Int) -> CodexAccountUsageSnapshot {
            CodexAccountUsageSnapshot(
                usage: CodexAccountUsage(
                    fiveHour: nil,
                    weekly: CodexUsageWindow(usedPercent: 100, resetsAt: now.addingTimeInterval(5 * 24 * 60 * 60)),
                    bankedResets: CodexBankedResetSummary(availableCount: count, nextExpiration: nil)
                ),
                fetchedAt: now
            )
        }
        let notifier = NtfyUsageNotifier(userDefaults: defaults, publisher: publisher, now: { now })
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: snapshot(1)])
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: snapshot(2)])
        let reopened = NtfyUsageNotifier(userDefaults: defaults, publisher: publisher, now: { now })
        await reopened.updateNotifications(for: [account], usageByAccountID: [account.id: snapshot(2)])

        let messages = await publisher.recordedMessages()
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.title, "Banked Codex reset added")
        XCTAssertEqual(messages.first?.body, "Personal: 2 banked resets available.")
    }

    func testRetriesARevisedDeadlineAfterPhoneDeliveryFails() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        defaults.set(true, forKey: NtfyUsageNotifier.enabledKey)
        let retryScheduled = expectation(description: "Failed delivery has scheduled its retry")
        let delivered = expectation(description: "Revised deadline delivered after refresh")
        let publisher = FailOnceNtfyPublisher(onDelivery: { delivered.fulfill() })
        let notifier = NtfyUsageNotifier(
            userDefaults: defaults,
            publisher: publisher,
            now: { now },
            retryDelay: { _ in
                retryScheduled.fulfill()
                return .seconds(60)
            }
        )
        let account = SavedAccount(
            id: UUID(), name: "Personal", createdAt: now, lastUsedAt: now, codexAccountID: nil
        )
        let initialUsage = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: nil,
                weekly: CodexUsageWindow(usedPercent: 20, resetsAt: now.addingTimeInterval(4 * 60 * 60))
            ),
            fetchedAt: now
        )
        let revisedUsage = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: nil,
                weekly: CodexUsageWindow(usedPercent: 20, resetsAt: now.addingTimeInterval(30 * 60))
            ),
            fetchedAt: now
        )
        notifier.setDeadlineUsageRefreshHandler { _ in revisedUsage }

        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: initialUsage])
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: revisedUsage])
        // Refresh only after the failed attempt has entered backoff. A fixed
        // sleep can refresh before delivery starts on a busy CI runner.
        await fulfillment(of: [retryScheduled], timeout: 10)
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: revisedUsage])
        // A refresh must retry immediately rather than wait for the 60s backoff.
        await fulfillment(of: [delivered], timeout: 10)

        let messageCount = await publisher.messageCount()
        XCTAssertEqual(messageCount, 1)
    }

    func testRetriesAnOrdinaryDueDeadlineAfterPhoneDeliveryFails() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        defaults.set(true, forKey: NtfyUsageNotifier.enabledKey)
        let publisher = FailOnceNtfyPublisher()
        let notifier = NtfyUsageNotifier(
            userDefaults: defaults,
            publisher: publisher,
            now: { now },
            retryDelay: { _ in .milliseconds(100) }
        )
        let account = SavedAccount(
            id: UUID(), name: "Personal", createdAt: now, lastUsedAt: now, codexAccountID: nil
        )
        let usage = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: nil,
                weekly: CodexUsageWindow(usedPercent: 20, resetsAt: now.addingTimeInterval(3 * 60 * 60 + 0.01))
            ),
            fetchedAt: now
        )
        notifier.setDeadlineUsageRefreshHandler { _ in usage }

        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: usage])
        try await Task.sleep(for: .milliseconds(20))
        // The deadline is now in the past, so it is absent from the next plan.
        // Its retry must nevertheless remain scheduled.
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: usage])
        for _ in 0..<50 {
            if await publisher.messageCount() == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let messageCount = await publisher.messageCount()
        XCTAssertEqual(messageCount, 1)
    }

    func testRetriesOnlyUndeliveredThresholdAlertsAfterAPartialFailure() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let defaults = try makeDefaults()
        defaults.set(true, forKey: NtfyUsageNotifier.enabledKey)
        let publisher = FailSecondNtfyPublisher()
        let notifier = NtfyUsageNotifier(userDefaults: defaults, publisher: publisher, now: { now })
        let account = SavedAccount(
            id: UUID(), name: "Personal", createdAt: now, lastUsedAt: now, codexAccountID: nil
        )
        let reset = now.addingTimeInterval(5 * 60 * 60)
        let previous = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 19, resetsAt: reset),
                weekly: nil
            ),
            fetchedAt: now.addingTimeInterval(-30)
        )
        let current = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 81, resetsAt: reset),
                weekly: nil
            ),
            fetchedAt: now
        )

        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: previous])
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: current])
        await notifier.updateNotifications(for: [account], usageByAccountID: [account.id: current])

        let titles = await publisher.recordedTitles()
        XCTAssertEqual(titles.count, 2)
        XCTAssertEqual(Set(titles), [
            "Codex 5-hour: less than 50% remaining",
            "Codex 5-hour: less than 20% remaining",
        ])
    }

    func testGeneratesAFriendlyReplacementTopic() throws {
        let notifier = NtfyUsageNotifier(userDefaults: try makeDefaults())
        let initialTopic = notifier.topic

        notifier.generateNewTopic()

        XCTAssertNotEqual(notifier.topic, initialTopic)
        XCTAssertTrue(notifier.topic.hasPrefix("codex-dashboard-"))
        XCTAssertEqual(notifier.topic.count, 32)
    }

    func testReplacesLegacyTopicThatExceedsNtfyLimit() throws {
        let defaults = try makeDefaults()
        defaults.set(
            "codex-dashboard-6a16a2d54e074acebd459180c2c8250e45892ace75b84d98980687ae00809342",
            forKey: NtfyUsageNotifier.topicKey
        )

        let notifier = NtfyUsageNotifier(userDefaults: defaults)

        XCTAssertTrue(notifier.topic.hasPrefix("codex-dashboard-"))
        XCTAssertEqual(notifier.topic.count, 32)
        XCTAssertEqual(defaults.string(forKey: NtfyUsageNotifier.topicKey), notifier.topic)
    }

    private func makeDefaults() throws -> UserDefaults {
        let suiteName = "NtfyUsageNotifierTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }
}
