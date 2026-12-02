import Photos
import UIKit
import XCTest
@testable import PhotoHelper

@MainActor
final class PhotosIntegrationTests: XCTestCase {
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
        try PHPhotoLibrary.shared().performChangesAndWait {
            let album = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "相册助手测试 \(suffix)")
            albumID = album.placeholderForCreatedAssetCollection.localIdentifier
            for n in 0..<66 {
                let create = PHAssetChangeRequest.creationRequestForAsset(from: image)
                guard let made = create.placeholderForCreatedAsset else { continue }
                sampleIDs.append(made.localIdentifier)
                if n == 0 { album.addAssets([made] as NSArray) }
            }
        }
        XCTAssertEqual(sampleIDs.count, 66)
        let referenceID = try XCTUnwrap(sampleIDs.first)
        let candidates = Set(sampleIDs.dropFirst())
        let engine = LibraryEngine()
        let (catalog, _, _) = try await engine.catalog()
        let album = try XCTUnwrap(catalog.first { $0.id == albumID })
        let targets: Set<String> = [albumID]
        func members() -> Set<String> {
            let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject!
            let assets = PHAsset.fetchAssets(in: collection, options: nil)
            return Set((0..<assets.count).map { assets.object(at: $0).localIdentifier })
        }
        try await engine.scan(targets: targets, allowCloud: false) { _ in }
        XCTAssertEqual(members(), [referenceID])
        let suggestions = try await engine.suggestions(for: albumID, targets: targets)
        var selection = ReviewSelection()
        selection.replace(with: suggestions.filter { candidates.contains($0.id) })
        selection.toggleAll()
        XCTAssertEqual(selection.selected, candidates)
        let untouched = try XCTUnwrap(selection.items.first)
        selection.toggle(untouched)
        let expected = candidates.subtracting([untouched.id])
        XCTAssertEqual(selection.selected, expected)
        let gate = ReviewApproval()
        gate.present(album: album, items: selection.selectedItems)
        let cancelled = try XCTUnwrap(gate.preview)
        XCTAssertEqual(Set(cancelled.items.map(\.id)), expected)
        XCTAssertEqual(members(), [referenceID])
        gate.cancel()
        let cancelledResult = try await gate.confirm(id: cancelled.id, accessAllowed: true, writer: SystemAlbumWriter())
        XCTAssertFalse(cancelledResult)
        XCTAssertEqual(members(), [referenceID])
        gate.present(album: album, items: selection.selectedItems)
        let accepted = try XCTUnwrap(gate.preview)
        let acceptedResult = try await gate.confirm(id: accepted.id, accessAllowed: true, writer: SystemAlbumWriter())
        XCTAssertTrue(acceptedResult)
        XCTAssertEqual(members(), expected.union([referenceID]))
        selection.toggleAll()
        gate.present(album: album, items: selection.selectedItems)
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
}
