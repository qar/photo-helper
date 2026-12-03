import Photos

struct DuplicateDeletionPlan: Identifiable {
    let id = UUID()
    let groupID: String
    let keeper: DuplicatePhoto
    let photos: [DuplicatePhoto]
    let exact: Bool

    init?(result: DuplicateResult, groupID: String, selected: Set<String>) {
        guard !selected.isEmpty, let group = result.groups.first(where: { $0.id == groupID }) else { return nil }
        let photos = group.others.filter { selected.contains($0.id) && result.canSelectForDeletion($0) }
        guard photos.count == selected.count, Set(photos.map(\.id)) == selected else { return nil }
        self.groupID = groupID
        self.keeper = group.keeper
        self.photos = photos
        self.exact = group.exact
    }
}

protocol DuplicateDeleting {
    func delete(_ plan: DuplicateDeletionPlan) async throws
}

actor SystemDuplicateDeleter: DuplicateDeleting {
    func delete(_ plan: DuplicateDeletionPlan) async throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw LibraryProblem.permission }
        guard let keeper = PHAsset.readableAsset(withID: plan.keeper.id), keeper.indexVersion == plan.keeper.version,
              !keeper.isHidden else { throw LibraryProblem.changed }
        let expected = Dictionary(uniqueKeysWithValues: plan.photos.map { ($0.id, $0) })
        let options = PHFetchOptions()
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared]
        options.includeAllBurstAssets = true
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(expected.keys), options: options)
        guard expected[keeper.localIdentifier] == nil, !expected.isEmpty, assets.count == expected.count else { throw LibraryProblem.changed }
        for index in 0..<assets.count {
            let asset = assets.object(at: index)
            guard let photo = expected[asset.localIdentifier], photo.version == asset.indexVersion,
                  photo.isShared == asset.sourceType.contains(.typeCloudShared),
                  asset.mediaType == .image, !asset.isFavorite, !asset.isHidden, asset.canPerform(.delete)
            else { throw LibraryProblem.changed }
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets)
        }
    }
}
