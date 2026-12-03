import Foundation

enum PhotoSubject: String {
    case other, cat, dog
}

enum AlbumConsensus {
    static let maximumDistance: Float = 0.75

    static func verifiedDistance(_ distance: Float, layout: VisualFingerprint?, other: VisualFingerprint?) -> Float? {
        guard distance.isFinite, distance >= 0 else { return nil }
        guard distance < 0.02 else { return distance }
        // Some Vision backends return almost identical feature prints for unrelated photos.
        guard let layout, let other, layout.colors.count == 192, other.colors.count == 192 else { return nil }
        let meanColorDifference = zip(layout.colors, other.colors).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) } / 192
        let changedBits = (layout.hash ^ other.hash).nonzeroBitCount
        if meanColorDifference > 32 || (meanColorDifference > 18 && changedBits > 16) { return nil }
        return distance
    }

    static func supportNeeded(planned: Int) -> Int {
        planned <= 1 ? 1 : max(2, (planned + 5) / 6)
    }

    static func representatives(count: Int, planned: Int, distance: (Int, Int) -> Float?) -> [Int] {
        let required = supportNeeded(planned: planned)
        guard count >= required else { return [] }
        var support = Array(repeating: 1, count: count)
        for i in 0..<count {
            for j in (i + 1)..<count {
                if let gap = distance(i, j), gap.isFinite, gap <= maximumDistance {
                    support[i] += 1
                    support[j] += 1
                }
            }
        }
        return support.indices.filter { support[$0] >= required }
    }

    static func score(distances: [Float], planned: Int) -> Float? {
        let ordered = distances.filter(\.isFinite).sorted()
        let needed = supportNeeded(planned: planned)
        guard ordered.count >= needed else { return nil }
        // A one-photo reference album can support only a very close visual match.
        return ordered[needed - 1] + (planned == 1 ? 0.40 : 0)
    }

    static func uncommonPets(in known: [PhotoSubject], planned: Int) -> Set<PhotoSubject> {
        guard known.count >= max(4, (planned + 1) / 2) else { return [] }
        return Set([PhotoSubject.cat, .dog].filter { subject in
            known.filter { $0 == subject }.count * 5 < known.count
        })
    }
}
