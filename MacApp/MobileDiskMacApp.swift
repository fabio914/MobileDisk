import SwiftUI

/// MobileDisk for the Mac: a menu bar app (no Dock icon) that finds iPhones, iPads and Vision Pros
/// running MobileDisk over USB or Wi-Fi, mounts their Documents folder, and manages the disk
/// images stored on them. It has to stay open while anything is mounted: it carries the USB
/// connection and ejects cleanly when a device goes away.
@main
struct MobileDiskMacApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environment(model)
        } label: {
            Image(systemName: model.isAnythingMounted ? "externaldrive.fill.badge.checkmark" : "externaldrive.connected.to.line.below")
                .onAppear { delegate.model = model }
        }
        .menuBarExtraStyle(.window)
    }
}

/// Stops a plain "Quit" (from logging out, for example) while disks are mounted, ejecting them
/// first.
final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor var model: AppModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let model, !model.readyToQuit, model.isAnythingMounted else { return .terminateNow }
            model.quit()
            return .terminateCancel
        }
    }
}
