import SwiftUI

@main
struct PhotoHelperApp: App {
    @State private var organizer = Organizer()
    @State private var access = AccessStore(client: StoreKitClient())
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            LibraryView(organizer: organizer, access: access)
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
