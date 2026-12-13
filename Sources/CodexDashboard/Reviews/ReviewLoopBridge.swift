import AppKit
import Foundation

@MainActor
final class ReviewLoopBridge {
    private let devTools: any DevToolsServing
    private let coordinator: ReviewLoopCoordinator
    private let makeDriver: (DevToolsTarget) -> any ReviewLoopDriving
    private var choicesTask: Task<Void, Never>?
    private var modelsTask: Task<Void, Never>?
    private var advanceTasks: [UUID: Task<Void, Never>] = [:]
    private var nextAdvanceByID: [UUID: ContinuousClock.Instant] = [:]
    private var stopTasks: [UUID: Task<Void, Never>] = [:]
    private var models: [ReviewModel]?
    private var modelTargetID: String?
    private var lastModelRefresh: Date?
    private var modelError: String?
    private var projects: [ReviewProject] = []
    private var pushableProjectIDs: Set<String> = []
    private var lastChoicesRefresh: Date?
    private var acknowledgedActionID: String?
    private var actionError: String?

    var threadIDs: Set<String> { coordinator.threadIDs }

    init(
        devTools: any DevToolsServing,
        store: any ReviewLoopStoring,
        stateDatabaseURL: URL,
        makeDriver: ((DevToolsTarget) -> any ReviewLoopDriving)? = nil
    ) {
        self.devTools = devTools
        self.makeDriver = makeDriver ?? { ReviewLoopDriver(devTools: devTools, target: $0, stateDatabaseURL: stateDatabaseURL) }
        coordinator = ReviewLoopCoordinator(store: store, workspaceReservations: .shared)
    }

    deinit {
        choicesTask?.cancel()
        modelsTask?.cancel()
        for task in advanceTasks.values { task.cancel() }
        for task in stopTasks.values { task.cancel() }
    }

    // Restart/account preflights drain work before checking for active chats.
    // Normal snapshot delivery must never await remote publication or inspection.
    func waitForOperations() async {
        let tasks = [choicesTask, modelsTask].compactMap { $0 } + Array(advanceTasks.values) + Array(stopTasks.values)
        for task in tasks { await task.value }
    }

    func synchronize(targets: [DevToolsTarget], threads: [RendererThread]) async throws {
        guard let target = targets.first else { return }
        let driver = makeDriver(target)
        scheduleModelRefresh(using: driver, targetID: target.id)
        scheduleChoicesRefresh(using: driver)
        try await handleActions(in: targets, using: driver)
        scheduleAdvances(using: driver, threads: threads)
        for window in targets { try await deliver(to: window) }
    }

    private func scheduleAdvances(using driver: any ReviewLoopDriving, threads: [RendererThread]) {
        let ids = coordinator.prepareAdvances()
        let activeIDs = Set(ids)
        nextAdvanceByID = nextAdvanceByID.filter { activeIDs.contains($0.key) }
        let now = ContinuousClock.now
        for id in ids where advanceTasks[id] == nil && (nextAdvanceByID[id] ?? now) <= now {
            nextAdvanceByID[id] = now + .seconds(5)
            advanceTasks[id] = Task { [self] in
                defer { advanceTasks[id] = nil }
                await coordinator.advance(id: id, using: driver, threads: threads)
            }
        }
    }

    private func scheduleChoicesRefresh(using driver: any ReviewLoopDriving) {
        guard choicesTask == nil,
              lastChoicesRefresh.map({ Date.now.timeIntervalSince($0) > 60 }) ?? true else { return }
        choicesTask = Task { [self] in
            defer { choicesTask = nil }
            do {
                let latestProjects = try await driver.projects()
                var latestPushableIDs: Set<String> = []
                for project in latestProjects where project.workspaceKindHint == .git {
                    if await ReviewGitPublisher.hasPushDestination(at: project.path) {
                        latestPushableIDs.insert(project.id)
                    }
                }
                projects = latestProjects
                pushableProjectIDs = latestPushableIDs
                lastChoicesRefresh = .now
                actionError = nil
            } catch { actionError = error.localizedDescription }
        }
    }

    private func scheduleModelRefresh(using driver: any ReviewLoopDriving, targetID: String) {
        if modelTargetID != targetID {
            modelsTask?.cancel()
            modelTargetID = targetID
            models = nil
            lastModelRefresh = nil
            modelError = nil
        }
        let retryInterval: TimeInterval = modelError == nil ? 60 : 15
        guard modelsTask == nil,
              lastModelRefresh.map({ Date.now.timeIntervalSince($0) >= retryInterval }) ?? true else { return }
        lastModelRefresh = .now
        modelsTask = Task { [self] in
            defer { modelsTask = nil }
            do {
                let latestModels = try await driver.models()
                guard !Task.isCancelled, modelTargetID == targetID else { return }
                models = latestModels
                modelError = nil
            } catch {
                // A failed fetch leaves the most recent catalog available to all pickers.
                guard !Task.isCancelled, modelTargetID == targetID else { return }
                modelError = error.localizedDescription
            }
        }
    }

    private func scheduleStop(for id: UUID, using driver: any ReviewLoopDriving) {
        guard stopTasks[id] == nil else { return }
        stopTasks[id] = Task { [self] in
            defer { stopTasks[id] = nil }
            do { try await coordinator.stopRunningTask(for: id, using: driver) }
            catch { actionError = error.localizedDescription }
        }
    }

    private func handleActions(in targets: [DevToolsTarget], using driver: any ReviewLoopDriving) async throws {
        for window in targets {
            if let serialized = try await devTools.evaluateString(RendererScript.pendingReviewAction, in: window),
               let action = try? JSONDecoder().decode(ReviewLoopAction.self, from: Data(serialized.utf8)) {
                if action.id != acknowledgedActionID {
                    do {
                        if action.kind == .openFile {
                            try openFile(for: action)
                        } else {
                            let actionToValidate = action.kind == .repeatLoop
                                ? try coordinator.repeatedStartAction(for: action, projects: projects)
                                : action
                            if let actionToValidate {
                                try validateSelections(in: actionToValidate)
                                try await validatePush(in: actionToValidate)
                            }
                            try coordinator.apply(action, projects: projects)
                            if let id = action.loopID, action.kind == .resume {
                                nextAdvanceByID[id] = nil
                            }
                            if action.kind == .stop, let id = action.loopID {
                                scheduleStop(for: id, using: driver)
                            }
                        }
                        actionError = nil
                    } catch { actionError = error.localizedDescription }
                    acknowledgedActionID = action.id
                }
                // Acknowledge each window before the next window can submit another action.
                try await deliver(to: window)
            }
        }
    }

    private func openFile(for action: ReviewLoopAction) throws {
        guard let loopID = action.loopID,
              let loop = coordinator.loops.first(where: { $0.id == loopID }),
              let filePath = action.filePath,
              let url = Self.reviewFileURL(filePath, projectPath: loop.project.path) else {
            throw ReviewLoopError("This review file link is unavailable.")
        }
        guard NSWorkspace.shared.open(url) else {
            throw ReviewLoopError("The review file could not be opened.")
        }
    }

    static func reviewFileURL(_ link: String, projectPath: String) -> URL? {
        var path: String
        if link.hasPrefix("file://") {
            guard let url = URL(string: link), url.isFileURL else { return nil }
            path = url.path
        } else {
            path = link.removingPercentEncoding ?? link
        }
        if let line = path.range(of: #":\d+(?::\d+)?$"#, options: .regularExpression) {
            path.removeSubrange(line)
        }
        let root = FileSystemPath.canonicalURL(projectPath)
        let candidate = FileSystemPath.canonicalURL(
            path.hasPrefix("/") ? path : root.appendingPathComponent(path).path
        )
        guard candidate.path != root.path, FileSystemPath.contains(candidate.path, in: root.path) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return nil }
        return candidate
    }

    private func validateSelections(in action: ReviewLoopAction) throws {
        guard [.start, .queue].contains(action.kind) else { return }
        guard let reviewSelection = action.reviewSelection, let fixSelection = action.fixSelection else {
            throw ReviewLoopError("Choose a review model and a fix model before starting a loop.")
        }
        for selection in [reviewSelection, fixSelection] {
            guard let model = models?.first(where: { $0.modelID == selection.modelID }),
                  selection.reasoningEffort.map(model.supportedReasoningEfforts.contains) ?? true else {
                throw ReviewLoopError("Choose available review and fix models with supported reasoning efforts.")
            }
        }
    }

    private func validatePush(in action: ReviewLoopAction) async throws {
        guard [.start, .queue].contains(action.kind), action.pushToRemote == true,
              let project = projects.first(where: { $0.id == action.projectID }) else { return }
        guard project.workspaceKindHint == .git, await ReviewGitPublisher.hasPushDestination(at: project.path) else {
            pushableProjectIDs.remove(project.id)
            throw ReviewLoopError("This project needs a Git push destination. Configure a branch upstream, origin, or a single remote, or start with local commits.")
        }
    }

    private func deliver(to target: DevToolsTarget) async throws {
        let loops = coordinator.loops.map(ReviewLoopDisplaySnapshot.init(loop:))
        let progress = Dictionary(uniqueKeysWithValues: loops.compactMap { display in
            ReviewLoopPresentation.progress(for: display.loop).map { (display.loop.id.uuidString, $0) }
        })
        let snapshot = ReviewPageSnapshot(projects: coordinator.projectChoices(for: projects, pushableProjectIDs: pushableProjectIDs),
                                         models: models,
                                         reviewTypes: ReviewType.allCases.map(ReviewTypeOption.init),
                                         loops: loops,
                                         progress: progress,
                                         error: coordinator.error ?? actionError ?? modelError,
                                         acknowledgedActionID: acknowledgedActionID)
        _ = try await devTools.evaluateBoolean(RendererScript.deliverReviewPageSnapshot(snapshot), in: target)
    }
}
