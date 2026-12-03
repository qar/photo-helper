import Photos
import SwiftUI

struct PhotoTile: View {
    let id: String?
    var cloud = false
    var fit = false
    var pixels: CGFloat = 360
    @State private var image: UIImage?
    @State private var request: PHImageRequestID?
    @State private var boundID: String?
    private static let manager = PHCachingImageManager()

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            Image(systemName: "photo").foregroundStyle(.tertiary)
            if let image { Image(uiImage: image).resizable().aspectRatio(contentMode: fit ? .fit : .fill) }
        }
        .clipped()
        .onAppear { load() }
        .onChange(of: id) { _, _ in load() }
        .onChange(of: cloud) { _, _ in load() }
        .onDisappear { cancel() }
        .accessibilityHidden(true)
    }

    private func cancel() {
        boundID = nil
        if let request { Self.manager.cancelImageRequest(request) }
        request = nil
    }

    private func load() {
        cancel()
        image = nil
        guard let id, let asset = PHAsset.readableAsset(withID: id) else { return }
        boundID = id
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = cloud
        request = Self.manager.requestImage(for: asset, targetSize: CGSize(width: pixels, height: pixels),
                                             contentMode: fit ? .aspectFit : .aspectFill, options: options) { result, info in
            guard let result, (info?[PHImageCancelledKey] as? Bool) != true else { return }
            DispatchQueue.main.async { if boundID == id { image = result } }
        }
    }
}

struct SquareTile: View {
    let id: String?
    var cloud = false
    var body: some View {
        Color.clear.aspectRatio(1, contentMode: .fit)
            .overlay { GeometryReader { proxy in
                PhotoTile(id: id, cloud: cloud).frame(width: proxy.size.width, height: proxy.size.height).clipped()
            } }
    }
}

struct PhotoSelectionMark: View {
    let selected: Bool

    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.title3.weight(.semibold))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, Color.accentColor)
            .background(Circle().fill(.black.opacity(0.45)))
            .accessibilityHidden(true)
    }
}
