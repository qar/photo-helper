import SwiftUI

struct DuplicateScanView: View {
    let progress: DuplicateProgress
    let paused: Bool
    let cloud: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    private var checking: Bool { progress.phase == .checking }
    private var tint: Color {
        switch progress.phase {
        case .reading: Color(red: 0.41, green: 0.97, blue: 0.78)
        case .matching: Color(red: 0.52, green: 0.82, blue: 1)
        case .checking: Color(red: 1, green: 0.76, blue: 0.35)
        }
    }
    private var animates: Bool { visible && scenePhase == .active && !paused && !reduceMotion && !lowPower }
    private var title: String {
        if paused { return "检测已暂停" }
        switch progress.phase {
        case .reading: return progress.sample == nil ? "正在读取照片" : "提取画面特征"
        case .matching: return "匹配相似画面"
        case .checking: return "核对候选文件"
        }
    }

    private var counts: (done: Int, total: Int) {
        switch progress.phase {
        case .reading: (progress.examined, progress.total)
        case .matching: (progress.matched, progress.examined - progress.unavailable)
        case .checking: (progress.groupsChecked, progress.groupsToCheck)
        }
    }

    private var countLabel: Text {
        switch progress.phase {
        case .reading: Text("已检查")
        case .matching: Text("已匹配")
        case .checking where progress.filesInGroup > 0:
            Text("本组已查 \(progress.filesCheckedInGroup) / \(progress.filesInGroup) 张")
        case .checking: Text("已核对")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: paused ? "pause.circle" : (checking ? "square.on.square" : "viewfinder"))
                .font(.headline).foregroundStyle(tint)
            ZStack {
                HStack(spacing: 12) {
                    specimen(progress.sample, pattern: false)
                    Image(systemName: checking ? "arrow.left.arrow.right" : "arrow.right").font(.caption.bold()).foregroundStyle(tint)
                    specimen(checking ? progress.comparison : progress.sample, pattern: !checking)
                }
                if animates {
                    TimelineView(.animation(minimumInterval: 1.0 / 20)) { timeline in
                        GeometryReader { geometry in
                            let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3) / 3
                            let position = (1 - cos(phase * 2 * .pi)) / 2
                            let y = (geometry.size.height - 1) * position
                            ZStack(alignment: .bottom) {
                                LinearGradient(colors: [.clear, tint.opacity(0.17)], startPoint: .top, endPoint: .bottom)
                                Rectangle().fill(tint.opacity(0.87)).frame(height: 1)
                            }.frame(height: 13).offset(y: y - 12)
                        }
                    }.clipped().allowsHitTesting(false)
                }
            }.frame(height: 122).accessibilityHidden(true)
            if counts.total > 0 {
                ViewThatFits(in: .horizontal) {
                    HStack { countLabel; Spacer(); counter }.fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading) { countLabel; counter }
                }.font(.subheadline).foregroundStyle(.white)
                ProgressView(value: Double(counts.done), total: Double(counts.total)).tint(tint)
                    .accessibilityHidden(true)
            }
        }
        .padding(16)
        .background(Color(red: 0.065, green: 0.082, blue: 0.082), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    private var counter: some View {
        Group {
            if checking { Text("\(counts.done) / \(counts.total) 组") }
            else { Text("\(counts.done) / \(counts.total) 张") }
        }.font(.system(.subheadline, design: .monospaced).weight(.medium))
    }

    private func specimen(_ sample: DuplicateScanSample?, pattern: Bool) -> some View {
        Color(white: 0.12)
            .overlay {
                if let sample {
                    if pattern { fingerprint(sample.colors) }
                    else { PhotoTile(id: sample.id, cloud: cloud, fit: true, pixels: 200) }
                } else {
                    Image(systemName: pattern ? "square.grid.3x3" : "photo").foregroundStyle(.white.opacity(0.45))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay {
                Canvas { context, size in
                    var frame = Path()
                    for x in [CGFloat(1), size.width - 1] {
                        for y in [CGFloat(1), size.height - 1] {
                            frame.move(to: CGPoint(x: x + (x == 1 ? 9 : -9), y: y))
                            frame.addLine(to: CGPoint(x: x, y: y))
                            frame.addLine(to: CGPoint(x: x, y: y + (y == 1 ? 9 : -9)))
                        }
                    }
                    context.stroke(frame, with: .color(tint), lineWidth: 1.5)
                }
            }
    }

    private func fingerprint(_ colors: Data) -> some View {
        Canvas { context, size in
            guard colors.count == 8 * 8 * 3 else { return }
            let w = size.width / 8, h = size.height / 8
            for row in 0..<8 {
                for col in 0..<8 {
                    let i = (row * 8 + col) * 3
                    let color = Color(red: Double(colors[i]) / 255, green: Double(colors[i + 1]) / 255,
                                      blue: Double(colors[i + 2]) / 255)
                    let cell = CGRect(x: CGFloat(col) * w, y: CGFloat(row) * h, width: max(0, w - 0.7), height: max(0, h - 0.7))
                    context.fill(Path(cell), with: .color(color))
                }
            }
        }
    }
}
