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
            if let center = progress.reel.focusIndex {
                photoReel(center: center, animate: animate)
                    .id(progress.reel.id)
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

    private func photoReel(center: Int, animate: Bool) -> some View {
        GeometryReader { geometry in
            let width = min(154, geometry.size.width * 0.39)
            ScrollViewReader { scroll in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(progress.reel.ids.indices, id: \.self) { position in
                            ReelThumbnail(photo: progress.reel.photo(at: position), cloud: cloud, focused: position == center)
                                .frame(width: width, height: 116)
                                .scaleEffect(position == center ? 1 : 0.88)
                                .id(position)
                        }
                    }.padding(.horizontal, (geometry.size.width - width) / 2)
                }
                .scrollIndicators(.hidden)
                .scrollDisabled(!paused && !finished)
                .onChange(of: center, initial: true) { previous, current in
                    withAnimation(animate && previous != current ? .linear(duration: 0.10) : nil) {
                        scroll.scrollTo(current, anchor: .center)
                    }
                }
            }
        }
        .frame(height: 146).clipped().accessibilityHidden(true)
    }
}

private struct ReelThumbnail: View {
    let photo: ArchiveReelPhoto
    let cloud: Bool
    let focused: Bool
    private var marked: Bool { photo.suggestedAlbumID != nil }
    private let gold = Color(red: 1, green: 0.77, blue: 0.27)
    private let shape = RoundedRectangle(cornerRadius: 8)

    var body: some View {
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
                }
            }
            .shadow(color: .black.opacity(focused ? 0.16 : 0.06), radius: focused ? 4 : 2, y: 2)
    }
}
