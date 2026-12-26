import Foundation

protocol ThreadCatalogProviding: Sendable {
    func loadCatalog(
        codexLaunchDate: Date?,
        requiredThreadIDs: Set<String>
    ) async throws -> ThreadCatalog
}

enum ThreadCatalogError: LocalizedError {
    case missingDatabase(URL)
    case queryFailed(URL, String)
    case invalidResponse(URL)

    var errorDescription: String? {
        switch self {
        case .missingDatabase(let databaseURL):
            return "The Codex database is missing: \(databaseURL.path)"
        case .queryFailed(let databaseURL, let message):
            return "Could not read \(databaseURL.path): \(message)"
        case .invalidResponse(let databaseURL):
            return "Codex returned unreadable data from \(databaseURL.path)."
        }
    }
}

actor CodexThreadCatalogProvider: ThreadCatalogProviding {
    static let defaultLoadedThreadLimit = 500
    static let requiredColumnNames: Set<String> = [
        "id", "name", "title", "preview", "cwd", "created_at", "is_pinned",
        "model", "rollout_path", "archived", "recency_at_ms", "project_id", "thread_source",
    ]

    private struct StoredThread: Decodable, Equatable, Sendable {
        let id: String
        let title: String
        let preview: String
        let threadSource: String?
        let projectID: String?
        let checkoutPath: String
        let pinnedValue: Int
        let model: String?
        let totalCount: Int
        let rolloutPath: String
        let recencyAtMilliseconds: Int64
    }

    private struct ProjectRoot: Decodable, Sendable {
        let id: String
        let name: String
        let path: String
    }

    private struct DatabaseSignature: Equatable {
        let database: FileSignature
        let writeAheadLog: FileSignature?
    }

    private let stateDatabaseURL: URL
    private let loadedThreadLimit: Int
    private var rolloutQuestionReader = RolloutQuestionReader()
    private var hasEstablishedQuestionBaseline = false
    private var rolloutActivityReader = RolloutActivityReader()
    private var rolloutGitActivityReader = RolloutGitActivityReader()
    private let gitActionAvailability = GitActionAvailability()
    private var cachedDatabaseSignature: DatabaseSignature?
    private var cachedLaunchMilliseconds: Int64?
    private var cachedRequiredThreadIDs: Set<String>?
    private var cachedProjectRoots: [ProjectRoot] = []
    private var cachedStoredThreads: [StoredThread]?
    private let subprocessTimeout: TimeInterval

    init(
        stateDatabaseURL: URL = CodexConfiguration.stateDatabaseURL,
        loadedThreadLimit: Int = CodexThreadCatalogProvider.defaultLoadedThreadLimit,
        subprocessTimeout: TimeInterval = 3
    ) {
        self.stateDatabaseURL = stateDatabaseURL
        self.loadedThreadLimit = max(1, loadedThreadLimit)
        self.subprocessTimeout = subprocessTimeout
    }

    func loadCatalog(
        codexLaunchDate: Date?,
        requiredThreadIDs: Set<String>
    ) async throws -> ThreadCatalog {
        let launchMilliseconds = codexLaunchDate.map {
            Int64($0.timeIntervalSince1970 * 1_000)
        }
        let currentLaunchPredicate = launchMilliseconds.map { "recency_at_ms >= \($0)" } ?? "0"
        // Inspect empty-preview tasks touched during this launch; only running
        // ones are kept in the visible catalog below.
        let candidateThreadPredicate = "(preview <> '' OR \(currentLaunchPredicate))"
        let requiredThreadPredicate = requiredThreadIDs.isEmpty
            ? "0"
            : "id IN (\(requiredThreadIDs.sorted().map(Self.sqlStringLiteral).joined(separator: ", ")))"
        let threadSQL = """
        WITH recent_threads AS (
            SELECT id
            FROM threads
            WHERE archived = 0 AND preview <> ''
            ORDER BY recency_at_ms DESC
            LIMIT \(loadedThreadLimit)
        )
        SELECT id,
               COALESCE(NULLIF(name,''), NULLIF(title,''), NULLIF(preview,''), 'Untitled thread') AS title,
               preview,
               thread_source AS threadSource,
               project_id AS projectID,
               cwd AS checkoutPath,
               is_pinned AS pinnedValue,
               model,
               rollout_path AS rolloutPath,
               recency_at_ms AS recencyAtMilliseconds,
               (
                   SELECT COUNT(*)
                   FROM threads AS countedThreads
                   WHERE countedThreads.archived = 0 AND countedThreads.preview <> ''
               ) AS totalCount
        FROM threads
        WHERE archived = 0
          AND \(candidateThreadPredicate)
          AND (id IN (SELECT id FROM recent_threads) OR \(requiredThreadPredicate) OR \(currentLaunchPredicate))
        ORDER BY recency_at_ms DESC
        """
        let databaseSignature = try signature(for: stateDatabaseURL)
        let threads: [StoredThread]
        if databaseSignature == cachedDatabaseSignature,
           requiredThreadIDs == cachedRequiredThreadIDs,
           launchMilliseconds == cachedLaunchMilliseconds,
           let cachedStoredThreads {
            threads = cachedStoredThreads
        } else {
            threads = try await query(databaseURL: stateDatabaseURL, sql: threadSQL)
            let roots: [ProjectRoot] = try await query(databaseURL: stateDatabaseURL, sql: """
                SELECT projects.id, projects.name, project_roots.path
                FROM projects JOIN project_roots ON project_roots.project_id = projects.id
                ORDER BY projects.position, project_roots.position
                """)
            cachedProjectRoots = roots.map { ProjectRoot(id: $0.id, name: $0.name, path: FileSystemPath.canonicalPath($0.path)) }
            cachedDatabaseSignature = databaseSignature
            cachedRequiredThreadIDs = requiredThreadIDs
            cachedLaunchMilliseconds = launchMilliseconds
            cachedStoredThreads = threads
        }
        let activityPaths = Set(threads.map(\.rolloutPath))
        rolloutActivityReader.retainCache(for: activityPaths)
        rolloutGitActivityReader.retainCache(for: activityPaths)
        var repositoryRoots: [String: String] = [:]
        var resolvedRepositoryPaths = Set<String>()
        func repositoryRoot(_ path: String) -> String? {
            if resolvedRepositoryPaths.insert(path).inserted {
                repositoryRoots[path] = FileSystemPath.gitRepositoryRoot(path)
            }
            return repositoryRoots[path]
        }
        // Any loaded task can be resumed or hit a usage limit without a database
        // write. The reader checks file signatures and only parses changed rollouts.
        var worktreeActivity: [String: [ThreadLifecycleEvent]] = [:]
        var worktreeByThreadID: [String: String] = [:]
        var toolRollouts: [String: String?] = [:]
        var candidates: [ThreadSummary] = []
        for thread in threads {
            let cwd = FileSystemPath.canonicalPath(thread.checkoutPath)
            // Project membership can differ from the checkout (for example, a
            // CV chat working in Job Hunting). Label and scan the same folder.
            let matchingRoots = cachedProjectRoots.filter {
                FileSystemPath.contains(cwd, in: $0.path)
            }
            let checkoutRoot = matchingRoots.max { $0.path.count < $1.path.count }
            let assignedRoot = matchingRoots.filter { $0.id == thread.projectID }
                .max { $0.path.count < $1.path.count }
                ?? cachedProjectRoots.first { $0.id == thread.projectID }
            let groupRoot = thread.projectID == nil ? checkoutRoot : assignedRoot
            // Worktree chats can be assigned to a project outside its saved root.
            let groupPath = groupRoot.map { root in
                checkoutRoot?.path ?? (FileSystemPath.contains(cwd, in: root.path) ? root.path : cwd)
            }
            let checkoutName = checkoutRoot.map { checkout in
                let names = Set(matchingRoots.filter { $0.path == checkout.path }.map(\.name))
                // Duplicate registrations can give the same folder different
                // project names. Its own name is the unambiguous group label.
                return names.count > 1 ? URL(fileURLWithPath: checkout.path).lastPathComponent : checkout.name
            }
            let recordedEvent = rolloutActivityReader.latestRecordedEvent(at: thread.rolloutPath)
            let isCurrentEvent = recordedEvent.map { event in
                codexLaunchDate.map { event.timestamp >= $0 } ?? false
            } ?? false
            let usageLimitWasContinued = recordedEvent.map { event in
                guard event.kind == .usageLimitReached else { return false }
                return thread.recencyAtMilliseconds > Int64(event.timestamp.timeIntervalSince1970 * 1_000)
            } ?? false
            let latestLifecycleEvent = isCurrentEvent || (
                recordedEvent?.kind == .usageLimitReached && !usageLimitWasContinued
            )
                ? recordedEvent
                : nil
            let runState: ThreadRunState = isCurrentEvent && recordedEvent?.kind == .started
                ? .running
                : .idle
            var summary = ThreadSummary(
                id: thread.id,
                title: thread.title,
                preview: thread.preview,
                projectName: groupRoot.map { checkoutName ?? $0.name } ?? "Other chats",
                checkoutPath: thread.checkoutPath,
                recencyEpochMillis: thread.recencyAtMilliseconds,
                isPinned: thread.pinnedValue != 0,
                model: thread.model,
                runState: runState,
                latestLifecycleEvent: latestLifecycleEvent,
                projectGitStatus: .notRepository
            )
            summary.threadSource = thread.threadSource
            // Folder grouping also includes projectless automation chats. Keep
            // explicit membership separate from the folder used for Git status.
            summary.projectID = assignedRoot?.id
            summary.projectGroupPath = groupPath
            let origin = repositoryRoot(cwd)
            if recordedEvent != nil { toolRollouts.updateValue(origin, forKey: thread.rolloutPath) }
            if let worktree = origin {
                if let groupPath, repositoryRoot(groupPath) == worktree {
                    summary.sharesGroupRepository = true
                    worktreeByThreadID[thread.id] = worktree
                }
                if let recordedEvent, recordedEvent.kind != .started || isCurrentEvent {
                    worktreeActivity[worktree, default: []].append(recordedEvent)
                }
            }
            candidates.append(summary)
        }
        let worktrees = Set(worktreeByThreadID.values)
        worktreeActivity = worktreeActivity.filter { worktrees.contains($0.key) }
        for worktree in worktrees where worktreeActivity[worktree] == nil { worktreeActivity[worktree] = [] }
        // Saved projects without loaded chats need a checkpoint only when a tool
        // actually targets them. Leave unrelated blank projects available.
        var destinations = worktrees
        for project in cachedProjectRoots {
            if let root = repositoryRoot(project.path) { destinations.insert(root) }
        }
        if !destinations.isEmpty {
            // A tool can target another checkout even when the chat starts in Git.
            let relevant = toolRollouts.filter { _, origin in
                destinations.count > 1 || origin != destinations.first
            }
            rolloutGitActivityReader.preload(Array(relevant.keys))
            for (rollout, origin) in relevant {
                for (directory, event) in rolloutGitActivityReader.activity(at: rollout, startedSince: codexLaunchDate) {
                    if let worktree = repositoryRoot(directory), worktree != origin,
                       destinations.contains(worktree) {
                        worktreeActivity[worktree, default: []].append(event)
                    }
                }
            }
        }
        let blockedWorktrees = await gitActionAvailability.blockedWorktrees(activity: worktreeActivity)
        let blockedProjectPaths = Set(cachedProjectRoots.compactMap { project -> String? in
            guard let root = repositoryRoots[project.path], blockedWorktrees.contains(root) else { return nil }
            return project.path
        })
        rolloutQuestionReader.retainCache(for: activityPaths)
        let observesQuestions = hasEstablishedQuestionBaseline
        if !observesQuestions {
            // The first snapshot never opens historical questions. Record the
            // existing ends so subsequent snapshots can inspect appends.
            rolloutQuestionReader.establishBaseline(for: activityPaths)
            hasEstablishedQuestionBaseline = true
        }
        for index in candidates.indices {
            if observesQuestions {
                candidates[index].latestQuestionEvent = rolloutQuestionReader.latestRecordedEvent(at: threads[index].rolloutPath)
            }
            if let worktree = worktreeByThreadID[candidates[index].id] {
                candidates[index].gitActionsBlockedUntilCompletion = blockedWorktrees.contains(worktree)
            }
        }
        let threadSummaries = candidates.filter { $0.preview != "" || $0.runState == .running }.sorted { left, right in
            if left.recencyEpochMillis == right.recencyEpochMillis {
                return left.id < right.id
            }
            return left.recencyEpochMillis > right.recencyEpochMillis
        }
        return ThreadCatalog(
            threads: threadSummaries,
            totalThreadCount: (threads.first?.totalCount ?? 0)
                + threadSummaries.count { $0.preview.isEmpty && $0.runState == .running },
            savedProjectNames: Dictionary(grouping: cachedProjectRoots, by: \.path).mapValues { roots in
                let names = Set(roots.map(\.name))
                return names.count == 1 ? names.first! : URL(fileURLWithPath: roots[0].path).lastPathComponent
            },
            blockedProjectPaths: blockedProjectPaths
        )
    }

    private static func sqlStringLiteral(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "''"))'"
    }

    private func signature(for databaseURL: URL) throws -> DatabaseSignature {
        guard let database = try? FileSignature.read(at: databaseURL) else {
            throw ThreadCatalogError.missingDatabase(databaseURL)
        }
        return DatabaseSignature(
            database: database,
            writeAheadLog: try? FileSignature.read(at: URL(fileURLWithPath: databaseURL.path + "-wal"))
        )
    }


    private func query<Row: Decodable>(databaseURL: URL, sql: String) async throws -> [Row] {
        do {
            let result = try await Subprocess.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"),
                arguments: ["-readonly", "-json", databaseURL.path, sql],
                timeout: subprocessTimeout
            )
            guard result.terminationStatus == 0 else {
                let message = String(data: result.standardError, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = message.flatMap { $0.isEmpty ? nil : $0 }
                    ?? "sqlite3 exited with status \(result.terminationStatus)"
                throw ThreadCatalogError.queryFailed(databaseURL, detail)
            }
            if result.standardOutput.isEmpty { return [] }
            do {
                return try JSONDecoder().decode([Row].self, from: result.standardOutput)
            } catch {
                throw ThreadCatalogError.invalidResponse(databaseURL)
            }
        } catch {
            if error is ThreadCatalogError { throw error }
            throw ThreadCatalogError.queryFailed(databaseURL, error.localizedDescription)
        }
    }
}
