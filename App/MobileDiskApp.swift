import SwiftUI

@main
struct MobileDiskApp: App {
    @State private var model = DiskServerModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onAppear {
                    // Handy for testing: launch with -share to start sharing right away.
                    if CommandLine.arguments.contains("-share") { model.isSharing = true }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: model.didBecomeActive()
            case .background: model.didEnterBackground()
            default: break
            }
        }
    }
}
