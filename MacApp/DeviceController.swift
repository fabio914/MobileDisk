import AppKit
import MobileDiskMac
import NFSServer
import Observation

/// One device in the menu: its connection, what's mounted, its disk images, and the actions.
/// Blocking work runs on the device's own queue; state is published on the main actor.
@MainActor
@Observable
final class DeviceController: Identifiable {
    enum Kind: Equatable {
        case usb(udid: String)
        case wifi(serviceName: String)
    }

    let id: String
    let kind: Kind
    /// For USB: usbmuxd's id for the device. It changes each time the device reconnects.
    private(set) var usbDeviceID: Int?
    private(set) var connection: DeviceConnection?

    /// The app answered (open, with sharing on, and the access code accepted).
    private(set) var isReachable = false
    private(set) var snapshot = DeviceConnection.Snapshot()
    private(set) var images: [DeviceConnection.ImageInfo] = []
    private(set) var freeBytes: UInt64 = 0
    /// What's running right now, such as "Attaching Projects…".
    private(set) var busy: String?
    /// The last problem or result, shown under the device.
    var message: String?
    /// For Wi-Fi: the access code was refused or is missing.
    private(set) var needsAccessCode = false
    /// For Wi-Fi: disconnected by the user; stays that way until Connect.
    private(set) var isDisconnected = false

    private let queue: DispatchQueue
    private var wifiService: WiFiDiscovery.Service?
    private var ticking = false
    private var lastImageRefresh = Date.distantPast
    var onGone: (() -> Void)?

    init(usb device: USBMux.Device) {
        id = "usb-" + device.udid
        kind = .usb(udid: device.udid)
        usbDeviceID = device.id
        queue = DispatchQueue(label: "MobileDisk.device.\(device.udid)")
        connection = DeviceConnection(transport: .usb(device))
        snapshot.linkSpeed = connection?.snapshot.linkSpeed
        setUpLogging()
    }

    init(wifi service: WiFiDiscovery.Service) {
        id = "wifi-" + service.name
        kind = .wifi(serviceName: service.name)
        queue = DispatchQueue(label: "MobileDisk.device.wifi.\(service.name)")
        wifiService = service
        if let code = Keychain.accessCode(for: service.name) {
            makeWiFiConnection(code: code)
        } else {
            needsAccessCode = true
        }
    }

    var title: String {
        if let name = snapshot.deviceName { return name }
        switch kind {
        case .usb(let udid): return "iPhone or iPad (\(udid.suffix(6)))"
        case .wifi(let name): return name
        }
    }

    var isUSB: Bool { if case .usb = kind { return true } else { return false } }

    var isInUse: Bool { snapshot.documentsMountPoint != nil || snapshot.attachedImage != nil }

    var compactOnEject = false {
        didSet {
            let value = compactOnEject
            let connection = connection
            queue.async { connection?.compactOnEject = value }
        }
    }

    // MARK: - Wi-Fi

    func updateWiFiService(_ service: WiFiDiscovery.Service) {
        guard service != wifiService else { return }
        wifiService = service
        // A new address: reconnect if nothing is mounted through the old one.
        if !isInUse, !isDisconnected, let code = Keychain.accessCode(for: service.name) { makeWiFiConnection(code: code) }
    }

    func connect(accessCode: String) {
        let code = accessCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !code.isEmpty, case .wifi(let name) = kind else { return }
        Keychain.setAccessCode(code, for: name)
        makeWiFiConnection(code: code)
        refresh()
    }

    /// Reconnects over Wi-Fi with the saved access code (or asks for one).
    func reconnect() {
        guard case .wifi(let name) = kind else { return }
        isDisconnected = false
        message = nil
        if let code = Keychain.accessCode(for: name) {
            makeWiFiConnection(code: code)
            refresh()
        } else {
            needsAccessCode = true
        }
    }

    /// Ejects and unmounts everything from this device and stops talking to it.
    func disconnect() {
        guard let connection, busy == nil else { return }
        busy = "Disconnecting…"
        message = nil
        queue.async { [weak self] in
            var problem: String?
            do { try connection.disconnectOrThrow() } catch { problem = "\(error)" }
            let snapshot = connection.snapshot
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = nil
                self.snapshot = snapshot
                if let problem {
                    self.message = problem
                    return
                }
                self.connection = nil
                self.isDisconnected = true
                self.isReachable = false
                self.images = []
                self.freeBytes = 0
            }
        }
    }

    private func makeWiFiConnection(code: String) {
        guard let service = wifiService else { return }
        connection = DeviceConnection(transport: .wifi(name: service.name, host: service.host, port: service.port, accessCode: code))
        connection?.compactOnEject = compactOnEject
        needsAccessCode = false
        setUpLogging()
    }

    private func setUpLogging() {
        connection?.log = { line in NSLog("MobileDisk: %@", line) }
    }

    // MARK: - Heartbeat

    /// Called every couple of seconds: checks the app, reports to it, follows the mounts.
    func refresh() {
        guard let connection, !ticking else { return }
        ticking = true
        let refreshImages = Date().timeIntervalSince(lastImageRefresh) > 10
        queue.async { [weak self] in
            var reachable = true
            var refusedCode = false
            do {
                try connection.checkReachable()
            } catch {
                reachable = false
                refusedCode = "\(error)".contains("access code")
            }
            let events = reachable ? connection.tick() : []
            let images = reachable && refreshImages ? try? connection.listImages() : nil
            let free = reachable && refreshImages ? connection.freeBytes : nil
            let snapshot = connection.snapshot
            DispatchQueue.main.async {
                guard let self else { return }
                self.ticking = false
                self.isReachable = reachable
                self.snapshot = snapshot
                if refusedCode {
                    self.needsAccessCode = true
                    self.message = "The access code was refused. Check it in MobileDisk on the device."
                }
                if let images {
                    self.images = images
                    self.lastImageRefresh = Date()
                }
                if let free { self.freeBytes = free }
                for event in events { self.handle(event) }
            }
        }
    }

    private func handle(_ event: DeviceConnection.Event) {
        switch event {
        case .deviceGone:
            message = "The device was disconnected; its disks were force-unmounted."
            onGone?()
        case .documentsUnmounted, .imageEjected:
            reloadImagesSoon()
        case .linkSpeedChanged:
            break
        }
    }

    private func reloadImagesSoon() {
        lastImageRefresh = .distantPast
        refresh()
    }

    // MARK: - Actions

    /// Runs `work` on the device's queue with a busy label, then refreshes.
    private func perform(_ label: String, _ work: @escaping (DeviceConnection) throws -> String?) {
        guard let connection, busy == nil else { return }
        busy = label
        message = nil
        queue.async { [weak self] in
            var result: String?
            do {
                result = try work(connection)
            } catch {
                result = "\(error)"
            }
            let snapshot = connection.snapshot
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = nil
                self.message = result
                self.snapshot = snapshot
                self.reloadImagesSoon()
            }
        }
    }

    func mountDocuments() {
        let mountPoint = DeviceController.documentsMountPoint(for: title)
        perform("Mounting the app's Documents…") { connection in
            try connection.mountDocuments(at: mountPoint)
            NSWorkspace.shared.open(URL(fileURLWithPath: mountPoint))
            return nil
        }
    }

    func unmountDocuments() {
        perform("Unmounting the app's Documents…") { connection in
            try connection.unmountDocuments()
            return nil
        }
    }

    func showDocuments() {
        if let mountPoint = snapshot.documentsMountPoint {
            NSWorkspace.shared.open(URL(fileURLWithPath: mountPoint))
        }
    }

    func attach(_ image: DeviceConnection.ImageInfo) {
        perform("Attaching \(image.name)…") { connection in
            let attached = try connection.attachImage(image.fileName)
            NSWorkspace.shared.open(URL(fileURLWithPath: attached.mountPoint))
            return nil
        }
    }

    func showImage() {
        if let mountPoint = snapshot.attachedImageMountPoint {
            NSWorkspace.shared.open(URL(fileURLWithPath: mountPoint))
        }
    }

    func eject() {
        perform("Ejecting…") { connection in
            try connection.ejectImage()
            return nil
        }
    }

    func compact(_ image: DeviceConnection.ImageInfo) {
        perform("Compacting \(image.name)…") { connection in
            try connection.compactImage(image.fileName)
        }
    }

    func delete(_ image: DeviceConnection.ImageInfo) {
        perform("Deleting \(image.name)…") { connection in
            try connection.deleteImage(image.fileName)
            return "Deleted \(image.name)."
        }
    }

    func createImage(name: String, sizeGB: Int, attach: Bool) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        perform("Creating \(trimmed)…") { connection in
            try connection.createImage(named: trimmed, size: "\(sizeGB)g")
            if attach {
                let attached = try connection.attachImage(DiskImage.fileName(for: trimmed))
                NSWorkspace.shared.open(URL(fileURLWithPath: attached.mountPoint))
            }
            return nil
        }
    }

    /// Ejects everything (for quitting). Calls back with nil on success, or what's still busy.
    func disconnect(completion: @escaping @MainActor (String?) -> Void) {
        guard let connection else { return completion(nil) }
        queue.async {
            var problem: String?
            do { try connection.disconnectOrThrow() } catch { problem = "\(error)" }
            DispatchQueue.main.async { completion(problem) }
        }
    }

    /// Where the Documents folder goes: ~/MobileDisk, or ~/MobileDisk (name) if that's taken.
    static func documentsMountPoint(for name: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let plain = home + "/MobileDisk"
        if !Mounter.isMounted(plain) { return plain }
        let safe = String(name.map { $0 == "/" || $0 == ":" ? "-" : $0 })
        return home + "/MobileDisk (\(safe))"
    }
}
