import SwiftUI

struct ArchiveScanView: View {
    let progress: ScanProgress
    let albums: [AlbumInfo]
    let cloud: Bool
    let paused: Bool
    let finished: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    private var title: String {
        if paused { return "分析已暂停" }
        switch progress.phase {
        case .references: return "读取参考相册"
        case .finding: return "筛选未归档项目"
        case .matching: return "匹配参考相册"
        }
    }

    private var counts: (done: Int, total: Int)? {
        switch progress.phase {
        case .references: nil
        case let .finding(checked): (checked, progress.total)
        case let .matching(total): (progress.examined - (progress.total - total), total)
        }
    }

    var body: some View {
        let animate = scenePhase == .active && !paused && !finished && !reduceMotion && !lowPower
        let photos = progress.reel.photos
        let albumName = progress.reel.focus?.suggestedAlbumID.flatMap { id in albums.first { $0.id == id }?.title }
        VStack(alignment: .leading, spacing: 6) {
            if !finished {
                HStack {
                    Text(title).font(.subheadline.weight(.semibold))
                    Spacer()
                    if let counts, counts.total > 0 {
                        Text("\(counts.done) / \(counts.total) 项")
                            .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            if let focus = progress.reel.focus, let center = photos.firstIndex(where: { $0.id == focus.id }) {
                GeometryReader { geometry in
                    let width = min(154, geometry.size.width * 0.39)
                    let step = width * 0.97
                    ZStack {
                        ForEach(photos) { photo in
                            let offset = (photos.firstIndex { $0.id == photo.id } ?? center) - center
                            ReelThumbnail(photo: photo, cloud: cloud, focused: offset == 0, animate: animate)
                                .frame(width: width, height: 116)
                                .scaleEffect(offset == 0 ? 1 : 0.84)
                                .rotationEffect(.degrees(Double(max(-1, min(1, offset))) * 3))
                                .offset(x: CGFloat(offset) * step, y: offset == 0 ? 0 : 5)
                                .zIndex(Double(4 - abs(offset)))
                                .transition(animate ? .asymmetric(insertion: .offset(x: step * 0.7).combined(with: .opacity),
                                                                  removal: .opacity) : .identity)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .animation(animate ? .smooth(duration: 0.42) : nil, value: photos)
                    .animation(animate ? .smooth(duration: 0.42) : nil, value: center)
                }
                .frame(height: 146).clipped().accessibilityHidden(true)
                ZStack(alignment: .leading) {
                    // Reserve one caption line so the pause button stays in place as matches change.
                    Text(" ").accessibilityHidden(true)
                    if let albumName {
                        Label("建议归入「\(albumName)」", systemImage: "tag.fill")
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    } else if case let .references(album) = progress.phase, let album {
                        Text(album).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    }
                }.font(.footnote).foregroundStyle(.secondary)
            }
            if !finished, let counts, counts.total > 0 {
                ProgressView(value: Double(counts.done), total: Double(counts.total)).accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }
}

private struct ReelThumbnail: View {
    let photo: ArchiveReelPhoto
    let cloud: Bool
    let focused: Bool
    let animate: Bool
    @State private var onScreen = false
    private var marked: Bool { photo.suggestedAlbumID != nil }
    private let gold = Color(red: 1, green: 0.77, blue: 0.27)
    private let shape = RoundedRectangle(cornerRadius: 8)

    var body: some View {
        let highlight = focused && marked && animate && onScreen
        Color.clear
            .overlay { PhotoTile(id: photo.id, cloud: cloud, pixels: 280) }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(marked ? gold : .primary.opacity(0.13), lineWidth: marked ? 2.5 : 0.5)
            }
            .overlay(alignment: .bottomTrailing) {
                if marked {
                    Image(systemName: "tag.fill").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.black.opacity(0.84)).padding(6)
                        .background(gold, in: Circle()).padding(6)
                        .transition(.scale(scale: 0.35).combined(with: .opacity))
                }
            }
            .shadow(color: .black.opacity(focused ? 0.16 : 0.06), radius: focused ? 4 : 2, y: 2)
            .animation(animate ? .spring(duration: 0.34, bounce: 0.3) : nil, value: marked)
            .keyframeAnimator(initialValue: CGFloat.zero, trigger: highlight) { card, pulse in
                card.overlay {
                    if highlight && pulse > 0 {
                        shape.stroke(gold.opacity(0.8 * (1 - pulse)), lineWidth: 2)
                            .scaleEffect(1 + 0.12 * pulse)
                    }
                }
            } keyframes: { _ in
                MoveKeyframe(0.001)
                CubicKeyframe(1, duration: 0.55)
                MoveKeyframe(0)
            }
            .onAppear { onScreen = true }
            .onDisappear { onScreen = false }
    }
}
