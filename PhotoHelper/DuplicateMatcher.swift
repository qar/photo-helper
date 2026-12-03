import CoreGraphics
import Foundation

struct VisualFingerprint: Hashable {
    let hash: UInt64
    let colors: Data
    let tone: Int

    init(hash: UInt64, colors: Data) {
        self.hash = hash
        self.colors = colors
        self.tone = colors.reduce(0) { $0 + Int($1) } / max(1, colors.count)
    }

    init?(image: CGImage) {
        let width = 9, height = 8
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }
        var hash: UInt64 = 0
        var colors = Data(capacity: 192)
        func luminance(_ i: Int) -> Int {
            3 * Int(pixels[i]) + 6 * Int(pixels[i + 1]) + Int(pixels[i + 2])
        }
        for y in 0..<height {
            for x in 0..<8 {
                let i = (y * width + x) * 4
                hash = (hash << 1) | (luminance(i) > luminance(i + 4) ? 1 : 0)
                colors.append(contentsOf: pixels[i..<(i + 3)])
            }
        }
        self.init(hash: hash, colors: colors)
    }

    func distance(to other: Self) -> Int? {
        let bits = (hash ^ other.hash).nonzeroBitCount
        guard bits <= 5, abs(tone - other.tone) <= 10 else { return nil }
        if bits == 0 && colors == other.colors { return 0 }
        let maximum = 10 * colors.count
        return colors.withUnsafeBytes { (lhs: UnsafeRawBufferPointer) -> Int? in
            other.colors.withUnsafeBytes { (rhs: UnsafeRawBufferPointer) -> Int? in
                guard lhs.count == rhs.count else { return nil }
                var sum = 0
                for index in 0..<lhs.count {
                    sum += abs(Int(lhs[index]) - Int(rhs[index]))
                    if sum > maximum { return nil }
                }
                return sum + bits * 100
            }
        }
    }

    // Up to five different bits leave at least one of these six bands unchanged.
    func bandKey(_ band: Int, toneBucket: Int) -> Int {
        (band << 16) | (toneBucket << 11) | Int((hash >> (band * 11)) & 0x7ff)
    }
}

struct DuplicatePhoto: Identifiable {
    let id: String
    let date: Date?
    let width: Int
    let height: Int
    let favorite: Bool
    let live: Bool
    let version: Double
    let canDelete: Bool
    var isShared = false

    func preferred(to other: Self) -> Bool {
        if isShared != other.isShared { return !isShared }
        if favorite != other.favorite { return favorite }
        if live != other.live { return live }
        let area = width * height, otherArea = other.width * other.height
        if area != otherArea { return area > otherArea }
        if date != other.date { return (date ?? .distantFuture) < (other.date ?? .distantFuture) }
        return id < other.id
    }
}

struct DuplicateSample {
    let photo: DuplicatePhoto
    let visual: VisualFingerprint
    var digest: Data?
}

struct DuplicateGroup: Identifiable {
    let keeper: DuplicatePhoto
    let others: [DuplicatePhoto]
    let exact: Bool
    var id: String { (exact ? "file:" : "visual:") + keeper.id }

    func canSelectForDeletion(_ photo: DuplicatePhoto) -> Bool {
        photo.id != keeper.id && photo.canDelete && !photo.favorite
    }
}

enum DuplicateMatcher {
    static func groups(_ samples: [DuplicateSample],
                       report: (Int, DuplicateSample) async -> Void = { _, _ in }) async -> [[DuplicateSample]] {
        let ranked = samples.sorted { $0.photo.preferred(to: $1.photo) }
        var buckets: [Int: [Int]] = [:]
        var anchors: [DuplicateSample] = []
        var matches: [Int: [DuplicateSample]] = [:]
        for (offset, sample) in ranked.enumerated() {
            let visual = sample.visual
            let tone = visual.tone / 16
            var seen: Set<Int> = []
            var best: (index: Int, distance: Int)?
            for band in 0..<6 {
                for bucket in max(0, tone - 1)...min(15, tone + 1) {
                    let key = visual.bandKey(band, toneBucket: bucket)
                    guard let indices = buckets[key] else { continue }
                    for index in indices where seen.insert(index).inserted {
                        let anchor = anchors[index]
                        let ratio = Double(sample.photo.width) * Double(anchor.photo.height)
                        let other = Double(sample.photo.height) * Double(anchor.photo.width)
                        guard abs(ratio - other) <= max(ratio, other) * 0.045,
                              let distance = visual.distance(to: anchor.visual) else { continue }
                        if let best, distance > best.distance || (distance == best.distance && index >= best.index) { continue }
                        best = (index, distance)
                    }
                }
            }
            if let best {
                matches[best.index, default: []].append(sample)
            } else {
                let index = anchors.count
                anchors.append(sample)
                for band in 0..<6 {
                    buckets[visual.bandKey(band, toneBucket: tone), default: []].append(index)
                }
            }
            let processed = offset + 1
            if processed.isMultiple(of: 64) || processed == ranked.count {
                await report(processed, sample)
            }
        }
        // Every member matches its keeper directly. Similarity does not propagate through a chain.
        return matches.keys.sorted().map { [anchors[$0]] + matches[$0, default: []] }
    }
}
