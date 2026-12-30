import XCTest
@testable import CodexDashboard

final class SharedProjectCatalogTests: XCTestCase {
    private func project(_ id: String, _ name: String, path: String = "/tmp/shared") -> CodexProject {
        .init(id: id, name: name, roots: [.init(path: path)])
    }
    private func setup() -> SharedProjectCatalog {
        var catalog = SharedProjectCatalog()
        catalog.observe(replicaID: "main", snapshot: [project("a", "Original")])
        catalog.observe(replicaID: "other", snapshot: [project("b", "Original")])
        return catalog
    }
    func testPresentationIgnoresAliasFromAnotherBackend() {
        let presentation = ProjectListPresentation.read(state: [
            "local-projects": ["server": [:], "foreign-import": [:]],
            "project-order": ["foreign-import", "server"],
            "app-server-project-id-by-legacy-project-id-by-host": ["shared": ["foreign-import": "server"]]
        ], projects: [project("server", "Original")], hostID: "local")
        XCTAssertEqual(presentation.sidebarProjectID(for: "server"), "server")
        XCTAssertEqual(presentation.merging(appServerProjectIDs: ["server"], into: presentation.sidebarOrderIDs),
                       ["foreign-import", "server"])
        XCTAssertTrue(presentation.duplicateSidebarIDs.isEmpty)
    }

    func testPresentationCollapsesTwoSidebarAliasesForTheSameRegistration() {
        let presentation = ProjectListPresentation.read(state: [
            "local-projects": ["server": [:], "old-import": [:]],
            "project-order": ["old-import", "server"],
            "app-server-project-id-by-legacy-project-id-by-host": ["local": ["old-import": "server"]]
        ], projects: [project("server", "Original")], hostID: "local")
        XCTAssertEqual(presentation.duplicateSidebarIDs, ["server"])
        XCTAssertEqual(presentation.orderedAppServerProjectIDs, ["server"])
        XCTAssertEqual(presentation.merging(appServerProjectIDs: ["server"], into: presentation.sidebarOrderIDs), ["old-import"])
    }

    func testPresentationReusesNativeAliasEvenIfOnlyServerIDIsCached() {
        let presentation = ProjectListPresentation.read(state: [
            "local-projects": ["server": [:]],
            "project-order": ["server"],
            "pinned-project-ids": ["server"],
            "app-server-project-id-by-legacy-project-id-by-host": [
                "local": ["own-import": "server"], "shared": ["foreign-import": "server"]
            ]
        ], projects: [project("server", "Original")], hostID: "local")
        XCTAssertEqual(presentation.sidebarProjectID(for: "server"), "own-import")
        XCTAssertEqual(presentation.duplicateSidebarIDs, ["server"])
        XCTAssertEqual(presentation.pinnedAppServerProjectIDs, ["server"])
        XCTAssertEqual(presentation.merging(appServerProjectIDs: presentation.pinnedAppServerProjectIDs, into: presentation.sidebarPinnedIDs), ["own-import"])
    }

    func testExistingImportedProjectsAdoptOneIdentityWithoutCollapsingDuplicates() throws {
        var catalog = SharedProjectCatalog()
        catalog.observe(replicaID: "main", snapshot: [project("a", "First"), project("b", "Second")])
        catalog.observe(replicaID: "other", snapshot: [project("x", "First")])
        XCTAssertEqual(catalog.projects.count, 2)
        XCTAssertEqual(catalog.replicas["main"]?.links["a"], catalog.replicas["other"]?.links["x"])
    }

    func testFirstSyncKeepsDifferentRegistrationsForTheSameFolder() throws {
        var catalog = SharedProjectCatalog()
        let main = project("a", "Client delivery")
        let renamed = project("b", "Personal experiments")
        var annotated = project("c", "Client delivery")
        annotated.metadata["color"] = "blue"
        catalog.observe(replicaID: "main", snapshot: [main])
        catalog.observe(replicaID: "other", snapshot: [renamed, annotated])
        XCTAssertEqual(catalog.order.compactMap { catalog.projects[$0] },
                       [main, renamed, annotated].map(SharedProjectCatalog.Value.init))
        XCTAssertNotEqual(catalog.replicas["main"]?.links["a"], catalog.replicas["other"]?.links["b"])
        XCTAssertNotEqual(catalog.replicas["main"]?.links["a"], catalog.replicas["other"]?.links["c"])
    }

    func testPresentationAcknowledgementPreservesConcurrentProjectChanges() throws {
        var catalog = setup()
        let id = try XCTUnwrap(catalog.replicas["main"]?.links["a"])
        let applied = project("a", "Merged name")
        catalog.observe(replicaID: "other", snapshot: [project("b", applied.name)])
        catalog.acknowledgeProject(replicaID: "main", appServerProjectID: "a", sharedID: id, value: .init(applied))

        // The user can change the catalog while the order and pins are saved.
        catalog.acknowledgePresentation(replicaID: "main", order: ["a"], pinned: [])
        catalog.observe(replicaID: "main", snapshot: [project("a", "Concurrent rename")])
        XCTAssertEqual(catalog.projects[id]?.name, "Concurrent rename")
        catalog.acknowledgePresentation(replicaID: "main", order: ["a"], pinned: [])
        catalog.observe(replicaID: "main", snapshot: [])
        XCTAssertNil(catalog.projects[id])
        XCTAssertTrue(catalog.deleted.contains(id))
    }

    func testRenamesPropagateBothWaysAndRemoteAcknowledgementDoesNotEcho() throws {
        var catalog = setup()
        let id = try XCTUnwrap(catalog.replicas["main"]?.links["a"])
        catalog.observe(replicaID: "other", snapshot: [project("b", "Renamed from other")])
        XCTAssertEqual(catalog.projects[id]?.name, "Renamed from other")
        catalog.acknowledgeProject(replicaID: "main", appServerProjectID: "a", sharedID: id,
                                   value: .init(project("a", "Renamed from other")))
        catalog.observe(replicaID: "main", snapshot: [project("a", "Renamed from main")])
        catalog.observe(replicaID: "other", snapshot: [project("b", "Renamed from other")])
        XCTAssertEqual(catalog.projects[id]?.name, "Renamed from main")
    }
    func testStaleSidebarKeepsReplacementPinnedAndInPosition() throws {
        var catalog = SharedProjectCatalog()
        let original = [project("old", "First"), project("b", "Second")]
        for window in ["main", "other"] {
            catalog.observe(replicaID: window, snapshot: original)
            catalog.observePinned(replicaID: window, appServerProjectIDs: ["old"])
        }
        let order = catalog.order
        var replacement = project("new", "First")
        replacement.metadata[SharedProjectCatalog.marker] = order[0]
        let snapshot = [original[1], replacement]
        let presentation = ProjectListPresentation.read(state: [
            "project-order": ["old", "b"], "pinned-project-ids": ["legacy"],
            "app-server-project-id-by-legacy-project-id-by-host": ["local": ["legacy": "old"]]
        ], projects: snapshot, hostID: "local")
        for _ in 0..<2 {
            catalog.observe(replicaID: "main", snapshot: snapshot, presentation: presentation)
            XCTAssertEqual(catalog.order, order)
            XCTAssertEqual(catalog.pinned, [order[0]])
            catalog = try JSONDecoder().decode(SharedProjectCatalog.self, from: JSONEncoder().encode(catalog))
        }
        let updated = ProjectListPresentation.read(state: ["project-order": ["b", "new"]],
                                                   projects: snapshot, hostID: "local")
        catalog.observe(replicaID: "main", snapshot: snapshot, presentation: updated)
        XCTAssertNil(catalog.replicas["main"]?.replacedLinks)
        XCTAssertEqual(catalog.order, order.reversed())
        XCTAssertTrue(catalog.pinned.isEmpty)
    }

    func testReplacementRegistrationPreservesSharedIdentityAndEdits() throws {
        var catalog = setup()
        let id = try XCTUnwrap(catalog.replicas["main"]?.links["a"])
        catalog.observePinned(replicaID: "main", appServerProjectIDs: ["a"])
        var replacement = project("new", "Renamed")
        replacement.metadata[SharedProjectCatalog.marker] = id
        catalog.observe(replicaID: "main", snapshot: [replacement])
        catalog.observePinned(replicaID: "main", appServerProjectIDs: ["new"])

        XCTAssertEqual(catalog.replicas["main"]?.links, ["new": id])
        XCTAssertEqual(catalog.replicas["main"]?.retiredAppServerProjectIDs, ["a"])
        XCTAssertEqual(catalog.replicas["other"]?.links["b"], id)
        XCTAssertFalse(catalog.deleted.contains(id))
        XCTAssertEqual(catalog.projects[id]?.name, "Renamed")
        XCTAssertEqual(catalog.order, [id])
        XCTAssertEqual(catalog.pinned, [id])
    }

    func testRemovalWinsOverStaleOfflineReplicaAndNewFolderCanBeAddedAgain() throws {
        var catalog = setup()
        let id = try XCTUnwrap(catalog.replicas["main"]?.links["a"])
        catalog.observe(replicaID: "other", snapshot: [])
        catalog.observe(replicaID: "main", snapshot: [project("a", "Original")])
        XCTAssertNil(catalog.projects[id]); XCTAssertTrue(catalog.deleted.contains(id))
        catalog.retire(replicaID: "main", appServerProjectID: "a")
        let saved = try JSONEncoder().encode(catalog)
        XCTAssertTrue(String(decoding: saved, as: UTF8.self).contains("\"retiredLocalIDs\""))
        XCTAssertEqual(try JSONDecoder().decode(SharedProjectCatalog.self, from: saved)
            .replicas["main"]?.retiredAppServerProjectIDs, ["a"])
        catalog.observe(replicaID: "main", snapshot: [project("new-id", "Added again")])
        XCTAssertEqual(catalog.projects.count, 1)
        XCTAssertNotEqual(catalog.replicas["main"]?.links["new-id"], id)
    }
    func testIndependentFieldEditsMergeRatherThanReplacingOneAnother() throws {
        var catalog = setup()
        catalog.observe(replicaID: "main", snapshot: [project("a", "Renamed")])
        var other = project("b", "Original"); other.metadata["color"] = "blue"
        catalog.observe(replicaID: "other", snapshot: [other])
        let id = try XCTUnwrap(catalog.replicas["main"]?.links["a"])
        XCTAssertEqual(catalog.projects[id]?.name, "Renamed")
        XCTAssertEqual(catalog.projects[id]?.metadata["color"], "blue")
    }
    func testNewProjectsAndOrderingFromEitherReplicaAreShared() throws {
        var catalog = setup()
        catalog.observe(replicaID: "other", snapshot: [project("new", "New", path: "/tmp/another"), project("b", "Original")])
        XCTAssertEqual(catalog.order.compactMap { catalog.projects[$0]?.name }, ["New", "Original"])
        catalog.observe(replicaID: "other", snapshot: [project("b", "Original"), project("new", "New", path: "/tmp/another")])
        XCTAssertEqual(catalog.order.compactMap { catalog.projects[$0]?.name }, ["Original", "New"])
    }

    func testConcurrentProjectAdditionPreservesReorderInEitherObservationOrder() {
        let first = project("a", "First", path: "/tmp/first")
        let second = project("b", "Second", path: "/tmp/second")
        let otherFirst = project("other-a", "First", path: "/tmp/first")
        let otherSecond = project("other-b", "Second", path: "/tmp/second")
        let added = project("other-c", "New", path: "/tmp/new")

        for reorderFirst in [true, false] {
            for position in 0...2 {
                var catalog = SharedProjectCatalog()
                catalog.observe(replicaID: "main", snapshot: [first, second])
                catalog.observe(replicaID: "other", snapshot: [otherFirst, otherSecond])
                var otherOrder = [otherFirst, otherSecond]
                otherOrder.insert(added, at: position)
                if reorderFirst { catalog.observe(replicaID: "main", snapshot: [second, first]) }
                catalog.observe(replicaID: "other", snapshot: otherOrder)
                if !reorderFirst { catalog.observe(replicaID: "main", snapshot: [second, first]) }
                var expected = ["Second", "First"]
                expected.insert("New", at: position)
                XCTAssertEqual(catalog.order.compactMap { catalog.projects[$0]?.name }, expected)
            }
        }
    }

    func testPinsMergeInBothDirectionsWithoutUnpinningFreshWindows() throws {
        var catalog = setup()
        let id = try XCTUnwrap(catalog.replicas["main"]?.links["a"])
        catalog.observePinned(replicaID: "main", appServerProjectIDs: ["a"])
        catalog.observePinned(replicaID: "other", appServerProjectIDs: [])
        XCTAssertEqual(catalog.pinned, [id])
        catalog.acknowledgePresentation(replicaID: "other", order: ["b"], pinned: ["b"])
        catalog.observePinned(replicaID: "other", appServerProjectIDs: [])
        XCTAssertEqual(catalog.pinned, [])
        catalog.acknowledgePresentation(replicaID: "main", order: ["a"], pinned: [])
        catalog.observePinned(replicaID: "main", appServerProjectIDs: ["a"])
        XCTAssertEqual(catalog.pinned, [id])
    }

    func testFirstSyncAdoptsExistingPinsFromBothWindows() throws {
        var catalog = setup()
        let mainID = try XCTUnwrap(catalog.replicas["main"]?.links["a"])
        catalog.observePinned(replicaID: "main", appServerProjectIDs: ["a"])
        let secondary = project("c", "Secondary project", path: "/tmp/secondary")
        catalog.observe(replicaID: "fresh", snapshot: [project("b", "Original"), secondary])
        let secondaryID = try XCTUnwrap(catalog.replicas["fresh"]?.links["c"])
        catalog.observePinned(replicaID: "fresh", appServerProjectIDs: ["c", "b"])
        XCTAssertEqual(catalog.pinned, [mainID, secondaryID])

        catalog.observePinned(replicaID: "main", appServerProjectIDs: [])
        catalog.observePinned(replicaID: "fresh", appServerProjectIDs: ["c", "b"])
        XCTAssertEqual(catalog.pinned, [secondaryID])
    }

    func testSidebarPresentationTranslatesNativeIDsAndPreservesRemoteEntries() {
        let hostID = "local:/tmp/profile"
        let value = ProjectListPresentation.read(state: [
            "project-order": ["legacy-a", "remote-project", "legacy-b"],
            "pinned-project-ids": ["legacy-a", "remote-project"],
            "app-server-project-id-by-legacy-project-id-by-host": [
                hostID: ["legacy-a": "a", "legacy-b": "b"]
            ]
        ], projects: [project("a", "A"), project("b", "B")], hostID: hostID)
        XCTAssertEqual(value.orderedAppServerProjectIDs, ["a", "b"])
        XCTAssertEqual(value.pinnedAppServerProjectIDs, ["a"])
        XCTAssertEqual(value.merging(appServerProjectIDs: ["b", "a"], into: value.sidebarOrderIDs), ["legacy-b", "remote-project", "legacy-a"])
        XCTAssertEqual(value.merging(appServerProjectIDs: [], into: value.sidebarPinnedIDs), ["remote-project"])
    }

    func testInterruptedCreateUsesMarkerInsteadOfDuplicatingRegistration() throws {
        var catalog = setup()
        let id = try XCTUnwrap(catalog.order.first)
        var restored = project("new-local-id", "Original")
        restored.metadata[SharedProjectCatalog.marker] = id
        catalog.observe(replicaID: "fresh", snapshot: [restored])
        XCTAssertEqual(catalog.projects.count, 1)
        XCTAssertEqual(catalog.replicas["fresh"]?.links["new-local-id"], id)
        let data = try JSONEncoder().encode(catalog)
        XCTAssertEqual(try JSONDecoder().decode(SharedProjectCatalog.self, from: data), catalog)
    }
}
