import CryptoKit
import Foundation
import Photos

enum DuplicateScope: Hashable {
    case all, personal, sharedAlbums, album(String)

    private var onlyShared: Bool {
        switch self {
        case .album, .sharedAlbums: return true
        case .all, .personal: return false
        }
    }

    func isSharedSource(_ asset: PHAsset) -> Bool { onlyShared || asset.sourceType.contains(.typeCloudShared) }

    func fetchPhotos() throws -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        switch self {
        case .all: options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared]
        case .personal: options.includeAssetSourceTypes = .typeUserLibrary
        case .sharedAlbums: options.includeAssetSourceTypes = .typeCloudShared
        case let .album(id):
            guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject,
                  album.assetCollectionSubtype == .albumCloudShared else { throw LibraryProblem.unavailable }
            options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared]
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
            return PHAsset.fetchAssets(in: album, options: options)
        }
        return PHAsset.fetchAssets(with: .image, options: options)
    }
}

struct CachedDuplicatePrint {
    let version: Double
    let visual: VisualFingerprint
    let digest: Data?
}

enum DuplicateScanPhase { case reading, matching, checking }

struct DuplicateScanSample {
    let id: String
    let colors: Data

    init(_ sample: DuplicateSample) {
        id = sample.photo.id
        colors = sample.visual.colors
    }
}

struct DuplicateProgress {
    var examined = 0
    var total = 0
    var unavailable = 0
    var matched = 0
    var groupsChecked = 0
    var groupsToCheck = 0
    var filesCheckedInGroup = 0
    var filesInGroup = 0
    var phase = DuplicateScanPhase.reading
    var sample: DuplicateScanSample?
    var comparison: DuplicateScanSample?
}

struct DuplicateResult {
    let groups: [DuplicateGroup]
    let progress: DuplicateProgress
    let paused: Bool
    func removing(_ ids: Set<String>) -> Self {
        // An exact group's representative may also be a candidate in a visual group.
        var replacements: [String: DuplicatePhoto] = [:]
        for group in groups where group.exact && ids.contains(group.keeper.id) {
            replacements[group.keeper.id] = group.others.first { !ids.contains($0.id) }
        }
        let remaining = groups.compactMap { group -> DuplicateGroup? in
            let keeper = ids.contains(group.keeper.id) ? replacements[group.keeper.id] : group.keeper
            guard let keeper else { return nil }
            let others = group.others.compactMap { photo -> DuplicatePhoto? in
                if photo.id == keeper.id { return nil }
                if !ids.contains(photo.id) { return photo }
                return group.exact ? nil : replacements[photo.id]
            }
            return others.isEmpty ? nil : DuplicateGroup(keeper: keeper, others: others, exact: group.exact)
        }
        return Self(groups: remaining, progress: progress, paused: paused)
    }
}

private struct OriginalCandidateKey: Hashable {
    let width: Int
    let height: Int
    let visual: VisualFingerprint
}

extension LibraryEngine {
    func detectDuplicates(scope: DuplicateScope = .all, cloud: Bool,
                          report: @Sendable (DuplicateProgress) async -> Void) async throws -> DuplicateResult {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw LibraryProblem.permission }
        let store = try localIndex()
        let cache = try store.duplicatePrints()
        var obsolete = Set(cache.keys)
        let assets = try scope.fetchPhotos()
        var progress = DuplicateProgress(total: assets.count)
        var samples: [DuplicateSample] = []
        var pending: [DuplicateSample] = []
        let clock = ContinuousClock()
        var nextUpdate = clock.now
        let displayInterval = Duration.milliseconds(750)
        await report(progress)
        for index in 0..<assets.count {
            if Task.isCancelled { break }
            let asset = assets.object(at: index)
            let id = asset.localIdentifier, version = asset.indexVersion
            let shared = scope.isSharedSource(asset)
            let photo = DuplicatePhoto(id: id, date: asset.creationDate, width: asset.pixelWidth, height: asset.pixelHeight,
                                       favorite: asset.isFavorite, live: asset.mediaSubtypes.contains(.photoLive),
                                       version: version, canDelete: asset.canPerform(.delete) && shared == asset.sourceType.contains(.typeCloudShared),
                                       isShared: shared)
            if let cached = cache[id], cached.version == version {
                samples.append(DuplicateSample(photo: photo, visual: cached.visual, digest: cached.digest))
                obsolete.remove(id)
            } else if let image = await ThumbnailRequest().load(asset, cloud: cloud, oriented: true),
                      let visual = VisualFingerprint(image: image) {
                let sample = DuplicateSample(photo: photo, visual: visual)
                samples.append(sample)
                pending.append(sample)
                obsolete.remove(id)
            } else if Task.isCancelled { break }
            else { progress.unavailable += 1 }
            progress.examined += 1
            if progress.examined.isMultiple(of: 64) {
                try store.saveDuplicatePrints(pending)
                pending.removeAll(keepingCapacity: true)
            }
            if clock.now >= nextUpdate {
                progress.sample = samples.last.map(DuplicateScanSample.init)
                await report(progress)
                nextUpdate = clock.now.advanced(by: displayInterval)
            }
        }
        try store.saveDuplicatePrints(pending)
        if scope == .all, progress.examined == assets.count { try store.pruneDuplicatePrints(obsolete) }
        progress.sample = samples.last.map(DuplicateScanSample.init)
        if !Task.isCancelled && !samples.isEmpty {
            progress.phase = .matching
            await report(progress)
        }
        let matches = await DuplicateMatcher.groups(samples) { count, sample in
            guard !Task.isCancelled else { return }
            progress.matched = count
            if clock.now >= nextUpdate {
                progress.sample = DuplicateScanSample(sample)
                await report(progress)
                nextUpdate = clock.now.advanced(by: displayInterval)
            }
        }
        nextUpdate = clock.now
        var groups: [DuplicateGroup] = []
        for match in matches {
            if !Task.isCancelled {
                progress.phase = .checking
                progress.groupsToCheck = matches.count
                progress.filesCheckedInGroup = 0
                progress.filesInGroup = 0
                progress.sample = DuplicateScanSample(match[0])
                progress.comparison = DuplicateScanSample(match[1])
                if clock.now >= nextUpdate {
                    await report(progress)
                    nextUpdate = clock.now.advanced(by: displayInterval)
                }
            }
            groups += try await classify(match, store: store) { first, second, completed, total in
                guard !Task.isCancelled else { return }
                progress.filesCheckedInGroup = completed
                progress.filesInGroup = total
                if clock.now >= nextUpdate {
                    progress.sample = DuplicateScanSample(first)
                    progress.comparison = DuplicateScanSample(second)
                    await report(progress)
                    nextUpdate = clock.now.advanced(by: displayInterval)
                }
            }
            if !Task.isCancelled { progress.groupsChecked += 1 }
        }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw LibraryProblem.permission }
        groups.sort { $0.keeper.date == $1.keeper.date ? $0.id < $1.id : ($0.keeper.date ?? .distantPast) > ($1.keeper.date ?? .distantPast) }
        return DuplicateResult(groups: groups, progress: progress, paused: Task.isCancelled)
    }

    private func classify(_ match: [DuplicateSample], store: ReviewIndex,
                          checking: (DuplicateSample, DuplicateSample, Int, Int) async -> Void) async throws -> [DuplicateGroup] {
        let candidates = Dictionary(grouping: match) {
            OriginalCandidateKey(width: $0.photo.width, height: $0.photo.height, visual: $0.visual)
        }
        var groups: [DuplicateGroup] = []
        var copies: Set<String> = []
        let batches = candidates.values.filter { $0.count > 1 }
        let total = batches.reduce(0) { $0 + $1.count }
        var completed = 0
        for possibleCopies in batches {
            var originals: [Data: [DuplicatePhoto]] = [:]
            for (index, sample) in possibleCopies.enumerated() {
                if let digest = try await originalDigest(for: sample, store: store) {
                    originals[digest, default: []].append(sample.photo)
                }
                completed += 1
                await checking(possibleCopies[0], index == 0 ? possibleCopies[1] : sample, completed, total)
            }
            for identical in originals.values where identical.count > 1 {
                let others = Array(identical.dropFirst())
                groups.append(DuplicateGroup(keeper: identical[0], others: others, exact: true))
                copies.formUnion(others.map(\.id))
            }
        }
        let remaining = match.map(\.photo).filter { !copies.contains($0.id) }
        if remaining.count > 1 {
            groups.append(DuplicateGroup(keeper: remaining[0], others: Array(remaining.dropFirst()), exact: false))
        }
        return groups
    }

    private func originalDigest(for sample: DuplicateSample, store: ReviewIndex) async throws -> Data? {
        if let digest = sample.digest { return digest }
        guard !Task.isCancelled, !sample.photo.live,
              let asset = PHAsset.readableAsset(withID: sample.photo.id),
              asset.indexVersion == sample.photo.version else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        // An edited photo, a RAW pair or a Live Photo can carry distinct adjustments or motion.
        guard resources.count == 1, let original = resources.first, original.type == .photo,
              let digest = await OriginalDigestRequest().read(original) else { return nil }
        var updated = sample
        updated.digest = digest
        try store.saveDuplicatePrints([updated])
        return digest
    }
}

private final class OriginalDigestRequest: @unchecked Sendable {
    private let lock = NSLock()
    private let manager = PHAssetResourceManager.default()
    private var hash = SHA256()
    private var receivedData = false
    private var cancelled = false
    private var request: PHAssetResourceDataRequestID?

    func read(_ resource: PHAssetResource) async -> Data? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { callback in
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = false
                let id = manager.requestData(for: resource, options: options) { chunk in
                    self.lock.withLock {
                        self.hash.update(data: chunk)
                        self.receivedData = self.receivedData || !chunk.isEmpty
                    }
                } completionHandler: { error in
                    let digest: Data? = self.lock.withLock {
                        guard error == nil, !self.cancelled, self.receivedData else { return nil }
                        return Data(self.hash.finalize())
                    }
                    callback.resume(returning: digest)
                }
                let stop = lock.withLock { request = id; return cancelled }
                if stop { manager.cancelDataRequest(id) }
            }
        } onCancel: {
            let id = self.lock.withLock { self.cancelled = true; return self.request }
            if let id { self.manager.cancelDataRequest(id) }
        }
    }
}
