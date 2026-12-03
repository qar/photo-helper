import Photos
import SwiftUI
import XCTest
@testable import PhotoHelper

final class PhotoHelperTests: XCTestCase {
    @MainActor func testIdleTimerFollowsForegroundAnalysis() async throws {
        let app = UIApplication.shared
        let original = app.isIdleTimerDisabled
        let scene = try XCTUnwrap(app.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        func screen(_ phase: ScenePhase, album: Bool, duplicates: Bool) -> some View {
            Color.clear
                .modifier(AnalysisIdleTimer(albumAnalysisRunning: album, duplicateDetectionRunning: duplicates))
                .environment(\.scenePhase, phase)
        }
        let host = UIHostingController(rootView: screen(.active, album: false, duplicates: false))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            app.isIdleTimerDisabled = original
        }
        func check(_ phase: ScenePhase, album: Bool, duplicates: Bool, awake: Bool, line: UInt = #line) async throws {
            host.rootView = screen(phase, album: album, duplicates: duplicates)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            for _ in 0..<50 where app.isIdleTimerDisabled != awake {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(app.isIdleTimerDisabled, awake, line: line)
        }
        try await check(.active, album: true, duplicates: false, awake: true)
        try await check(.active, album: true, duplicates: true, awake: true)
        try await check(.active, album: false, duplicates: true, awake: true)
        try await check(.inactive, album: false, duplicates: true, awake: false)
        try await check(.active, album: false, duplicates: true, awake: true)
        try await check(.background, album: false, duplicates: true, awake: false)
        try await check(.active, album: false, duplicates: true, awake: true)
        try await check(.active, album: false, duplicates: false, awake: false)
    }

    #if DEBUG && PHOTOHELPER_DEVICE_TESTING
    @MainActor func testDeviceBuildOpensWithoutAStoreTransaction() async {
        let access = AccessStore(client: StoreKitClient(), defaults: nil)
        await access.start()
        await access.refresh()
        XCTAssertTrue(access.requireAccess())
        XCTAssertEqual(access.status, .deviceTesting)
        XCTAssertFalse(access.presentationRequested)
    }
    #endif

    let album = AlbumInfo(id: "album", title: "示例", count: 3, coverID: nil, isShared: false, canAddContent: true)
    let sample = Suggestion(id: "one", version: 1, albumID: "album", distance: 0.3, date: 10)

    @MainActor final class Spy: AlbumAdding {
        var received: [FilingPlan] = []
        func add(_ plan: FilingPlan) async throws { received.append(plan) }
    }

    @MainActor func testOnlyExplicitConfirmationOfCurrentPlanCanWrite() async throws {
        let gate = ReviewApproval()
        let target = Spy()
        gate.present(album: album, items: [])
        XCTAssertNil(gate.preview)
        gate.present(album: album, items: [sample])
        let cancelled = try XCTUnwrap(gate.preview)
        XCTAssertTrue(target.received.isEmpty)
        gate.cancel()
        _ = try await gate.confirm(id: cancelled.id, accessAllowed: true, writer: target)
        XCTAssertTrue(target.received.isEmpty)
        gate.present(album: album, items: [sample])
        let current = try XCTUnwrap(gate.preview)
        _ = try await gate.confirm(id: cancelled.id, accessAllowed: true, writer: target)
        XCTAssertTrue(target.received.isEmpty)
        _ = try await gate.confirm(id: current.id, accessAllowed: true, writer: target)
        _ = try await gate.confirm(id: current.id, accessAllowed: true, writer: target)
        XCTAssertEqual(target.received.count, 1)
        XCTAssertEqual(target.received.first?.items, [sample])
        XCTAssertEqual(target.received.first?.album.id, album.id)
    }

    @MainActor func testExpiredAccessRejectsAnAlreadyOpenPreview() async throws {
        let gate = ReviewApproval()
        let target = Spy()
        gate.present(album: album, items: [sample])
        do {
            _ = try await gate.confirm(id: XCTUnwrap(gate.preview).id, accessAllowed: false, writer: target)
            XCTFail("Expired access was accepted")
        } catch { XCTAssertTrue(target.received.isEmpty) }
        XCTAssertNil(gate.preview)
    }

    @MainActor func testReadOnlySharedReferenceCannotBecomeAFilingDestination() async throws {
        let gate = ReviewApproval()
        let writer = Spy()
        gate.present(album: album, items: [sample])
        let prior = try XCTUnwrap(gate.preview)
        let shared = AlbumInfo(id: "shared", title: "共享", count: 4, coverID: nil, isShared: true, canAddContent: false)
        gate.present(album: shared, items: [sample])
        XCTAssertNil(gate.preview)
        let wrote = try await gate.confirm(id: prior.id, accessAllowed: true, writer: writer)
        XCTAssertFalse(wrote)
        XCTAssertTrue(writer.received.isEmpty)
    }

    @MainActor func testWritableSharedAlbumRequiresConfirmationOfThatDestination() async throws {
        let gate = ReviewApproval()
        let writer = Spy()
        let shared = AlbumInfo(id: "shared", title: "共享", count: 4, coverID: nil, isShared: true, canAddContent: true)
        gate.present(album: shared, items: [sample])
        let plan = try XCTUnwrap(gate.preview)
        XCTAssertTrue(writer.received.isEmpty)
        let wrote = try await gate.confirm(id: plan.id, accessAllowed: true, writer: writer)
        XCTAssertTrue(wrote)
        XCTAssertEqual(writer.received.map(\.album), [shared])
        XCTAssertEqual(writer.received.first?.items, [sample])
    }

    func testDuplicateGroupPrefersPersonalPhotoToSharedCopy() async {
        let personal = DuplicatePhoto(id: "personal", date: nil, width: 200, height: 200, favorite: false, live: false, version: 1, canDelete: true)
        let shared = DuplicatePhoto(id: "shared", date: nil, width: 200, height: 200,
                                    favorite: false, live: false, version: 1, canDelete: false, isShared: true)
        let visual = VisualFingerprint(hash: 0, colors: Data(repeating: 90, count: 192))
        let samples = [shared, personal].map { DuplicateSample(photo: $0, visual: visual) }
        let groups = await DuplicateMatcher.groups(samples)
        XCTAssertEqual(groups.first?.map(\.photo.id), ["personal", "shared"])
    }

    @MainActor func testManualDuplicateDeletionOnlyAcceptsCurrentReviewedSelection() async throws {
        final class Writer: DuplicateDeleting {
            var calls: [[String]] = []
            var cancel = false
            func delete(_ plan: DuplicateDeletionPlan) async throws {
                calls.append(plan.photos.map(\.id))
                if cancel { throw NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.userCancelled.rawValue) }
            }
        }
        func photo(_ id: String, favorite: Bool = false, writable: Bool = true) -> DuplicatePhoto {
            DuplicatePhoto(id: id, date: nil, width: 20, height: 10, favorite: favorite, live: false, version: 1, canDelete: writable)
        }
        let keeper = photo("keeper"), otherKeeper = photo("otherKeeper"), copy = photo("copy")
        let group = DuplicateGroup(keeper: keeper, others: [otherKeeper, copy, photo("favorite", favorite: true), photo("readonly", writable: false)], exact: false)
        let replacement = photo("otherCopy")
        let exact = DuplicateGroup(keeper: otherKeeper, others: [replacement], exact: true)
        let initial = DuplicateResult(groups: [group, exact], progress: DuplicateProgress(), paused: false)
        let review = DuplicateReviewModel(result: initial)
        let writer = Writer()
        review.previewDeletion(groupID: group.id, selected: [otherKeeper.id])
        XCTAssertEqual(review.deletionPreview?.photos.map(\.id), [otherKeeper.id])
        let remaining = initial.removing([otherKeeper.id])
        XCTAssertEqual(remaining.groups.map(\.id), [group.id])
        XCTAssertEqual(remaining.groups.first?.others.first?.id, replacement.id)
        let threeCopies = DuplicateGroup(keeper: otherKeeper, others: [replacement, photo("third")], exact: true)
        let promoted = DuplicateResult(groups: [group, threeCopies], progress: DuplicateProgress(), paused: false)
            .removing([otherKeeper.id])
        XCTAssertEqual(promoted.groups.last?.keeper.id, replacement.id)
        XCTAssertEqual(promoted.groups.last?.others.map(\.id), ["third"])
        for blocked in ["keeper", "otherCopy", "favorite", "readonly", "missing"] {
            review.previewDeletion(groupID: group.id, selected: ["copy", blocked])
            XCTAssertNil(review.deletionPreview)
        }
        review.previewDeletion(groupID: group.id, selected: [])
        XCTAssertNil(review.deletionPreview)
        func propose() throws -> UUID {
            review.previewDeletion(groupID: group.id, selected: [copy.id])
            return try XCTUnwrap(review.deletionPreview?.id)
        }
        let cancelled = try propose()
        review.cancelDeletion()
        _ = try await review.confirmDeletion(id: cancelled, accessAllowed: true, writer: writer)
        let expired = try propose()
        do {
            _ = try await review.confirmDeletion(id: expired, accessAllowed: false, writer: writer)
            XCTFail("Expired access allowed deleting")
        } catch LibraryProblem.unavailable { }
        let current = try propose()
        _ = try await review.confirmDeletion(id: expired, accessAllowed: true, writer: writer)
        XCTAssertTrue(writer.calls.isEmpty)
        writer.cancel = true
        let refused = try await review.confirmDeletion(id: current, accessAllowed: true, writer: writer)
        XCTAssertTrue(refused.isEmpty)
        XCTAssertEqual(review.result?.groups.first?.others.count, 4)
        writer.cancel = false
        let confirmed = try propose()
        let deleted = try await review.confirmDeletion(id: confirmed, accessAllowed: true, writer: writer)
        _ = try await review.confirmDeletion(id: confirmed, accessAllowed: true, writer: writer)
        XCTAssertEqual(writer.calls, [["copy"], ["copy"]])
        XCTAssertEqual(deleted, ["copy"])
        XCTAssertEqual(review.result?.groups.first?.others.map(\.id), ["otherKeeper", "favorite", "readonly"])
        XCTAssertEqual(initial.removing(["otherCopy"]).groups.map(\.id), [group.id])
    }

    func testTrialEndsAtExactlySevenDaysAndRefundFallsBack() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let trial = AccessTransaction(productID: AccessPolicy.trialProductID, originalPurchaseDate: start)
        let end = start.addingTimeInterval(7 * 86_400)
        XCTAssertEqual(AccessPolicy.status(for: [trial], at: end.addingTimeInterval(-1)), .trial(expiresAt: end))
        XCTAssertEqual(AccessPolicy.status(for: [trial], at: end), .expired)
        var full = AccessTransaction(productID: AccessPolicy.fullProductID, originalPurchaseDate: end)
        XCTAssertEqual(AccessPolicy.status(for: [trial, full], at: end), .unlocked)
        full.revocationDate = end
        XCTAssertEqual(AccessPolicy.status(for: [trial, full], at: end), .expired)
    }

    func testIndexResumesWith44000MetadataRowsAndLimitsReviewPage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("index.sqlite")
        do {
            let store = try ReviewIndex(url: url)
            try store.useScope("A")
            for start in stride(from: 0, to: 44_000, by: 200) {
                try store.save((start..<(start + 200)).map { n in
                    ScanRecord(item: Suggestion(id: String(n), version: 1, albumID: "A", distance: 0.3, date: Double(n)), reviewed: false)
                })
            }
        }
        let store = try ReviewIndex(url: url)
        try store.useScope("A")
        XCTAssertEqual(try store.versions().count, 44_000)
        XCTAssertEqual(try store.counts()["A"], 44_000)
        XCTAssertEqual(try store.suggestions(in: "A", limit: 60).map(\.id), (43940...43999).reversed().map(String.init))
        try store.save([ScanRecord(item: sample, reviewed: false)])
        var selection = ReviewSelection()
        selection.replace(with: try store.suggestions(in: "A"))
        selection.toggleAll()
        XCTAssertTrue(selection.allSelected)
        XCTAssertEqual(selection.selectedItems.count, 44_000)
        XCTAssertFalse(selection.selected.contains(sample.id))
        XCTAssertTrue(selection.selected.contains("0"))
        try store.setSkipped(["0"], skipped: true)
        selection.replace(with: try store.suggestions(in: "A"))
        XCTAssertFalse(selection.selected.contains("0"))
        XCTAssertEqual(selection.selected.count, 43_999)
        selection.toggleAll()
        XCTAssertTrue(selection.selectedItems.isEmpty)
        try store.setSkipped(["0"], skipped: false)
        try store.remove(["43999"])
        XCTAssertEqual(try store.counts()["A"], 43_999)
        try store.useScope("B")
        XCTAssertTrue(try store.versions().isEmpty)
    }

    func testExamplesAreBoundedAndSpanTheAlbum() {
        XCTAssertEqual(LibraryEngine.sampleIndices(count: 0), [])
        XCTAssertEqual(LibraryEngine.sampleIndices(count: 1), [0])
        XCTAssertEqual(LibraryEngine.sampleIndices(count: 4), [0,1,2,3])
        let indices = LibraryEngine.sampleIndices(count: 44_000)
        XCTAssertEqual(indices.count, 24)
        XCTAssertEqual(indices.last, 43_999)
    }

    func testReelKeepsEveryPhotoInOrderAcrossAnAnalysisBurst() {
        let ids = ["first", "hit", "miss", "next"] + (0..<1_000).map(String.init)
        var reel = ArchivePhotoReel(ids: ids)
        XCTAssertEqual(reel.focus?.id, "first")
        reel.record()
        reel.record(suggestedAlbumID: "lunch")
        reel.record()
        XCTAssertEqual(reel.focus?.id, "miss")
        XCTAssertEqual(reel.photo(at: 1), ArchiveReelPhoto(id: "hit", suggestedAlbumID: "lunch"))
        let snapshot = reel
        for position in 3..<ids.count {
            reel.record(suggestedAlbumID: position == 3 ? "dinner" : nil)
        }
        XCTAssertEqual(snapshot.processed, 3)
        XCTAssertNil(snapshot.photo(at: 3).suggestedAlbumID)
        XCTAssertEqual(reel.ids.indices.map { reel.photo(at: $0).id }, ids)
        XCTAssertEqual(reel.processed, ids.count)
        XCTAssertEqual(reel.focus?.id, ids.last)
        XCTAssertEqual(reel.photo(at: 1).suggestedAlbumID, "lunch")
        XCTAssertNil(reel.photo(at: 2).suggestedAlbumID)
        XCTAssertEqual(reel.photo(at: 3).suggestedAlbumID, "dinner")
    }

    func testReelHoldsMatchesWhileAnalysisContinuesInOrder() {
        var reel = ArchivePhotoReel(ids: ["plain", "first hit", "plain 2", "second hit", "plain 3"])
        var playback = ArchiveReelPlayback()
        let start = ContinuousClock.now
        reel.record()
        reel.record(suggestedAlbumID: "lunch")
        reel.record()
        playback.advance(in: reel, at: start)
        XCTAssertEqual(playback.position, 1)
        reel.record(suggestedAlbumID: "lunch")
        reel.record()
        playback.advance(in: reel, at: start.advanced(by: .milliseconds(1_799)))
        XCTAssertEqual(reel.processed, 5)
        XCTAssertEqual(playback.position, 1)
        playback.advance(in: reel, at: start.advanced(by: .milliseconds(1_800)))
        XCTAssertEqual(playback.position, 3)
        playback.advance(in: reel, at: start.advanced(by: .milliseconds(3_600)))
        XCTAssertEqual(playback.position, 4)
        XCTAssertNil(playback.releaseAt)
    }

    func testReelKeepsARecommendationVisibleWhenPlaybackStops() {
        let now = ContinuousClock.now
        var reel = ArchivePhotoReel(ids: ["first", "second", "last"])
        var playback = ArchiveReelPlayback()
        reel.record(suggestedAlbumID: "a")
        playback.advance(in: reel, at: now)
        reel.record(suggestedAlbumID: "b")
        reel.record()
        playback.settle(in: reel)
        XCTAssertEqual(playback.position, 0)
        XCTAssertNil(playback.releaseAt)
        // A short scan can also finish before the UI sees a single intermediate report.
        var late = ArchiveReelPlayback()
        late.settle(in: reel)
        XCTAssertEqual(late.position, 1)
        XCTAssertNil(late.releaseAt)
    }

    func testWeakAndAmbiguousMatchesStayOutOfTheQueue() {
        XCTAssertFalse(LibraryEngine.recommends(best: 0.9, runnerUp: nil))
        XCTAssertFalse(LibraryEngine.recommends(best: 0.37, runnerUp: 0.38))
        XCTAssertTrue(LibraryEngine.recommends(best: 0.37, runnerUp: 0.60))
    }

    func testOneCatInFitnessSamplesCannotRecommendUnrelatedCats() throws {
        let planned = 24, cat = 7
        let keep = AlbumConsensus.representatives(count: planned, planned: planned) { i, j in
            i == cat || j == cat ? 1.10 : 0.40
        }
        XCTAssertEqual(keep, Array(0..<planned).filter { $0 != cat })
        let catDistances: [Float] = (0..<planned).map { $0 == cat ? 0.04 : 0.98 }
        let catScore = try XCTUnwrap(AlbumConsensus.score(distances: catDistances, planned: planned))
        XCTAssertFalse(LibraryEngine.recommends(best: catScore, runnerUp: nil))
        let workoutScore = try XCTUnwrap(AlbumConsensus.score(distances: keep.map { _ in 0.39 }, planned: planned))
        XCTAssertTrue(LibraryEngine.recommends(best: workoutScore, runnerUp: nil))
        XCTAssertNil(AlbumConsensus.score(distances: [0.01], planned: planned))
        XCTAssertFalse(LibraryEngine.recommends(best: try XCTUnwrap(AlbumConsensus.score(distances: [0.5], planned: 1)), runnerUp: nil))
        let subjects = Array(repeating: PhotoSubject.other, count: 23) + [.cat]
        XCTAssertTrue(AlbumConsensus.uncommonPets(in: subjects, planned: planned).contains(.cat))
        XCTAssertFalse(AlbumConsensus.uncommonPets(in: Array(repeating: .cat, count: 24), planned: planned).contains(.cat))
        XCTAssertTrue(AlbumConsensus.uncommonPets(in: [.other], planned: planned).isEmpty)
    }

    func testUpdatedMatchingDropsOldSuggestionsAndKeepsManualSkips() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try ReviewIndex(url: url)
        try store.useScope("vision2:fitness")
        try store.useReferences("old")
        let skipped = Suggestion(id: "skip", version: 1, albumID: "fitness", distance: 0.1, date: 1)
        try store.save([ScanRecord(item: sample, reviewed: false), ScanRecord(item: skipped, reviewed: false)])
        try store.setSkipped([skipped.id], skipped: true)
        try store.useScope("album-consensus-v2:fitness", upgradingFrom: ["vision2:fitness", "album-consensus-v1:fitness"])
        XCTAssertTrue(try store.counts().isEmpty)
        try store.useReferences("new")
        XCTAssertEqual(try store.versions(), ["skip": 1])
    }

    func testCollapsedFeaturePrintsCannotVoteForUnrelatedPictures() {
        let workout = VisualFingerprint(hash: 0, colors: Data(repeating: 140, count: 192))
        let cat = VisualFingerprint(hash: UInt64.max, colors: Data(repeating: 109, count: 192))
        XCTAssertNil(AlbumConsensus.verifiedDistance(0, layout: workout, other: cat))
        XCTAssertNil(AlbumConsensus.verifiedDistance(0.0018, layout: workout, other: cat))
        XCTAssertEqual(AlbumConsensus.verifiedDistance(0, layout: workout, other: workout), 0)
        XCTAssertEqual(AlbumConsensus.verifiedDistance(0.40, layout: workout, other: cat), 0.40)
    }

    func testSimilarGroupsMatchTheKeeperDirectlyAndPreferFavorites() async {
        func sample(_ id: String, hash: UInt64, color: UInt8, favorite: Bool = false, width: Int = 400) -> DuplicateSample {
            let photo = DuplicatePhoto(id: id, date: nil, width: width, height: 400, favorite: favorite, live: false, version: 1, canDelete: true)
            return DuplicateSample(photo: photo, visual: VisualFingerprint(hash: hash, colors: Data(repeating: color, count: 192)))
        }
        let keeper = sample("a", hash: 0, color: 80, favorite: true)
        let near = sample("b", hash: 0b111, color: 89)
        let chain = sample("c", hash: 0b111111, color: 97)
        let otherColor = sample("d", hash: 0, color: 200)
        let landscape = sample("e", hash: 0, color: 80, width: 600)
        let groups = await DuplicateMatcher.groups([landscape, chain, near, otherColor, keeper])
        XCTAssertEqual(groups.map { $0.map(\.photo.id) }, [["a", "b"]])
    }

    func testMatching44000PhotoRecordsKeepsEveryMemberOfALargeGroup() async {
        let visual = VisualFingerprint(hash: 728, colors: Data(repeating: 123, count: 192))
        let samples = (0..<44_000).map { index in
            let photo = DuplicatePhoto(id: String(index), date: nil, width: 400, height: 300,
                                       favorite: index == 43_999, live: false, version: 1, canDelete: true)
            return DuplicateSample(photo: photo, visual: visual)
        }
        var lastCount = 0
        let groups = await DuplicateMatcher.groups(samples) { count, _ in
            XCTAssertGreaterThan(count, lastCount)
            lastCount = count
        }
        XCTAssertEqual(lastCount, samples.count)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.count, 44_000)
        XCTAssertEqual(groups.first?.first?.photo.id, "43999")
    }

    func testChangedReferencesInvalidateRecommendations() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewIndex(url: root.appendingPathComponent("index.sqlite"))
        try store.useScope("A")
        try store.useReferences("v1")
        try store.save([ScanRecord(item: sample, reviewed: false)])
        try store.useReferences("v1")
        XCTAssertEqual(try store.counts()[sample.albumID], 1)
        try store.setSkipped([sample.id], skipped: true)
        XCTAssertTrue(try store.counts().isEmpty)
        XCTAssertEqual(try store.weakMatchCount(), 0)
        try store.setSkipped([sample.id], skipped: false)
        XCTAssertEqual(try store.counts()[sample.albumID], 1)
        try store.useReferences("v2")
        XCTAssertTrue(try store.counts().isEmpty)
    }
}
