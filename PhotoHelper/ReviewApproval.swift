import Foundation
import Photos

struct AlbumInfo: Identifiable, Hashable {
    let id: String
    let title: String
    let count: Int
    let coverID: String?
    let isShared: Bool
    let canAddContent: Bool
}

struct FilingPlan: Identifiable {
    let id = UUID()
    let album: AlbumInfo
    let items: [Suggestion]
}

enum LibraryProblem: LocalizedError {
    case permission, unavailable, readOnly, changed, missingReferences, noReferences, noSelection
    var errorDescription: String? {
        switch self {
        case .permission: return "需要完整照片访问权限，才能整理现有相册。"
        case .unavailable: return "目标相册已不可用，请重新选择。"
        case .readOnly: return "当前无法向这个相册添加照片。"
        case .changed: return "照片或相册已变更。请刷新后重新核对。"
        case .missingReferences: return "部分参考相册暂不可用。请刷新图库或重新选择参考相册。"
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
        guard album.canAddContent, !items.isEmpty else { preview = nil; return }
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
        let subtype: PHAssetCollectionSubtype = plan.album.isShared ? .albumCloudShared : .albumRegular
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [plan.album.id], options: nil).firstObject,
              album.assetCollectionType == .album, album.assetCollectionSubtype == subtype,
              album.localizedTitle == plan.album.title else { throw LibraryProblem.changed }
        guard plan.album.canAddContent, album.canPerform(.addContent) else { throw LibraryProblem.readOnly }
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
            guard album.canPerform(.addContent), let request = PHAssetCollectionChangeRequest(for: album) else { return }
            request.addAssets(assets)
            requested = true
        }
        guard requested else { throw LibraryProblem.readOnly }
    }

    private func verifyUnfiled(_ assets: PHFetchResult<PHAsset>, selected: Set<String>) throws {
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        if assets.count <= albums.count {
            for index in 0..<assets.count {
                let containing = PHAssetCollection.fetchAssetCollectionsContaining(assets.object(at: index), with: .album, options: nil)
                for offset in 0..<containing.count where containing.object(at: offset).isFilingAlbum {
                    throw LibraryProblem.changed
                }
            }
            return
        }

        // For a large selection, fetch each album once instead of querying PhotoKit for every photo.
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAllBurstAssets = true
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared]
        for index in 0..<albums.count {
            let album = albums.object(at: index)
            guard album.isFilingAlbum else { continue }
            let members = PHAsset.fetchAssets(in: album, options: options)
            for offset in 0..<members.count where selected.contains(members.object(at: offset).localIdentifier) {
                throw LibraryProblem.changed
            }
        }
    }
}

private extension PHAssetCollection {
    var isFilingAlbum: Bool {
        assetCollectionSubtype == .albumRegular || assetCollectionSubtype == .albumCloudShared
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
