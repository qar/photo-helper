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
