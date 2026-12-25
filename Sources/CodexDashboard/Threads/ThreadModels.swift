import Foundation

struct ThreadActivityObservation {
    let completion: ThreadCompletionTracker.Result
    let questionThreadIDToOpen: String?
}

enum ThreadRunState: String, Codable, Equatable, Sendable {
    case running
    case idle
}

enum ThreadLifecycleEventKind: String, Codable, Equatable, Sendable {
    case started
    case completed
    case aborted
    case usageLimitReached
}

struct ThreadLifecycleEvent: Codable, Equatable, Sendable {
    let kind: ThreadLifecycleEventKind
    let timestamp: Date
}

enum ProjectGitStatus: String, Codable, Equatable, Sendable {
    case notRepository
    case unavailable
    case clean
    case uncommittedChanges
    case unpushedCommits
    case uncommittedChangesAndUnpushedCommits
}

struct ThreadSummary: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let preview: String
    let projectName: String
    let checkoutPath: String
    let recencyEpochMillis: Int64
    let isPinned: Bool
    var isUnread = false
    let model: String?
    let runState: ThreadRunState
    let latestLifecycleEvent: ThreadLifecycleEvent?
    var latestQuestionEvent: ThreadQuestionEvent? = nil
    var projectID: String? = nil
    var projectGroupPath: String? = nil
    var sharesGroupRepository = false
    var projectGitStatus: ProjectGitStatus
    var threadSource: String? = nil
    var gitActionsBlockedUntilCompletion = false

    var isScheduledAutomation: Bool { threadSource == "automation" }

    var allowsAutomaticOpening: Bool { !isScheduledAutomation && !hasChromeSidePanelPreviewMarker }

    var hasChromeSidePanelPreviewMarker: Bool {
        preview.contains("# Chrome tabs:\n- The user has the Chrome extension side panel open.")
    }
}

struct ThreadCatalog: Sendable {
    let threads: [ThreadSummary]
    let totalThreadCount: Int
    var savedProjectNames: [String: String] = [:]
    var blockedProjectPaths: Set<String> = []
}

struct RendererThread: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let preview: String
    let projectName: String
    let checkoutPath: String
    let recencyEpochMillis: Int64
    let isPinned: Bool
    let isUnread: Bool
    let model: String?
    let runState: ThreadRunState
    let latestLifecycleEventKind: ThreadLifecycleEventKind?
    let projectID: String?
    let projectGroupPath: String?
    let sharesGroupRepository: Bool
    let projectGitStatus: ProjectGitStatus
    let gitActionsBlockedUntilCompletion: Bool

    init(_ thread: ThreadSummary) {
        id = thread.id
        title = thread.title
        preview = thread.preview
        projectName = thread.projectName
        checkoutPath = thread.checkoutPath
        recencyEpochMillis = thread.recencyEpochMillis
        isPinned = thread.isPinned
        isUnread = thread.isUnread
        model = thread.model
        runState = thread.runState
        latestLifecycleEventKind = thread.latestLifecycleEvent?.kind
        projectID = thread.projectID
        projectGroupPath = thread.projectGroupPath
        sharesGroupRepository = thread.sharesGroupRepository
        projectGitStatus = thread.projectGitStatus
        gitActionsBlockedUntilCompletion = thread.gitActionsBlockedUntilCompletion
    }
}

struct RendererProject: Codable, Equatable, Sendable {
    let path: String
    let name: String
    let gitStatus: ProjectGitStatus
    let gitActionsBlockedUntilCompletion: Bool
}

struct DashboardSnapshot: Codable, Equatable, Sendable {
    let threads: [RendererThread]
    let projects: [RendererProject]
    let accountPopover: AccountPopoverSnapshot?

    init(threads: [ThreadSummary], projects: [RendererProject] = [], accountPopover: AccountPopoverSnapshot? = nil) {
        self.threads = threads.map(RendererThread.init)
        self.projects = projects
        self.accountPopover = accountPopover
    }
}
