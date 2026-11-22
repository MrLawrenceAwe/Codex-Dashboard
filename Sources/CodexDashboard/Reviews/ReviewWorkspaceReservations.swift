import Foundation

/// The dashboard process owns reservations for every account's review loops.
@MainActor
final class ReviewWorkspaceReservations {
    static let shared = ReviewWorkspaceReservations()

    private struct Reservation {
        let root: String
        let projectName: String
    }

    private var reservations: [UUID: Reservation] = [:]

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
