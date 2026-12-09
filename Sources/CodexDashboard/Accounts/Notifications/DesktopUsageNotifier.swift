import Foundation
import UserNotifications

@MainActor
protocol DesktopUsageNotifying {
    func setDeadlineUsageRefreshHandler(_ handler: @escaping DeadlineUsageRefreshHandler)
    func updateNotifications(
        for accounts: [SavedAccount],
        usageByAccountID: [UUID: CodexAccountUsageSnapshot]
    ) async
}

@MainActor
struct NoopDesktopUsageNotifier: DesktopUsageNotifying {
    func setDeadlineUsageRefreshHandler(_ handler: @escaping DeadlineUsageRefreshHandler) {}

    func updateNotifications(
        for accounts: [SavedAccount],
        usageByAccountID: [UUID: CodexAccountUsageSnapshot]
    ) async {}
}

@MainActor
final class DesktopUsageNotifier: DesktopUsageNotifying {
    private struct Delivery {
        let notification: ScheduledUsageNotification
        let task: Task<Void, Never>
    }

    private static let fallbackDelay: TimeInterval = 30

    private let notificationCenter: any DesktopNotificationCenter
    private let updateContext: UsageNotificationUpdateCoordinator
    private var history: UsageNotificationHistory { updateContext.history }
    private var deadlineUsageRefresh: DeadlineUsageRefreshHandler?
    private var liveDeliveriesByIdentifier: [String: Delivery] = [:]

    init(
        notificationCenter: any DesktopNotificationCenter = SystemDesktopNotificationCenter(),
        userDefaults: UserDefaults = .standard
    ) {
        self.notificationCenter = notificationCenter
        updateContext = UsageNotificationUpdateCoordinator(userDefaults: userDefaults, channel: .desktop)
    }

    static func sendReminderPreview() async throws -> Bool {
        let now = Date.now
        let account = SavedAccount(id: UUID(), name: "Example", createdAt: now, lastUsedAt: now, codexAccountID: nil)
        let weeklyReset = now.addingTimeInterval(24 * 60 * 60)
        let snapshot = CodexAccountUsageSnapshot(usage: CodexAccountUsage(
            fiveHour: CodexUsageWindow(usedPercent: 40, resetsAt: now.addingTimeInterval(60 * 60)),
            weekly: CodexUsageWindow(usedPercent: 70, resetsAt: weeklyReset),
            bankedResets: CodexBankedResetSummary(availableCount: 1, nextExpiration: nil)
        ), fetchedAt: now)
        let reminders = UsageNotificationPlanner.deadlineNotificationCandidates(
            for: [account], usageByAccountID: [account.id: snapshot], now: now
        )
        let previous = CodexUsageWindow(usedPercent: 65, resetsAt: weeklyReset)
        guard let reminder = reminders.first(where: { $0.kind == .fiveHourReset }),
              let preview = UsageNotificationPlanner.refreshedContent(
                for: reminder, using: snapshot, previousReminderWeeklyUsage: previous, now: now
              ) else { throw CocoaError(.coderInvalidValue) }
        let center = SystemDesktopNotificationCenter()
        guard await center.requestAuthorizationIfNeeded() else { return false }
        let content = UNMutableNotificationContent()
        content.title = preview.title
        content.body = preview.body
        content.sound = .default
        try await center.add(UNNotificationRequest(identifier: "codex-dashboard-usage-preview", content: content, trigger: nil))
        return true
    }

    deinit {
        liveDeliveriesByIdentifier.values.forEach { $0.task.cancel() }
    }

    func setDeadlineUsageRefreshHandler(_ handler: @escaping DeadlineUsageRefreshHandler) {
        deadlineUsageRefresh = handler
    }

    func updateNotifications(
        for accounts: [SavedAccount],
        usageByAccountID: [UUID: CodexAccountUsageSnapshot]
    ) async {
        await updateContext.perform(
            for: accounts,
            usageByAccountID: usageByAccountID,
            now: { .now }
        ) { plan, currentDate in
            await apply(plan, for: accounts, usageByAccountID: usageByAccountID, now: currentDate)
        }
    }

    private func apply(
        _ plan: UsageNotificationPlanner.Plan,
        for accounts: [SavedAccount],
        usageByAccountID: [UUID: CodexAccountUsageSnapshot],
        now currentDate: Date
    ) async {
        var requestsByIdentifier = Dictionary(
            uniqueKeysWithValues: plan.scheduled.map { ($0.identifier, $0) }
        )
        for notification in plan.deadlinesWithoutUpdateAlerts where
            !notification.isDeadlineUpdate
                && notification.notificationDate.addingTimeInterval(Self.fallbackDelay) > currentDate
        {
            requestsByIdentifier[notification.identifier] = notification
        }
        let requests = requestsByIdentifier.values
            .filter { !wasDelivered($0) }
            .sorted { $0.identifier < $1.identifier }
        let pendingRequests = await notificationCenter.pendingRequests()
        let existingIdentifiers = pendingRequests.compactMap { request in
            UsageDeadlineNotificationID.isDeadlineIdentifier(request.identifier) ? request.identifier : nil
        }
        notificationCenter.removePendingRequests(withIdentifiers: existingIdentifiers)
        await removeOutdatedDeliveredNotifications(using: usageByAccountID)

        let immediateNotifications = plan.immediate
        guard !requests.isEmpty || !immediateNotifications.isEmpty, await notificationCenter.requestAuthorizationIfNeeded() else {
            cancelAllLiveTasks()
            if immediateNotifications.isEmpty {
                history.saveObservations(for: accounts, usageByAccountID: usageByAccountID)
            }
            return
        }
        reconcileLiveDeliveries(requests.filter { !$0.isDeadlineUpdate }, now: currentDate)
        for notification in requests {
            let content = UNMutableNotificationContent()
            if notification.isDeadlineUpdate {
                content.title = notification.title
                content.body = notification.body
            } else {
                content.title = "Check Codex usage"
                content.body = "\(notification.accountName)’s usage deadline was last recorded as \(UsageNotificationPlanner.formattedDeadline(notification.deadlineDate)). Open Codex Dashboard for current usage."
            }
            content.userInfo["deadlineTimestamp"] = notification.deadlineDate.timeIntervalSince1970
            content.sound = .default
            let trigger = UNCalendarNotificationTrigger(
                dateMatching: Calendar.current.dateComponents(
                    [.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second],
                    from: notification.notificationDate.addingTimeInterval(
                        notification.isDeadlineUpdate ? 0 : Self.fallbackDelay
                    )
                ),
                repeats: false
            )
            do {
                try await notificationCenter.add(
                    UNNotificationRequest(
                        identifier: notification.identifier,
                        content: content,
                        trigger: trigger
                    )
                )
                if notification.isDeadlineUpdate {
                    history.saveDeadlines([notification], for: .known)
                    history.saveDeadlines([notification], for: .updates)
                }
            } catch {
                // Keep the previous deadline so a later refresh can retry an
                // immediate revised-deadline alert that macOS rejected.
            }
        }
        var deliveredImmediateIdentifiers = history.deliveredImmediateIdentifiers()
        var immediateDeliveryFailed = false
        for notification in immediateNotifications where !deliveredImmediateIdentifiers.contains(notification.identifier) {
            let content = UNMutableNotificationContent()
            content.title = notification.title
            content.body = notification.body
            content.sound = .default
            do {
                try await notificationCenter.add(UNNotificationRequest(
                    identifier: notification.identifier,
                    content: content,
                    trigger: nil
                ))
                deliveredImmediateIdentifiers.insert(notification.identifier)
                history.recordImmediateDelivery(notification.identifier)
            } catch {
                immediateDeliveryFailed = true
            }
        }
        if !immediateDeliveryFailed {
            history.saveObservations(for: accounts, usageByAccountID: usageByAccountID)
        }
    }

    private func reconcileLiveDeliveries(
        _ notifications: [ScheduledUsageNotification],
        now: Date
    ) {
        let desired = Dictionary(uniqueKeysWithValues: notifications.map { ($0.identifier, $0) })
        for identifier in Set(liveDeliveriesByIdentifier.keys).subtracting(desired.keys) {
            cancelLiveTask(identifier)
        }
        for notification in notifications {
            if liveDeliveriesByIdentifier[notification.identifier]?.notification == notification { continue }
            cancelLiveTask(notification.identifier)
            let delay = max(0, notification.notificationDate.timeIntervalSince(now))
            let task = Task { [weak self] in
                if delay > 0 {
                    try? await Task.sleep(for: .seconds(delay))
                }
                guard !Task.isCancelled else { return }
                await self?.deliverFresh(notification)
            }
            liveDeliveriesByIdentifier[notification.identifier] = Delivery(notification: notification, task: task)
        }
    }

    private func deliverFresh(_ notification: ScheduledUsageNotification) async {
        guard liveDeliveriesByIdentifier[notification.identifier]?.notification == notification,
              !wasDelivered(notification),
              let deadlineUsageRefresh,
              let snapshot = await deadlineUsageRefresh(notification.accountID),
              !Task.isCancelled,
              liveDeliveriesByIdentifier[notification.identifier]?.notification == notification,
              !wasDelivered(notification)
        else { return }
        guard let refreshed = UsageNotificationPlanner.refreshedContent(
            for: notification, using: snapshot,
            previousReminderWeeklyUsage: history.weeklyUsageAtPreviousReminder(for: notification), now: .now
        ) else {
            notificationCenter.removePendingRequests(withIdentifiers: [notification.identifier])
            cancelLiveTask(notification.identifier)
            return
        }

        let content = UNMutableNotificationContent()
        content.title = refreshed.title
        content.body = refreshed.body
        content.userInfo["deadlineTimestamp"] = notification.deadlineDate.timeIntervalSince1970
        content.sound = .default
        do {
            try await notificationCenter.add(
                UNNotificationRequest(identifier: refreshed.identifier, content: content, trigger: nil)
            )
        } catch {
            return
        }
        history.recordDeadlineDelivery(notification, using: snapshot)
        notificationCenter.removePendingRequests(withIdentifiers: [notification.identifier])
        notificationCenter.removeDeliveredNotifications(withIdentifiers: [notification.identifier])
        cancelLiveTask(notification.identifier)
    }

    private func wasDelivered(_ notification: ScheduledUsageNotification) -> Bool {
        guard let deliveredDeadline = history.deliveredDeadline(for: notification.identifier) else {
            return false
        }
        return !UsageNotificationPlanner.deadlinesDifferMeaningfully(
            deliveredDeadline, notification.deadlineDate
        )
    }

    private func removeOutdatedDeliveredNotifications(
        using usageByAccountID: [UUID: CodexAccountUsageSnapshot]
    ) async {
        let delivered = await notificationCenter.deliveredNotifications()
        let outdated = delivered.compactMap { notification -> String? in
            guard let notificationID = UsageDeadlineNotificationID(rawValue: notification.identifier),
                  let snapshot = usageByAccountID[notificationID.accountID] else { return nil }
            let currentDeadline = notificationID.kind.deadline(in: snapshot.usage)
            let recordedDeadline = notification.deadlineDate
                ?? history.deliveredDeadline(for: notificationID.deliveryIdentifier)
            if notification.title.hasPrefix("Codex limit resets in ") {
                return notification.identifier
            }
            guard let currentDeadline else { return notification.identifier }
            if let recordedDeadline,
               UsageNotificationPlanner.deadlinesDifferMeaningfully(recordedDeadline, currentDeadline) {
                return notification.identifier
            }
            return nil
        }
        if !outdated.isEmpty {
            notificationCenter.removeDeliveredNotifications(withIdentifiers: outdated)
        }
    }

    private func cancelLiveTask(_ identifier: String) {
        liveDeliveriesByIdentifier.removeValue(forKey: identifier)?.task.cancel()
    }

    private func cancelAllLiveTasks() {
        liveDeliveriesByIdentifier.values.forEach { $0.task.cancel() }
        liveDeliveriesByIdentifier = [:]
    }
}
