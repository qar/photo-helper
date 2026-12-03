import SwiftUI
import UIKit

@main
struct PhotoHelperApp: App {
    @State private var organizer = Organizer()
    @State private var access = AccessStore(client: StoreKitClient())
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            LibraryView(organizer: organizer, access: access)
                .modifier(AnalysisIdleTimer(albumAnalysisRunning: organizer.isScanning,
                                            duplicateDetectionRunning: organizer.duplicates.running))
                .task {
                    async let commerce: Void = access.start()
                    await organizer.refresh()
                    await commerce
                }
                .onChange(of: phase) { _, next in
                    if next == .active {
                        Task { await organizer.refresh(); await access.refresh() }
                    } else if next == .background {
                        organizer.pause()
                        organizer.duplicates.pause()
                        organizer.duplicates.cancelDeletion()
                        organizer.approval.cancel()
                    }
                }
                .onChange(of: access.status) { _, status in
                    if !status.allowsOrganizing {
                        organizer.pause()
                        organizer.duplicates.pause()
                        organizer.duplicates.cancelDeletion()
                        organizer.approval.cancel()
                    }
                }
        }
    }
}

struct AnalysisIdleTimer: ViewModifier {
    @Environment(\.scenePhase) private var phase
    let albumAnalysisRunning: Bool
    let duplicateDetectionRunning: Bool

    func body(content: Content) -> some View {
        let keepAwake = phase == .active && (albumAnalysisRunning || duplicateDetectionRunning)
        content.onChange(of: keepAwake, initial: true) { _, keepAwake in
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
    }
}
