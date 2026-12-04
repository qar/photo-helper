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
    var pending: [String: PendingAlbumSummary] = [:]
}

struct ArchiveCounts: Equatable {
    let total: Int
    let unfiled: Int

    var filed: Int { total - unfiled }
}

private struct ArchiveDescriptor {
    let print: VNFeaturePrintObservation
    let layout: VisualFingerprint?

    func distance(to other: Self) -> Float? {
        var gap: Float = 0
        guard (try? print.computeDistance(&gap, to: other.print)) != nil else { return nil }
        return AlbumConsensus.verifiedDistance(gap, layout: layout, other: other.layout)
    }
}

private struct AlbumReference {
    let feature: ArchiveDescriptor
    let subject: PhotoSubject?
}

private struct ReferenceAlbum {
    let id: String
    let planned: Int
    let features: [ArchiveDescriptor]
    let uncommonPets: Set<PhotoSubject>

    init(id: String, planned: Int, samples: [AlbumReference]) {
        self.id = id
        self.planned = planned
        let kept = AlbumConsensus.representatives(count: samples.count, planned: planned) { i, j in
            samples[i].feature.distance(to: samples[j].feature)
        }
        features = kept.map { samples[$0].feature }
        uncommonPets = AlbumConsensus.uncommonPets(in: samples.compactMap(\.subject), planned: planned)
    }

    func score(_ query: ArchiveDescriptor) -> Float? {
        let distances = features.compactMap { query.distance(to: $0) }
        return AlbumConsensus.score(distances: distances, planned: planned)
    }
}

actor LibraryEngine {
    typealias Catalog = (albums: [AlbumInfo], counts: ArchiveCounts, recent: [String])
    private var index: ReviewIndex?

    func catalog() throws -> Catalog {
        try checkAccess()
        var albums: [AlbumInfo] = []
        var filed = try filedAssetIDs { album, members in
            let shared = album.assetCollectionSubtype == .albumCloudShared
            let canAddContent = album.canPerform(.addContent)
            guard shared || canAddContent else { return }
            albums.append(AlbumInfo(id: album.localIdentifier, title: album.localizedTitle ?? "未命名相册",
                                    count: members.count, coverID: members.firstObject?.localIdentifier,
                                    isShared: shared, canAddContent: canAddContent))
        }
        let assets = PHAsset.fetchAssets(with: mediaOptions())
        var unfiled = assets.count
        if !filed.isEmpty {
            assets.enumerateObjects { asset, _, stop in
                if Task.isCancelled { stop.pointee = true; return }
                if filed.remove(asset.localIdentifier) != nil {
                    unfiled -= 1
                    if filed.isEmpty { stop.pointee = true }
                }
            }
        }
        try Task.checkCancellation()
        let counts = ArchiveCounts(total: assets.count, unfiled: unfiled)
        #if DEBUG && PHOTOHELPER_DEVICE_TESTING
        if ProcessInfo.processInfo.arguments.contains("--report-archive-counts") {
            let report = "PHOTOHELPER_ARCHIVE_COUNTS total=\(counts.total) filed=\(counts.filed) unfiled=\(counts.unfiled)\n"
            FileHandle.standardOutput.write(Data(report.utf8))
        }
        if ProcessInfo.processInfo.arguments.contains("--report-shared-album-access") {
            let shared = albums.filter(\.isShared)
            let report = "PHOTOHELPER_SHARED_ACCESS total=\(shared.count) writable=\(shared.filter(\.canAddContent).count)\n"
            FileHandle.standardOutput.write(Data(report.utf8))
        }
        #endif
        return (albums.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }, counts,
                (0..<min(assets.count, 5)).map { assets.object(at: $0).localIdentifier })
    }

    func pendingAlbums(for targets: Set<String>) throws -> [String: PendingAlbumSummary] {
        try checkAccess()
        return try store(for: targets).pendingAlbums()
    }

    func archiveState(for targets: Set<String>) throws -> (runID: String?, pending: [String: PendingAlbumSummary]) {
        try checkAccess()
        let store = try store(for: targets)
        return try (store.activeArchiveRun(), store.pendingAlbums())
    }

    func discardArchiveRun(_ id: String) throws {
        try localIndex().discardArchiveRun(id)
    }

    func discardPending(expectedCount: Int) throws {
        try checkAccess()
        try localIndex().discardPending(expectedCount: expectedCount)
    }

    func discardSuggestions(_ items: [Suggestion]) throws {
        try checkAccess()
        try localIndex().discardSuggestions(items)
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
        let runID = try store.beginArchiveRun()
        var referenceAlbums: [ReferenceAlbum] = []
        var referenceKeys: [String] = []
        var progress = ScanProgress()
        let clock = ContinuousClock()
        let displayInterval = Duration.milliseconds(100)
        var nextUpdate = clock.now
        var referenceInputs: [(album: PHAssetCollection, assets: PHFetchResult<PHAsset>, indices: [Int])] = []
        let filed = try filedAssetIDs { album, assets in
            let shared = album.assetCollectionSubtype == .albumCloudShared
            let useAsReference = targets.contains(album.localIdentifier) && (shared || album.canPerform(.addContent))
            if useAsReference { referenceInputs.append((album, assets, Self.sampleIndices(count: assets.count))) }
        }
        guard referenceInputs.count == targets.count else { throw LibraryProblem.missingReferences }
        progress.reel = ArchivePhotoReel(ids: referenceInputs.flatMap { input in
            input.indices.map { input.assets.object(at: $0).localIdentifier }
        })
        for (album, assets, indices) in referenceInputs {
            var samples: [AlbumReference] = []
            progress.phase = .references(album: album.localizedTitle)
            for n in indices {
                try Task.checkCancellation()
                let source = assets.object(at: n)
                if clock.now >= nextUpdate {
                    await report(progress)
                    nextUpdate = clock.now.advanced(by: displayInterval)
                }
                if let (feature, image) = await feature(of: source, cloud: allowCloud) {
                    let subject = indices.count >= 4 ? prominentSubject(in: image) : nil
                    samples.append(AlbumReference(feature: feature, subject: subject))
                    referenceKeys.append("\(album.localIdentifier)|\(source.localIdentifier)|\(source.indexVersion.bitPattern)|\(subject?.rawValue ?? "unknown")")
                }
                progress.reel.record()
            }
            if !samples.isEmpty {
                referenceKeys.append("\(album.localIdentifier)|sample-count|\(indices.count)")
                referenceAlbums.append(ReferenceAlbum(id: album.localIdentifier, planned: indices.count, samples: samples))
            }
        }
        try Task.checkCancellation()
        guard !referenceAlbums.isEmpty else { throw LibraryProblem.noReferences }
        let digest = SHA256.hash(data: Data(referenceKeys.sorted().joined(separator: "\n").utf8))
        try store.useReferences(Data(digest).base64EncodedString())

        let assets = PHAsset.fetchAssets(with: mediaOptions())
        progress.total = assets.count
        progress.phase = .finding(checked: 0)
        await report(progress)
        nextUpdate = clock.now.advanced(by: displayInterval)
        let versions = try store.versions()
        let baselineOnly = try store.baselineOnlyVersions()
        var obsolete = Set(versions.keys).union(baselineOnly.keys)
        var pending: [(index: Int, id: String)] = []
        for i in 0..<assets.count {
            if i.isMultiple(of: 200) {
                try Task.checkCancellation()
                if clock.now >= nextUpdate {
                    progress.phase = .finding(checked: i)
                    await report(progress)
                    nextUpdate = clock.now.advanced(by: displayInterval)
                }
            }
            autoreleasepool {
                let asset = assets.object(at: i)
                let id = asset.localIdentifier
                guard !filed.contains(id) else { return }
                let version = asset.indexVersion
                if versions[id] == version || baselineOnly[id] == version { obsolete.remove(id) }
                if versions[id] != version { pending.append((i, id)) }
            }
        }
        try Task.checkCancellation()
        try store.remove(obsolete)
        progress.examined = assets.count - pending.count
        progress.pending = try store.pendingAlbums()
        progress.weakMatches = try store.weakMatchCount()
        progress.phase = .matching(total: pending.count)
        progress.reel = ArchivePhotoReel(ids: pending.map(\.id))
        await report(progress)
        nextUpdate = clock.now
        var batch: [ScanRecord] = []
        do {
            for candidate in pending {
                try Task.checkCancellation()
                if progress.examined.isMultiple(of: 24) { try checkAccess() }
                let asset = assets.object(at: candidate.index)
                let vector = await feature(of: asset, cloud: allowCloud)
                try Task.checkCancellation()
                progress.examined += 1
                var suggestedAlbumID: String?
                if let (feature, image) = vector {
                    let match = nearest(feature, image: image, in: referenceAlbums)
                    if match.recommend { suggestedAlbumID = match.id }
                    let item = Suggestion(id: asset.localIdentifier, version: asset.indexVersion, albumID: match.id,
                                          distance: Double(match.distance),
                                          date: (asset.creationDate ?? .distantPast).timeIntervalSince1970)
                    batch.append(ScanRecord(item: item, reviewed: !match.recommend))
                    if !match.recommend { progress.weakMatches += 1 }
                } else { progress.deferred += 1 }
                progress.reel.record(suggestedAlbumID: suggestedAlbumID)
                if batch.count >= 24 || progress.examined.isMultiple(of: 200) {
                    try store.save(batch)
                    batch.removeAll(keepingCapacity: true)
                    await Task.yield()
                }
                if clock.now >= nextUpdate {
                    progress.pending = try store.pendingAlbums()
                    await report(progress)
                    nextUpdate = clock.now.advanced(by: displayInterval)
                }
            }
            try store.save(batch)
            batch.removeAll()
            progress.pending = try store.pendingAlbums()
            await report(progress)
            try Task.checkCancellation()
            try store.finishArchiveRun(runID)
        } catch {
            try store.save(batch)
            if error is CancellationError {
                progress.pending = try store.pendingAlbums()
                await report(progress)
            }
            throw error
        }
    }

    static func sampleIndices(count: Int, maximum: Int = 24) -> [Int] {
        let n = min(count, maximum)
        guard n > 1 else { return n == 1 ? [0] : [] }
        return (0..<n).map { $0 * (count - 1) / (n - 1) }
    }

    private func nearest(_ query: ArchiveDescriptor, image: CGImage,
                         in albums: [ReferenceAlbum]) -> (id: String, distance: Float, recommend: Bool) {
        var ranked = albums.compactMap { album in album.score(query).map { (album: album, distance: $0) } }
        if ranked.contains(where: { $0.distance <= AlbumConsensus.maximumDistance && !$0.album.uncommonPets.isEmpty }),
           let subject = prominentSubject(in: image), subject != .other {
            ranked.removeAll { $0.album.uncommonPets.contains(subject) }
        }
        ranked.sort {
            $0.distance == $1.distance ? $0.album.id < $1.album.id : $0.distance < $1.distance
        }
        guard let best = ranked.first else { return ("", .greatestFiniteMagnitude, false) }
        return (best.album.id, best.distance, Self.recommends(best: best.distance, runnerUp: ranked.dropFirst().first?.distance))
    }

    static func recommends(best: Float, runnerUp: Float?) -> Bool {
        best <= AlbumConsensus.maximumDistance && (runnerUp.map { $0 - best >= 0.05 } ?? true)
    }

    private func feature(of asset: PHAsset, cloud: Bool) async -> (ArchiveDescriptor, CGImage)? {
        guard let image = await ThumbnailRequest().load(asset, cloud: cloud, oriented: true), !Task.isCancelled,
              let feature = autoreleasepool(invoking: { extractFeature(image) }) else { return nil }
        return (ArchiveDescriptor(print: feature, layout: VisualFingerprint(image: image)), image)
    }

    private func prominentSubject(in image: CGImage) -> PhotoSubject? {
        autoreleasepool {
            let request = VNRecognizeAnimalsRequest()
            request.revision = VNRecognizeAnimalsRequestRevision2
            #if targetEnvironment(simulator)
            for case let .cpu(cpu) in MLComputeDevice.allComputeDevices {
                request.setComputeDevice(.cpu(cpu), for: .main)
                break
            }
            #endif
            guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }
            let animals = (request.results ?? []).filter { observation in
                let area = observation.boundingBox.width * observation.boundingBox.height
                let confidence = observation.labels.first?.confidence ?? 0
                return (area >= 0.20 && confidence >= 0.80) || (area >= 0.35 && confidence >= 0.55)
            }
            let largest = animals.max { a, b in
                a.boundingBox.width * a.boundingBox.height < b.boundingBox.width * b.boundingBox.height
            }
            switch largest?.labels.first?.identifier {
            case VNAnimalIdentifier.cat.rawValue: return .cat
            case VNAnimalIdentifier.dog.rawValue: return .dog
            default: return .other
            }
        }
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

    private func filedAssetIDs(visit: (PHAssetCollection, PHFetchResult<PHAsset>) -> Void) throws -> Set<String> {
        try Task.checkCancellation()
        var filed: Set<String> = []
        for album in albumCollections() {
            try Task.checkCancellation()
            let shared = album.assetCollectionSubtype == .albumCloudShared
            let members = PHAsset.fetchAssets(in: album, options: mediaOptions(shared: shared))
            members.enumerateObjects { asset, _, stop in
                if Task.isCancelled { stop.pointee = true; return }
                // A shared copy has its own ID. Only a membership of the original counts as filed.
                if !shared || !asset.sourceType.contains(.typeCloudShared) { filed.insert(asset.localIdentifier) }
            }
            try Task.checkCancellation()
            visit(album, members)
        }
        return filed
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
        let albums = targets.sorted().joined(separator: "\n")
        try index.useScope("album-consensus-v2:" + albums, upgradingFrom: ["vision2:" + albums, "album-consensus-v1:" + albums])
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
