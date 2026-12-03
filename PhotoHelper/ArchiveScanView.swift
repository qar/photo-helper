import SwiftUI

struct ArchiveScanView: View {
    let progress: ScanProgress
    let albums: [AlbumInfo]
    let cloud: Bool
    let paused: Bool
    let finished: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
        let referenceTitle: String? = if case let .references(album) = progress.phase { album } else { nil }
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
            if !progress.reel.ids.isEmpty {
                ArchiveReelStrip(reel: progress.reel, albums: albums, referenceTitle: referenceTitle,
                                 cloud: cloud, browsing: paused || finished, animate: animate)
                    .id(progress.reel.id)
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

private struct ArchiveReelStrip: View {
    let reel: ArchivePhotoReel
    let albums: [AlbumInfo]
    let referenceTitle: String?
    let cloud: Bool
    let browsing: Bool
    let animate: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var playback = ArchiveReelPlayback()
    @State private var scrollPosition: Int?
    @State private var wake = 0

    private struct Update: Equatable {
        let processed: Int
        let browsing: Bool
        let active: Bool
        let wake: Int
    }

    var body: some View {
        let center = browsing ? scrollPosition ?? playback.position : playback.position
        let destination = reel.photo(at: center).suggestedAlbumID
        let albumName = destination.flatMap { id in albums.first { $0.id == id }?.title }
        let active = scenePhase == .active
        VStack(alignment: .leading, spacing: 2) {
            GeometryReader { geometry in
                let width = min(175, geometry.size.width * 0.46)
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(reel.ids.indices, id: \.self) { position in
                            ReelThumbnail(photo: reel.photo(at: position), cloud: cloud, focused: position == center,
                                          albumName: position == center ? albumName : nil)
                                .frame(width: width, height: 120)
                                .scaleEffect(position == center ? 1 : 0.86)
                                .id(position)
                        }
                    }.scrollTargetLayout()
                }
                .contentMargins(.horizontal, (geometry.size.width - width) / 2, for: .scrollContent)
                .scrollPosition(id: $scrollPosition, anchor: .center)
                .scrollIndicators(.hidden)
                .scrollDisabled(!browsing)
            }
            .frame(height: 144).clipped().accessibilityHidden(true)
            if let referenceTitle {
                Text(referenceTitle).font(.footnote).foregroundStyle(.secondary)
            } else if typeSize.isAccessibilitySize, let albumName {
                Label("建议归入「\(albumName)」", systemImage: "tag.fill").font(.body)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(albumName.map { "建议归入「\($0)」" } ?? referenceTitle ?? "")
        .onChange(of: Update(processed: reel.processed, browsing: browsing, active: active, wake: wake), initial: true) { _, _ in
            guard active else { return }
            let old = playback.position
            if browsing { playback.settle(in: reel) }
            else { playback.advance(in: reel, at: .now) }
            if scrollPosition == nil || old != playback.position {
                withAnimation(animate && old != playback.position ? .easeOut(duration: 0.14) : nil) {
                    scrollPosition = playback.position
                }
            }
        }
        .task(id: active && !browsing ? playback.releaseAt : nil) {
            guard active, !browsing, let deadline = playback.releaseAt else { return }
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            // Wake the current view so it reads the latest scan result after the hold.
            wake += 1
        }
    }
}

private struct ReelThumbnail: View {
    let photo: ArchiveReelPhoto
    let cloud: Bool
    let focused: Bool
    let albumName: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    private var marked: Bool { photo.suggestedAlbumID != nil }
    private let gold = Color(red: 1, green: 0.77, blue: 0.27)
    private let shape = RoundedRectangle(cornerRadius: 8)

    var body: some View {
        Color.clear
            .overlay { PhotoTile(id: photo.id, cloud: cloud, pixels: 280) }
            .overlay(alignment: .bottomTrailing) {
                if marked && focused && !typeSize.isAccessibilitySize {
                    HStack(spacing: 6) {
                        Image(systemName: "tag.fill").foregroundStyle(gold)
                        Text(albumName ?? "归档建议").lineLimit(2).multilineTextAlignment(.leading)
                    }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.black.opacity(0.82))
                } else if marked {
                    Image(systemName: "tag.fill").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.black.opacity(0.84)).padding(6)
                        .background(gold, in: Circle()).padding(6)
                }
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(marked ? gold : .primary.opacity(0.13), lineWidth: marked ? (focused ? 4 : 2) : 0.5)
            }
            .shadow(color: .black.opacity(focused ? 0.16 : 0.06), radius: focused ? 4 : 2, y: 2)
    }
}
