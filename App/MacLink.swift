import NFSServer
import Observation
import SwiftUI
import UIKit

/// What the Mac app reports over the control channel: whether a Mac is connected, over what
/// link, what's mounted, and what it's doing. Disk images are managed from the Mac app.
@MainActor
@Observable
final class MacLink {
    private(set) var status: MobileDiskControl.MacStatus?
    /// "usb" or "wifi" while a Mac is reporting; nil once it hasn't for a few seconds.
    private(set) var connection: String?

    @ObservationIgnored private var lastSeen: Date?
    @ObservationIgnored private var expiryTimer: Timer?

    /// Whether a Mac is connected over "usb" or "wifi".
    func isConnected(over connection: String) -> Bool {
        self.connection == connection
    }

    func reported(_ status: MobileDiskControl.MacStatus) {
        if status != self.status { self.status = status }
        if connection != status.connection { connection = status.connection }
        lastSeen = Date()
        guard expiryTimer == nil else { return }
        // The Mac reports every 2 seconds; when it stops, mark it gone.
        expiryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkExpiry() }
        }
    }

    private func checkExpiry() {
        guard let lastSeen, Date().timeIntervalSince(lastSeen) >= 6 else { return }
        connection = nil
        expiryTimer?.invalidate()
        expiryTimer = nil
    }
}

/// Whether a Mac is connected over one method (USB or Wi-Fi), and if so, over what link and
/// what's mounted.
struct MacConnectionRow: View {
    let mac: MacLink
    /// "usb" or "wifi".
    let connection: String

    var body: some View {
        Group {
            if mac.isConnected(over: connection), let status = mac.status {
                VStack(alignment: .leading, spacing: 2) {
                    Label(connectionText(status), systemImage: status.connection == "usb" ? "cable.connector" : "wifi")
                    if let speed = status.linkSpeed, speed <= 480_000_000 {
                        Text("USB 2 speed. With a USB 3 cable: unlock this device, replug it, and try the plug the other way up.")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    ForEach(usage(status), id: \.self) { line in
                        Text(line).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let activity = status.activity {
                        Text(activity).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else {
                Label("Not connected", systemImage: "laptopcomputer.slash")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func connectionText(_ status: MobileDiskControl.MacStatus) -> String {
        if status.connection == "usb" {
            let speed = status.linkSpeed.map { MobileDiskControl.describe(linkSpeed: $0) } ?? "USB"
            return "Mac connected · \(speed)"
        }
        return "Mac connected"
    }

    private func usage(_ status: MobileDiskControl.MacStatus) -> [String] {
        var lines: [String] = []
        if status.documentsMounted == true { lines.append("Documents mounted in Finder") }
        if let image = status.attachedImage {
            lines.append("Disk image attached: " + image.replacingOccurrences(of: ".sparsebundle", with: ""))
        }
        return lines
    }
}
