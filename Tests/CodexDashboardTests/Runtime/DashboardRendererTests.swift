import XCTest

@testable import CodexDashboard

actor StubRendererDevTools: DevToolsServing {
    private let rendererTargets: [DevToolsTarget]
    private var evaluationResult = false
    private var evaluatedExpressions: [String] = []
    private var modelPickerResult: String?
    private var matchingEvaluation: (expression: String, result: Bool)?
    private var failThreadChangesInTargetID: String?

    init(targets: [DevToolsTarget]) {
        rendererTargets = targets
    }

    func mainRendererTargets() -> [DevToolsTarget] {
        rendererTargets
    }

    func evaluateString(_ expression: String, in target: DevToolsTarget, timeout: Duration) -> String? {
        guard expression.contains("codexUIContracts.probeModelPickerControls()") else { return nil }
        evaluatedExpressions.append(expression)
        return modelPickerResult
    }

    func setModelPickerResult(_ result: String) {
        modelPickerResult = result
    }

    func evaluateBoolean(_ expression: String, in target: DevToolsTarget) -> Bool {
        evaluatedExpressions.append(expression)
        if target.id == failThreadChangesInTargetID, expression.contains("applyThreadChanges") { return false }
        if let matchingEvaluation, expression.contains(matchingEvaluation.expression) {
            return matchingEvaluation.result
        }
        return evaluationResult
    }

    func setEvaluationResult(_ result: Bool) {
        evaluationResult = result
    }

    func setEvaluationResult(_ result: Bool, matching expression: String) {
        matchingEvaluation = (expression, result)
    }

    func failThreadChanges(in targetID: String?) {
        failThreadChangesInTargetID = targetID
    }

    func expressions() -> [String] {
        evaluatedExpressions
    }
}

actor SuspendedMountDevTools: DevToolsServing {
    func evaluateString(_ expression: String, in target: DevToolsTarget, timeout: Duration) -> String? { nil }

    private let target: DevToolsTarget
    private var mountContinuation: CheckedContinuation<Void, Never>?
    private var evaluatedExpressions: [String] = []

    init(target: DevToolsTarget) {
        self.target = target
    }

    func mainRendererTargets() -> [DevToolsTarget] {
        [target]
    }

    func evaluateBoolean(_ expression: String, in target: DevToolsTarget) async -> Bool {
        evaluatedExpressions.append(expression)
        if expression == "mount" {
            await withCheckedContinuation { continuation in
                mountContinuation = continuation
            }
        }
        return true
    }

    func mountHasStarted() -> Bool {
        mountContinuation != nil
    }

    func resumeMount() {
        mountContinuation?.resume()
        mountContinuation = nil
    }

    func expressions() -> [String] {
        evaluatedExpressions
    }
}

actor OrderedSnapshotDevTools: DevToolsServing {
    func evaluateString(_ expression: String, in target: DevToolsTarget, timeout: Duration) -> String? { nil }

    private let target: DevToolsTarget
    private var oldSnapshotContinuation: CheckedContinuation<Void, Never>?
    private var completedSnapshots: [String] = []

    init(target: DevToolsTarget) {
        self.target = target
    }

    func mainRendererTargets() -> [DevToolsTarget] { [target] }

    func evaluateBoolean(_ expression: String, in target: DevToolsTarget) async -> Bool {
        guard expression.contains("applyThreads") || expression.contains("applyThreadChanges") else { return true }
        if expression.contains("Old snapshot") {
            await withCheckedContinuation { continuation in
                oldSnapshotContinuation = continuation
            }
            completedSnapshots.append("old")
        } else if expression.contains("New snapshot") {
            completedSnapshots.append("new")
        } else if expression.contains("Middle snapshot") {
            completedSnapshots.append("middle")
        } else if expression.contains("Latest snapshot") {
            completedSnapshots.append("latest")
        }
        return true
    }

    func oldSnapshotHasStarted() -> Bool {
        oldSnapshotContinuation != nil
    }

    func resumeOldSnapshot() {
        oldSnapshotContinuation?.resume()
        oldSnapshotContinuation = nil
    }

    func completedSnapshotOrder() -> [String] {
        completedSnapshots
    }
}

actor RendererPollingDevTools: DevToolsServing {
    func evaluateString(_ expression: String, in target: DevToolsTarget, timeout: Duration) -> String? { nil }

    private let target: DevToolsTarget
    private var targetRequestCount = 0
    private var booleanEvaluationCount = 0

    init(target: DevToolsTarget) {
        self.target = target
    }

    func mainRendererTargets() -> [DevToolsTarget] {
        targetRequestCount += 1
        return [target]
    }

    func evaluateBoolean(_ expression: String, in target: DevToolsTarget) -> Bool {
        booleanEvaluationCount += 1
        return true
    }

    func counts() -> (targets: Int, evaluations: Int) {
        (targetRequestCount, booleanEvaluationCount)
    }
}

actor EmptyRendererPollingDevTools: DevToolsServing {
    func evaluateString(_ expression: String, in target: DevToolsTarget, timeout: Duration) -> String? { nil }

    private var targetRequestCount = 0

    func mainRendererTargets() -> [DevToolsTarget] {
        targetRequestCount += 1
        return []
    }

    func evaluateBoolean(_ expression: String, in target: DevToolsTarget) -> Bool { true }

    func requests() -> Int { targetRequestCount }
}

actor FailingRendererDevTools: DevToolsServing {
    func evaluateString(_ expression: String, in target: DevToolsTarget, timeout: Duration) -> String? { nil }

    private let staleTarget: DevToolsTarget
    private let freshTarget: DevToolsTarget
    private var targetRequestCount = 0

    init(staleTarget: DevToolsTarget, freshTarget: DevToolsTarget) {
        self.staleTarget = staleTarget
        self.freshTarget = freshTarget
    }

    func mainRendererTargets() -> [DevToolsTarget] {
        targetRequestCount += 1
        return targetRequestCount == 1 ? [staleTarget] : [freshTarget]
    }

    func evaluateBoolean(_ expression: String, in target: DevToolsTarget) throws -> Bool {
        throw DashboardError.invalidDevToolsResponse
    }

    func requests() -> Int { targetRequestCount }
}

actor PromptLibraryRendererDevTools: DevToolsServing {
    private let target: DevToolsTarget
    private var exportedLibrary: String
    private var pendingLibrary: String?
    private var booleanExpressions: [String] = []
    private var stringExpressions: [String] = []

    init(target: DevToolsTarget, exportedLibrary: String, pendingLibrary: String? = nil) {
        self.target = target
        self.exportedLibrary = exportedLibrary
        self.pendingLibrary = pendingLibrary
    }

    func mainRendererTargets() -> [DevToolsTarget] { [target] }

    func evaluateBoolean(_ expression: String, in target: DevToolsTarget) -> Bool {
        booleanExpressions.append(expression)
        return true
    }

    func evaluateString(_ expression: String, in target: DevToolsTarget, timeout: Duration) -> String? {
        stringExpressions.append(expression)
        if expression.contains("exportPendingPromptLibrary") { return pendingLibrary }
        return exportedLibrary
    }

    func expressions() -> [String] { booleanExpressions }

    func promptLibraryReadCount() -> Int {
        stringExpressions.filter { $0.contains("exportPromptLibrary") || $0.contains("exportPendingPromptLibrary") }.count
    }

    func setPendingLibrary(_ library: String?) {
        pendingLibrary = library
    }
}

actor MultiTargetPromptLibraryRendererDevTools: DevToolsServing {
    private let targets: [DevToolsTarget]
    private let exportedLibrary: String
    private var pendingLibraryByTargetID: [String: String?]
    private var acknowledgements: [String] = []

    init(
        targets: [DevToolsTarget],
        exportedLibrary: String,
        pendingLibraryByTargetID: [String: String?]
    ) {
        self.targets = targets
        self.exportedLibrary = exportedLibrary
        self.pendingLibraryByTargetID = pendingLibraryByTargetID
    }

    func mainRendererTargets() -> [DevToolsTarget] { targets }

    func evaluateBoolean(_ expression: String, in target: DevToolsTarget) -> Bool {
        if expression.contains("acknowledgePendingPromptLibrary") {
            acknowledgements.append(target.id)
            pendingLibraryByTargetID[target.id] = nil
        }
        return true
    }

    func evaluateString(_ expression: String, in target: DevToolsTarget, timeout: Duration) -> String? {
        if expression.contains("exportPendingPromptLibrary") {
            return pendingLibraryByTargetID[target.id] ?? nil
        }
        return exportedLibrary
    }

    func acknowledgementTargetIDs() -> [String] { acknowledgements }

    func pendingLibrary(for targetID: String) -> String? { pendingLibraryByTargetID[targetID] ?? nil }
}

actor AccountPopoverRendererDevTools: DevToolsServing {
    private let targets: [DevToolsTarget]
    private let actions: [String: String]

    private var losesAcknowledgement = false
    private var losesCompletion = false
    private(set) var completionAttempts = 0

    init(target: DevToolsTarget, action: String?, losesAcknowledgement: Bool = false, losesCompletion: Bool = false) {
        self.losesAcknowledgement = losesAcknowledgement
        self.losesCompletion = losesCompletion
        self.targets = [target]
        self.actions = action.map { [target.id: $0] } ?? [:]
    }

    init(targets: [DevToolsTarget], actions: [String: String]) {
        self.targets = targets
        self.actions = actions
    }

    func mainRendererTargets() -> [DevToolsTarget] { targets }

    func evaluateBoolean(_ expression: String, in target: DevToolsTarget) throws -> Bool {
        if expression.contains("acknowledgeAccountPopoverAction"), losesAcknowledgement {
            losesAcknowledgement = false
            throw DashboardError.devToolsTimedOut
        }
        if expression.contains("completeAccountPopoverAction") {
            completionAttempts += 1
            if losesCompletion {
                losesCompletion = false
                throw DashboardError.devToolsTimedOut
            }
        }
        return true
    }

    func evaluateString(_ expression: String, in target: DevToolsTarget, timeout: Duration) -> String? {
        actions[target.id]
    }
}

@MainActor
final class DashboardRendererTests: XCTestCase {
    func testRepeatedAccountPollDoesNotRepeatActionAndRetriesCompletionDelivery() async throws {
        let target = DevToolsTarget(id: "main", type: "page", url: "app://-/index.html",
                                   webSocketURL: "ws://127.0.0.1/main")
        let action = AccountPopoverAction(requestID: "lost-response", kind: .restartForSignIn, accountID: nil)
        let devTools = AccountPopoverRendererDevTools(
            target: target, action: String(data: try JSONEncoder().encode(action), encoding: .utf8),
            losesAcknowledgement: true, losesCompletion: true
        )
        let renderer = try DashboardRenderer(devTools: devTools,
            injectionBundle: InjectionBundle(version: "test", mountExpression: "true"))
        let first = await renderer.pollAccountPopoverAction()
        let repeated = await renderer.pollAccountPopoverAction()
        XCTAssertEqual(first, .action(action))
        XCTAssertEqual(repeated, .empty)
        await renderer.completeAccountPopoverAction(action, snapshot: AccountPopoverSnapshot(
            accounts: [], activeAccountID: nil, statusMessage: "Wait for active chats to finish.",
            isBusy: false, usageBlockage: nil
        ))
        let afterLostCompletion = await renderer.pollAccountPopoverAction()
        XCTAssertEqual(afterLostCompletion, .empty)
        let completionAttempts = await devTools.completionAttempts
        XCTAssertEqual(completionAttempts, 2)
    }

    func testUnavailableAccountPollRediscoversTargetsWithoutWaitingForHealthDeadline() async throws {
        let devTools = EmptyRendererPollingDevTools()
        let renderer = try DashboardRenderer(devTools: devTools,
            injectionBundle: InjectionBundle(version: "test", mountExpression: "true"))
        let first = await renderer.pollAccountPopoverAction()
        let second = await renderer.pollAccountPopoverAction()
        XCTAssertEqual(first, .unavailable)
        XCTAssertEqual(second, .unavailable)
        let requests = await devTools.requests()
        XCTAssertEqual(requests, 2)
    }

    func testEmptyRendererTargetsAreCachedUntilRefreshDeadline() async throws {
        let devTools = EmptyRendererPollingDevTools()
        var currentDate = Date(timeIntervalSince1970: 1_000)
        let renderer = try DashboardRenderer(
            devTools: devTools,
            injectionBundle: InjectionBundle(version: "test", mountExpression: "true"),
            healthCheckInterval: 30,
            now: { currentDate }
        )

        let initialTargets = await renderer.targets()
        let cachedTargets = await renderer.targets()
        let cachedRequestCount = await devTools.requests()
        XCTAssertTrue(initialTargets.isEmpty)
        XCTAssertTrue(cachedTargets.isEmpty)
        XCTAssertEqual(cachedRequestCount, 1)

        currentDate.addTimeInterval(31)
        let refreshedTargets = await renderer.targets()
        let refreshedRequestCount = await devTools.requests()
        XCTAssertTrue(refreshedTargets.isEmpty)
        XCTAssertEqual(refreshedRequestCount, 2)
    }

    func testFailedRemountDoesNotCacheRendererAsHealthy() async throws {
        let target = DevToolsTarget(id: "main", type: "page", url: "app://-/index.html",
                                   webSocketURL: "ws://127.0.0.1/main")
        let devTools = StubRendererDevTools(targets: [target])
        let bundle = InjectionBundle(version: "test", mountExpression: "mount")
        var currentDate = Date(timeIntervalSince1970: 1_000)
        let renderer = try DashboardRenderer(
            devTools: devTools, injectionBundle: bundle, healthCheckInterval: 30, now: { currentDate }
        )
        let snapshot = DashboardSnapshot(threads: [])
        await devTools.setEvaluationResult(true)
        try await renderer.synchronize(snapshot, on: [target])
        currentDate.addTimeInterval(31)
        await devTools.setEvaluationResult(false)

        for _ in 0..<2 {
            do {
                try await renderer.synchronize(snapshot, on: [target])
                XCTFail("Expected the unhealthy renderer to fail mounting")
            } catch DashboardError.mountFailed {
                continue
            }
        }

        let expressions = await devTools.expressions()
        XCTAssertEqual(expressions.filter { $0 == bundle.healthCheckExpression }.count, 2)
        XCTAssertEqual(expressions.filter { $0 == bundle.mountExpression }.count, 3)
    }

    func testSnapshotDeliveryEmbedsThreadPayloadOnce() throws {
        let marker = "unique-snapshot-payload-marker"
        let snapshot = DashboardSnapshot(threads: [.fixture(title: marker)])

        let expression = try RendererScript.deliverThreads(snapshot.threads)

        XCTAssertEqual(expression.components(separatedBy: marker).count - 1, 1)
        XCTAssertTrue(expression.contains("applyThreads"))
    }

    func testConsumesAccountPopoverActionFromRenderer() async throws {
        let accountID = UUID()
        let target = DevToolsTarget(
            id: "main",
            type: "page",
            url: "app://-/index.html",
            webSocketURL: "ws://127.0.0.1/main"
        )
        let devTools = AccountPopoverRendererDevTools(
            target: target,
            action: "{\"requestID\":\"request-1\",\"kind\":\"refreshUsage\",\"accountID\":\"\(accountID.uuidString)\"}"
        )
        let renderer = try DashboardRenderer(
            devTools: devTools,
            injectionBundle: InjectionBundle(version: "test", mountExpression: "true")
        )

        let result = await renderer.pollAccountPopoverAction()

        XCTAssertEqual(
            result,
            .action(AccountPopoverAction(requestID: "request-1", kind: .refreshUsage, accountID: accountID))
        )
    }

    func testAccountActionIsConsumedFromSecondWindow() async throws {
        let targets = ["first", "second"].map {
            DevToolsTarget(id: $0, type: "page", url: "app://-/index.html",
                           webSocketURL: "ws://127.0.0.1/\($0)")
        }
        for firstResult in ["null", RendererScript.accountPopoverUnavailable, RendererScript.reviewActionPending, "invalid"] {
            let renderer = try DashboardRenderer(
                devTools: AccountPopoverRendererDevTools(targets: targets, actions: [
                    "first": firstResult,
                    "second": "{\"requestID\":\"request-2\",\"kind\":\"saveCurrentAccount\"}",
                ]),
                injectionBundle: InjectionBundle(version: "test", mountExpression: "true")
            )
            let result = await renderer.pollAccountPopoverAction()
            XCTAssertEqual(result, .action(AccountPopoverAction(requestID: "request-2", kind: .saveCurrentAccount, accountID: nil)))
        }
    }

    func testAccountPopoverPollDistinguishesEmptyQueueFromUnavailableRenderer() async throws {
        let target = DevToolsTarget(
            id: "main",
            type: "page",
            url: "app://-/index.html",
            webSocketURL: "ws://127.0.0.1/main"
        )
        let emptyRenderer = try DashboardRenderer(
            devTools: AccountPopoverRendererDevTools(target: target, action: "null"),
            injectionBundle: InjectionBundle(version: "test", mountExpression: "true")
        )
        let unavailableRenderer = try DashboardRenderer(
            devTools: AccountPopoverRendererDevTools(
                target: target,
                action: RendererScript.accountPopoverUnavailable
            ),
            injectionBundle: InjectionBundle(version: "test", mountExpression: "true")
        )

        let emptyResult = await emptyRenderer.pollAccountPopoverAction()
        let unavailableResult = await unavailableRenderer.pollAccountPopoverAction()

        XCTAssertEqual(emptyResult, .empty)
        XCTAssertEqual(unavailableResult, .unavailable)
    }

    func testOpeningThreadDispatchesItsRoute() async throws {
        let target = DevToolsTarget(
            id: "main",
            type: "page",
            url: "app://-/index.html",
            webSocketURL: "ws://127.0.0.1/main"
        )
        let devTools = StubRendererDevTools(targets: [target])
        await devTools.setEvaluationResult(true)
        let renderer = try DashboardRenderer(
            devTools: devTools,
            injectionBundle: InjectionBundle(version: "test", mountExpression: "true")
        )

        await renderer.openThread("thread/with spaces")

        let expressions = await devTools.expressions()
        let expression = try XCTUnwrap(expressions.last)
        XCTAssertTrue(expression.contains("navigate-to-route"))
        XCTAssertTrue(expression.contains("encodeURIComponent"))
        XCTAssertTrue(expression.contains("thread"))
    }

    func testDashboardSnapshotContainsOnlyDashboardFields() throws {
        let snapshot = DashboardSnapshot(threads: [
            .fixture(latestLifecycleEvent: ThreadLifecycleEvent(kind: .completed, timestamp: .now))
        ])

        let data = try JSONEncoder().encode(snapshot)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let threads = try XCTUnwrap(object["threads"] as? [[String: Any]])

        XCTAssertEqual(threads.first?["title"] as? String, "Thread")
        XCTAssertEqual(threads.first?["latestLifecycleEventKind"] as? String, "completed")
    }

    func testPreparingForRestartRestoresMaintenance() async throws {
        let renderer = try DashboardRenderer(
            devTools: StubRendererDevTools(targets: []),
            injectionBundle: InjectionBundle(version: "test", mountExpression: "true")
        )
        let outcome = try await renderer.disable()
        XCTAssertEqual(outcome, .rendererUnavailable)
        XCTAssertFalse(renderer.maintainsDashboard)

        renderer.prepareForRestart()

        XCTAssertTrue(renderer.maintainsDashboard)
    }

    func testFailedDisableKeepsDashboardMaintenanceEnabled() async throws {
        let target = DevToolsTarget(
            id: "main",
            type: "page",
            url: "app://-/index.html",
            webSocketURL: "ws://127.0.0.1/main"
        )
        let devTools = StubRendererDevTools(targets: [target])
        let renderer = try DashboardRenderer(
            devTools: devTools,
            injectionBundle: InjectionBundle(version: "test", mountExpression: "true")
        )

        do {
            _ = try await renderer.disable()
            XCTFail("Expected the renderer to reject dashboard removal")
        } catch DashboardError.disableFailed {
            XCTAssertTrue(renderer.maintainsDashboard)
        }

        await devTools.setEvaluationResult(true)
        let disabled = try await renderer.disable()
        XCTAssertEqual(disabled, .disabled)
        XCTAssertFalse(renderer.maintainsDashboard)
    }

}
