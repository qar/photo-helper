import Foundation

struct ArchiveReelPhoto: Identifiable, Equatable {
    let id: String
    let suggestedAlbumID: String?
}

struct ArchivePhotoReel {
    let id = UUID()
    let ids: [String]
    private(set) var processed = 0
    private var matches: [Int: String] = [:]

    init(ids: [String] = []) {
        self.ids = ids
    }

    var focusIndex: Int? { ids.isEmpty ? nil : max(0, processed - 1) }
    var focus: ArchiveReelPhoto? { focusIndex.map { photo(at: $0) } }

    func photo(at index: Int) -> ArchiveReelPhoto {
        ArchiveReelPhoto(id: ids[index], suggestedAlbumID: matches[index])
    }

    mutating func record(suggestedAlbumID: String? = nil) {
        guard processed < ids.count else { return }
        if let suggestedAlbumID { matches[processed] = suggestedAlbumID }
        processed += 1
    }
}

struct ArchiveReelPlayback {
    private(set) var position = 0
    private(set) var releaseAt: ContinuousClock.Instant?
    private var nextPosition = 0
    private var stopped = false

    mutating func advance(in reel: ArchivePhotoReel, at now: ContinuousClock.Instant) {
        stopped = false
        if let releaseAt, now < releaseAt { return }
        releaseAt = nil
        guard nextPosition < reel.processed else { return }
        if let match = (nextPosition..<reel.processed).first(where: { reel.photo(at: $0).suggestedAlbumID != nil }) {
            position = match
            releaseAt = now.advanced(by: .milliseconds(1_800))
        } else {
            position = reel.processed - 1
        }
        nextPosition = position + 1
    }

    mutating func settle(in reel: ArchivePhotoReel) {
        guard !stopped else { return }
        stopped = true
        // Keep a visible recommendation in place when the results become available for browsing.
        if releaseAt == nil, nextPosition < reel.processed {
            position = (nextPosition..<reel.processed).last(where: { reel.photo(at: $0).suggestedAlbumID != nil })
                ?? (reel.processed - 1)
        }
        releaseAt = nil
    }
}
