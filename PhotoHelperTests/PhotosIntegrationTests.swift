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
            for n in 0..<3 {
                let create = PHAssetChangeRequest.creationRequestForAsset(from: image)
                guard let made = create.placeholderForCreatedAsset else { continue }
                sampleIDs.append(made.localIdentifier)
                if n == 0 { album.addAssets([made] as NSArray) }
            }
        }
        XCTAssertEqual(sampleIDs.count, 3)
        let (referenceID, firstID, untouchedID) = (sampleIDs[0], sampleIDs[1], sampleIDs[2])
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
        let suggestions = try await engine.suggestions(for: albumID, targets: targets, limit: 500)
        let chosen = try XCTUnwrap(suggestions.first { $0.id == firstID })
        XCTAssertNotNil(suggestions.first { $0.id == untouchedID })
        let gate = ReviewApproval()
        gate.present(album: album, items: [chosen])
        let cancelled = try XCTUnwrap(gate.preview)
        gate.cancel()
        let cancelledResult = try await gate.confirm(id: cancelled.id, accessAllowed: true, writer: SystemAlbumWriter())
        XCTAssertFalse(cancelledResult)
        XCTAssertEqual(members(), [referenceID])
        gate.present(album: album, items: [chosen])
        let accepted = try XCTUnwrap(gate.preview)
        let acceptedResult = try await gate.confirm(id: accepted.id, accessAllowed: true, writer: SystemAlbumWriter())
        XCTAssertTrue(acceptedResult)
        XCTAssertEqual(members(), [referenceID, firstID])
        let allThree = PHAsset.fetchAssets(withLocalIdentifiers: sampleIDs, options: nil)
        XCTAssertEqual(allThree.count, 3)
        try await engine.scan(targets: targets, allowCloud: false) { _ in }
        let after = try await engine.suggestions(for: albumID, targets: targets, limit: 500)
        XCTAssertFalse(after.contains { $0.id == firstID })
        XCTAssertTrue(after.contains { $0.id == untouchedID })
        #endif
    }
}
