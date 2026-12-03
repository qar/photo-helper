import CoreML
import CryptoKit
import Foundation
import Photos
import UIKit
import Vision

enum ArchiveScanPhase {
    case references(album: String?)
    case finding(checked: Int)
    case matching(total: Int)
}

struct ScanProgress {
    var phase = ArchiveScanPhase.references(album: nil)
    var reel = ArchivePhotoReel()
    var total = 0
    var examined = 0
    var deferred = 0
    var weakMatches = 0
    var pending: [String: Int] = [:]
}

private struct AlbumReference {
    let albumID: String
    let feature: VNFeaturePrintObservation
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
        var examples: [AlbumReference] = []
        var referenceKeys: [String] = []
        var progress = ScanProgress()
        let clock = ContinuousClock()
        let displayInterval = Duration.milliseconds(600)
        var nextUpdate = clock.now
        for album in albumCollections() {
            try Task.checkCancellation()
            let shared = album.assetCollectionSubtype == .albumCloudShared
            let useAsReference = targets.contains(album.localIdentifier) && (shared || album.canPerform(.addContent))
            if shared && !useAsReference { continue }
            let assets = PHAsset.fetchAssets(in: album, options: mediaOptions(shared: shared))
            if !shared { assets.enumerateObjects { asset, _, _ in filed.insert(asset.localIdentifier) } }
            if useAsReference {
                let indices = Self.sampleIndices(count: assets.count)
                for (offset, n) in indices.enumerated() {
                    try Task.checkCancellation()
                    let source = assets.object(at: n)
                    if clock.now >= nextUpdate {
                        progress.phase = .references(album: album.localizedTitle)
                        progress.reel.observe(ArchiveReelPhoto(id: source.localIdentifier))
                        let next = indices.dropFirst(offset + 1).prefix(2).map { assets.object(at: $0).localIdentifier }
                        progress.reel.advance(upcomingIDs: next)
                        await report(progress)
                        nextUpdate = clock.now.advanced(by: displayInterval)
                    }
                    if let feature = await feature(of: source, cloud: allowCloud) {
                        examples.append(AlbumReference(albumID: album.localIdentifier, feature: feature))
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
        progress.total = assets.count
        progress.phase = .finding(checked: 0)
        progress.reel = ArchivePhotoReel()
        await report(progress)
        nextUpdate = clock.now.advanced(by: displayInterval)
        let versions = try store.versions()
        var obsolete = Set(versions.keys)
        var pending = IndexSet()
        for i in 0..<assets.count {
            if i.isMultiple(of: 200) {
                try Task.checkCancellation()
                if clock.now >= nextUpdate {
                    progress.phase = .finding(checked: i)
                    progress.reel.advance(upcomingIDs: pending.prefix(3).map { assets.object(at: $0).localIdentifier })
                    await report(progress)
                    nextUpdate = clock.now.advanced(by: displayInterval)
                }
            }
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
        let first = pending.first
        progress.phase = .matching(total: pending.count)
        progress.reel.advance(upcomingIDs: pending.prefix(3).map { assets.object(at: $0).localIdentifier })
        await report(progress)
        var batch: [ScanRecord] = []
        do {
            for position in pending.indices {
                let i = pending[position]
                try Task.checkCancellation()
                if progress.examined.isMultiple(of: 24) { try checkAccess() }
                let asset = assets.object(at: i)
                let vector = await feature(of: asset, cloud: allowCloud)
                try Task.checkCancellation()
                progress.examined += 1
                var sample = ArchiveReelPhoto(id: asset.localIdentifier)
                if let vector, let match = nearest(vector, in: examples) {
                    if match.recommend { sample.suggestedAlbumID = match.reference.albumID }
                    let item = Suggestion(id: asset.localIdentifier, version: asset.indexVersion, albumID: match.reference.albumID,
                                          distance: Double(match.distance),
                                          date: (asset.creationDate ?? .distantPast).timeIntervalSince1970)
                    batch.append(ScanRecord(item: item, reviewed: !match.recommend))
                    if !match.recommend { progress.weakMatches += 1 }
                } else { progress.deferred += 1 }
                progress.reel.observe(sample)
                if batch.count >= 24 || progress.examined.isMultiple(of: 200) {
                    try store.save(batch)
                    batch.removeAll(keepingCapacity: true)
                    progress.pending = try store.counts()
                    await Task.yield()
                }
                if i == first || clock.now >= nextUpdate {
                    let next = pending[pending.index(after: position)...].prefix(2).map { assets.object(at: $0).localIdentifier }
                    progress.reel.advance(upcomingIDs: next)
                    await report(progress)
                    nextUpdate = clock.now.advanced(by: displayInterval)
                }
            }
            try store.save(batch)
            progress.pending = try store.counts()
            progress.reel.advance(upcomingIDs: [])
            await report(progress)
        } catch {
            try store.save(batch)
            if error is CancellationError {
                progress.pending = try store.counts()
                progress.reel.advance(upcomingIDs: [])
                await report(progress)
            }
            throw error
        }
    }

    static func sampleIndices(count: Int, maximum: Int = 6) -> [Int] {
        let n = min(count, maximum)
        guard n > 1 else { return n == 1 ? [0] : [] }
        return (0..<n).map { $0 * (count - 1) / (n - 1) }
    }

    private func nearest(_ query: VNFeaturePrintObservation,
                         in examples: [AlbumReference]) -> (reference: AlbumReference, distance: Float, recommend: Bool)? {
        var closest: [String: (reference: AlbumReference, distance: Float)] = [:]
        for reference in examples {
            var distance: Float = 0
            guard (try? query.computeDistance(&distance, to: reference.feature)) != nil else { continue }
            if let previous = closest[reference.albumID], previous.distance <= distance { continue }
            closest[reference.albumID] = (reference, distance)
        }
        let ranked = closest.values.sorted {
            $0.distance == $1.distance ? $0.reference.albumID < $1.reference.albumID : $0.distance < $1.distance
        }
        guard let best = ranked.first else { return nil }
        return (best.reference, best.distance, Self.recommends(best: best.distance, runnerUp: ranked.dropFirst().first?.distance))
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
