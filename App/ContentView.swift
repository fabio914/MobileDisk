import NFSServer
import SwiftUI

struct ContentView: View {
    @Bindable var model: DiskServerModel

    var body: some View {
        NavigationStack {
            Form {
                diskSection
                usbSection
                wifiSection
                DiskImageSection(images: model.images, freeBytes: model.freeBytes)
                if model.isSharing { activitySection }
                logSection
            }
            .navigationTitle("MobileDisk")
        }
    }

    // MARK: - Sections

    private var diskSection: some View {
        Section {
            Toggle(isOn: $model.isSharing) {
                Label("Share disk", systemImage: "externaldrive.connected.to.line.below")
            }
            HStack {
                Circle().fill(statusColor).frame(width: 10, height: 10)
                Text(statusText)
                    .foregroundStyle(.secondary)
            }
            MacConnectionRow(images: model.images)
            if let free = model.freeBytes, let total = model.totalBytes {
                LabeledContent("Space available", value: "\(bytes(free)) of \(bytes(total))")
            }
        } footer: {
            Text("Shares the app's Documents folder. Keep MobileDisk open in the foreground while your Mac uses the disk; the screen stays on while sharing.")
        }
    }

    private var usbSection: some View {
        Section("Over USB") {
            Text("Connect this device to your Mac with a cable, then run:")
            command("mobiledisk mount")
            command("mobiledisk mount --image")
        }
    }

    private var wifiSection: some View {
        Section {
            Toggle("Also share over Wi-Fi", isOn: $model.allowWiFi)
            if model.allowWiFi {
                LabeledContent("Access code") {
                    HStack {
                        Text(model.accessCode).font(.body.monospaced()).textSelection(.enabled)
                        Button {
                            model.regenerateAccessCode()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("New access code")
                    }
                }
                LabeledContent("Address", value: model.wifiAddress.map { "\($0):\(NFSServer.defaultPort)" } ?? "Not on Wi-Fi")
                command("mobiledisk mount --wifi --code \(model.accessCode)")
            }
        } header: {
            Text("Over Wi-Fi")
        } footer: {
            if model.allowWiFi {
                Text("Anyone on this network who knows the access code can use the disk, and Wi-Fi traffic isn't encrypted. Use it on networks you trust.")
            }
        }
    }

    private var activitySection: some View {
        Section("Activity") {
            LabeledContent("Connections", value: "\(model.statistics.activeConnections)")
            LabeledContent("Reading", value: rate(model.readBytesPerSecond))
            LabeledContent("Writing", value: rate(model.writtenBytesPerSecond))
            LabeledContent("Total read", value: bytes(Int64(model.statistics.bytesRead)))
            LabeledContent("Total written", value: bytes(Int64(model.statistics.bytesWritten)))
        }
    }

    private var logSection: some View {
        Section("Log") {
            if model.log.isEmpty {
                Text("Nothing yet.").foregroundStyle(.secondary)
            }
            ForEach(model.log.suffix(30).reversed()) { line in
                VStack(alignment: .leading, spacing: 2) {
                    Text(line.text).font(.footnote)
                    Text(line.time.formatted(date: .omitted, time: .standard))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Helpers

    private func command(_ text: String) -> some View {
        HStack {
            Text(text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
            Spacer()
            Button {
                UIPasteboard.general.string = text
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Copy command")
        }
    }

    private var statusColor: Color {
        switch model.status {
        case .sharing: return .green
        case .starting, .paused: return .orange
        case .failed: return .red
        case .off: return .gray
        }
    }

    private var statusText: String {
        switch model.status {
        case .off: return "Not sharing"
        case .starting: return "Starting…"
        case .sharing(let port):
            return model.allowWiFi ? "Sharing over USB and Wi-Fi (port \(port))" : "Sharing over USB (port \(port))"
        case .paused: return "Paused while in the background"
        case .failed(let message): return "Problem: \(message)"
        }
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    private func rate(_ bytesPerSecond: Double) -> String {
        bytesPerSecond < 1000 ? "–" : String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
    }
}
