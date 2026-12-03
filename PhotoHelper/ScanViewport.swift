import SwiftUI

struct ScanViewport<Leading: View, Trailing: View>: View {
    let tint: Color
    let connector: String
    let paused: Bool
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    var body: some View {
        ZStack {
            HStack(spacing: 12) {
                pane(leading())
                Image(systemName: connector).font(.caption.bold()).foregroundStyle(tint)
                pane(trailing())
            }
            if visible && scenePhase == .active && !paused && !reduceMotion && !lowPower {
                TimelineView(.animation(minimumInterval: 1.0 / 20)) { timeline in
                    GeometryReader { geometry in
                        let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3) / 3
                        let y = (geometry.size.height - 1) * (1 - cos(phase * 2 * .pi)) / 2
                        ZStack(alignment: .bottom) {
                            LinearGradient(colors: [.clear, tint.opacity(0.17)], startPoint: .top, endPoint: .bottom)
                            Rectangle().fill(tint.opacity(0.87)).frame(height: 1)
                        }.frame(height: 13).offset(y: y - 12)
                    }
                }.clipped().allowsHitTesting(false)
            }
        }
        .frame(height: 122).accessibilityHidden(true)
        .onAppear { visible = true; lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled }
        .onDisappear { visible = false }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    private func pane(_ content: some View) -> some View {
        Color(white: 0.12)
            .overlay { content }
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
}
