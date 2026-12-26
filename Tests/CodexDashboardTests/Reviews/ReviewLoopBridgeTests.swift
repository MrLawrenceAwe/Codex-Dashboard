import XCTest
@testable import CodexDashboard

@MainActor
final class ReviewLoopBridgeTests: ReviewLoopTestCase {
    func testResumeAdvancesIndependentlyWhileAnotherLoopInspectsItsWorkspace() async throws {
        let store = ReviewTestStore()
        let coordinator = ReviewLoopCoordinator(store: store)
        let driver = ReviewTestDriver()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = ReviewProject(id: "first", name: "First", path: root.appendingPathComponent("first").path)
        try coordinator.apply(startAction(id: "first", kind: .start, projectID: first.id,
                                          projectContext: nil, maxRounds: 2, loopID: nil), projects: [first])
        let slowID = try XCTUnwrap(store.loops.first?.id)
        let other = ReviewProject(id: "other", name: "Other", path: root.appendingPathComponent("other").path)
        try coordinator.apply(startAction(id: "other", kind: .start, projectID: other.id,
                                          projectContext: nil, maxRounds: 2, loopID: nil), projects: [other])
        let otherID = try XCTUnwrap(store.loops.last?.id)
        let devTools = ReviewBridgeDevTools()
        let bridge = ReviewLoopBridge(devTools: devTools, store: store,
                                      stateDatabaseURL: CodexConfiguration.stateDatabaseURL, makeDriver: { _ in driver })
        let inspecting = expectation(description: "First workspace inspection started")
        var release: CheckedContinuation<Void, Never>?
        driver.onWorkspaceAsync = {
            await withCheckedContinuation { continuation in
                release = continuation
                inspecting.fulfill()
            }
        }
        try await devTools.queue(ReviewLoopAction(id: "resume-first", kind: .resume, projectID: nil,
                                                 projectContext: nil, maxRounds: nil, loopID: slowID))
        try await bridge.synchronize(targets: [target], threads: [])
        await fulfillment(of: [inspecting], timeout: 2)
        driver.onWorkspaceAsync = nil
        defer { release?.resume() }

        let launched = expectation(description: "Other review submitted its turn")
        driver.onStartTurn = { launched.fulfill() }
        try await devTools.queue(ReviewLoopAction(id: "resume-other", kind: .resume, projectID: nil,
                                                 projectContext: nil, maxRounds: nil, loopID: otherID))
        try await bridge.synchronize(targets: [target], threads: [])
        await fulfillment(of: [launched], timeout: 2)
        XCTAssertEqual(store.loops.first { $0.id == otherID }?.phase, .running)
        XCTAssertEqual(store.loops.first { $0.id == slowID }?.phase, .waiting)

        driver.onStartTurn = nil
        release?.resume()
        release = nil
        await bridge.waitForOperations()
        XCTAssertEqual(driver.createCalls, 2)
        for id in [slowID, otherID] {
            try await devTools.queue(ReviewLoopAction(id: "stop-\(id)", kind: .stop, projectID: nil,
                                                     projectContext: nil, maxRounds: nil, loopID: id))
            try await bridge.synchronize(targets: [target], threads: [])
            await bridge.waitForOperations()
        }
    }

    func testSlowInspectionDoesNotBlockSnapshotsOrStopReceiptAndStillDrains() async throws {
        let (_, store, driver) = try make()
        let loopID = try XCTUnwrap(store.loops.first?.id)
        let devTools = ReviewBridgeDevTools()
        let bridge = ReviewLoopBridge(devTools: devTools, store: store, stateDatabaseURL: CodexConfiguration.stateDatabaseURL, makeDriver: { _ in driver })
        let inspecting = expectation(description: "Inspection started")
        var release: CheckedContinuation<Void, Never>?
        driver.onWorkspaceAsync = {
            await withCheckedContinuation { continuation in
                release = continuation
                inspecting.fulfill()
            }
        }
        try await devTools.queue(ReviewLoopAction(id: "resume", kind: .resume, projectID: nil, projectContext: nil, maxRounds: nil, loopID: loopID))
        try await bridge.synchronize(targets: [target], threads: [])
        await fulfillment(of: [inspecting], timeout: 2)
        try await devTools.queue(ReviewLoopAction(id: "stop", kind: .stop, projectID: nil, projectContext: nil, maxRounds: nil, loopID: loopID))
        try await bridge.synchronize(targets: [target], threads: [])
        XCTAssertEqual(store.loops.first?.phase, .stopped)
        let deliveries = await devTools.deliveryCount
        XCTAssertGreaterThanOrEqual(deliveries, 2)
        var drained = false
        let drain = Task { await bridge.waitForOperations(); drained = true }
        await Task.yield()
        XCTAssertFalse(drained)
        release?.resume()
        await drain.value
        XCTAssertTrue(drained)
        XCTAssertEqual(driver.createCalls, 0, "Stop during inspection must prevent a late chat launch")
    }

    func testSlowChoicesDoNotBlockSnapshotsOrDuplicateChoiceRequests() async throws {
        let store = ReviewTestStore()
        let driver = ReviewTestDriver()
        let devTools = ReviewBridgeDevTools()
        let bridge = ReviewLoopBridge(devTools: devTools, store: store, stateDatabaseURL: CodexConfiguration.stateDatabaseURL, makeDriver: { _ in driver })
        let loading = expectation(description: "Choices started")
        let fetchedModels = expectation(description: "Models loaded while projects are pending")
        var release: CheckedContinuation<Void, Never>?
        var calls = 0
        driver.onModels = {
            fetchedModels.fulfill()
            return [ReviewModel(modelID: "live-catalog-choice", displayName: "Live Catalog Choice", supportedReasoningEfforts: ["high"])]
        }
        driver.onProjectsAsync = {
            calls += 1
            await withCheckedContinuation { continuation in
                release = continuation
                loading.fulfill()
            }
        }
        try await bridge.synchronize(targets: [target], threads: [])
        await fulfillment(of: [loading, fetchedModels], timeout: 2)
        try await bridge.synchronize(targets: [target], threads: [])
        XCTAssertEqual(calls, 1)
        let deliveries = await devTools.deliveryCount
        XCTAssertEqual(deliveries, 2)
        let expression = await devTools.lastDelivery
        XCTAssertTrue(expression?.contains("live-catalog-choice") == true)
        release?.resume()
        await bridge.waitForOperations()
    }

    func testSeparateAccountStopChecksItsOwnCatalogForAnUnloadedChat() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("review-account-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("state_5.sqlite")
        let project = ReviewProject(id: "account-project", name: "Account project", path: directory.path)
        let store = ReviewTestStore()
        let coordinator = ReviewLoopCoordinator(store: store)
        try coordinator.apply(startAction(id: "start", kind: .start, projectID: project.id,
                                          projectContext: nil, maxRounds: 2, loopID: nil), projects: [project])
        await coordinator.advance(using: ReviewTestDriver(), threads: [])
        let loop = try XCTUnwrap(store.loops.first)
        let threadID = try XCTUnwrap(loop.rounds.last?.threadID)

        let sqlite = URL(fileURLWithPath: "/usr/bin/sqlite3")
        let setup = try await Subprocess.run(executableURL: sqlite, arguments: [
            database.path, "CREATE TABLE threads (id TEXT); INSERT INTO threads VALUES ('\(threadID)');"
        ], timeout: 5)
        XCTAssertEqual(setup.terminationStatus, 0)
        let devTools = ReviewBridgeDevTools(unloadedThreadID: threadID)
        let bridge = ReviewLoopBridge(devTools: devTools, store: store, stateDatabaseURL: database)
        for (attempt, expected) in [(1, ReviewLoopPhase.stopping), (2, .stopped)] {
            if attempt == 2 {
                let deleted = try await Subprocess.run(executableURL: sqlite, arguments: [database.path, "DELETE FROM threads;"], timeout: 5)
                XCTAssertEqual(deleted.terminationStatus, 0)
            }
            try await devTools.queue(ReviewLoopAction(id: "stop-\(attempt)", kind: .stop, projectID: nil,
                                                     projectContext: nil, maxRounds: nil, loopID: loop.id))
            try await bridge.synchronize(targets: [target], threads: [])
            await bridge.waitForOperations()
            XCTAssertEqual(store.loops.first?.phase, expected)
        }
    }

    private var target: DevToolsTarget {
        DevToolsTarget(id: "review", type: "page", url: nil, webSocketURL: nil)
    }

    func testUnknownReviewActionKindDoesNotDecode() {
        let payload = Data(#"{"id":"unknown","kind":"retry"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(ReviewLoopAction.self, from: payload))
    }

    func testReviewFileLinksStayInsideTheProject() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-files-\(UUID().uuidString)")
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = project.appendingPathComponent("File.swift")
        try Data("source".utf8).write(to: file)
        let outside = root.appendingPathComponent("outside.swift")
        try Data("outside".utf8).write(to: outside)
        let alias = project.appendingPathComponent("alias.swift")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)

        XCTAssertEqual(ReviewLoopBridge.reviewFileURL("File.swift:12", projectPath: project.path), file)
        XCTAssertEqual(ReviewLoopBridge.reviewFileURL(file.absoluteString, projectPath: project.path), file)
        XCTAssertNil(ReviewLoopBridge.reviewFileURL("../outside.swift", projectPath: project.path))
        XCTAssertNil(ReviewLoopBridge.reviewFileURL(outside.path, projectPath: project.path))
        XCTAssertNil(ReviewLoopBridge.reviewFileURL("alias.swift", projectPath: project.path))
    }
}

private actor ReviewBridgeDevTools: DevToolsServing {
    let unloadedThreadID: String?
    private var action: String?
    private(set) var deliveryCount = 0
    private(set) var lastDelivery: String?
    init(unloadedThreadID: String? = nil) { self.unloadedThreadID = unloadedThreadID }
    func queue(_ action: ReviewLoopAction) throws {
        self.action = String(decoding: try JSONEncoder().encode(action), as: UTF8.self)
    }
    func mainRendererTargets() -> [DevToolsTarget] { [] }
    func evaluateBoolean(_ expression: String, in target: DevToolsTarget) -> Bool {
        if expression.contains("applyReviewPageSnapshot") {
            deliveryCount += 1
            lastDelivery = expression
        }
        return true
    }
    func evaluateString(_ expression: String, in target: DevToolsTarget, timeout: Duration) -> String? {
        let prefix = "window.__codexDashboard?.requestAppServer?.("
        if let unloadedThreadID, expression.hasPrefix(prefix) {
            let data = Data(expression.dropFirst(prefix.count).dropLast().utf8)
            let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if request?["method"] as? String == "thread/turns/list" {
                return #"{"error":{"message":"thread not loaded: \#(unloadedThreadID)"}}"#
            }
            return #"{"result":{"data":[]}}"#
        }
        defer { action = nil }
        return action
    }
}
