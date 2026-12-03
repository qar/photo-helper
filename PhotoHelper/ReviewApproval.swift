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

enum FilingDestination: Equatable {
    case existing(AlbumInfo)
    case temporary(title: String)
}

struct FilingPlan: Identifiable {
    let id = UUID()
    var destination: FilingDestination
    let items: [Suggestion]
}

enum LibraryProblem: LocalizedError {
    case permission, unavailable, readOnly, changed, missingReferences, noReferences, noSelection, emptyAlbumTitle, albumTitleInUse
    var errorDescription: String? {
        switch self {
        case .permission: return "需要完整照片访问权限，才能整理现有相册。"
        case .unavailable: return "目标相册已不可用，请重新选择。"
        case .readOnly: return "当前无法向这个相册添加照片。"
        case .changed: return "照片或相册已变更。请刷新后重新核对。"
        case .missingReferences: return "部分参考相册暂不可用。请刷新图库或重新选择参考相册。"
        case .noReferences: return "选中的相册没有可读取的参考图。请换一个相册，或允许读取 iCloud 缩略图。"
        case .noSelection: return "请先选择要加入相册的照片。"
        case .emptyAlbumTitle: return "请输入临时相册的名称。"
        case .albumTitleInUse: return "已有同名相册，请换个名称。"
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
    var createdTemporaryAlbum: String?

    func present(_ destination: FilingDestination, items: [Suggestion]) {
        guard !isWriting else { return }
        guard !items.isEmpty else { preview = nil; return }
        if case let .existing(album) = destination, !album.canAddContent { preview = nil; return }
        preview = FilingPlan(destination: destination, items: items)
    }

    func cancel() { preview = nil }

    /// The only caller is the final button in the preview of this exact plan.
    @discardableResult
    func confirm(id: UUID, accessAllowed: Bool, writer: AlbumAdding, temporaryTitle: String? = nil) async throws -> Bool {
        guard !isWriting, var plan = preview, plan.id == id else { return false }
        if case let .temporary(title) = plan.destination {
            let name = (temporaryTitle ?? title).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw LibraryProblem.emptyAlbumTitle }
            plan.destination = .temporary(title: name)
        }
        preview = nil
        guard accessAllowed else { throw LibraryProblem.unavailable }
        isWriting = true
        defer { isWriting = false }
        try await writer.add(plan)
        if case let .temporary(title) = plan.destination { createdTemporaryAlbum = title }
        return true
    }
}

actor SystemAlbumWriter: AlbumAdding {
    func add(_ plan: FilingPlan) async throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw LibraryProblem.permission }
        let ids = plan.items.map(\.id)
        let selected = Set(ids)
        guard !ids.isEmpty, selected.count == ids.count else { throw LibraryProblem.noSelection }
        let expected = Dictionary(uniqueKeysWithValues: plan.items.map { ($0.id, $0.version) })
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        guard assets.count == ids.count else { throw LibraryProblem.changed }
        for index in 0..<assets.count {
            let asset = assets.object(at: index)
            guard !asset.sourceType.contains(.typeCloudShared),
                  expected[asset.localIdentifier] == asset.indexVersion else { throw LibraryProblem.changed }
        }
        try verifyUnfiled(assets, selected: selected)
        switch plan.destination {
        case let .temporary(title):
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LibraryProblem.emptyAlbumTitle }
            let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            for i in 0..<albums.count {
                if albums.object(at: i).localizedTitle?.localizedCaseInsensitiveCompare(title) == .orderedSame {
                    throw LibraryProblem.albumTitleInUse
                }
            }
            try await PHPhotoLibrary.shared().performChanges {
                let creation = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                creation.addAssets(assets)
            }
        case let .existing(target):
            try await add(assets, to: target)
        }
    }

    private func add(_ assets: PHFetchResult<PHAsset>, to target: AlbumInfo) async throws {
        let subtype: PHAssetCollectionSubtype = target.isShared ? .albumCloudShared : .albumRegular
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [target.id], options: nil).firstObject,
              album.assetCollectionType == .album, album.assetCollectionSubtype == subtype,
              album.localizedTitle == target.title else { throw LibraryProblem.changed }
        guard target.canAddContent, album.canPerform(.addContent) else { throw LibraryProblem.readOnly }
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
