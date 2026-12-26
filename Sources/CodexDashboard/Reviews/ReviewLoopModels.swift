import Foundation

struct ReviewModel: Codable, Sendable {
    let modelID: String
    let displayName: String
    let supportedReasoningEfforts: [String]
}

struct ReviewModelSelection: Codable, Equatable, Sendable {
    let modelID: String
    let reasoningEffort: String?
}

enum ReviewType: String, Codable, CaseIterable, Sendable {
    case bugs, bugsAndPerformance, organisation, organisationAndNaming, performance, content

    private var reviewsBugsOrPerformance: Bool {
        switch self {
        case .bugs, .bugsAndPerformance, .performance: true
        case .organisation, .organisationAndNaming, .content: false
        }
    }

    var usesPriorities: Bool { reviewsBugsOrPerformance }
    var isStructureReview: Bool { self == .organisation || self == .organisationAndNaming }
    var supportsPreservingUICopy: Bool { isStructureReview }
    var supportsLiveTesting: Bool { reviewsBugsOrPerformance }
    var supportsProjectContext: Bool { reviewsBugsOrPerformance }

    var scopeDescription: String {
        switch self {
        case .bugs: "Find bugs and correctness issues."
        case .bugsAndPerformance: "Find bugs and issues, and improve performance and responsiveness."
        case .organisation: "Simplify and organise code, UI copy, documentation, prompts, and configuration."
        case .organisationAndNaming: "Simplify and organise code and content, including folders, files, symbols, and UI names."
        case .performance: "Improve performance and responsiveness."
        case .content: "Review content accuracy, clarity, consistency, completeness, presentation, and effectiveness."
        }
    }

    var label: String {
        switch self {
        case .bugs: "Bugs and issues"
        case .bugsAndPerformance: "Bugs and performance"
        case .organisation: "Structure"
        case .organisationAndNaming: "Structure and naming"
        case .performance: "Performance"
        case .content: "Content and quality"
        }
    }
}

enum ReviewSpeed: String, Codable, Sendable {
    case standard, fast
    var serviceTier: String { self == .fast ? "priority" : "default" }
}

enum ReviewProjectContext: Equatable, Sendable {
    case general
    case personal
    case savedContext(String)

    var promptSuffix: String {
        switch self {
        case .general: ""
        case .personal: " (this is a project for personal use)"
        case .savedContext(let context): " \(context)"
        }
    }
}

extension ReviewProjectContext: Codable {
    private enum CodingKeys: String, CodingKey { case kind, context }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .kind) {
        case "general": self = .general
        case "personal": self = .personal
        case "savedContext": self = .savedContext(try values.decode(String.self, forKey: .context))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: values, debugDescription: "Unknown review project context")
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .general: try values.encode("general", forKey: .kind)
        case .personal: try values.encode("personal", forKey: .kind)
        case .savedContext(let context):
            try values.encode("savedContext", forKey: .kind)
            try values.encode(context, forKey: .context)
        }
    }
}

struct ReviewProject: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let path: String

    /// A display hint. Launch inspects the actual workspace before starting a turn.
    var workspaceKindHint: ReviewWorkspaceKind {
        GitMetadataLocator.markerURL(for: URL(fileURLWithPath: path)) == nil ? .folder : .git
    }

    func matches(_ other: ReviewProject) -> Bool {
        id == other.id || FileSystemPath.canonicalPath(path) == FileSystemPath.canonicalPath(other.path)
    }
}

enum ReviewLoopPhase: String, Codable, Sendable {
    case queued, waiting, running, paused, completed, limitReached, stopping, stopped, blocked, awaitingExtensionReload

    var isFinished: Bool {
        switch self {
        case .completed, .limitReached, .stopped: true
        case .queued, .waiting, .running, .paused, .stopping, .blocked, .awaitingExtensionReload: false
        }
    }
}

struct ReviewRound: Codable, Equatable, Sendable {
    let number: Int
    let baseRevision: String
    var threadID: String?
    var reviewTurnID: String?
    /// The chat exists and the initial prompt has yet to pass the submission checks.
    var reviewSubmissionPending: Bool?
    var fixTurnID: String?
    var fixRequested = false
    /// Records the one automatic report correction and the workspace it must leave untouched.
    var fixReportCorrectionRevision: String?
    /// Allows reconciliation of additional turns after explicit Resume or native submission.
    var allowsFollowUpTurns = false
    /// Consumed when the confirmed extension-reload continuation is submitted.
    var extensionReloadContinuationPending = false
    var fixVerification: ReviewFixVerification?
    /// The exact HEAD produced by automatic remote reconciliation for this round.
    var reconciledRevision: String?
    var review: ReviewReport?
    var result: ReviewRoundResult?
}

struct ReviewFixVerification: Codable, Equatable, Sendable {
    let sourceFixTurnID: String
    let targetRevision: String
    var turnID: String?
}

struct ReviewFinding: Codable, Equatable, Sendable {
    enum Priority: String, Codable, CaseIterable, Sendable {
        case p0 = "P0", p1 = "P1", p2 = "P2", p3 = "P3"
        var rank: Int { Self.allCases.firstIndex(of: self)! }
        var rangeLabel: String { self == .p0 ? "P0" : "P0–\(rawValue)" }
    }
    let priority: Priority?
    let title: String
    let body: String
}

struct ReviewReport: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable { case reviewed, blocked }
    let outcome: Outcome
    let findings: [ReviewFinding]
    let summary: String
    func numberedFindings(upTo limit: ReviewFinding.Priority?) -> [(number: Int, finding: ReviewFinding)] {
        findings.enumerated().compactMap { index, finding in
            if let limit {
                guard let priority = finding.priority, priority.rank <= limit.rank else { return nil }
            }
            return (index + 1, finding)
        }
    }
}

enum ReviewTurnKind { case review(ReviewFinding.Priority?), fix, fixContinuation }

struct ReviewRoundResult: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable { case clean, fixed, withdrawn }
    let outcome: Outcome
    let addressedFindingCount: Int
    let fixCommit: String?
    let summary: String
    var verifiedRevision: String? = nil
}

struct ReviewLoop: Codable, Equatable, Sendable {
    let id: UUID
    let startActionID: String
    let project: ReviewProject
    let projectContext: ReviewProjectContext
    let maxRounds: Int
    var reviewSelection: ReviewModelSelection? = nil
    var fixSelection: ReviewModelSelection? = nil
    var reviewType: ReviewType = .bugs
    var speed: ReviewSpeed = .standard
    var priorityLimit: ReviewFinding.Priority? = nil
    var liveTesting = false
    var reloadExtensionBeforeTesting = false
    var preserveUICopy = false
    var muteTestPlayback = false
    var pushToRemote = false
    var workspaceKind: ReviewWorkspaceKind? = nil
    var phase: ReviewLoopPhase = .waiting
    var pauseRequested = false
    var branch: String?
    var workspaceRoot: String?
    var expectedRevision: String?
    var rounds: [ReviewRound] = []
    var message = "Waiting for the project to be idle."
    /// Unix timestamp; absent for saved reviews predating timestamp tracking.
    var updatedAt: TimeInterval? = nil
    /// Set only by the explicit Move to history action.
    var movedToHistoryAt: TimeInterval? = nil

    var allowsExtensionReload: Bool {
        liveTesting && reviewType.supportsLiveTesting && reloadExtensionBeforeTesting
    }

    var completedRoundCount: Int {
        rounds.filter { $0.result != nil }.count
    }
}

struct ReviewLoopsDocument: Codable {
    static let currentVersion = 20
    let version: Int
    let loops: [ReviewLoop]
}
