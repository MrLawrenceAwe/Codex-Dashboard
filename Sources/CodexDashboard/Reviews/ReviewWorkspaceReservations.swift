import Foundation

/// Review loops coordinate workspace access across the dashboard process.
@MainActor
final class ReviewWorkspaceReservations {
    static let shared = ReviewWorkspaceReservations()

    private struct Reservation {
        let root: String
        let projectName: String
    }

    private var reservations: [UUID: Reservation] = [:]
    private var chatSnapshots: [ObjectIdentifier: () -> [ThreadSummary]] = [:]

    func monitorChats(from source: AnyObject, snapshot: @escaping () -> [ThreadSummary]) {
        chatSnapshots[ObjectIdentifier(source)] = snapshot
    }

    func stopMonitoringChats(from source: AnyObject) {
        chatSnapshots.removeValue(forKey: ObjectIdentifier(source))
    }

    func hasRunningChat(in root: String, excluding threadID: String?) -> Bool {
        chatSnapshots.values.contains { snapshot in
            snapshot().contains { thread in
                thread.id != threadID && thread.runState == .running && thread.checkoutPath.hasPrefix("/")
                    && FileSystemPath.overlaps(FileSystemPath.canonicalPath(thread.checkoutPath), root)
            }
        }
    }

    func check(_ root: String, for loopID: UUID) throws {
        if let owner = reservations.first(where: { id, reservation in
            id != loopID && FileSystemPath.overlaps(root, reservation.root)
        })?.value {
            throw ReviewLoopError("This project folder already has an active review loop for \(owner.projectName). Stop that loop before starting another.")
        }
    }

    func hold(_ root: String, for loop: ReviewLoop) {
        reservations[loop.id] = Reservation(root: FileSystemPath.canonicalPath(root), projectName: loop.project.name)
    }

    func release(_ loopID: UUID) {
        reservations.removeValue(forKey: loopID)
    }
}
