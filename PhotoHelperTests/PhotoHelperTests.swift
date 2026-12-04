import SQLite3
import SwiftUI
import XCTest
@testable import PhotoHelper

final class PhotoHelperTests: XCTestCase {
    @MainActor func testIdleTimerFollowsForegroundAnalysis() async throws {
        let app = UIApplication.shared
        let original = app.isIdleTimerDisabled
        let scene = try XCTUnwrap(app.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        func screen(_ phase: ScenePhase, album: Bool) -> some View {
            Color.clear
                .modifier(AnalysisIdleTimer(albumAnalysisRunning: album))
                .environment(\.scenePhase, phase)
        }
        let host = UIHostingController(rootView: screen(.active, album: false))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            app.isIdleTimerDisabled = original
        }
        func check(_ phase: ScenePhase, album: Bool, awake: Bool, line: UInt = #line) async throws {
            host.rootView = screen(phase, album: album)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            for _ in 0..<50 where app.isIdleTimerDisabled != awake {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(app.isIdleTimerDisabled, awake, line: line)
        }
        try await check(.active, album: true, awake: true)
        try await check(.inactive, album: true, awake: false)
        try await check(.active, album: true, awake: true)
        try await check(.background, album: true, awake: false)
        try await check(.active, album: true, awake: true)
        try await check(.active, album: false, awake: false)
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
        gate.present(.existing(album), items: [])
        XCTAssertNil(gate.preview)
        gate.present(.existing(album), items: [sample])
        let cancelled = try XCTUnwrap(gate.preview)
        XCTAssertTrue(target.received.isEmpty)
        gate.cancel()
        _ = try await gate.confirm(id: cancelled.id, accessAllowed: true, writer: target)
        XCTAssertTrue(target.received.isEmpty)
        gate.present(.existing(album), items: [sample])
        let current = try XCTUnwrap(gate.preview)
        _ = try await gate.confirm(id: cancelled.id, accessAllowed: true, writer: target)
        XCTAssertTrue(target.received.isEmpty)
        _ = try await gate.confirm(id: current.id, accessAllowed: true, writer: target, temporaryTitle: "临时名称")
        _ = try await gate.confirm(id: current.id, accessAllowed: true, writer: target)
        XCTAssertEqual(target.received.count, 1)
        XCTAssertEqual(target.received.first?.items, [sample])
        XCTAssertEqual(target.received.first?.destination, .existing(album))
    }

    @MainActor func testTemporaryAlbumUsesConfirmedNameAndSelectionExactlyOnce() async throws {
        let gate = ReviewApproval()
        let writer = Spy()
        let destination = FilingDestination.temporary(title: "待共享 · 示例")
        gate.present(destination, items: [])
        XCTAssertNil(gate.preview)
        gate.present(destination, items: [sample])
        let cancelled = try XCTUnwrap(gate.preview)
        gate.cancel()
        let wroteAfterCancel = try await gate.confirm(id: cancelled.id, accessAllowed: true, writer: writer)
        XCTAssertFalse(wroteAfterCancel)
        gate.present(destination, items: [sample])
        let preview = try XCTUnwrap(gate.preview)
        XCTAssertEqual(preview.destination, destination)
        XCTAssertTrue(writer.received.isEmpty)
        let created = try await gate.confirm(id: preview.id, accessAllowed: true, writer: writer, temporaryTitle: "  本次分享\n")
        let repeated = try await gate.confirm(id: preview.id, accessAllowed: true, writer: writer)
        XCTAssertTrue(created)
        XCTAssertFalse(repeated)
        XCTAssertEqual(writer.received.map(\.destination), [.temporary(title: "本次分享")])
        XCTAssertEqual(writer.received.first?.items, [sample])
    }

    @MainActor func testBlankTemporaryTitleAndExpiredAccessCannotWrite() async throws {
        let gate = ReviewApproval()
        let writer = Spy()
        let destination = FilingDestination.temporary(title: "待共享")
        gate.present(destination, items: [sample])
        let blank = try XCTUnwrap(gate.preview)
        do {
            let wrote = try await gate.confirm(id: blank.id, accessAllowed: true, writer: writer, temporaryTitle: " \n\t")
            XCTAssertFalse(wrote)
        } catch { }
        gate.present(destination, items: [sample])
        let expired = try XCTUnwrap(gate.preview)
        do {
            _ = try await gate.confirm(id: expired.id, accessAllowed: false, writer: writer)
            XCTFail("Expired access was accepted")
        } catch { }
        XCTAssertTrue(writer.received.isEmpty)
    }

    @MainActor func testExpiredAccessRejectsAnAlreadyOpenPreview() async throws {
        let gate = ReviewApproval()
        let target = Spy()
        gate.present(.existing(album), items: [sample])
        do {
            _ = try await gate.confirm(id: XCTUnwrap(gate.preview).id, accessAllowed: false, writer: target)
            XCTFail("Expired access was accepted")
        } catch { XCTAssertTrue(target.received.isEmpty) }
        XCTAssertNil(gate.preview)
    }

    @MainActor func testReadOnlySharedReferenceCannotBecomeAFilingDestination() async throws {
        let gate = ReviewApproval()
        let writer = Spy()
        gate.present(.existing(album), items: [sample])
        let prior = try XCTUnwrap(gate.preview)
        let shared = AlbumInfo(id: "shared", title: "共享", count: 4, coverID: nil, isShared: true, canAddContent: false)
        gate.present(.existing(shared), items: [sample])
        XCTAssertNil(gate.preview)
        let wrote = try await gate.confirm(id: prior.id, accessAllowed: true, writer: writer)
        XCTAssertFalse(wrote)
        XCTAssertTrue(writer.received.isEmpty)
    }

    @MainActor func testWritableSharedAlbumRequiresConfirmationOfThatDestination() async throws {
        let gate = ReviewApproval()
        let writer = Spy()
        let shared = AlbumInfo(id: "shared", title: "共享", count: 4, coverID: nil, isShared: true, canAddContent: true)
        gate.present(.existing(shared), items: [sample])
        let plan = try XCTUnwrap(gate.preview)
        XCTAssertTrue(writer.received.isEmpty)
        let wrote = try await gate.confirm(id: plan.id, accessAllowed: true, writer: writer)
        XCTAssertTrue(wrote)
        XCTAssertEqual(writer.received.map(\.destination), [.existing(shared)])
        XCTAssertEqual(writer.received.first?.items, [sample])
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

    private func archiveRecord(_ id: String, album: String = "A", weak: Bool = false) -> ScanRecord {
        ScanRecord(item: Suggestion(id: id, version: 1, albumID: album, distance: 0.3, date: 1), reviewed: weak)
    }

    func testDiscardAfterRelaunchKeepsLegacyAndCompletedArchiveResults() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let legacy = """
            CREATE TABLE scope (value TEXT NOT NULL);
            INSERT INTO scope VALUES ('A');
            CREATE TABLE reference_model (value TEXT NOT NULL);
            INSERT INTO reference_model VALUES ('v1');
            CREATE TABLE entries (id TEXT PRIMARY KEY, version REAL NOT NULL, album TEXT NOT NULL,
                                  distance REAL NOT NULL, date REAL NOT NULL, reviewed INTEGER NOT NULL);
            INSERT INTO entries VALUES ('legacy', 1, 'A', 0.3, 1, 0), ('manual-skip', 1, 'A', 0.2, 2, 2);
            """
        XCTAssertEqual(sqlite3_exec(db, legacy, nil, nil, nil), SQLITE_OK)
        let completed: String
        let paused: String
        do {
            let store = try ReviewIndex(url: url)
            try store.useScope("A")
            XCTAssertNil(try store.activeArchiveRun())
            XCTAssertEqual(try store.counts(), ["A": 1])
            completed = try store.beginArchiveRun()
            try store.save([archiveRecord("completed"), archiveRecord("old-weak", weak: true)])
            try store.finishArchiveRun(completed)
            XCTAssertNil(try store.activeArchiveRun())
            paused = try store.beginArchiveRun()
            XCTAssertNotEqual(paused, completed)
            try store.save([archiveRecord("first-batch"), archiveRecord("new-weak", weak: true)])
        }
        let oldCache = """
            CREATE TABLE IF NOT EXISTS duplicate_print_v1 (id TEXT PRIMARY KEY, version REAL NOT NULL,
                hash INTEGER NOT NULL, colors BLOB NOT NULL, digest BLOB);
            INSERT INTO duplicate_print_v1 VALUES ('legacy', 1, 0, zeroblob(192), NULL);
            """
        XCTAssertEqual(sqlite3_exec(db, oldCache, nil, nil, nil), SQLITE_OK)
        let reopened = try ReviewIndex(url: url)
        let cacheQuery = "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'duplicate_print_v1'"
        var cacheTable: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, cacheQuery, -1, &cacheTable, nil), SQLITE_OK)
        defer { sqlite3_finalize(cacheTable) }
        XCTAssertEqual(sqlite3_step(cacheTable), SQLITE_DONE, "The retired cache must be gone after upgrading.")
        try reopened.useScope("A")
        try reopened.useReferences("v1")
        XCTAssertEqual(Set(try reopened.suggestions(in: "A").map(\.id)), ["legacy", "completed", "first-batch"])
        XCTAssertEqual(try reopened.activeArchiveRun(), paused)
        XCTAssertEqual(try reopened.beginArchiveRun(), paused)
        try reopened.discardArchiveRun(completed)
        XCTAssertEqual(try reopened.activeArchiveRun(), paused)
        try reopened.save([archiveRecord("resumed-batch")])
        try reopened.discardArchiveRun(paused)
        try reopened.discardArchiveRun(paused)
        XCTAssertNil(try reopened.activeArchiveRun())
        XCTAssertEqual(try reopened.versions(), ["legacy": 1, "manual-skip": 1, "completed": 1, "old-weak": 1])
        XCTAssertEqual(try reopened.weakMatchCount(), 1)
        XCTAssertEqual(Set(try reopened.suggestions(in: "A").map(\.id)), ["legacy", "completed"])
        try reopened.setSkipped(["manual-skip"], skipped: false)
        XCTAssertEqual(Set(try reopened.suggestions(in: "A").map(\.id)), ["legacy", "manual-skip", "completed"])
    }

    func testDiscardRestoresPreviousReferenceModelAndHonorsManualReview() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try ReviewIndex(url: url)
        try store.useScope("A")
        try store.useReferences("original")
        try store.save(["previous", "unskip-old", "filed", "deleted"].map { archiveRecord($0) })
        try store.setSkipped(["unskip-old"], skipped: true)

        let run = try store.beginArchiveRun()
        try store.useReferences("updated")
        // The old reference model's suggestions are hidden while the new model runs.
        XCTAssertTrue(try store.suggestions(in: "A").isEmpty)
        try store.save(["previous", "filed", "keep-skipped", "undo-new", "new"].map { archiveRecord($0, album: "B") })
        try store.setSkipped(["keep-skipped", "undo-new"], skipped: true)
        try store.setSkipped(["unskip-old", "undo-new"], skipped: false)
        try store.remove(["filed", "deleted"])
        try store.discardArchiveRun(run)

        try store.useReferences("original")
        XCTAssertEqual(Set(try store.suggestions(in: "A").map(\.id)), ["previous", "unskip-old"])
        XCTAssertTrue(try store.suggestions(in: "B").isEmpty)
        XCTAssertEqual(try store.versions(), ["previous": 1, "unskip-old": 1, "keep-skipped": 1])
        try store.setSkipped(["keep-skipped"], skipped: false)
        XCTAssertEqual(try store.suggestions(in: "B").map(\.id), ["keep-skipped"])
    }

    func testChangingReferenceAlbumsIsolatesTheNextArchiveRun() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try ReviewIndex(url: url)
        try store.useScope("A")
        let previous = try store.beginArchiveRun()
        try store.save([archiveRecord("old-target")])
        try store.useScope("B")
        XCTAssertNil(try store.activeArchiveRun())
        let next = try store.beginArchiveRun()
        try store.save([archiveRecord("new-target", album: "B")])
        try store.discardArchiveRun(previous)
        try store.finishArchiveRun(previous)
        XCTAssertEqual(try store.activeArchiveRun(), next)
        try store.finishArchiveRun(next)
        try store.discardArchiveRun(next)
        XCTAssertNil(try store.activeArchiveRun())
        XCTAssertEqual(try store.versions(), ["new-target": 1])
    }

    func testDiscardSelectedSuggestionsRejectsStaleBatchesAndAllowsRescanning() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try ReviewIndex(url: url)
        try store.useScope("A")
        let selected = archiveRecord("selected")
        let skipped = archiveRecord("skipped")
        let changed = archiveRecord("changed")
        let stale = Suggestion(id: changed.item.id, version: 0, albumID: "A", distance: 0.3, date: 1)
        try store.save([selected, skipped, changed])
        let run = try store.beginArchiveRun()
        try store.setSkipped([skipped.item.id], skipped: true)
        for invalid in [skipped.item, stale] {
            XCTAssertThrowsError(try store.discardSuggestions([selected.item, invalid]))
            XCTAssertEqual(Set(try store.suggestions(in: "A")), [selected.item, changed.item])
        }
        try store.discardSuggestions([selected.item])
        XCTAssertEqual(try store.versions(), ["skipped": 1, "changed": 1])
        try store.discardArchiveRun(run)
        XCTAssertEqual(try store.suggestions(in: "A"), [changed.item])
        XCTAssertNil(try store.versions()[selected.item.id])
        try store.save([selected])
        XCTAssertEqual(Set(try store.suggestions(in: "A")), [selected.item, changed.item])
    }

    func testDiscardPendingRequiresTheConfirmedCountAndAnIdleIndex() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try ReviewIndex(url: url)
        try store.useScope("A+B")
        try store.save([archiveRecord("first"), archiveRecord("second", album: "B"),
                        archiveRecord("skipped"), archiveRecord("weak", weak: true)])
        try store.setSkipped(["skipped"], skipped: true)
        let original = try store.versions()
        XCTAssertThrowsError(try store.discardPending(expectedCount: 1))
        XCTAssertEqual(try store.versions(), original)
        let run = try store.beginArchiveRun()
        XCTAssertThrowsError(try store.discardPending(expectedCount: 2))
        XCTAssertEqual(try store.activeArchiveRun(), run)
        XCTAssertEqual(try store.versions(), original)
        try store.finishArchiveRun(run)

        try store.discardPending(expectedCount: 2)
        XCTAssertTrue(try store.pendingAlbums().isEmpty)
        XCTAssertEqual(try store.versions(), ["skipped": 1, "weak": 1])
        XCTAssertEqual(try store.weakMatchCount(), 1)
        try store.setSkipped(["skipped"], skipped: false)
        XCTAssertEqual(try store.suggestions(in: "A").map(\.id), ["skipped"])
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
