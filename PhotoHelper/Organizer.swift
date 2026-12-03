import Photos
import SwiftUI

@MainActor @Observable
final class Organizer {
    let engine = LibraryEngine()
    let approval = ReviewApproval()
    let duplicates = DuplicateReviewModel()
    private(set) var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private(set) var albums: [AlbumInfo] = []
    private(set) var libraryCount = 0
    private(set) var recent: [String] = []
    private(set) var targets = Set(UserDefaults.standard.stringArray(forKey: "referenceAlbums") ?? [])
    private(set) var progress: ScanProgress?
    private(set) var pendingAlbums: [String: PendingAlbumSummary] = [:]
    private(set) var isScanning = false
    private(set) var scanPaused = false
    private(set) var loading = false
    var statusText: String?
    var problem: String?
    var allowCloud = UserDefaults.standard.bool(forKey: "allowCloudThumbnails") {
        didSet { UserDefaults.standard.set(allowCloud, forKey: "allowCloudThumbnails") }
    }
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    private var generation = 0

    var chosenAlbums: [AlbumInfo] { albums.filter { targets.contains($0.id) } }
    var filingAlbums: [AlbumInfo] { albums.filter { !$0.isShared } }
    var sharedAlbums: [AlbumInfo] { albums.filter(\.isShared) }

    func requestPermission() async {
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        await refresh()
    }

    func refresh() async {
        generation += 1
        let current = generation
        authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard authorization == .authorized else {
            pause()
            approval.cancel()
            duplicates.clear()
            albums = []; pendingAlbums = [:]; recent = []; libraryCount = 0; progress = nil; statusText = nil; loading = false
            return
        }
        loading = true
        defer { if generation == current { loading = false } }
        do {
            let (fresh, total, latest) = try await engine.catalog()
            guard generation == current, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
            albums = fresh
            if case let .album(id) = duplicates.scope, !sharedAlbums.contains(where: { $0.id == id }) {
                duplicates.setScope(.sharedAlbums)
            }
            libraryCount = total
            recent = latest
            if !isScanning {
                let available = Set(fresh.map(\.id))
                targets.formIntersection(available)
                let snapshot = try await engine.pendingAlbums(for: targets)
                if generation == current { pendingAlbums = snapshot }
            }
        } catch { if generation == current { problem = error.localizedDescription } }
    }

    func setTargets(_ ids: Set<String>) async {
        guard !isScanning, !approval.isWriting, ids != targets else { return }
        approval.cancel()
        targets = ids
        UserDefaults.standard.set(ids.sorted(), forKey: "referenceAlbums")
        pendingAlbums = [:]; progress = nil; statusText = nil; scanPaused = false
        await refresh()
    }

    func start() {
        guard scanTask == nil, !approval.isWriting, !duplicates.deleting, !targets.isEmpty, authorization == .authorized else { return }
        let selected = targets
        let cloud = allowCloud
        progress = ScanProgress()
        scanPaused = false
        statusText = nil
        isScanning = true
        scanTask = Task {
            defer { isScanning = false; scanTask = nil }
            do {
                try await engine.scan(targets: selected, allowCloud: cloud) { [weak self] update in
                    await self?.receive(update)
                }
                scanPaused = false
                if case .matching(total: 0) = progress?.phase {
                    statusText = "本轮没有需要重新分析的项目"
                } else { statusText = "本轮分析完成" }
            } catch is CancellationError {
                scanPaused = authorization == .authorized && progress != nil
            } catch { scanPaused = false; problem = error.localizedDescription; statusText = nil }
            if authorization == .authorized {
                do { pendingAlbums = try await engine.pendingAlbums(for: targets) }
                catch { problem = error.localizedDescription }
            }
        }
    }

    private func receive(_ update: ScanProgress) {
        guard authorization == .authorized else { return }
        progress = update
        if case .matching = update.phase { pendingAlbums = update.pending }
    }

    func pause() {
        guard let scanTask else { return }
        scanPaused = true
        scanTask.cancel()
    }

    func didFile(_ items: [Suggestion]) async {
        do { try await engine.complete(Set(items.map(\.id)), targets: targets) }
        catch { problem = error.localizedDescription }
        await refresh()
    }

    func didDelete(_ ids: Set<String>) async {
        if let scanTask {
            scanTask.cancel()
            await scanTask.value
        }
        do { try await engine.forgetDeleted(ids) }
        catch { problem = error.localizedDescription }
        await refresh()
    }
}
