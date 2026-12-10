#if os(macOS)
import Foundation
import NFSServer

/// Everything the Mac does with one device running MobileDisk: reaching it (over USB, through
/// the USB network link when it's there and usbmuxd otherwise, or over Wi-Fi), mounting its Documents folder in Finder, managing and attaching its
/// disk images, and reporting to the app over the control channel.
///
/// Calls block (mounting, hdiutil) and are serialized by a lock, so call them off the main
/// thread. `tick()` should run every couple of seconds while connected.
public final class DeviceConnection: @unchecked Sendable {
    public enum Transport: Sendable {
        case usb(USBMux.Device)
        case wifi(name: String, host: String, port: UInt16, accessCode: String)

        public var isUSB: Bool { if case .usb = self { return true } else { return false } }
    }

    public struct ImageInfo: Sendable, Equatable, Identifiable {
        public var id: String { fileName }
        /// "Projects.sparsebundle"
        public let fileName: String
        /// Space its band files take on the device.
        public let usedBytes: UInt64
        /// Its maximum size, from its Info.plist.
        public let maximumBytes: UInt64?

        public var name: String { String(fileName.dropLast(".sparsebundle".count)) }
    }

    /// What the UI shows.
    public struct Snapshot: Sendable, Equatable {
        public var deviceName: String?
        public var linkSpeed: Int64?
        public var documentsMountPoint: String?
        public var attachedImage: String?
        public var attachedImageMountPoint: String?
        public var activity: String?
        /// The USB network interface in use ("en9"), or nil when going through usbmuxd.
        public var usbNetworkInterface: String?

        public init() {}
    }

    public enum Event: Sendable {
        /// The device disconnected or the app stopped answering for good; everything was
        /// force-unmounted.
        case deviceGone
        /// The Documents mount or the disk image was unmounted outside (Finder's eject).
        case documentsUnmounted
        case imageEjected(String)
        case linkSpeedChanged(Int64?)
    }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        public init(_ description: String) { self.description = description }
    }

    public let transport: Transport
    public let port: UInt16
    public var log: (String) -> Void = { _ in }
    /// Compact the disk image after ejecting it, so space freed on it returns to the device.
    public var compactOnEject = false
    /// Over USB, use the USB network link when there is one instead of usbmuxd.
    public var useUSBNetworkLink = true

    private let lock = NSRecursiveLock()
    private let stateDirectory: String
    private var forwarder: PortForwarder?
    private var client: NFSClient?
    private var rootHandle: [UInt8] = []
    private var shareMountPoint: String?
    private var documentsMountPoint: String?
    private var image: (fileName: String, attached: DiskImage.Attached)?
    private var deviceName: String?
    private var linkSpeed: Int64?
    private var activity: String?
    /// The USB network link, once found; nil means usbmuxd.
    private var link: USBNetworkLink.Endpoint?
    private var linkLastLooked: Date?

    public init(transport: Transport, port: UInt16 = NFSServer.defaultPort,
                stateDirectory: String = ("~/.mobiledisk" as NSString).expandingTildeInPath) {
        self.transport = transport
        self.port = port
        self.stateDirectory = stateDirectory
        if case .usb(let device) = transport { linkSpeed = USBLink.speed(udid: device.udid) }
    }

    deinit { forwarder?.stop() }

    public var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        var snapshot = Snapshot()
        snapshot.deviceName = deviceName
        snapshot.linkSpeed = linkSpeed
        snapshot.documentsMountPoint = documentsMountPoint
        snapshot.attachedImage = image?.fileName
        snapshot.attachedImageMountPoint = image?.attached.mountPoint
        snapshot.activity = activity
        snapshot.usbNetworkInterface = link?.interface
        return snapshot
    }

    /// Whether anything of this device is mounted or attached on the Mac.
    public var isInUse: Bool {
        lock.lock()
        defer { lock.unlock() }
        return documentsMountPoint != nil || image != nil
    }

    private var key: String {
        switch transport {
        case .usb(let device): return device.udid
        case .wifi(let name, _, _, _):
            return "wifi-" + String(name.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        }
    }

    // MARK: - Reaching the app

    /// Looks for the USB network link (at most every 15 seconds while there isn't one).
    private func lookForLink() {
        guard case .usb(let device) = transport, useUSBNetworkLink, link == nil else { return }
        if let linkLastLooked, Date().timeIntervalSince(linkLastLooked) < 15 { return }
        linkLastLooked = Date()
        if let found = USBNetworkLink.find(device: device, port: port, status: currentStatus) {
            link = found
            log("USB: using the USB network link (\(found.interface)) instead of usbmuxd.")
        }
    }

    private func openSocket() throws -> Int32 {
        switch transport {
        case .usb(let device):
            if let link {
                do {
                    return try TCPConnection.open(host: link.host, port: port, timeout: 2)
                } catch {
                    log("USB: the USB network link stopped answering; using usbmuxd.")
                    self.link = nil
                    linkLastLooked = nil
                }
            }
            let fd = try USBMux.connect(deviceID: device.id, port: port)
            // Don't wait forever if the cable's link drops in the middle of a call.
            var timeout = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            return fd
        case .wifi(_, let host, let port, _): return try TCPConnection.open(host: host, port: port)
        }
    }

    private var exportPath: String {
        accessCode.map { "/" + $0 } ?? "/"
    }

    /// Needed over Wi-Fi and the USB network link; usbmuxd connections are trusted.
    private var accessCode: String? {
        if case .wifi(_, _, _, let code) = transport { return code }
        return link?.accessCode
    }

    /// The direct NFS client used for the control channel and for managing images (no kernel
    /// mount needed, and no macOS network-volume permission).
    private func connectedClient() throws -> (NFSClient, [UInt8]) {
        if let client { return (client, rootHandle) }
        lookForLink()
        let client = NFSClient(socket: try openSocket())
        do {
            rootHandle = try client.mount(exportPath)
        } catch {
            throw Failure(accessCode != nil ? "The access code was refused." : "\(error)")
        }
        self.client = client
        return (client, rootHandle)
    }

    /// Runs `body` with the client; reconnects once if the connection had dropped (for example
    /// after the app was in the background).
    private func withClient<T>(_ body: (NFSClient, [UInt8]) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        do {
            let (client, root) = try connectedClient()
            return try body(client, root)
        } catch {
            client = nil
            let (client, root) = try connectedClient()
            return try body(client, root)
        }
    }

    /// Whether the app is open with sharing on (and, over Wi-Fi, accepts the access code).
    public func checkReachable() throws {
        try withClient { _, _ in }
    }

    /// Where the Mac's NFS client should connect: for USB, the device's address on the USB
    /// network link, or else a local port forwarded through usbmuxd.
    private func mountSource() throws -> (host: String, port: UInt16) {
        switch transport {
        case .usb(let device):
            lookForLink()
            if let link { return (link.host, port) }
            if let forwarder { return ("127.0.0.1", forwarder.localPort) }
            let forwarder = PortForwarder(deviceID: device.id, devicePort: port)
            forwarder.log = { [weak self] in self?.log($0) }
            try forwarder.start()
            self.forwarder = forwarder
            log("USB: port \(port) on the device forwarded to 127.0.0.1:\(forwarder.localPort)")
            return ("127.0.0.1", forwarder.localPort)
        case .wifi(_, let host, let port, _):
            return (host, port)
        }
    }

    /// Mounts the share with the Mac's NFS client. If the USB network link fails, tries again
    /// through usbmuxd.
    private func mount(at mountPoint: String, browse: Bool) throws {
        let source = try mountSource()
        do {
            try Mounter.mount(host: source.host, port: source.port, exportPath: exportPath, at: mountPoint, browse: browse)
        } catch where link != nil {
            log("USB: mounting over the USB network link failed (\(error)); using usbmuxd.")
            link = nil
            linkLastLooked = Date() // don't switch back right away
            client = nil
            let source = try mountSource()
            try Mounter.mount(host: source.host, port: source.port, exportPath: exportPath, at: mountPoint, browse: browse)
        }
    }

    // MARK: - Documents in Finder

    public func mountDocuments(at mountPoint: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard documentsMountPoint == nil else { return }
        try checkReachable()
        if Mounter.isMounted(mountPoint) { throw Failure("Something is already mounted at \(mountPoint).") }
        try mount(at: mountPoint, browse: true)
        documentsMountPoint = mountPoint
        log("Documents mounted at \(mountPoint).")
        exchange()
    }

    public func unmountDocuments(force: Bool = false) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let mountPoint = documentsMountPoint else { return }
        if Mounter.isMounted(mountPoint), !Mounter.unmount(mountPoint, force: force) {
            throw Failure("Couldn't unmount the Documents folder: something is using it.")
        }
        documentsMountPoint = nil
        log("Documents unmounted.")
        exchange()
    }

    // MARK: - The hidden share for disk images

    /// hdiutil works on paths, so disk images need the share mounted; it's mounted out of sight.
    private func ensureShare() throws -> String {
        if let shareMountPoint, Mounter.isMounted(shareMountPoint) { return shareMountPoint }
        let mountPoint = stateDirectory + "/" + key + "/share"
        if !Mounter.isMounted(mountPoint) {
            try mount(at: mountPoint, browse: false)
        }
        shareMountPoint = mountPoint
        return mountPoint
    }

    private func releaseShare(force: Bool = false) {
        guard image == nil, let mountPoint = shareMountPoint else { return }
        if Mounter.isMounted(mountPoint) { _ = Mounter.unmount(mountPoint, force: force) }
        shareMountPoint = nil
    }

    private func setActivity(_ text: String?) {
        activity = text
        exchange()
    }

    /// Free space on the device (0 if it can't be reached).
    public var freeBytes: UInt64 {
        (try? withClient { client, root in try client.fileSystemSpace(root).available }) ?? 0
    }

    // MARK: - Disk images

    public func listImages() throws -> [ImageInfo] {
        try withClient { client, root in
            let entries = try client.listDetailed(root)
            return try entries
                .filter { $0.isDirectory && DiskImage.isValidFileName($0.name) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map { entry in
                    let contents = try client.listDetailed(entry.handle)
                    var used = contents.reduce(UInt64(0)) { $0 + $1.used }
                    if let bands = contents.first(where: { $0.name == "bands" && $0.isDirectory }) {
                        used += try client.listDetailed(bands.handle).reduce(UInt64(0)) { $0 + $1.used }
                    }
                    var maximum: UInt64?
                    if let info = contents.first(where: { $0.name == "Info.plist" }),
                       let plist = try? PropertyListSerialization.propertyList(
                           from: Data(client.readFile(info.handle)), format: nil) as? [String: Any] {
                        maximum = (plist["size"] as? NSNumber)?.uint64Value
                    }
                    return ImageInfo(fileName: entry.name, usedBytes: used, maximumBytes: maximum)
                }
        }
    }

    private func imageExists(_ fileName: String) throws -> Bool {
        try withClient { client, root in
            (try? client.lookup(in: root, name: fileName)) != nil
        }
    }

    /// Creates an empty APFS disk image on the device. `size` is its maximum, such as "200g".
    public func createImage(named name: String, size: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let fileName = DiskImage.fileName(for: name)
        guard DiskImage.isValidFileName(fileName) else { throw Failure("\"\(name)\" isn't a usable name.") }
        guard try !imageExists(fileName) else { throw Failure("There's already a disk image called \(name).") }
        let share = try ensureShare()
        defer { releaseShare() }
        log("Creating \(fileName) (up to \(size))…")
        setActivity("Creating \(name)…")
        defer { setActivity(nil) }
        try DiskImage.create(at: share + "/" + fileName, size: size, volumeName: name)
        log("Created \(fileName).")
    }

    @discardableResult
    public func attachImage(_ fileName: String) throws -> DiskImage.Attached {
        lock.lock()
        defer { lock.unlock() }
        if let image, image.fileName == fileName { return image.attached }
        guard image == nil else { throw Failure("Eject \(image!.fileName) first.") }
        guard DiskImage.isValidFileName(fileName), try imageExists(fileName) else {
            throw Failure("There's no disk image called \(fileName).")
        }
        let share = try ensureShare()
        log("Attaching \(fileName)…")
        setActivity("Attaching \(fileName)…")
        defer { setActivity(nil) }
        do {
            let attached = try DiskImage.attach(share + "/" + fileName)
            image = (fileName, attached)
            log("\(fileName) attached at \(attached.mountPoint).")
            return attached
        } catch {
            releaseShare()
            throw error
        }
    }

    /// Ejects the attached disk image (compacting it after, if `compactOnEject`).
    public func ejectImage(force: Bool = false) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let current = image else { return }
        if DiskImage.isAttached(current.attached), !DiskImage.detach(current.attached.device, force: force) {
            throw Failure("Couldn't eject \(current.fileName): something is using it.")
        }
        image = nil
        log("Ejected \(current.fileName).")
        afterEject(current.fileName)
    }

    private func afterEject(_ fileName: String) {
        if compactOnEject, let share = shareMountPoint, Mounter.isMounted(share) {
            _ = compact(fileName, share: share)
        }
        releaseShare()
        exchange()
    }

    private func compact(_ fileName: String, share: String) -> String {
        log("Compacting \(fileName)…")
        setActivity("Compacting \(fileName)…")
        defer { setActivity(nil) }
        let result = DiskImage.compact(share + "/" + fileName)
        let message = result.ok ? "Compacted \(fileName). \(result.summary)" : "Compacting \(fileName) failed: \(result.summary)"
        log(message)
        return message
    }

    /// Gives space freed inside an image back to the device. An attached image is ejected,
    /// compacted and attached again.
    @discardableResult
    public func compactImage(_ fileName: String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        guard DiskImage.isValidFileName(fileName), try imageExists(fileName) else {
            throw Failure("There's no disk image called \(fileName).")
        }
        let reattach = image?.fileName == fileName
        if reattach, let current = image {
            guard DiskImage.detach(current.attached.device, force: false) else {
                throw Failure("Couldn't eject \(fileName) to compact it: something is using it.")
            }
            image = nil
        }
        let share = try ensureShare()
        let message = compact(fileName, share: share)
        if reattach {
            try attachImage(fileName)
        } else {
            releaseShare()
        }
        return message
    }

    public func deleteImage(_ fileName: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard DiskImage.isValidFileName(fileName) else { throw Failure("Not a disk image name.") }
        guard image?.fileName != fileName else { throw Failure("Eject \(fileName) before deleting it.") }
        setActivity("Deleting \(fileName)…")
        defer { setActivity(nil) }
        try withClient { client, root in
            try client.removeTree(in: root, name: fileName)
            // Its AppleDouble companion, if macOS left one.
            try? client.removeTree(in: root, name: "._" + fileName)
        }
        log("Deleted \(fileName).")
    }

    // MARK: - Heartbeat

    /// Reports to the app, and checks the link, the mounts and that the device is still there.
    public func tick() -> [Event] {
        lock.lock()
        defer { lock.unlock() }
        var events: [Event] = []

        if case .usb(let device) = transport {
            let present = (try? USBMux.listDevices().contains { $0.id == device.id }) ?? true
            if !present {
                disconnect(force: true)
                return [.deviceGone]
            }
            let speed = USBLink.speed(udid: device.udid)
            if speed != linkSpeed {
                linkSpeed = speed
                events.append(.linkSpeedChanged(speed))
            }
        }
        if let mountPoint = documentsMountPoint, !Mounter.isMounted(mountPoint) {
            documentsMountPoint = nil
            log("The Documents folder was unmounted.")
            events.append(.documentsUnmounted)
        }
        if let current = image, !DiskImage.isAttached(current.attached) {
            image = nil
            log("\(current.fileName) was ejected.")
            afterEject(current.fileName)
            events.append(.imageEjected(current.fileName))
        }
        exchange()
        if forwarder != nil, documentsMountPoint == nil, image == nil, shareMountPoint == nil {
            forwarder?.stop()
            forwarder = nil
        }
        return events
    }

    /// Sends the Mac's status to the app and notes the app's name. Failures are ignored (the
    /// app may be briefly in the background).
    private var currentStatus: MobileDiskControl.MacStatus {
        MobileDiskControl.MacStatus(
            connection: transport.isUSB ? "usb" : "wifi", linkSpeed: linkSpeed,
            documentsMounted: documentsMountPoint != nil, attachedImage: image?.fileName,
            activity: activity, accessCode: accessCode
        )
    }

    private func exchange() {
        let status = currentStatus
        if let state = try? withClient({ client, _ in try client.exchange(status) }), let name = state.deviceName {
            deviceName = name
        }
    }

    /// Ejects and unmounts everything. Without `force`, stops at the first thing that's busy
    /// (and throws); with it, drops everything (for a device that's gone).
    public func disconnect(force: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if force {
            // Drop the share first so the image's pending I/O fails instead of waiting forever.
            if let share = shareMountPoint { _ = Mounter.unmount(share, force: true) }
            if let current = image { DiskImage.detach(current.attached.device, force: true) }
            if let documents = documentsMountPoint { _ = Mounter.unmount(documents, force: true) }
            image = nil
            shareMountPoint = nil
            documentsMountPoint = nil
            client = nil
            link = nil
            linkLastLooked = nil
            forwarder?.stop()
            forwarder = nil
            return
        }
        try? ejectImage()
        try? unmountDocuments()
        if image == nil, documentsMountPoint == nil {
            releaseShare()
            forwarder?.stop()
            forwarder = nil
        }
    }

    /// Like `disconnect(force: false)`, but throws if something couldn't be ejected.
    public func disconnectOrThrow() throws {
        lock.lock()
        defer { lock.unlock() }
        try ejectImage()
        try unmountDocuments()
        releaseShare()
        forwarder?.stop()
        forwarder = nil
        // Close the control connection too, so the app stops showing this Mac.
        client = nil
    }
}
#endif
