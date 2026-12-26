import Foundation
import XCTest

@testable import CodexDashboard

final class UsageNotificationPlannerTests: XCTestCase {
    func testSuppressesLimitRemindersWhileWeeklyUsageIsExhaustedButKeepsBankedExpiry() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let weeklyReset = now.addingTimeInterval(96 * 60 * 60)
        let previous = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 10, resetsAt: now.addingTimeInterval(5 * 60 * 60)),
            weekly: CodexUsageWindow(usedPercent: 10, resetsAt: weeklyReset)
        )
        for usedPercent in [100, 101] {
            let current = CodexAccountUsageSnapshot(
                usage: CodexAccountUsage(
                    fiveHour: CodexUsageWindow(usedPercent: 90, resetsAt: previous.fiveHour?.resetsAt),
                    weekly: CodexUsageWindow(usedPercent: usedPercent, resetsAt: weeklyReset),
                    bankedResets: CodexBankedResetSummary(availableCount: 2, nextExpiration: weeklyReset)
                ),
                fetchedAt: now
            )
            let plan = UsageNotificationPlanner.plan(
                for: [savedAccount], usageByAccountID: [savedAccount.id: current],
                previousObservations: [savedAccount.id: previous],
                previousDeadlines: [:], sentUpdates: [:], now: now
            )
            XCTAssertEqual(plan.scheduled.count, 7)
            XCTAssertEqual(
                plan.scheduled.filter { $0.identifier.contains("-weekly-") }.count,
                0
            )
            XCTAssertEqual(
                plan.scheduled.filter { $0.identifier.contains("banked-reset-expiry") }.count,
                7
            )
            XCTAssertFalse(plan.scheduled.contains { $0.identifier.contains("-5-hour-") })
            XCTAssertTrue(plan.immediate.isEmpty)
            XCTAssertEqual(plan.deadlinesWithoutUpdateAlerts.count, 7)
        }
    }

    func testResumesAlertsWhenExhaustedWeeklyUsageResets() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let current = snapshot(
            fiveHourReset: nil, weeklyReset: now.addingTimeInterval(7 * 24 * 60 * 60),
            bankedResetExpiration: now.addingTimeInterval(96 * 60 * 60), now: now
        )
        let previous = CodexAccountUsage(
            fiveHour: nil, weekly: CodexUsageWindow(usedPercent: 100, resetsAt: now.addingTimeInterval(-30))
        )
        let plan = UsageNotificationPlanner.plan(
            for: [savedAccount], usageByAccountID: [savedAccount.id: current],
            previousObservations: [savedAccount.id: previous],
            previousDeadlines: [:], sentUpdates: [:], now: now
        )
        XCTAssertEqual(plan.scheduled.count, 17)
        XCTAssertEqual(plan.immediate.count, 1)
        XCTAssertEqual(plan.immediate.first?.title, "Codex weekly usage reset")
    }

    func testAlertsWhenBankedResetsAreAddedEvenWithNoWeeklyUsage() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let account = account(named: "Personal")
        let expiration = now.addingTimeInterval(24 * 60 * 60)
        let previous = CodexAccountUsage(
            fiveHour: nil,
            weekly: CodexUsageWindow(usedPercent: 100, resetsAt: expiration),
            bankedResets: CodexBankedResetSummary(availableCount: 1, nextExpiration: expiration)
        )
        let current = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: nil,
                weekly: previous.weekly,
                bankedResets: CodexBankedResetSummary(availableCount: 3, nextExpiration: expiration)
            ),
            fetchedAt: now
        )
        let plan = UsageNotificationPlanner.plan(
            for: [account], usageByAccountID: [account.id: current],
            previousObservations: [account.id: previous],
            previousDeadlines: [:], sentUpdates: [:], now: now
        )

        XCTAssertEqual(plan.immediate.count, 1)
        XCTAssertEqual(plan.immediate.first?.title, "2 banked Codex resets added")
        XCTAssertTrue(plan.immediate.first?.body.contains("Personal: 3 banked resets available · next expires ") == true)
        XCTAssertTrue(plan.immediate.first?.identifier.contains(account.id.uuidString.lowercased()) == true)
    }

    func testImmediateAlertsDeliverBankedResetsThenWindowResetsThenThresholds() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let account = account(named: "Personal")
        let weeklyReset = now.addingTimeInterval(48 * 60 * 60)
        let previous = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 80, resetsAt: now),
            weekly: CodexUsageWindow(usedPercent: 10, resetsAt: weeklyReset),
            bankedResets: CodexBankedResetSummary(availableCount: 0, nextExpiration: nil)
        )
        let current = snapshot(fiveHourReset: now.addingTimeInterval(5 * 60 * 60),
                               weeklyReset: weeklyReset, bankedResetExpiration: weeklyReset, now: now)
        let plan = UsageNotificationPlanner.plan(
            for: [account], usageByAccountID: [account.id: current],
            previousObservations: [account.id: previous],
            previousDeadlines: [:], sentUpdates: [:], now: now
        )
        XCTAssertEqual(plan.immediate.map(\.title), [
            "2 banked Codex resets added", "Codex 5-hour usage reset", "Codex Weekly: less than 80% remaining",
        ])
    }

    func testBankedResetAlertRequiresAKnownIncrease() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let account = account(named: "Personal")
        func snapshot(_ count: Int) -> CodexAccountUsageSnapshot {
            CodexAccountUsageSnapshot(
                usage: CodexAccountUsage(
                    fiveHour: nil, weekly: nil,
                    bankedResets: CodexBankedResetSummary(availableCount: count, nextExpiration: nil)
                ),
                fetchedAt: now
            )
        }
        let current = snapshot(2)
        let previous = snapshot(3).usage

        XCTAssertTrue(UsageNotificationPlanner.bankedResetNotifications(
            for: [account], usageByAccountID: [account.id: current], previousObservations: [:]
        ).isEmpty)
        XCTAssertTrue(UsageNotificationPlanner.bankedResetNotifications(
            for: [account], usageByAccountID: [account.id: current],
            previousObservations: [account.id: previous]
        ).isEmpty)
        XCTAssertTrue(UsageNotificationPlanner.bankedResetNotifications(
            for: [account], usageByAccountID: [account.id: snapshot(3)],
            previousObservations: [account.id: previous]
        ).isEmpty)
        XCTAssertEqual(UsageNotificationPlanner.bankedResetNotifications(
            for: [account], usageByAccountID: [account.id: current],
            previousObservations: [account.id: snapshot(1).usage]
        ).first?.title, "Banked Codex reset added")
    }

    func testPlansFiveHourWeeklyAndBankedExpiryWarningsAtRequestedLeadTimes() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let account = account(named: "Personal")
        let weeklyReset = now.addingTimeInterval(96 * 60 * 60)
        let notifications = scheduledNotifications(
            for: [account],
            usageByAccountID: [
                account.id: snapshot(
                    fiveHourReset: now.addingTimeInterval(2 * 60 * 60),
                    weeklyReset: weeklyReset,
                    bankedResetExpiration: now.addingTimeInterval(96 * 60 * 60),
                    now: now
                ),
            ],
            now: now
        )

        XCTAssertEqual(notifications.count, 18)
        XCTAssertTrue(notifications.allSatisfy { $0.identifier.hasPrefix("codex-dashboard-account-deadline-v2-") })
        let fiveHourReminder = notifications.first { $0.identifier.contains("-5-hour-1h") }
        XCTAssertEqual(fiveHourReminder?.kind, .fiveHourReset)
        XCTAssertEqual(fiveHourReminder?.title, "Codex 5-hour usage resets in one hour")
        XCTAssertTrue(notifications.allSatisfy { !$0.body.contains("\n") })
        let weeklyReminders = notifications.filter { $0.kind == .weeklyReset }
            .sorted { $0.notificationDate < $1.notificationDate }
        let weeklyLeadHours = [48, 43, 38, 33, 28, 23, 18, 13, 8, 3]
        XCTAssertEqual(weeklyReminders.map(\.notificationDate), weeklyLeadHours.map {
            weeklyReset.addingTimeInterval(-TimeInterval($0 * 60 * 60))
        })
        XCTAssertEqual(weeklyReminders.map(\.title), weeklyLeadHours.map {
            "Codex weekly usage resets in \($0) hours"
        })
        XCTAssertEqual(
            Set(notifications.filter { $0.identifier.contains("banked-reset-expiry") }.map(\.title)),
            [
                "Banked Codex reset expires in 24 hours",
                "Banked Codex reset expires in 36 hours",
                "Banked Codex reset expires in 48 hours",
                "Banked Codex reset expires in 72 hours",
                "Banked Codex reset expires in 12 hours",
                "Banked Codex reset expires in 5 hours",
                "Banked Codex reset expires in one hour",
            ]
        )
        XCTAssertTrue(notifications.contains {
            $0.body.contains("Personal’s next banked reset expires ")
        })
        XCTAssertTrue(notifications.filter { $0.identifier.contains("weekly") }.allSatisfy {
            !$0.body.contains("resets at ") && !$0.body.contains("resets tomorrow at ")
        })
    }

    func testScheduledResetReminderDoesNotFreezeUsageSnapshotIntoBody() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let weeklyReset = now.addingTimeInterval(96 * 60 * 60)

        func weeklyReminder(usedPercent: Int) -> ScheduledUsageNotification? {
            let usage = CodexAccountUsageSnapshot(
                usage: CodexAccountUsage(
                    fiveHour: CodexUsageWindow(
                        usedPercent: usedPercent,
                        resetsAt: now.addingTimeInterval(5 * 60 * 60)
                    ),
                    weekly: CodexUsageWindow(usedPercent: usedPercent, resetsAt: weeklyReset),
                    bankedResets: CodexBankedResetSummary(availableCount: 0, nextExpiration: nil)
                ),
                fetchedAt: now
            )
            return scheduledNotifications(
                for: [savedAccount],
                usageByAccountID: [savedAccount.id: usage],
                now: now
            ).first { $0.identifier.contains("-weekly-48h") }
        }

        let earlySnapshot = weeklyReminder(usedPercent: 3)
        let laterSnapshot = weeklyReminder(usedPercent: 83)

        XCTAssertEqual(earlySnapshot?.body, laterSnapshot?.body)
        XCTAssertFalse(earlySnapshot?.body.contains("%") == true)
        XCTAssertTrue(earlySnapshot?.body.hasPrefix("Personal’s Weekly usage resets ") == true)
    }

    func testFiveHourReminderUsesFreshUsageAndStopsWhenAllowanceIsExhausted() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let account = account(named: "Personal")
        let fiveHourReset = now.addingTimeInterval(2 * 60 * 60)
        let weeklyReset = now.addingTimeInterval(4 * 24 * 60 * 60)
        func snapshot(fiveHourUsed: Int, weeklyUsed: Int) -> CodexAccountUsageSnapshot {
            CodexAccountUsageSnapshot(
                usage: CodexAccountUsage(
                    fiveHour: CodexUsageWindow(usedPercent: fiveHourUsed, resetsAt: fiveHourReset),
                    weekly: CodexUsageWindow(usedPercent: weeklyUsed, resetsAt: weeklyReset)
                ),
                fetchedAt: now
            )
        }
        let initial = snapshot(fiveHourUsed: 20, weeklyUsed: 30)
        let reminder = try XCTUnwrap(scheduledNotifications(
            for: [account], usageByAccountID: [account.id: initial], now: now
        ).first { $0.kind == .fiveHourReset })
        let fresh = snapshot(fiveHourUsed: 60, weeklyUsed: 30)
        let refreshed = UsageNotificationPlanner.refreshedContent(
            for: reminder, using: fresh, now: now
        )
        XCTAssertTrue(refreshed?.body.contains("5-hour: 40% left") == true)
        XCTAssertNil(UsageNotificationPlanner.refreshedContent(
            for: reminder, using: snapshot(fiveHourUsed: 100, weeklyUsed: 30), now: now
        ))
        XCTAssertNil(UsageNotificationPlanner.refreshedContent(
            for: reminder, using: snapshot(fiveHourUsed: 60, weeklyUsed: 100), now: now
        ))
    }

    func testRefreshesScheduledReminderFromMatchingDeliveryTimeSnapshot() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let weeklyReset = now.addingTimeInterval(48 * 60 * 60)
        let scheduledSnapshot = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 3, resetsAt: now.addingTimeInterval(5 * 60 * 60)),
                weekly: CodexUsageWindow(usedPercent: 3, resetsAt: weeklyReset)
            ),
            fetchedAt: now
        )
        let notification = try XCTUnwrap(
            UsageNotificationPlanner.deadlineNotificationCandidates(
                for: [savedAccount],
                usageByAccountID: [savedAccount.id: scheduledSnapshot],
                now: now
            ).first { $0.identifier.contains("-weekly-48h") }
        )
        let deliverySnapshot = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 40, resetsAt: now.addingTimeInterval(3 * 60 * 60)),
                weekly: CodexUsageWindow(usedPercent: 83, resetsAt: weeklyReset),
                bankedResets: CodexBankedResetSummary(availableCount: 1, nextExpiration: nil)
            ),
            fetchedAt: now.addingTimeInterval(60)
        )

        let refreshed = UsageNotificationPlanner.refreshedContent(
            for: notification,
            using: deliverySnapshot,
            now: now.addingTimeInterval(60)
        )

        XCTAssertTrue(refreshed?.body.contains("Personal’s Weekly: 17% left") == true)
        XCTAssertTrue(refreshed?.body.contains("⏱ 5-hour 60% · 🎟 Banked 1") == true)
        XCTAssertFalse(refreshed?.body.contains("📅 Weekly 17%") == true)
    }

    func testResetReminderShowsWeeklyUsageChangeOnlyWithinTheSameWeeklyPeriod() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let account = account(named: "Personal")
        let weeklyReset = now.addingTimeInterval(48 * 60 * 60)
        let current = CodexAccountUsageSnapshot(usage: CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 40, resetsAt: now.addingTimeInterval(60 * 60)),
            weekly: CodexUsageWindow(usedPercent: 70, resetsAt: weeklyReset)
        ), fetchedAt: now)
        let reminders = UsageNotificationPlanner.deadlineNotificationCandidates(
            for: [account], usageByAccountID: [account.id: current], now: now
        )
        for kind in [ScheduledUsageNotificationKind.fiveHourReset, .weeklyReset] {
            let reminder = try XCTUnwrap(reminders.first { $0.kind == kind })
            let previous = CodexUsageWindow(usedPercent: 65, resetsAt: weeklyReset)
            let message = try XCTUnwrap(UsageNotificationPlanner.refreshedContent(
                for: reminder, using: current, previousReminderWeeklyUsage: previous, now: now
            ))
            XCTAssertTrue(message.body.contains("30% left · 5 pts used since last reminder"))
            XCTAssertEqual(message.body.split(separator: "\n").count, 2)

            let otherPeriod = CodexUsageWindow(usedPercent: 65, resetsAt: weeklyReset.addingTimeInterval(-7 * 86400))
            let higherUsage = CodexUsageWindow(usedPercent: 75, resetsAt: weeklyReset)
            for baseline in [nil, otherPeriod, higherUsage] {
                let message = try XCTUnwrap(UsageNotificationPlanner.refreshedContent(
                    for: reminder, using: current, previousReminderWeeklyUsage: baseline, now: now
                ))
                XCTAssertTrue(message.body.contains("30%"))
                XCTAssertFalse(message.body.contains("pts used since last reminder"))
            }
        }
    }

    func testOmitsEmptyBankedResetsFromUsageNotifications() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let account = account(named: "Personal")
        let fiveHourReset = now.addingTimeInterval(5 * 60 * 60)
        let weeklyReset = now.addingTimeInterval(48 * 60 * 60)
        let current = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 60, resetsAt: fiveHourReset),
                weekly: CodexUsageWindow(usedPercent: 30, resetsAt: weeklyReset),
                bankedResets: CodexBankedResetSummary(availableCount: 0, nextExpiration: nil)
            ),
            fetchedAt: now
        )
        let reminder = try XCTUnwrap(UsageNotificationPlanner.deadlineNotificationCandidates(
            for: [account], usageByAccountID: [account.id: current], now: now
        ).first { $0.kind == .weeklyReset })
        let refreshed = UsageNotificationPlanner.refreshedContent(for: reminder, using: current, now: now)
        XCTAssertTrue(refreshed?.body.hasSuffix("⏱ 5-hour 40%") == true)

        let previous = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 20, resetsAt: fiveHourReset),
            weekly: current.usage.weekly
        )
        let thresholds = UsageNotificationPlanner.windowNotifications(
            for: [account], usageByAccountID: [account.id: current],
            previousObservations: [account.id: previous], now: now
        )
        XCTAssertEqual(thresholds.count, 1)
        XCTAssertTrue(thresholds[0].body.hasSuffix("📅 Weekly 70%"))
        XCTAssertFalse(thresholds[0].body.contains("⏱ 5-hour 40%"))
    }

    func testRejectsDeliveryTimeSnapshotForChangedDeadline() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let scheduledReset = now.addingTimeInterval(48 * 60 * 60)
        let notification = try XCTUnwrap(
            UsageNotificationPlanner.deadlineNotificationCandidates(
                for: [savedAccount],
                usageByAccountID: [
                    savedAccount.id: CodexAccountUsageSnapshot(
                        usage: CodexAccountUsage(
                            fiveHour: nil,
                            weekly: CodexUsageWindow(usedPercent: 3, resetsAt: scheduledReset)
                        ),
                        fetchedAt: now
                    ),
                ],
                now: now
            ).first { $0.identifier.contains("-weekly-48h") }
        )
        let changed = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: nil,
                weekly: CodexUsageWindow(
                    usedPercent: 83,
                    resetsAt: scheduledReset.addingTimeInterval(10 * 60)
                )
            ),
            fetchedAt: now.addingTimeInterval(60)
        )

        XCTAssertNil(UsageNotificationPlanner.refreshedContent(for: notification, using: changed, now: now))
    }

    func testPlansOneDeadlineUpdateWhenTheWarningTimeHasPassed() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let original = UsageNotificationPlanner.deadlineNotificationCandidates(
            for: [savedAccount],
            usageByAccountID: [
                savedAccount.id: snapshot(
                    fiveHourReset: nil,
                    weeklyReset: now.addingTimeInterval(5 * 60 * 60),
                    bankedResetExpiration: nil,
                    now: now
                ),
            ],
            now: now
        )
        let revised = UsageNotificationPlanner.deadlineNotificationCandidates(
            for: [savedAccount],
            usageByAccountID: [
                savedAccount.id: snapshot(
                    fiveHourReset: nil,
                    weeklyReset: now.addingTimeInterval(30 * 60),
                    bankedResetExpiration: nil,
                    now: now
                ),
            ],
            now: now
        )
        let previousDeadlines = Dictionary(uniqueKeysWithValues: original.map { ($0.sourceIdentifier, $0.deadlineDate) })

        let updates = UsageNotificationPlanner.deadlineUpdateNotifications(
            from: revised,
            previousDeadlines: previousDeadlines,
            sentUpdates: [:],
            now: now
        )

        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates.first?.title, "Weekly reset time changed")
        XCTAssertTrue(
            UsageNotificationPlanner.deadlineUpdateNotifications(
                from: revised,
                previousDeadlines: previousDeadlines,
                sentUpdates: [revised[0].sourceIdentifier: revised[0].deadlineDate],
                now: now
            ).isEmpty
        )
    }

    func testDoesNotPlanDeadlineUpdateForSmallResetTimeCorrection() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let reset = now.addingTimeInterval(30 * 60)
        let notifications = UsageNotificationPlanner.deadlineNotificationCandidates(
            for: [savedAccount],
            usageByAccountID: [
                savedAccount.id: snapshot(
                    fiveHourReset: nil,
                    weeklyReset: reset,
                    bankedResetExpiration: nil,
                    now: now
                ),
            ],
            now: now
        )

        let updates = UsageNotificationPlanner.deadlineUpdateNotifications(
            from: notifications,
            previousDeadlines: [notifications[0].sourceIdentifier: reset.addingTimeInterval(-60)],
            sentUpdates: [:],
            now: now
        )

        XCTAssertTrue(updates.isEmpty)
    }

    func testDoesNotRepeatDeadlineUpdateForSmallCorrectionAfterDelivery() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let reset = now.addingTimeInterval(30 * 60)
        let notifications = UsageNotificationPlanner.deadlineNotificationCandidates(
            for: [savedAccount],
            usageByAccountID: [
                savedAccount.id: snapshot(
                    fiveHourReset: nil,
                    weeklyReset: reset,
                    bankedResetExpiration: nil,
                    now: now
                ),
            ],
            now: now
        )

        let updates = UsageNotificationPlanner.deadlineUpdateNotifications(
            from: notifications,
            previousDeadlines: [notifications[0].sourceIdentifier: reset.addingTimeInterval(-10 * 60)],
            sentUpdates: [notifications[0].sourceIdentifier: reset.addingTimeInterval(-60)],
            now: now
        )

        XCTAssertTrue(updates.isEmpty)
    }

    func testDoesNotScheduleFiveHourWarningAfterItsLeadTime() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let notifications = scheduledNotifications(
            for: [savedAccount],
            usageByAccountID: [
                savedAccount.id: snapshot(
                    fiveHourReset: now.addingTimeInterval(45 * 60),
                    weeklyReset: nil,
                    bankedResetExpiration: nil,
                    now: now
                ),
            ],
            now: now
        )

        XCTAssertTrue(notifications.isEmpty)
    }

    func testSkipsAllFiveHourImmediateAlertsWhenWeeklyUsageIsExhausted() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let previous = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 80, resetsAt: now.addingTimeInterval(2 * 60 * 60)),
            weekly: CodexUsageWindow(usedPercent: 99, resetsAt: now.addingTimeInterval(5 * 24 * 60 * 60))
        )
        let current = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 10, resetsAt: now.addingTimeInterval(5 * 60 * 60)),
                weekly: CodexUsageWindow(usedPercent: 100, resetsAt: now.addingTimeInterval(5 * 24 * 60 * 60))
            ),
            fetchedAt: now
        )
        let observations = [savedAccount.id: previous]

        XCTAssertTrue(
            UsageNotificationPlanner.windowNotifications(
                for: [savedAccount],
                usageByAccountID: [savedAccount.id: current],
                previousObservations: observations,
                now: now
            ).isEmpty
        )
    }

    func testPlansAnImmediateAlertWhenUsageDropsBeforeTheKnownReset() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let previous = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 80, resetsAt: now.addingTimeInterval(2 * 60 * 60)),
                weekly: CodexUsageWindow(usedPercent: 50, resetsAt: now.addingTimeInterval(5 * 24 * 60 * 60))
            ),
            fetchedAt: now.addingTimeInterval(-30)
        )
        let current = CodexAccountUsageSnapshot(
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

        let alerts = UsageNotificationPlanner.windowNotifications(
            for: [savedAccount],
            usageByAccountID: [savedAccount.id: current],
            previousObservations: [savedAccount.id: previous.usage],
            now: now
        )

        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts.first?.title, "Codex 5-hour usage reset early")
        XCTAssertTrue(alerts.first?.body.contains("Personal’s 5-hour: 20% → 90% early") == true)
        XCTAssertTrue(alerts.first?.body.contains("\n📅 Weekly 50% · 🎟 Banked 2") == true)
    }

    func testWeeklyEarlyResetTitleIdentifiesTheWeeklyLimit() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let previous = CodexAccountUsage(
            fiveHour: nil,
            weekly: CodexUsageWindow(usedPercent: 67, resetsAt: now.addingTimeInterval(24 * 60 * 60))
        )
        let current = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: nil,
                weekly: CodexUsageWindow(usedPercent: 0, resetsAt: now.addingTimeInterval(7 * 24 * 60 * 60))
            ),
            fetchedAt: now
        )

        let alerts = UsageNotificationPlanner.windowNotifications(
            for: [savedAccount],
            usageByAccountID: [savedAccount.id: current],
            previousObservations: [savedAccount.id: previous],
            now: now
        )

        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts.first?.title, "Codex weekly usage reset early")
    }

    func testPlansAnImmediateAlertWhenUsageDropsAfterTheScheduledReset() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let current = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 0, resetsAt: now.addingTimeInterval(5 * 60 * 60)),
                weekly: CodexUsageWindow(usedPercent: 50, resetsAt: now.addingTimeInterval(5 * 24 * 60 * 60)),
                bankedResets: CodexBankedResetSummary(
                    availableCount: 2,
                    nextExpiration: now.addingTimeInterval(24 * 60 * 60)
                )
            ),
            fetchedAt: now
        )
        let previous = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 80, resetsAt: now.addingTimeInterval(-30)),
            weekly: nil
        )

        let alerts = UsageNotificationPlanner.windowNotifications(
            for: [savedAccount],
            usageByAccountID: [savedAccount.id: current],
            previousObservations: [savedAccount.id: previous],
            now: now
        )

        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts.first?.title, "Codex 5-hour usage reset")
        XCTAssertTrue(alerts.first?.body.contains("Personal’s 5-hour reset: 100% left") == true)
        XCTAssertTrue(alerts.first?.body.contains("\n📅 Weekly 50% · 🎟 Banked 2") == true)
    }

    func testPlansAWeeklyResetAlertWhenTheNewCycleIsObserved() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let current = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: nil,
                weekly: CodexUsageWindow(usedPercent: 99, resetsAt: now.addingTimeInterval(7 * 24 * 60 * 60))
            ),
            fetchedAt: now
        )
        let previous = CodexAccountUsage(
            fiveHour: nil,
            weekly: CodexUsageWindow(usedPercent: 20, resetsAt: now.addingTimeInterval(-30))
        )

        let alerts = UsageNotificationPlanner.windowNotifications(
            for: [savedAccount],
            usageByAccountID: [savedAccount.id: current],
            previousObservations: [savedAccount.id: previous],
            now: now
        )

        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts.first?.title, "Codex weekly usage reset")
        XCTAssertTrue(alerts.first?.body.contains("Personal’s Weekly reset: 1% left") == true)
    }

    func testDoesNotCallAShortDeadlineExtensionAReset() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let previous = CodexAccountUsage(
            fiveHour: nil,
            weekly: CodexUsageWindow(usedPercent: 20, resetsAt: now.addingTimeInterval(-30))
        )
        let current = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: nil,
                weekly: CodexUsageWindow(usedPercent: 20, resetsAt: now.addingTimeInterval(30 * 60))
            ),
            fetchedAt: now
        )

        XCTAssertTrue(UsageNotificationPlanner.windowNotifications(
            for: [savedAccount], usageByAccountID: [savedAccount.id: current],
            previousObservations: [savedAccount.id: previous], now: now
        ).isEmpty)
    }

    func testPlansEachUsageThresholdOncePerWindow() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let reset = now.addingTimeInterval(5 * 60 * 60)
        let previous = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 19, resetsAt: reset),
            weekly: CodexUsageWindow(usedPercent: 49, resetsAt: now.addingTimeInterval(5 * 24 * 60 * 60))
        )
        let current = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 81, resetsAt: reset),
                weekly: CodexUsageWindow(usedPercent: 81, resetsAt: now.addingTimeInterval(5 * 24 * 60 * 60))
            ),
            fetchedAt: now
        )

        let alerts = UsageNotificationPlanner.windowNotifications(
            for: [savedAccount],
            usageByAccountID: [savedAccount.id: current],
            previousObservations: [savedAccount.id: previous],
            now: now
        )

        XCTAssertEqual(alerts.count, 4)
        XCTAssertEqual(
            Set(alerts.map(\.title)),
            [
                "Codex 5-hour: less than 50% remaining",
                "Codex 5-hour: less than 20% remaining",
                "Codex Weekly: less than 50% remaining",
                "Codex Weekly: less than 20% remaining",
            ]
        )
        XCTAssertTrue(alerts.allSatisfy { $0.body.contains(": 19% left") })

        let repeatAlerts = UsageNotificationPlanner.windowNotifications(
            for: [savedAccount],
            usageByAccountID: [savedAccount.id: current],
            previousObservations: [savedAccount.id: current.usage],
            now: now
        )
        XCTAssertTrue(repeatAlerts.isEmpty)
    }

    func testDoesNotPlanThresholdAlertsWhenTheWindowHasReset() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let current = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 80, resetsAt: now.addingTimeInterval(5 * 60 * 60)),
                weekly: nil
            ),
            fetchedAt: now
        )
        let previous = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 10, resetsAt: now.addingTimeInterval(-60)),
            weekly: nil
        )

        let alerts = UsageNotificationPlanner.windowNotifications(
            for: [savedAccount], usageByAccountID: [savedAccount.id: current],
            previousObservations: [savedAccount.id: previous], now: now
        )
        XCTAssertEqual(alerts.map(\.title), ["Codex 5-hour usage reset"])
    }

    func testSkipsTheFiveHourEightyPercentThresholdWhenTheResetTimeHasASmallCorrection() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let savedAccount = account(named: "Personal")
        let previous = CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 19, resetsAt: now.addingTimeInterval(5 * 60 * 60)),
            weekly: nil
        )
        let current = CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 21, resetsAt: now.addingTimeInterval(5 * 60 * 60 + 60)),
                weekly: nil
            ),
            fetchedAt: now
        )

        let alerts = UsageNotificationPlanner.windowNotifications(
            for: [savedAccount],
            usageByAccountID: [savedAccount.id: current],
            previousObservations: [savedAccount.id: previous],
            now: now
        )

        XCTAssertTrue(alerts.isEmpty)
    }

    private func scheduledNotifications(
        for accounts: [SavedAccount],
        usageByAccountID: [UUID: CodexAccountUsageSnapshot],
        now: Date
    ) -> [ScheduledUsageNotification] {
        UsageNotificationPlanner.deadlineNotificationCandidates(
            for: accounts, usageByAccountID: usageByAccountID, now: now
        ).filter { $0.notificationDate > now }
    }

    private func account(named name: String) -> SavedAccount {
        SavedAccount(id: UUID(), name: name, createdAt: .now, lastUsedAt: .now, codexAccountID: nil)
    }

    private func snapshot(
        fiveHourReset: Date?,
        weeklyReset: Date?,
        bankedResetExpiration: Date?,
        now: Date
    ) -> CodexAccountUsageSnapshot {
        CodexAccountUsageSnapshot(
            usage: CodexAccountUsage(
                fiveHour: CodexUsageWindow(usedPercent: 25, resetsAt: fiveHourReset),
                weekly: CodexUsageWindow(usedPercent: 50, resetsAt: weeklyReset),
                bankedResets: CodexBankedResetSummary(
                    availableCount: bankedResetExpiration == nil ? 0 : 2,
                    nextExpiration: bankedResetExpiration
                )
            ),
            fetchedAt: now
        )
    }
}
