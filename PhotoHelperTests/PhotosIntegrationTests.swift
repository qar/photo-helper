import Photos
import UIKit
import XCTest
@testable import PhotoHelper

@MainActor
final class PhotosIntegrationTests: XCTestCase {
    func testReadExistingICloudSharedAlbum() async throws {
        try XCTSkipUnless(PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                          "Requires existing full Photos access.")
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared, options: nil)
        try XCTSkipUnless(collections.count > 0, "No iCloud Shared Albums are available on this device.")
        let (catalog, _, _) = try await LibraryEngine().catalog()
        XCTAssertEqual(catalog.filter(\.isShared).count, collections.count)
        let allShared = try DuplicateScope.sharedAlbums.fetchPhotos()
        let combined = try DuplicateScope.all.fetchPhotos()
        var checkedPhoto = false
        var localThumbnail = false
        for index in 0..<collections.count {
            let collection = collections.object(at: index)
            let info = try XCTUnwrap(catalog.first { $0.id == collection.localIdentifier && $0.isShared })
            XCTAssertEqual(info.canAddContent, collection.canPerform(.addContent))
            let scope = DuplicateScope.album(info.id)
            let photos = try scope.fetchPhotos()
            XCTAssertLessThanOrEqual(photos.count, info.count)
            guard let first = photos.firstObject else { continue }
            XCTAssertNotEqual(allShared.index(of: first), NSNotFound)
            XCTAssertNotEqual(combined.index(of: first), NSNotFound)
            let item = try XCTUnwrap(PHAsset.readableAsset(withID: first.localIdentifier))
            XCTAssertTrue(scope.isSharedSource(item))
            checkedPhoto = true
            localThumbnail = await ThumbnailRequest().load(item, cloud: false) != nil
            if localThumbnail { break }
        }
        print("PHOTOHELPER_SHARED_CHECK albums=\(collections.count) photos=\(allShared.count) checkedPhoto=\(checkedPhoto) localThumbnail=\(localThumbnail)")
        if allShared.count > 0 { XCTAssertTrue(checkedPhoto) }
    }

    func testDuplicateDetectionSeparatesOriginalsAndSimilarPhotosWithoutChangingLibrary() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic fixtures require the dedicated simulator.")
        #else
        try XCTSkipUnless(FileManager.default.fileExists(atPath: URL.documentsDirectory
            .appendingPathComponent("allow-photo-helper-test-fixtures").path))
        func png(blue: CGFloat) throws -> Data {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 152, height: 118)).image { ctx in
                UIColor(red: 0.83, green: 0.12, blue: blue, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 152, height: 118))
                UIColor.darkGray.setFill()
                ctx.fill(CGRect(x: 30, y: 12, width: 76, height: 86))
            }
            return try XCTUnwrap(image.pngData())
        }
        let base = try png(blue: 0.32), near = try png(blue: 0.35)
        let unrelated = try png(blue: 0.99)
        let albumTitle = "查重测试 " + UUID().uuidString
        var ids: [String] = []
        var albumID = ""
        try PHPhotoLibrary.shared().performChangesAndWait {
            let album = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumTitle)
            albumID = album.placeholderForCreatedAssetCollection.localIdentifier
            for (index, data) in [base, base, near, unrelated].enumerated() {
                let request = PHAssetCreationRequest.forAsset()
                request.isFavorite = index == 0
                request.creationDate = Date(timeIntervalSince1970: Double(index + 1))
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = "fixture-\(index).png"
                request.addResource(with: .photo, data: data, options: options)
                if let item = request.placeholderForCreatedAsset {
                    ids.append(item.localIdentifier)
                    if index == 2 { album.addAssets([item] as NSArray) }
                }
            }
        }
        let collection = try XCTUnwrap(PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject)
        XCTAssertThrowsError(try DuplicateScope.album(albumID).fetchPhotos())
        let sharedPhotos = try DuplicateScope.sharedAlbums.fetchPhotos()
        let personalPhotos = try DuplicateScope.personal.fetchPhotos()
        for id in ids {
            let asset = try XCTUnwrap(PHAsset.readableAsset(withID: id))
            XCTAssertEqual(sharedPhotos.index(of: asset), NSNotFound)
            XCTAssertNotEqual(personalPhotos.index(of: asset), NSNotFound)
        }
        let before = PHAsset.fetchAssets(with: .image, options: nil).count
        let engine = LibraryEngine()
        XCTAssertEqual(ids.count, 4)
        // Other runs can leave authorized fixtures in the simulator. Compare the four from this run.
        let testIDs = Set(ids)
        func check(_ result: DuplicateResult) throws {
            let exact = try XCTUnwrap(result.groups.first { group in
                group.exact && Set(([group.keeper] + group.others).map(\.id)).isSuperset(of: ids.prefix(2))
            })
            XCTAssertTrue(exact.keeper.favorite)
            let exactMembers = Set(([exact.keeper] + exact.others).map(\.id))
            XCTAssertEqual(exactMembers.intersection(testIDs), Set(ids.prefix(2)))
            let similar = try XCTUnwrap(result.groups.first { group in
                !group.exact && (([group.keeper] + group.others).contains { $0.id == exact.keeper.id })
            })
            let nearIDs = Set(([similar.keeper] + similar.others).map(\.id))
            XCTAssertFalse(nearIDs.contains(ids[3]))
            XCTAssertTrue(nearIDs.contains(ids[2]) || result.groups.contains { group in
                group.exact && nearIDs.contains(group.keeper.id) && group.others.contains { $0.id == ids[2] }
            })
        }
        try check(try await engine.detectDuplicates(cloud: false) { _ in })
        try check(try await LibraryEngine().detectDuplicates(cloud: false) { _ in })
        XCTAssertEqual(PHAsset.fetchAssets(with: .image, options: nil).count, before)
        let members = PHAsset.fetchAssets(in: collection, options: nil)
        XCTAssertEqual(members.count, 1)
        XCTAssertEqual(members.firstObject?.localIdentifier, ids[2])
        #endif
    }

    func testScanCancelAndConfirmedFilingInIsolatedSimulator() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Fixture tests run only in an explicitly opted-in simulator.")
        #else
        let sentinel = URL.documentsDirectory.appendingPathComponent("allow-photo-helper-test-fixtures")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: sentinel.path),
                          "Requires an opt-in marker in the test simulator.")
        XCTAssertEqual(PHPhotoLibrary.authorizationStatus(for: .readWrite), .authorized)
        let suffix = UUID().uuidString
        let image = UIGraphicsImageRenderer(size: CGSize(width: 180, height: 180)).image { ctx in
            UIColor.systemTeal.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 180, height: 180))
            UIColor.systemOrange.setFill(); ctx.fill(CGRect(x: 48, y: 21, width: 60, height: 125))
        }
        var albumID = ""
        var sampleIDs: [String] = []
        let newestFixtureDate = Date().addingTimeInterval(3_600)
        try PHPhotoLibrary.shared().performChangesAndWait {
            let album = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "相册助手测试 \(suffix)")
            albumID = album.placeholderForCreatedAssetCollection.localIdentifier
            for n in 0..<66 {
                let create = PHAssetChangeRequest.creationRequestForAsset(from: image)
                create.creationDate = newestFixtureDate.addingTimeInterval(Double(n))
                guard let made = create.placeholderForCreatedAsset else { continue }
                sampleIDs.append(made.localIdentifier)
                if n == 0 { album.addAssets([made] as NSArray) }
            }
        }
        XCTAssertEqual(sampleIDs.count, 66)
        let referenceID = try XCTUnwrap(sampleIDs.first)
        let candidates = Set(sampleIDs.dropFirst())
        let engine = LibraryEngine()
        let (catalog, initialCounts, _) = try await engine.catalog()
        let album = try XCTUnwrap(catalog.first { $0.id == albumID })
        let targets: Set<String> = [albumID]
        let defaults = UserDefaults.standard
        let previousTargets = defaults.array(forKey: "referenceAlbums")
        defaults.set([albumID], forKey: "referenceAlbums")
        defer {
            if let previousTargets { defaults.set(previousTargets, forKey: "referenceAlbums") }
            else { defaults.removeObject(forKey: "referenceAlbums") }
        }
        func members() -> Set<String> {
            let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject!
            let assets = PHAsset.fetchAssets(in: collection, options: nil)
            return Set((0..<assets.count).map { assets.object(at: $0).localIdentifier })
        }
        let tail = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let partialScan = Task {
            try await engine.scan(targets: targets, allowCloud: false) { update in
                guard case .matching = update.phase, update.reel.processed > 0,
                      let focus = update.reel.focus, candidates.contains(focus.id),
                      focus.suggestedAlbumID == album.id else { return }
                let matches = (0..<update.reel.processed).filter {
                    update.reel.photo(at: $0).suggestedAlbumID == album.id
                }
                // The most recent match has not reached the review queue yet.
                guard matches.count > (update.pending[album.id]?.count ?? 0) else { return }
                tail.continuation.yield(focus.id)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            try await partialScan.value
            XCTFail("The scan finished without pausing on an uncommitted suggestion")
        } catch is CancellationError { }
        tail.continuation.finish()
        var tailItems = tail.stream.makeAsyncIterator()
        let lastProcessed = await tailItems.next()
        let tailID = try XCTUnwrap(lastProcessed)
        let reopened = LibraryEngine()
        let paused = try await reopened.archiveState(for: targets)
        XCTAssertNotNil(paused.runID)
        let partial = try await reopened.suggestions(for: album.id, targets: targets)
        XCTAssertTrue(partial.contains { $0.id == tailID })
        let organizer = Organizer()
        await organizer.refresh()
        XCTAssertTrue(organizer.scanPaused)
        await organizer.discardCurrentScan()
        XCTAssertFalse(organizer.scanPaused)
        XCTAssertFalse(organizer.isScanning)
        XCTAssertNil(organizer.progress)
        let discarded = try await reopened.archiveState(for: targets)
        XCTAssertNil(discarded.runID)
        let remaining = try await reopened.suggestions(for: album.id, targets: targets)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(members(), [referenceID])
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: sampleIDs, options: nil).count, 66)

        let updates = AsyncStream<ScanProgress>.makeStream()
        try await engine.scan(targets: targets, allowCloud: false) { updates.continuation.yield($0) }
        updates.continuation.finish()
        var sawReference = false, sawInventory = false
        var tagged: Set<String> = []
        for await update in updates.stream {
            switch update.phase {
            case .references:
                sawReference = sawReference || update.reel.ids.contains(referenceID)
            case let .finding(checked):
                XCTAssertLessThanOrEqual(checked, update.total)
                sawInventory = true
            case let .matching(total):
                let analyzed = update.examined - (update.total - total)
                XCTAssertTrue((0...total).contains(analyzed))
                XCTAssertEqual(update.reel.ids.count, total)
                XCTAssertEqual(update.reel.processed, analyzed)
                for photo in update.reel.ids.indices.map({ update.reel.photo(at: $0) }) {
                    XCTAssertNotEqual(photo.id, referenceID)
                    if let destination = photo.suggestedAlbumID {
                        XCTAssertEqual(destination, albumID)
                        tagged.insert(photo.id)
                    }
                }
            }
        }
        XCTAssertTrue(sawReference && sawInventory)
        XCTAssertEqual(members(), [referenceID])
        let suggestions = try await engine.suggestions(for: albumID, targets: targets)
        await organizer.refresh()
        guard case let .ready(analyzedCounts) = organizer.archiveCountState else { return XCTFail("Missing home counts") }
        XCTAssertEqual(analyzedCounts.unfiled, initialCounts.unfiled)
        organizer.start()
        XCTAssertTrue(organizer.isScanning)
        await organizer.discardCurrentScan()
        XCTAssertFalse(organizer.isScanning)
        XCTAssertFalse(organizer.scanPaused)
        XCTAssertNil(organizer.progress)
        let afterStop = try await reopened.archiveState(for: targets)
        XCTAssertNil(afterStop.runID)
        let preserved = try await reopened.suggestions(for: albumID, targets: targets)
        XCTAssertEqual(preserved, suggestions)
        XCTAssertEqual(members(), [referenceID])
        let summaries = try await engine.pendingAlbums(for: targets)
        XCTAssertEqual(summaries[albumID]?.previewID, suggestions.first?.id)
        XCTAssertNotEqual(summaries[albumID]?.previewID, referenceID)
        XCTAssertFalse(tagged.isEmpty)
        XCTAssertTrue(tagged.isSubset(of: Set(suggestions.map(\.id))))
        var selection = ReviewSelection()
        selection.replace(with: suggestions.filter { candidates.contains($0.id) })
        selection.toggleAll()
        XCTAssertEqual(selection.selected, candidates)
        let untouched = try XCTUnwrap(selection.items.first)
        selection.toggle(untouched)
        let expected = candidates.subtracting([untouched.id])
        XCTAssertEqual(selection.selected, expected)
        let gate = ReviewApproval()
        gate.present(.existing(album), items: selection.selectedItems)
        let cancelled = try XCTUnwrap(gate.preview)
        XCTAssertEqual(Set(cancelled.items.map(\.id)), expected)
        XCTAssertEqual(members(), [referenceID])
        gate.cancel()
        let cancelledResult = try await gate.confirm(id: cancelled.id, accessAllowed: true, writer: SystemAlbumWriter())
        XCTAssertFalse(cancelledResult)
        XCTAssertEqual(members(), [referenceID])
        gate.present(.existing(album), items: selection.selectedItems)
        let accepted = try XCTUnwrap(gate.preview)
        let acceptedResult = try await gate.confirm(id: accepted.id, accessAllowed: true, writer: SystemAlbumWriter())
        XCTAssertTrue(acceptedResult)
        XCTAssertEqual(members(), expected.union([referenceID]))
        await organizer.didFile(selection.selectedItems)
        guard case let .ready(filedCounts) = organizer.archiveCountState else { return XCTFail("Missing updated home counts") }
        XCTAssertEqual(filedCounts.total, initialCounts.total)
        XCTAssertEqual(filedCounts.unfiled, initialCounts.unfiled - expected.count)
        selection.toggleAll()
        gate.present(.existing(album), items: selection.selectedItems)
        let stale = try XCTUnwrap(gate.preview)
        do {
            try await gate.confirm(id: stale.id, accessAllowed: true, writer: SystemAlbumWriter())
            XCTFail("A batch with previously filed photos was accepted")
        } catch LibraryProblem.changed { }
        XCTAssertEqual(members(), expected.union([referenceID]))
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: sampleIDs, options: nil).count, 66)
        try await engine.scan(targets: targets, allowCloud: false) { _ in }
        let after = try await engine.suggestions(for: albumID, targets: targets)
        XCTAssertEqual(Set(after.map(\.id)).intersection(candidates), [untouched.id])
        #endif
    }

    func testTemporaryAlbumCreatesOneRegularAlbumOnlyAfterValidConfirmation() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Fixture albums require the dedicated simulator.")
        #else
        try XCTSkipUnless(FileManager.default.fileExists(atPath: URL.documentsDirectory
            .appendingPathComponent("allow-photo-helper-test-fixtures").path))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        let suffix = UUID().uuidString
        let engine = LibraryEngine()
        let defaults = UserDefaults.standard
        let previousTargets = defaults.array(forKey: "referenceAlbums")
        defaults.removeObject(forKey: "referenceAlbums")
        let organizer = Organizer()
        if let previousTargets { defaults.set(previousTargets, forKey: "referenceAlbums") }
        XCTAssertTrue(organizer.targets.isEmpty)
        guard case .counting = organizer.archiveCountState else { return XCTFail("Initial count is unknown") }
        await organizer.refresh()
        guard case let .ready(baseline) = organizer.archiveCountState else { return XCTFail("Missing counts without reference albums") }
        var referenceID = ""
        var secondID = ""
        var assetIDs: [String] = []
        try PHPhotoLibrary.shared().performChangesAndWait {
            let reference = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "参考 \(suffix)")
            referenceID = reference.placeholderForCreatedAssetCollection.localIdentifier
            let second = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "其他 \(suffix)")
            secondID = second.placeholderForCreatedAssetCollection.localIdentifier
            for index in 0..<4 {
                let create = PHAssetChangeRequest.creationRequestForAsset(from: image)
                create.isFavorite = index == 3
                guard let item = create.placeholderForCreatedAsset else { continue }
                assetIDs.append(item.localIdentifier)
                if index == 0 {
                    reference.addAssets([item] as NSArray)
                    second.addAssets([item] as NSArray)
                }
            }
        }
        guard assetIDs.count == 4 else { return XCTFail("Missing fixture photos") }
        func checkCounts(additionalUnfiled: Int, line: UInt = #line) async throws {
            let counts = try await engine.catalog().counts
            XCTAssertEqual(counts.total, baseline.total + 4, line: line)
            XCTAssertEqual(counts.unfiled, baseline.unfiled + additionalUnfiled, line: line)
            XCTAssertEqual(counts.filed, baseline.filed + 4 - additionalUnfiled, line: line)
        }
        func regularAlbumIDs() -> Set<String> {
            let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            return Set((0..<albums.count).map { albums.object(at: $0).localIdentifier })
        }
        func members(_ album: PHAssetCollection) -> Set<String> {
            let assets = PHAsset.fetchAssets(in: album, options: nil)
            return Set((0..<assets.count).map { assets.object(at: $0).localIdentifier })
        }
        let reference = try XCTUnwrap(PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [referenceID], options: nil).firstObject)
        let candidates = try assetIDs.dropFirst().map { id in
            let asset = try XCTUnwrap(PHAsset.readableAsset(withID: id))
            return Suggestion(id: id, version: asset.indexVersion, albumID: referenceID, distance: 0.2, date: 0)
        }
        let selection = Array(candidates.prefix(2))
        let before = regularAlbumIDs()
        let imageCount = PHAsset.fetchAssets(with: .image, options: nil).count
        let gate = ReviewApproval()
        let writer = SystemAlbumWriter()
        let destination = FilingDestination.temporary(title: "待共享 \(suffix)")
        gate.present(destination, items: selection)
        let cancelled = try XCTUnwrap(gate.preview)
        gate.cancel()
        let cancelledResult = try await gate.confirm(id: cancelled.id, accessAllowed: true, writer: writer)
        XCTAssertFalse(cancelledResult)
        XCTAssertEqual(regularAlbumIDs(), before)
        try await checkCounts(additionalUnfiled: 3)
        gate.present(destination, items: selection)
        let accepted = try XCTUnwrap(gate.preview)
        let title = "已核对 \(suffix)"
        let created = try await gate.confirm(id: accepted.id, accessAllowed: true, writer: writer, temporaryTitle: title)
        XCTAssertTrue(created)
        let newIDs = regularAlbumIDs().subtracting(before)
        XCTAssertEqual(newIDs.count, 1)
        let album = try XCTUnwrap(PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: Array(newIDs), options: nil).firstObject)
        XCTAssertEqual(album.localizedTitle, title)
        XCTAssertEqual(members(album), Set(selection.map(\.id)))

        let unfiled = candidates[2]
        gate.present(destination, items: [unfiled])
        let sameName = try XCTUnwrap(gate.preview)
        do {
            _ = try await gate.confirm(id: sameName.id, accessAllowed: true, writer: writer, temporaryTitle: title.lowercased())
            XCTFail("A second album was created under the same name")
        } catch LibraryProblem.albumTitleInUse { }
        let stale = Suggestion(id: unfiled.id, version: unfiled.version.nextUp, albumID: referenceID, distance: 0.2, date: 0)
        for invalidSelection in [[unfiled, selection[0]], [stale]] {
            gate.present(.temporary(title: "过期 \(suffix)"), items: invalidSelection)
            let invalid = try XCTUnwrap(gate.preview)
            do {
                _ = try await gate.confirm(id: invalid.id, accessAllowed: true, writer: writer)
                XCTFail("A stale selection created an album")
            } catch LibraryProblem.changed { }
        }
        XCTAssertEqual(regularAlbumIDs(), before.union(newIDs))
        XCTAssertEqual(members(reference), [assetIDs[0]])
        XCTAssertEqual(members(album), Set(selection.map(\.id)))
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil).count, 4)
        XCTAssertEqual(PHAsset.fetchAssets(with: .image, options: nil).count, imageCount)
        let sharedMember = try XCTUnwrap(PHAsset.readableAsset(withID: assetIDs[0]))
        let second = try XCTUnwrap(PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [secondID], options: nil).firstObject)
        for (collection, expectedUnfiled) in [(reference, 1), (second, 2)] {
            try PHPhotoLibrary.shared().performChangesAndWait {
                PHAssetCollectionChangeRequest(for: collection)?.removeAssets([sharedMember] as NSArray)
            }
            try await checkCounts(additionalUnfiled: expectedUnfiled)
        }
        #endif
    }

    func testFavoritingOneSelectedPhotoRejectsTheEntireDeletion() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("This test changes only newly created simulator fixtures.")
        #else
        try XCTSkipUnless(FileManager.default.fileExists(atPath: URL.documentsDirectory
            .appendingPathComponent("allow-photo-helper-test-fixtures").path))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { ctx in
            UIColor.systemPurple.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        var ids: [String] = []
        try PHPhotoLibrary.shared().performChangesAndWait {
            for _ in 0..<3 {
                if let item = PHAssetChangeRequest.creationRequestForAsset(from: image).placeholderForCreatedAsset {
                    ids.append(item.localIdentifier)
                }
            }
        }
        let assets = try ids.map { try XCTUnwrap(PHAsset.readableAsset(withID: $0)) }
        let photos = assets.map { asset in
            DuplicatePhoto(id: asset.localIdentifier, date: asset.creationDate, width: asset.pixelWidth, height: asset.pixelHeight,
                           favorite: asset.isFavorite, live: false, version: asset.indexVersion, canDelete: asset.canPerform(.delete))
        }
        guard photos.count == 3 else { return XCTFail("Missing simulator fixtures") }
        let group = DuplicateGroup(keeper: photos[0], others: Array(photos.dropFirst()), exact: true)
        let review = DuplicateReviewModel(result: DuplicateResult(groups: [group], progress: DuplicateProgress(), paused: false))
        review.previewDeletion(groupID: group.id, selected: Set(ids.dropFirst()))
        let plan = try XCTUnwrap(review.deletionPreview)
        try PHPhotoLibrary.shared().performChangesAndWait { PHAssetChangeRequest(for: assets[2]).isFavorite = true }
        do {
            _ = try await review.confirmDeletion(id: plan.id, accessAllowed: true, writer: SystemDuplicateDeleter())
            XCTFail("A newly favorited photo was accepted for deletion")
        } catch LibraryProblem.changed { }
        XCTAssertEqual(PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).count, 3)
        XCTAssertEqual(review.result?.groups.first?.others.count, 2)
        #endif
    }
}
