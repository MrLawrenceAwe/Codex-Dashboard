import CoreServices
import Foundation

final class RecursiveProjectChangeMonitor: @unchecked Sendable {
    private final class StreamContext {
        weak var monitor: RecursiveProjectChangeMonitor?

        init(monitor: RecursiveProjectChangeMonitor) {
            self.monitor = monitor
        }
    }

    private let projectPaths: Set<String>
    private let observedRoots: [(path: String, projectPaths: Set<String>)]
    private let action: @Sendable (Set<String>) async -> Void
    private var stream: FSEventStreamRef?

    init(
        projectPaths: Set<String>,
        action: @escaping @Sendable (Set<String>) async -> Void
    ) {
        self.projectPaths = projectPaths
        var pathsByObservedRoot: [String: Set<String>] = [:]
        for projectPath in projectPaths {
            pathsByObservedRoot[Self.standardizedPath(projectPath), default: []].insert(projectPath)
            pathsByObservedRoot[FileSystemPath.canonicalPath(projectPath), default: []].insert(projectPath)
        }
        observedRoots = pathsByObservedRoot.map { (path: $0.key, projectPaths: $0.value) }
        self.action = action
    }

    @discardableResult
    func start() -> Bool {
        guard !projectPaths.isEmpty else { return false }
        let streamContext = StreamContext(monitor: self)
        var context = FSEventStreamContext(
            version: 0,
            // The stream can still invoke a callback already queued on its
            // dispatch queue after its owner starts tearing it down. Keep a
            // context alive for the stream lifetime, but only a weak reference
            // to the monitor so the stream does not form an ownership cycle.
            info: Unmanaged.passUnretained(streamContext).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                return UnsafeRawPointer(Unmanaged<StreamContext>.fromOpaque(pointer).retain().toOpaque())
            },
            release: { pointer in
                guard let pointer else { return }
                Unmanaged<StreamContext>.fromOpaque(pointer).release()
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, context, count, eventPaths, eventFlags, _ in
            guard let context else { return }
            let streamContext = Unmanaged<StreamContext>
                .fromOpaque(context)
                .takeUnretainedValue()
            guard let monitor = streamContext.monitor else { return }
            let droppedEvents = UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
            if (0..<count).contains(where: { eventFlags[$0] & droppedEvents != 0 }) {
                monitor.notifyProjects(monitor.projectPaths)
                return
            }
            let pathArray = Unmanaged<CFArray>
                .fromOpaque(eventPaths)
                .takeUnretainedValue()
            let paths = (0..<CFArrayGetCount(pathArray)).compactMap { index -> String? in
                guard let pointer = CFArrayGetValueAtIndex(pathArray, index) else { return nil }
                return Unmanaged<CFString>
                    .fromOpaque(pointer)
                    .takeUnretainedValue() as String
            }
            monitor.notifyChanges(at: paths)
        }
        // Directory-level events identify the affected project without producing
        // one callback entry for every generated file in a build or install.
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagWatchRoot
                | kFSEventStreamCreateFlagUseCFTypes
        )
        let createdStream = withExtendedLifetime(streamContext) {
            FSEventStreamCreate(
                nil,
                callback,
                &context,
                Array(projectPaths) as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.5,
                flags
            )
        }
        guard let stream = createdStream else { return false }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return false
        }
        self.stream = stream
        return true
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit { stop() }

    private func notifyChanges(at changedPaths: [String]) {
        var affectedProjectPaths: Set<String> = []
        for changedPath in changedPaths {
            // FSEvents normally returns canonical paths for watched roots. Project roots
            // keep both canonical and standardized spellings, so matching path prefixes
            // here avoids resolving symlinks and allocating every ancestor for every
            // file event in a busy build tree.
            let normalizedPath = Self.standardizedPath(changedPath)
            for root in observedRoots where FileSystemPath.contains(normalizedPath, in: root.path) {
                affectedProjectPaths.formUnion(root.projectPaths)
            }
        }
        notifyProjects(affectedProjectPaths)
    }

    private func notifyProjects(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        let action = action
        Task { await action(paths) }
    }

    private static func standardizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}
