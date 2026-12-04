import Photos
import SwiftUI

enum ArchiveCountState: Equatable {
    case counting
    case ready(ArchiveCounts)
    case unavailable
}

@MainActor @Observable
final class Organizer {
    let engine = LibraryEngine()
    let approval = ReviewApproval()
    let duplicates = DuplicateReviewModel()
    private(set) var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private(set) var albums: [AlbumInfo] = []
    private(set) var archiveCountState = ArchiveCountState.counting
    private(set) var recent: [String] = []
    private(set) var targets = Set(UserDefaults.standard.stringArray(forKey: "referenceAlbums") ?? [])
    private(set) var progress: ScanProgress?
    private(set) var pendingAlbums: [String: PendingAlbumSummary] = [:]
    private(set) var isScanning = false
    private(set) var scanPaused = false
    private(set) var isDiscarding = false
    private(set) var loading = false
    var statusText: String?
    var problem: String?
    var allowCloud = UserDefaults.standard.bool(forKey: "allowCloudThumbnails") {
        didSet { UserDefaults.standard.set(allowCloud, forKey: "allowCloudThumbnails") }
    }
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var catalogTask: Task<LibraryEngine.Catalog, Error>?
    private var pausedRunID: String?
    private var generation = 0

    var chosenAlbums: [AlbumInfo] { albums.filter { targets.contains($0.id) } }
    var filingAlbums: [AlbumInfo] { albums.filter(\.canAddContent) }
    var sharedAlbums: [AlbumInfo] { albums.filter(\.isShared) }

    func requestPermission() async {
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        await refresh()
    }

    func refresh() async {
        generation += 1
        let current = generation
        catalogTask?.cancel()
        authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard authorization == .authorized else {
            pause()
            approval.cancel()
            duplicates.clear()
            pausedRunID = nil
            scanPaused = false
            catalogTask = nil
            archiveCountState = .unavailable
            albums = []; pendingAlbums = [:]; recent = []; progress = nil; statusText = nil; loading = false
            return
        }
        if archiveCountState == .unavailable { archiveCountState = .counting }
        loading = true
        let task = Task { [engine] in try await engine.catalog() }
        catalogTask = task
        defer { if generation == current { catalogTask = nil; loading = false } }
        let catalog: LibraryEngine.Catalog
        do {
            catalog = try await task.value
        } catch {
            if generation == current { archiveCountState = .unavailable; problem = error.localizedDescription }
            return
        }
        guard generation == current, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        albums = catalog.albums
        archiveCountState = .ready(catalog.counts)
        recent = catalog.recent
        if case let .album(id) = duplicates.scope, !sharedAlbums.contains(where: { $0.id == id }) {
            duplicates.setScope(.sharedAlbums)
        }
        await refreshSuggestions()
    }

    func refreshSuggestions() async {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            await refresh()
            return
        }
        guard !isScanning, !isDiscarding else { return }
        let selected = targets
        let current = generation
        do {
            let snapshot = try await engine.archiveState(for: selected)
            guard generation == current, targets == selected, !isScanning, !isDiscarding else { return }
            applyArchiveState(snapshot)
        } catch { if generation == current, targets == selected { problem = error.localizedDescription } }
    }

    func setTargets(_ ids: Set<String>) async {
        guard !isScanning, !isDiscarding, !approval.isWriting, ids != targets else { return }
        approval.cancel()
        targets = ids
        UserDefaults.standard.set(ids.sorted(), forKey: "referenceAlbums")
        pendingAlbums = [:]; progress = nil; statusText = nil; scanPaused = false; pausedRunID = nil
        await refreshSuggestions()
    }

    func start() {
        guard scanTask == nil, !loading, !isDiscarding, !approval.isWriting, !duplicates.deleting,
              !targets.isEmpty, authorization == .authorized else { return }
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
            } catch { problem = error.localizedDescription; statusText = nil }
            if authorization == .authorized {
                do {
                    let snapshot = try await engine.archiveState(for: selected)
                    if authorization == .authorized { applyArchiveState(snapshot) }
                }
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

    private func applyArchiveState(_ state: (runID: String?, pending: [String: PendingAlbumSummary])) {
        pendingAlbums = state.pending
        pausedRunID = state.runID
        scanPaused = state.runID != nil
    }

    func discardCurrentScan() async {
        guard isScanning || scanPaused, !isDiscarding, !approval.isWriting else { return }
        isDiscarding = true
        defer { isDiscarding = false }
        if let scanTask {
            pause()
            // Wait for the final partial batch before rolling back this run.
            await scanTask.value
        }
        guard let id = pausedRunID, authorization == .authorized else { return }
        approval.cancel()
        do {
            try await engine.discardArchiveRun(id)
            try await finishDiscard(message: "已放弃本次分析")
        } catch { problem = error.localizedDescription }
    }

    func discardPendingSuggestions(targets expectedTargets: Set<String>, count: Int) async {
        guard targets == expectedTargets, !isScanning, !scanPaused, !isDiscarding, !approval.isWriting,
              authorization == .authorized else { return }
        isDiscarding = true
        defer { isDiscarding = false }
        approval.cancel()
        do {
            try await engine.discardPending(expectedCount: count)
            try await finishDiscard(message: "已放弃待核对建议")
        } catch {
            problem = error.localizedDescription
        }
    }

    private func finishDiscard(message: String) async throws {
        let snapshot = try await engine.archiveState(for: targets)
        guard authorization == .authorized else { return }
        applyArchiveState(snapshot)
        progress = nil
        statusText = message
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
