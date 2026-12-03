import SwiftUI

struct ArchiveScanView: View {
    let progress: ScanProgress
    let albums: [AlbumInfo]
    let cloud: Bool
    let paused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        switch progress.phase {
        case let .references(album, sampleID):
            panel("读取参考相册", symbol: "rectangle.stack", tint: Color(red: 0.52, green: 0.82, blue: 1),
                  photo: sampleID, detail: album ?? "\(albums.count) 个参考相册")
        case let .finding(checked):
            panel("筛选未归档项目", symbol: "line.3.horizontal.decrease", tint: Color(red: 0.41, green: 0.97, blue: 0.78),
                  detail: "已检查图库", counts: (checked, progress.total))
        case let .matching(total, sample):
            let album = sample?.suggestedAlbumID.flatMap { id in albums.first { $0.id == id } }
            let detail = album.map { "建议归入「\($0.title)」" } ?? (sample?.referenceID == nil ? "本轮已分析" : "暂无明确匹配")
            panel("匹配参考照片", symbol: "rectangle.stack", tint: Color(red: 0.80, green: 0.72, blue: 1),
                  photo: sample?.assetID, reference: sample?.referenceID, detail: detail,
                  counts: (progress.examined - (progress.total - total), total))
        }
    }

    private func panel(_ title: String, symbol: String, tint: Color, photo: String? = nil, reference: String? = nil,
                       detail: String, counts: (done: Int, total: Int)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(paused ? "分析已暂停" : title, systemImage: paused ? "pause.circle" : symbol)
                .font(.headline).foregroundStyle(tint)
            ScanViewport(tint: tint, connector: "arrow.right", paused: paused) {
                tile(photo, placeholder: "photo")
            } trailing: {
                tile(reference, placeholder: symbol)
            }
            let counter = counts.map { Text("\($0.done) / \($0.total) 项").monospacedDigit() }
            Group {
                if typeSize.isAccessibilitySize {
                    VStack(alignment: .leading) { Text(detail); counter }
                } else {
                    HStack { Text(detail).lineLimit(1); Spacer(minLength: 6); counter.fixedSize() }
                }
            }.font(.subheadline).foregroundStyle(.white)
            ProgressView(value: Double(counts?.done ?? 0), total: Double(max(1, counts?.total ?? 0)))
                .tint(tint).opacity((counts?.total ?? 0) > 0 ? 1 : 0).accessibilityHidden(true)
        }
        .padding(16)
        .background(Color(red: 0.065, green: 0.082, blue: 0.082), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func tile(_ id: String?, placeholder: String) -> some View {
        if let id { PhotoTile(id: id, cloud: cloud, fit: true, pixels: 200) }
        else { Image(systemName: placeholder).font(.title2).foregroundStyle(.white.opacity(0.55)) }
    }
}
