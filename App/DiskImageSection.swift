import NFSServer
import SwiftUI

/// Where the Mac stands: connected or not, over what link, and what it's doing.
struct MacConnectionRow: View {
    let images: DiskImageManager

    var body: some View {
        // Re-evaluated every second so "connected" lapses when the Mac stops reporting.
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if images.isMacConnected, let status = images.macStatus {
                VStack(alignment: .leading, spacing: 2) {
                    Label(connectionText(status), systemImage: status.connection == "usb" ? "cable.connector" : "wifi")
                    if let speed = status.linkSpeed, speed <= 480_000_000 {
                        Text("USB 2 speed. With a USB 3 cable: unlock the iPhone, replug it, and try the plug the other way up.")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    if let activity = status.activity {
                        Text(activity).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else {
                Label("No Mac connected", systemImage: "laptopcomputer.slash")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func connectionText(_ status: MobileDiskControl.MacStatus) -> String {
        if status.connection == "usb" {
            let speed = status.linkSpeed.map { MobileDiskControl.describe(linkSpeed: $0) } ?? "USB"
            return "Mac connected · \(speed)"
        }
        return "Mac connected · Wi-Fi"
    }
}

struct DiskImageSection: View {
    @Bindable var images: DiskImageManager
    let freeBytes: Int64?
    @State private var imageToDelete: DiskImageManager.ImageInfo?

    var body: some View {
        Section {
            if images.images.isEmpty {
                Text("No disk image yet. On your Mac, run `mobiledisk mount --image` to create one.")
                    .foregroundStyle(.secondary)
            }
            ForEach(images.images) { image in
                imageRow(image)
            }
            Picker("Size for a new image", selection: $images.newImageSizeGB) {
                Text("All free space").tag(Int?.none)
                ForEach(sizeChoices, id: \.self) { size in
                    Text(size >= 1000 ? "\(size / 1000) TB" : "\(size) GB").tag(Int?.some(size))
                }
            }
            Toggle("Compact when ejecting", isOn: $images.compactOnEject)
            if let result = images.lastResult {
                Text(result).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Disk image")
        } footer: {
            Text("A disk image is a whole APFS disk stored here and attached on your Mac, best for projects with many files. It only takes space as it fills, but space freed on it returns to this iPhone only after compacting. Your Mac does the compacting: it ejects the disk, compacts it and attaches it again.")
        }
        .confirmationDialog(
            "Delete \(imageToDelete?.name ?? "")?",
            isPresented: Binding(get: { imageToDelete != nil }, set: { if !$0 { imageToDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete Disk Image", role: .destructive) {
                if let imageToDelete { images.delete(imageToDelete) }
                imageToDelete = nil
            }
        } message: {
            Text("Everything on this disk will be lost.")
        }
    }

    private func imageRow(_ image: DiskImageManager.ImageInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "externaldrive.fill")
                Text(image.name).font(.headline)
                Spacer()
                if images.isAttached(image) {
                    Text("Attached").font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.green.opacity(0.2), in: Capsule())
                }
            }
            Text(usageText(image)).font(.subheadline).foregroundStyle(.secondary)
            if let maximum = image.maximumBytes, maximum > 0 {
                ProgressView(value: Double(min(image.usedBytes, maximum)), total: Double(maximum))
            }
            HStack {
                Button {
                    images.compact(image)
                } label: {
                    if images.pendingRequest?.image == image.name {
                        Label("Compacting…", systemImage: "hourglass")
                    } else {
                        Label("Compact Now", systemImage: "arrow.down.right.and.arrow.up.left")
                    }
                }
                .disabled(!images.isMacConnected || images.pendingRequest != nil)
                Spacer()
                Button(role: .destructive) {
                    imageToDelete = image
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .disabled(images.isAttached(image))
            }
            .buttonStyle(.bordered)
            if !images.isMacConnected {
                Text("Compacting needs your Mac: run `mobiledisk mount` or `mobiledisk mount --image`.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func usageText(_ image: DiskImageManager.ImageInfo) -> String {
        let used = ByteCountFormatter.string(fromByteCount: image.usedBytes, countStyle: .file)
        guard let maximum = image.maximumBytes else { return "Uses \(used) on this iPhone" }
        return "Uses \(used) on this iPhone · up to \(ByteCountFormatter.string(fromByteCount: maximum, countStyle: .file))"
    }

    /// Sizes that fit in the free space (plus the current choice).
    private var sizeChoices: [Int] {
        let all = [16, 32, 64, 128, 256, 512, 1000, 2000]
        let freeGB = freeBytes.map { Int($0 / 1_000_000_000) } ?? Int.max
        var choices = all.filter { $0 <= freeGB }
        if let current = images.newImageSizeGB, !choices.contains(current) { choices.append(current) }
        return choices.sorted()
    }
}
