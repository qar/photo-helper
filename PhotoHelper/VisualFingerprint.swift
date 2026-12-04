import CoreGraphics
import Foundation

struct VisualFingerprint {
    let hash: UInt64
    let colors: Data
}

extension VisualFingerprint {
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
}
