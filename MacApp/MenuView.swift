import AppKit
import MobileDiskMac
import NFSServer
import SwiftUI

struct MenuView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            Text("MobileDisk").font(.headline)

            if let problem = model.wifiProblem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if model.cableWithoutData {
                Label("An iPhone or iPad is connected with a cable but isn't using it for data. Unlock it, and tap Trust if it asks. If that doesn't help, unplug it and plug it back in while it's unlocked.",
                      systemImage: "lock.iphone")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if model.visibleDevices.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No devices").foregroundStyle(.secondary)
                    Text("Open MobileDisk on your iPhone or iPad and turn on Share Disk, then connect it with a cable. Or turn on Wi-Fi sharing in the app.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ForEach(model.visibleDevices) { device in
                    DeviceView(device: device)
                    Divider()
                }
            }

            Toggle("Compact disk images when ejecting", isOn: $model.compactOnEject)
                .help("Gives space freed inside a disk image back to the device. Takes a few seconds after each eject.")
            Toggle("Open at login", isOn: $model.openAtLogin)

            if let message = model.quitMessage {
                Text(message).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(model.isAnythingMounted ? "Eject All and Quit" : "Quit") { model.quit() }
                    .keyboardShortcut("q")
            }
        }
        .padding(14)
        .frame(width: 360)
    }
}

struct DeviceView: View {
    let device: DeviceController
    @State private var accessCode = ""
    @State private var showingCreate = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header

            if device.isDisconnected {
                HStack {
                    Text("Disconnected").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Connect") { device.reconnect() }
                }
            } else if device.needsAccessCode {
                accessCodeForm
            } else if !device.isReachable {
                Text(device.isUSB
                     ? "Open MobileDisk on the device and turn on Share Disk."
                     : "Waiting for the device…")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                documentsRow
                imagesSection
            }

            if let busy = device.busy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(busy).font(.caption)
                }
            } else if let message = device.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(device.busy != nil)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            headerRow
            if isSlowUSB {
                Label("USB 2 speed (about 35 MB/s at best). With a USB 3 cable: unlock the device, unplug it and plug it back in, and if it's still slow, turn the plug over.",
                      systemImage: "tortoise")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: device.isUSB ? "cable.connector" : "wifi")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.title).font(.body.weight(.semibold))
                Text(connectionText).font(.caption)
                    .foregroundStyle(isSlowUSB ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(connectionHelp)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                if device.isReachable, device.freeBytes > 0 {
                    Text("\(bytes(device.freeBytes)) free").font(.caption).foregroundStyle(.secondary)
                }
                if !device.isUSB, device.isReachable, !device.isDisconnected {
                    Button("Disconnect") { device.disconnect() }
                        .controlSize(.small)
                        .help("Eject everything from this device and stop using it over Wi-Fi.")
                }
            }
        }
    }

    private var connectionText: String {
        guard device.isUSB else { return "Wi-Fi · slower than USB" }
        let direct = device.snapshot.usbNetworkInterface != nil ? " · direct" : ""
        guard let speed = device.snapshot.linkSpeed else { return "USB" + direct }
        return MobileDiskControl.describe(linkSpeed: speed) + direct
    }

    private var connectionHelp: String {
        guard device.isUSB else { return "Connected over Wi-Fi." }
        if let interface = device.snapshot.usbNetworkInterface {
            return "Connected directly over the USB network link (\(interface))."
        }
        return "Connected through usbmuxd. The faster direct USB network link isn't available."
    }

    private var isSlowUSB: Bool {
        guard device.isUSB, let speed = device.snapshot.linkSpeed else { return false }
        return speed <= 480_000_000
    }

    private var accessCodeForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Enter the access code shown in MobileDisk on the device.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField("Access code", text: $accessCode)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(connect)
                Button("Connect", action: connect)
                    .disabled(accessCode.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func connect() {
        device.message = nil
        device.connect(accessCode: accessCode)
        accessCode = ""
    }

    private var documentsRow: some View {
        HStack {
            Image(systemName: "folder").frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text("App's Documents")
                if let mountPoint = device.snapshot.documentsMountPoint {
                    Text((mountPoint as NSString).abbreviatingWithTildeInPath)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if device.snapshot.documentsMountPoint != nil {
                Button("Show") { device.showDocuments() }
                Button("Unmount") { device.unmountDocuments() }
            } else {
                Button("Mount") { device.mountDocuments() }
            }
        }
    }

    private var imagesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Disk images").font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    showingCreate = true
                } label: {
                    Label("New…", systemImage: "plus")
                }
                .disabled(device.snapshot.attachedImage != nil || showingCreate)
                .help(device.snapshot.attachedImage != nil ? "Eject the attached disk image first." : "Create a disk image on the device.")
            }
            if showingCreate {
                CreateImageView(device: device, isPresented: $showingCreate)
            } else if device.images.isEmpty {
                Text("None yet. A disk image is much faster than Documents for projects with many small files.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(device.images) { image in
                ImageRow(device: device, image: image)
            }
            if let activity = device.snapshot.activity, device.busy == nil {
                Text(activity).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct ImageRow: View {
    let device: DeviceController
    let image: DeviceConnection.ImageInfo

    private var isAttached: Bool { device.snapshot.attachedImage == image.fileName }

    var body: some View {
        HStack(alignment: .center) {
            Image(systemName: isAttached ? "externaldrive.fill" : "externaldrive").frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(image.name)
                    if isAttached {
                        Text("Attached").font(.caption2.weight(.semibold))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(.green.opacity(0.2), in: Capsule())
                    }
                }
                if let maximum = image.maximumBytes, maximum > 0 {
                    ProgressView(value: min(Double(image.usedBytes) / Double(maximum), 1))
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 140)
                    // Two short lines rather than one that gets cut off next to the buttons.
                    Text("\(bytes(image.usedBytes)) on device")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Up to \(bytes(maximum))")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("\(bytes(image.usedBytes)) on device").font(.caption).foregroundStyle(.secondary)
                }
            }
            .layoutPriority(1)
            Spacer()
            if isAttached {
                Button("Show") { device.showImage() }
                Button("Eject") { device.eject() }
            } else {
                Button("Attach") { device.attach(image) }
                    .disabled(device.snapshot.attachedImage != nil)
                    .help(device.snapshot.attachedImage != nil ? "Eject the attached disk image first." : "")
            }
            Menu {
                Button("Compact Now") { device.compact(image) }
                Divider()
                Button("Delete…", role: .destructive) { confirmDelete() }
                    .disabled(isAttached)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private func confirmDelete() {
        let alert = NSAlert()
        alert.messageText = "Delete \(image.name)?"
        alert.informativeText = "Everything on this disk image will be deleted from the device. This can't be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn { device.delete(image) }
    }
}

struct CreateImageView: View {
    let device: DeviceController
    @Binding var isPresented: Bool
    @State private var name = "Projects"
    @State private var sizeGB = 64
    @State private var attach = true

    private var freeGB: Int { Int(device.freeBytes / 1_000_000_000) }

    private var sizes: [Int] {
        var options = [16, 32, 64, 128, 256, 512, 1024].filter { $0 < freeGB }
        if freeGB > 0, !options.contains(freeGB) { options.append(freeGB) }
        return options.isEmpty ? [16] : options
    }

    private var nameIsTaken: Bool {
        device.images.contains { $0.name.caseInsensitiveCompare(name.trimmingCharacters(in: .whitespaces)) == .orderedSame }
    }

    private var nameIsValid: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && !trimmed.hasPrefix(".") && !trimmed.contains("/") && !trimmed.contains(":")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("New disk image").font(.caption.weight(.semibold))
            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
            Picker("Maximum size", selection: $sizeGB) {
                ForEach(sizes, id: \.self) { size in
                    Text(size == freeGB ? "\(size) GB (all free space)" : "\(size) GB").tag(size)
                }
            }
            Toggle("Attach when created", isOn: $attach)
            Text("It only takes the space its files use, growing up to the maximum. This Mac formats it as APFS.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if nameIsTaken {
                Text("There's already a disk image with this name.").font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                Button("Create") {
                    device.createImage(name: name, sizeGB: sizeGB, attach: attach)
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!nameIsValid || nameIsTaken)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .onAppear {
            if !sizes.contains(sizeGB) { sizeGB = sizes.last ?? 16 }
        }
    }
}

func bytes(_ count: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
}
