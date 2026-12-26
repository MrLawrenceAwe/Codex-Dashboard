import Foundation

struct ReviewLoopAction: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case start, queue, repeatLoop, pause, resume, stop, setMuteTestPlayback, openFile, moveToHistory, delete, deleteOlder, deleteAll
    }

    let id: String
    let kind: Kind
    let projectID: String?
    let projectContext: ReviewProjectContext?
    let maxRounds: Int?
    let loopID: UUID?
    var liveTesting: Bool? = nil
    var reloadExtensionBeforeTesting: Bool? = nil
    var preserveUICopy: Bool? = nil
    var muteTestPlayback: Bool? = nil
    var pushToRemote: Bool? = nil
    var filePath: String? = nil
    var reviewSelection: ReviewModelSelection? = nil
    var fixSelection: ReviewModelSelection? = nil
    var reviewType: ReviewType? = nil
    var speed: ReviewSpeed? = nil
    var priorityLimit: ReviewFinding.Priority? = nil
}

struct ReviewPageSnapshot: Encodable, Sendable {
    let projects: [ReviewProjectChoice]
    let models: [ReviewModel]?
    let reviewTypes: [ReviewTypeOption]
    let loops: [ReviewLoopDisplaySnapshot]
    let progress: [String: ReviewLoopProgress]
    let error: String?
    let acknowledgedActionID: String?
}

struct ReviewTypeOption: Encodable, Sendable {
    let id: ReviewType
    let label: String
    let scopeDescription: String
    let usesPriorities: Bool
    let supportsProjectContext: Bool
    let supportsPreservingUICopy: Bool
    let supportsLiveTesting: Bool

    init(_ reviewType: ReviewType) {
        id = reviewType
        label = reviewType.label
        scopeDescription = reviewType.scopeDescription
        usesPriorities = reviewType.usesPriorities
        supportsProjectContext = reviewType.supportsProjectContext
        supportsPreservingUICopy = reviewType.supportsPreservingUICopy
        supportsLiveTesting = reviewType.supportsLiveTesting
    }
}

struct ReviewPromptPreview: Encodable, Sendable {
    let title: String
    let text: String
    let note: String
}

enum UpcomingReviewPrompt: Encodable, Sendable {
    case prompt(preview: ReviewPromptPreview)
    case unavailable(message: String)
}

struct ReviewLoopProgress: Encodable, Sendable {
    let step: String
    let current: ReviewPromptPreview?
    let upcoming: UpcomingReviewPrompt
    let threadID: String?
}

/// Adds derived presentation values without duplicating them in saved loop documents.
struct ReviewLoopDisplaySnapshot: Encodable, Sendable {
    let loop: ReviewLoop

    init(loop: ReviewLoop) {
        var displayLoop = loop
        displayLoop.workspaceKind = loop.workspaceKind ?? loop.project.workspaceKindHint
        self.loop = displayLoop
    }

    private enum CodingKeys: String, CodingKey { case completedRoundCount, isFinished }

    func encode(to encoder: Encoder) throws {
        try loop.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(loop.completedRoundCount, forKey: .completedRoundCount)
        try values.encode(loop.phase.isFinished, forKey: .isFinished)
    }
}

/// Catalog hint for setup controls; launch still inspects the actual workspace.
struct ReviewProjectChoice: Encodable, Sendable {
    let id: String
    let name: String
    let workspaceKind: ReviewWorkspaceKind
    let requiresQueue: Bool
    let canPush: Bool

    init(_ project: ReviewProject, requiresQueue: Bool, canPush: Bool) {
        id = project.id
        name = project.name
        workspaceKind = project.workspaceKindHint
        self.requiresQueue = requiresQueue
        self.canPush = canPush
    }
}
