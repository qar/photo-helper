struct ArchiveReelPhoto: Identifiable, Equatable {
    let id: String
    var suggestedAlbumID: String?
}

struct ArchivePhotoReel {
    private var history: [ArchiveReelPhoto] = []
    private var upcoming: [ArchiveReelPhoto] = []
    private var next: ArchiveReelPhoto?

    var photos: [ArchiveReelPhoto] { history + upcoming }
    var focus: ArchiveReelPhoto? { history.last ?? upcoming.first }

    mutating func observe(_ photo: ArchiveReelPhoto) {
        // Keep a recommendation visible even when many items finish between frames.
        if photo.suggestedAlbumID != nil || next?.suggestedAlbumID == nil { next = photo }
    }

    mutating func advance(upcomingIDs: [String]) {
        if let next {
            history.removeAll { $0.id == next.id }
            history.append(next)
            if history.count > 3 { history.removeFirst() }
            self.next = nil
        }
        var visible = Set(history.map(\.id))
        upcoming = upcomingIDs.prefix(3).filter { visible.insert($0).inserted }.map { ArchiveReelPhoto(id: $0) }
    }
}
