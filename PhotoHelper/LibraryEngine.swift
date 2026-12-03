import CoreML
import CryptoKit
import Foundation
import Photos
import UIKit
import Vision

struct ScanProgress {
    var total = 0
    var examined = 0
    var deferred = 0
    var weakMatches = 0
    var pending: [String: Int] = [:]
}

actor LibraryEngine {
    private var index: ReviewIndex?

    func catalog() throws -> (albums: [AlbumInfo], count: Int, recent: [String]) {
        try checkAccess()
        var albums: [AlbumInfo] = []
        for album in albumCollections() {
            let shared = album.assetCollectionSubtype == .albumCloudShared
            guard shared || album.canPerform(.addContent) else { continue }
            let members = PHAsset.fetchAssets(in: album, options: shared ? mediaOptions(shared: true) : nil)
            albums.append(AlbumInfo(id: album.localIdentifier, title: album.localizedTitle ?? "未命名相册",
                                    count: members.count, coverID: members.firstObject?.localIdentifier, isShared: shared))
        }
        let assets = PHAsset.fetchAssets(with: mediaOptions())
        return (albums.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }, assets.count,
                (0..<min(assets.count, 5)).map { assets.object(at: $0).localIdentifier })
    }

    func counts(for targets: Set<String>) throws -> [String: Int] {
        try checkAccess()
        return try store(for: targets).counts()
    }

    func suggestions(for albumID: String, targets: Set<String>, limit: Int? = nil) throws -> [Suggestion] {
        try checkAccess()
        return try store(for: targets).suggestions(in: albumID, limit: limit)
    }

    func complete(_ ids: Set<String>, targets: Set<String>) throws {
        try store(for: targets).remove(ids)
    }

    func forgetDeleted(_ ids: Set<String>) throws {
        let store = try localIndex()
        try store.remove(ids)
        try store.pruneDuplicatePrints(ids)
    }

    func setSkipped(_ ids: Set<String>, skipped: Bool, targets: Set<String>) throws {
        try checkAccess()
        try store(for: targets).setSkipped(ids, skipped: skipped)
    }

    func scan(targets: Set<String>, allowCloud: Bool,
              report: @Sendable (ScanProgress) async -> Void) async throws {
        try checkAccess()
        let store = try store(for: targets)
        var filed: Set<String> = []
        var examples: [(String, VNFeaturePrintObservation)] = []
        var referenceKeys: [String] = []
        for album in albumCollections() {
            try Task.checkCancellation()
            let shared = album.assetCollectionSubtype == .albumCloudShared
            let useAsReference = targets.contains(album.localIdentifier) && (shared || album.canPerform(.addContent))
            if shared && !useAsReference { continue }
            let assets = PHAsset.fetchAssets(in: album, options: mediaOptions(shared: shared))
            if !shared { assets.enumerateObjects { asset, _, _ in filed.insert(asset.localIdentifier) } }
            if useAsReference {
                for n in Self.sampleIndices(count: assets.count) {
                    try Task.checkCancellation()
                    let source = assets.object(at: n)
                    if let feature = await feature(of: source, cloud: allowCloud) {
                        examples.append((album.localIdentifier, feature))
                        referenceKeys.append("\(album.localIdentifier)|\(source.localIdentifier)|\(source.indexVersion.bitPattern)")
                    }
                }
            }
        }
        try Task.checkCancellation()
        let digest = SHA256.hash(data: Data(referenceKeys.sorted().joined(separator: "\n").utf8))
        try store.useReferences(Data(digest).base64EncodedString())
        guard !examples.isEmpty else { throw LibraryProblem.noReferences }

        let assets = PHAsset.fetchAssets(with: mediaOptions())
        let versions = try store.versions()
        var obsolete = Set(versions.keys)
        var progress = ScanProgress(total: assets.count)
        var pending = IndexSet()
        for i in 0..<assets.count {
            if i.isMultiple(of: 200) { try Task.checkCancellation() }
            autoreleasepool {
                let asset = assets.object(at: i)
                let id = asset.localIdentifier
                guard !filed.contains(id) else { return }
                if versions[id] == asset.indexVersion { obsolete.remove(id) }
                else { pending.insert(i) }
            }
        }
        try store.remove(obsolete)
        progress.examined = assets.count - pending.count
        progress.pending = try store.counts()
        progress.weakMatches = try store.weakMatchCount()
        await report(progress)
        var batch: [ScanRecord] = []
        do {
            for i in pending {
                try Task.checkCancellation()
                if progress.examined.isMultiple(of: 24) { try checkAccess() }
                let asset = assets.object(at: i)
                let vector = await feature(of: asset, cloud: allowCloud)
                try Task.checkCancellation()
                progress.examined += 1
                if let vector, let match = nearest(vector, in: examples) {
                    let item = Suggestion(id: asset.localIdentifier, version: asset.indexVersion, albumID: match.id,
                                          distance: Double(match.distance),
                                          date: (asset.creationDate ?? .distantPast).timeIntervalSince1970)
                    batch.append(ScanRecord(item: item, reviewed: !match.recommend))
                    if !match.recommend { progress.weakMatches += 1 }
                } else { progress.deferred += 1 }
                if batch.count >= 24 || progress.examined.isMultiple(of: 200) {
                    try store.save(batch)
                    batch.removeAll(keepingCapacity: true)
                    progress.pending = try store.counts()
                    await report(progress)
                    await Task.yield()
                }
            }
            try store.save(batch)
            progress.pending = try store.counts()
            await report(progress)
        } catch {
            try store.save(batch)
            throw error
        }
    }

    static func sampleIndices(count: Int, maximum: Int = 6) -> [Int] {
        let n = min(count, maximum)
        guard n > 1 else { return n == 1 ? [0] : [] }
        return (0..<n).map { $0 * (count - 1) / (n - 1) }
    }

    private func nearest(_ query: VNFeaturePrintObservation,
                         in examples: [(String, VNFeaturePrintObservation)]) -> (id: String, distance: Float, recommend: Bool)? {
        var closest: [String: Float] = [:]
        for (id, reference) in examples {
            var distance: Float = 0
            guard (try? query.computeDistance(&distance, to: reference)) != nil else { continue }
            closest[id] = min(closest[id] ?? .infinity, distance)
        }
        let ranked = closest.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value }
        guard let best = ranked.first else { return nil }
        return (best.key, best.value, Self.recommends(best: best.value, runnerUp: ranked.dropFirst().first?.value))
    }

    static func recommends(best: Float, runnerUp: Float?) -> Bool {
        best <= 0.75 && (runnerUp.map { $0 - best >= 0.05 } ?? true)
    }

    private func feature(of asset: PHAsset, cloud: Bool) async -> VNFeaturePrintObservation? {
        guard let image = await ThumbnailRequest().load(asset, cloud: cloud), !Task.isCancelled else { return nil }
        return autoreleasepool { extractFeature(image) }
    }

    private func extractFeature(_ image: CGImage) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        request.imageCropAndScaleOption = .scaleFit
        #if targetEnvironment(simulator)
        for case let .cpu(cpu) in MLComputeDevice.allComputeDevices {
            request.setComputeDevice(.cpu(cpu), for: .main)
            break
        }
        #endif
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }
        return request.results?.first
    }

    private func albumCollections() -> [PHAssetCollection] {
        var albums: [PHAssetCollection] = []
        for subtype in [PHAssetCollectionSubtype.albumRegular, .albumCloudShared] {
            let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: subtype, options: nil)
            collections.enumerateObjects { album, _, _ in albums.append(album) }
        }
        return albums
    }

    private func mediaOptions(shared: Bool = false) -> PHFetchOptions {
        let options = PHFetchOptions()
        if shared { options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared] }
        options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                       PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return options
    }

    private func checkAccess() throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw LibraryProblem.permission }
    }

    private func store(for targets: Set<String>) throws -> ReviewIndex {
        let index = try localIndex()
        try index.useScope("vision2:" + targets.sorted().joined(separator: "\n"))
        return index
    }

    func localIndex() throws -> ReviewIndex {
        if index == nil {
            let directory = try FileManager.default.url(for: .applicationSupportDirectory,
                                                       in: .userDomainMask, appropriateFor: nil, create: true)
            let url = directory.appendingPathComponent("ReviewIndex.sqlite")
            index = try ReviewIndex(url: url)
            var excluded = url
            var resource = URLResourceValues()
            resource.isExcludedFromBackup = true
            try? excluded.setResourceValues(resource)
        }
        guard let index else { throw LibraryProblem.unavailable }
        return index
    }
}
