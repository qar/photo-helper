import Foundation
import Photos

struct AlbumInfo: Identifiable, Hashable {
    let id: String
    let title: String
    let count: Int
    let coverID: String?
    var isShared = false
}

struct FilingPlan: Identifiable {
    let id = UUID()
    let album: AlbumInfo
    let items: [Suggestion]
}

enum LibraryProblem: LocalizedError {
    case permission, unavailable, changed, noReferences, noSelection
    var errorDescription: String? {
        switch self {
        case .permission: return "需要完整照片访问权限，才能整理现有相册。"
        case .unavailable: return "目标相册已不可用，请重新选择。"
        case .changed: return "照片或相册已变更。请刷新后重新核对。"
        case .noReferences: return "选中的相册没有可读取的参考图。请换一个相册，或允许读取 iCloud 缩略图。"
        case .noSelection: return "请先选择要加入相册的照片。"
        }
    }
}

protocol AlbumAdding {
    func add(_ plan: FilingPlan) async throws
}

@MainActor
@Observable
final class ReviewApproval {
    private(set) var preview: FilingPlan?
    private(set) var isWriting = false

    func present(album: AlbumInfo, items: [Suggestion]) {
        guard !isWriting else { return }
        guard !album.isShared, !items.isEmpty else { preview = nil; return }
        preview = FilingPlan(album: album, items: items)
    }

    func cancel() { preview = nil }

    /// The only caller is the final button in the preview of this exact plan.
    @discardableResult
    func confirm(id: UUID, accessAllowed: Bool, writer: AlbumAdding) async throws -> Bool {
        guard !isWriting, let plan = preview, plan.id == id else { return false }
        preview = nil
        guard accessAllowed else { throw LibraryProblem.unavailable }
        isWriting = true
        defer { isWriting = false }
        try await writer.add(plan)
        return true
    }
}

actor SystemAlbumWriter: AlbumAdding {
    func add(_ plan: FilingPlan) async throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw LibraryProblem.permission }
        let ids = plan.items.map(\.id)
        let selected = Set(ids)
        guard !ids.isEmpty, selected.count == ids.count else { throw LibraryProblem.noSelection }
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [plan.album.id], options: nil).firstObject,
              album.assetCollectionType == .album, album.assetCollectionSubtype == .albumRegular,
              album.localizedTitle == plan.album.title, album.canPerform(.addContent) else { throw LibraryProblem.changed }
        let expected = Dictionary(uniqueKeysWithValues: plan.items.map { ($0.id, $0.version) })
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        guard assets.count == ids.count else { throw LibraryProblem.changed }
        for index in 0..<assets.count {
            let asset = assets.object(at: index)
            guard !asset.sourceType.contains(.typeCloudShared),
                  expected[asset.localIdentifier] == asset.indexVersion else { throw LibraryProblem.changed }
        }
        try verifyUnfiled(assets, selected: selected)
        // Fail closed if PhotoKit can no longer form a request for this collection.
        var requested = false
        try await PHPhotoLibrary.shared().performChanges {
            guard let request = PHAssetCollectionChangeRequest(for: album) else { return }
            request.addAssets(assets)
            requested = true
        }
        guard requested else { throw LibraryProblem.changed }
    }

    private func verifyUnfiled(_ assets: PHFetchResult<PHAsset>, selected: Set<String>) throws {
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        if assets.count <= albums.count {
            for index in 0..<assets.count {
                let containing = PHAssetCollection.fetchAssetCollectionsContaining(assets.object(at: index), with: .album, options: nil)
                for offset in 0..<containing.count where containing.object(at: offset).assetCollectionSubtype == .albumRegular {
                    throw LibraryProblem.changed
                }
            }
            return
        }

        // For a large selection, fetch each album once instead of querying PhotoKit for every photo.
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAllBurstAssets = true
        for index in 0..<albums.count {
            let members = PHAsset.fetchAssets(in: albums.object(at: index), options: options)
            for offset in 0..<members.count where selected.contains(members.object(at: offset).localIdentifier) {
                throw LibraryProblem.changed
            }
        }
    }
}

extension PHAsset {
    var indexVersion: Double { (modificationDate ?? creationDate ?? .distantPast).timeIntervalSinceReferenceDate }

    static func readableAsset(withID id: String) -> PHAsset? {
        let options = PHFetchOptions()
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
        return fetchAssets(withLocalIdentifiers: [id], options: options).firstObject
    }
}
