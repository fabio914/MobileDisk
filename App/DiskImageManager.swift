import Foundation
import NFSServer
import Observation

/// The app's side of disk-image management. Creating and compacting an APFS disk image needs
/// macOS's hdiutil, so the Mac tool does that work; this keeps the settings and requests the Mac
/// picks up over the control channel, follows what the Mac reports, and measures the images
/// in Documents.
@MainActor
@Observable
final class DiskImageManager {
    struct ImageInfo: Identifiable, Equatable {
        var id: String { name }
        let name: String
        /// Space the image's band files take on this device.
        let usedBytes: Int64
        /// The image's maximum size, from its Info.plist.
        let maximumBytes: Int64?
    }

    /// The Mac's latest report, and when it came.
    private(set) var macStatus: MobileDiskControl.MacStatus?
    private(set) var macLastSeen: Date?
    private(set) var images: [ImageInfo] = []
    private(set) var pendingRequest: MobileDiskControl.Request?
    private(set) var lastResult: String?

    var newImageSizeGB: Int? = UserDefaults.standard.object(forKey: "newImageSizeGB") as? Int {
        didSet {
            UserDefaults.standard.set(newImageSizeGB, forKey: "newImageSizeGB")
            publishState()
        }
    }

    var compactOnEject: Bool = UserDefaults.standard.bool(forKey: "compactOnEject") {
        didSet {
            UserDefaults.standard.set(compactOnEject, forKey: "compactOnEject")
            publishState()
        }
    }

    /// What the server hands the Mac. Read from the server's threads, so kept behind a lock.
    nonisolated let store = ControlStore()

    private let documentsURL: URL
    private var refreshing = false

    init(documentsURL: URL) {
        self.documentsURL = documentsURL
        publishState()
        refreshImages()
    }

    /// Whether a Mac reported in the last few seconds.
    var isMacConnected: Bool {
        guard let macLastSeen else { return false }
        return Date().timeIntervalSince(macLastSeen) < 6
    }

    func isAttached(_ image: ImageInfo) -> Bool {
        isMacConnected && macStatus?.attachedImage == image.name
    }

    // MARK: - Mac reports

    /// Called (on the main actor) after the Mac reported its status.
    func macReported(_ status: MobileDiskControl.MacStatus) {
        let previous = macStatus
        macStatus = status
        macLastSeen = Date()
        if let pending = pendingRequest, status.completedRequestID == pending.id {
            pendingRequest = nil
            lastResult = status.completedRequestResult
            publishState()
            refreshImages()
        }
        if previous?.attachedImage != status.attachedImage || previous?.activity != status.activity {
            refreshImages()
        }
    }

    // MARK: - Actions

    func compact(_ image: ImageInfo) {
        lastResult = nil
        pendingRequest = MobileDiskControl.Request(kind: .compact, image: image.name)
        publishState()
    }

    func delete(_ image: ImageInfo) {
        guard !isAttached(image) else {
            lastResult = "Eject the disk on your Mac before deleting it."
            return
        }
        do {
            try FileManager.default.removeItem(at: documentsURL.appendingPathComponent(image.name))
            // Its AppleDouble companion, if macOS left one.
            try? FileManager.default.removeItem(at: documentsURL.appendingPathComponent("._" + image.name))
            lastResult = "Deleted \(image.name)."
        } catch {
            lastResult = "Couldn't delete \(image.name): \(error.localizedDescription)"
        }
        refreshImages()
    }

    private func publishState() {
        store.state = MobileDiskControl.AppState(
            newImageSizeGB: newImageSizeGB, compactOnEject: compactOnEject, request: pendingRequest
        )
    }

    // MARK: - Measuring images

    /// Measures every .sparsebundle in Documents, off the main thread.
    func refreshImages() {
        guard !refreshing else { return }
        refreshing = true
        let documentsURL = documentsURL
        Task.detached(priority: .utility) {
            let images = Self.measureImages(in: documentsURL)
            await MainActor.run {
                self.images = images
                self.refreshing = false
            }
        }
    }

    nonisolated private static func measureImages(in folder: URL) -> [ImageInfo] {
        let manager = FileManager.default
        let names = (try? manager.contentsOfDirectory(atPath: folder.path)) ?? []
        // Only real image folders: macOS also leaves "._<name>" files (AppleDouble, holding
        // extended attributes NFS can't store) next to them.
        let imageNames = names.filter { name in
            var isDirectory: ObjCBool = false
            return name.hasSuffix(".sparsebundle") && !name.hasPrefix("._")
                && manager.fileExists(atPath: folder.appendingPathComponent(name).path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
        return imageNames.sorted().map { name in
            let url = folder.appendingPathComponent(name)
            var used: Int64 = 0
            let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
            if let enumerator = manager.enumerator(at: url, includingPropertiesForKeys: keys) {
                for case let file as URL in enumerator {
                    let values = try? file.resourceValues(forKeys: Set(keys))
                    used += Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
                }
            }
            var maximum: Int64?
            if let data = try? Data(contentsOf: url.appendingPathComponent("Info.plist")),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                maximum = (plist["size"] as? NSNumber)?.int64Value
            }
            return ImageInfo(name: name, usedBytes: used, maximumBytes: maximum)
        }
    }
}

/// The app state the server hands to the Mac, readable from any thread.
final class ControlStore: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = MobileDiskControl.AppState()

    var state: MobileDiskControl.AppState {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
