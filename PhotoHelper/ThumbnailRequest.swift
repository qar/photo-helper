import Photos
import UIKit

/// PhotoKit may deliver a callback before returning its request identifier.
final class ThumbnailRequest: @unchecked Sendable {
    private let lock = NSLock()
    private let manager = PHImageManager.default()
    private var request: PHImageRequestID?
    private var continuation: CheckedContinuation<CGImage?, Never>?
    private var finished = false

    func load(_ asset: PHAsset, cloud: Bool, oriented: Bool = false) async -> CGImage? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { callback in
                lock.lock()
                if finished { lock.unlock(); callback.resume(returning: nil); return }
                continuation = callback
                lock.unlock()
                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = cloud
                let id = manager.requestImage(for: asset, targetSize: CGSize(width: 320, height: 320),
                                              contentMode: .aspectFit, options: options) { image, info in
                    if (info?[PHImageCancelledKey] as? Bool) == true || info?[PHImageErrorKey] != nil {
                        self.finish(nil, cancelling: false)
                        return
                    }
                    if image != nil && (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                    if oriented, let image, image.imageOrientation != .up {
                        let format = UIGraphicsImageRendererFormat()
                        format.scale = 1
                        let upright = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
                            image.draw(in: CGRect(origin: .zero, size: image.size))
                        }
                        self.finish(upright.cgImage, cancelling: false)
                    } else { self.finish(image?.cgImage, cancelling: false) }
                }
                lock.lock()
                let shouldCancel = finished
                if !finished { request = id }
                lock.unlock()
                if shouldCancel { manager.cancelImageRequest(id) }
            }
        } onCancel: {
            self.finish(nil, cancelling: true)
        }
    }

    private func finish(_ result: CGImage?, cancelling: Bool) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let callback = continuation
        let id = request
        continuation = nil
        request = nil
        lock.unlock()
        if cancelling, let id { manager.cancelImageRequest(id) }
        callback?.resume(returning: result)
    }
}
