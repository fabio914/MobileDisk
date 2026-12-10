import Foundation
import MobileDiskMac
import NFSServer

let usage = """
mobiledisk: use the MobileDisk app on an iPhone, iPad or Vision Pro as a disk on this Mac.
(The MobileDisk Mac app does the same from the menu bar.)

Usage:
  mobiledisk devices
      List iPhones and iPads that usbmuxd can see, with their USB link speed.

  mobiledisk mount [--at <folder>] [--no-open]
      Mount the app's Documents folder (default: ~/MobileDisk) and keep it mounted until Ctrl-C.

  mobiledisk mount --image [<name>] [--size <size>] [--compact-on-eject] [--no-open]
      Attach a disk image stored on the device (default name: MobileDisk), creating it first if
      needed (--size: its maximum, such as 200g; default: the device's free space). Much faster
      for many small files, and it behaves exactly like a local disk.

  Both mount over USB by default, through the USB network link when there is one (--usbmux to
  go through usbmuxd instead). For Wi-Fi add: --wifi --code <code> [--host <address>] [--port <port>]

  mobiledisk browse
      Watch for devices sharing over Wi-Fi.

  mobiledisk images [--wifi …]
      List the disk images on the device.

  mobiledisk image create <name> [--size <size>] | compact <name> | delete <name>  [--wifi …]
      Manage disk images. Compact gives space freed on an image back to the device.

  mobiledisk check [--mb <size>] [--usbmux | --via <local port> | --host <address> [--port <port>]] [--code <code>]
      Talk NFS straight to the app over USB (no mount): write and read back <size> MB (default
      256) with timings, and time small operations.

  mobiledisk serve <folder> [--port <port>] [--remote --code <code>]
      Run the server on this Mac and export <folder>, for testing without a device.
"""

var arguments = Array(CommandLine.arguments.dropFirst())

func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...(index + 1))
    return value
}

func flag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

func log(_ message: String) {
    let time = Date().formatted(date: .omitted, time: .standard)
    print("[\(time)] \(message)")
    fflush(stdout)
}

/// The device to talk to: USB by default, Wi-Fi with --wifi --code.
func connectToDevice() -> DeviceConnection {
    let port = option("--port").flatMap(UInt16.init) ?? NFSServer.defaultPort
    let usbmuxOnly = flag("--usbmux")
    let transport: DeviceConnection.Transport
    if flag("--wifi") {
        guard let code = option("--code") else { fail("--wifi needs --code (shown in the app)") }
        if let host = option("--host") {
            transport = .wifi(name: host, host: host, port: port, accessCode: code)
        } else {
            log("Looking for MobileDisk on the network…")
            guard let service = WiFiDiscovery.find().first else {
                fail("no MobileDisk found over Wi-Fi. Is the app open with Wi-Fi sharing on, on the same network?")
            }
            log("Found \"\(service.name)\" at \(service.host):\(service.port)")
            transport = .wifi(name: service.name, host: service.host, port: service.port, accessCode: code)
        }
    } else {
        let wanted = option("--device")
        let devices: [USBMux.Device]
        do { devices = try USBMux.listDevices().filter(\.isUSB) } catch { fail("\(error)") }
        guard let device = devices.first(where: { wanted == nil || $0.udid == wanted }) else {
            fail(wanted == nil ? "no device connected over USB. Connect it with a cable and trust this Mac."
                               : "device \(wanted!) is not connected over USB")
        }
        transport = .usb(device)
    }
    let connection = DeviceConnection(transport: transport, port: port)
    connection.log = log
    connection.useUSBNetworkLink = !usbmuxOnly
    do { try connection.checkReachable() } catch { fail("\(error)") }
    if transport.isUSB {
        log(connection.snapshot.usbNetworkInterface.map { "Path: USB network link (\($0))" } ?? "Path: usbmuxd")
    }
    if case .usb(let device) = transport, let speed = USBLink.speed(udid: device.udid) {
        log("USB link: \(MobileDiskControl.describe(linkSpeed: speed))")
        if let advice = USBLink.advice(for: speed) { log(advice) }
    }
    return connection
}

func bytes(_ count: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
}

guard let command = arguments.first else {
    print(usage)
    exit(0)
}
arguments.removeFirst()

switch command {
case "devices":
    do {
        let devices = try USBMux.listDevices()
        if devices.isEmpty { print("No devices.") }
        if !devices.contains(where: \.isUSB), USBLink.appleDeviceWithoutData() {
            print("An iPhone or iPad is plugged in but isn't using the cable for data. Unlock it (and trust this Mac).")
        }
        for device in devices {
            let speed = device.isUSB ? USBLink.speed(udid: device.udid).map { "  " + MobileDiskControl.describe(linkSpeed: $0) } ?? "" : ""
            let link = device.isUSB ? USBNetworkLink.interfaces(udid: device.udid).first.map { "  network link \($0)" } ?? "" : ""
            print("\(device.udid)  \(device.connectionType)\(speed)\(link)  (usbmux id \(device.id))")
        }
    } catch {
        fail("\(error)")
    }

case "mount":
    let imageMode = flag("--image")
    let noOpen = flag("--no-open")
    let compactOnEject = flag("--compact-on-eject")
    let size = option("--size")
    let mountPoint = (option("--at") ?? "~/MobileDisk").expandingTildeInPath
    let connection = connectToDevice()
    connection.compactOnEject = compactOnEject
    let imageName = arguments.first ?? "MobileDisk"

    do {
        if imageMode {
            let fileName = DiskImage.fileName(for: imageName)
            if try !connection.listImages().contains(where: { $0.fileName == fileName }) {
                try connection.createImage(named: imageName, size: size ?? "\(defaultImageSizeGB(connection))g")
            }
            let attached = try connection.attachImage(fileName)
            log("Press Ctrl-C to eject.")
            if !noOpen { Mounter.run("/usr/bin/open", [attached.mountPoint]) }
        } else {
            try connection.mountDocuments(at: mountPoint)
            log("Press Ctrl-C to unmount.")
            if !noOpen { Mounter.run("/usr/bin/open", [mountPoint]) }
        }
    } catch {
        connection.disconnect(force: false)
        fail("\(error)")
    }

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let sources = [SIGINT, SIGTERM].map { number in
        let source = DispatchSource.makeSignalSource(signal: number, queue: DispatchQueue(label: "signals"))
        source.setEventHandler {
            log("Ejecting…")
            do {
                try connection.disconnectOrThrow()
                log("Done.")
                exit(0)
            } catch {
                log("\(error) Close it and press Ctrl-C again.")
            }
        }
        source.resume()
        return source
    }
    withExtendedLifetime(sources) {
        while true {
            Thread.sleep(forTimeInterval: 2)
            for event in connection.tick() {
                switch event {
                case .deviceGone:
                    log("The device was disconnected; force-unmounted so the Mac doesn't hang.")
                    exit(1)
                case .documentsUnmounted, .imageEjected:
                    connection.disconnect(force: false)
                    log("Done.")
                    exit(0)
                case .linkSpeedChanged(let speed):
                    if let speed {
                        log("USB link is now \(MobileDiskControl.describe(linkSpeed: speed))")
                        if let advice = USBLink.advice(for: speed) { log(advice) }
                    }
                }
            }
        }
    }

case "browse":
    // The live Wi-Fi discovery the Mac app uses.
    let browser = WiFiBrowser()
    browser.onChange = { services in
        log(services.isEmpty ? "No devices sharing over Wi-Fi." : services.map { "\($0.name) at \($0.host):\($0.port)" }.joined(separator: ", "))
    }
    browser.start()
    log("Looking for MobileDisk over Wi-Fi (Ctrl-C to stop)…")
    let seconds = option("--seconds").flatMap(Double.init)
    if let seconds { DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { exit(0) } }
    dispatchMain()

case "images":
    let connection = connectToDevice()
    do {
        let images = try connection.listImages()
        if images.isEmpty { print("No disk images.") }
        for image in images {
            let maximum = image.maximumBytes.map { " of up to \(bytes($0))" } ?? ""
            print("\(image.name): uses \(bytes(image.usedBytes)) on the device\(maximum)")
        }
    } catch {
        fail("\(error)")
    }

case "image":
    guard arguments.count >= 2, ["create", "compact", "delete"].contains(arguments[0]) else {
        fail("usage: mobiledisk image create|compact|delete <name>")
    }
    let action = arguments[0]
    let name = arguments[1]
    let size = option("--size")
    let connection = connectToDevice()
    do {
        switch action {
        case "create":
            try connection.createImage(named: name, size: size ?? "\(defaultImageSizeGB(connection))g")
        case "compact":
            try connection.compactImage(DiskImage.fileName(for: name))
        default:
            try connection.deleteImage(DiskImage.fileName(for: name))
        }
    } catch {
        fail("\(error)")
    }

case "check":
    let megabytes = option("--mb").flatMap(Int.init) ?? 256
    let port = option("--port").flatMap(UInt16.init) ?? NFSServer.defaultPort
    let viaPort = option("--via").flatMap(UInt16.init)
    let host = option("--host")
    var code = option("--code")
    let usbmuxOnly = flag("--usbmux")
    let wanted = option("--device")
    do {
        let socket: Int32
        if let host {
            // Straight to an address, such as the device's end of its USB network link.
            socket = try TCPConnection.open(host: host, port: port)
        } else if let tcpPort = viaPort {
            // Through a local TCP port (a running mount's USB forwarder, or `serve` on this Mac).
            socket = try TCPConnection.open(host: "127.0.0.1", port: tcpPort)
        } else {
            let devices = try USBMux.listDevices().filter(\.isUSB)
            guard let device = devices.first(where: { wanted == nil || $0.udid == wanted }) else {
                fail("no device connected over USB")
            }
            if !usbmuxOnly, let link = USBNetworkLink.find(device: device, port: port) {
                log("Path: USB network link (\(link.host))")
                code = link.accessCode
                socket = try TCPConnection.open(host: link.host, port: port)
            } else {
                log("Path: usbmuxd")
                socket = try USBMux.connect(deviceID: device.id, port: port)
            }
        }
        let client = NFSClient(socket: socket)
        let root = try client.mount(code.map { "/" + $0 } ?? "/")
        log("MOUNT / OK")
        let folderName = ".mobiledisk-check-\(getpid())"
        let folder = try client.makeDirectory(in: root, name: folderName)
        log("MKDIR OK")
        let file = try client.createFile(in: folder, name: "data.bin")
        log("CREATE OK")
        let chunkSize = 1 << 20
        var generator = SystemRandomNumberGenerator()
        let pattern = (0..<chunkSize).map { _ in UInt8.random(in: 0...255, using: &generator) }
        let chunks = (0..<megabytes).map { index -> [UInt8] in
            var chunk = pattern
            chunk[0] = UInt8(truncatingIfNeeded: index) // make each chunk distinct
            chunk[1] = UInt8(truncatingIfNeeded: index >> 8)
            return chunk
        }
        var start = Date()
        try client.write(file, chunks: chunks)
        var seconds = Date().timeIntervalSince(start)
        log(String(format: "WRITE %d MB in %.2f s: %.1f MB/s (includes COMMIT/fsync)", megabytes, seconds, Double(megabytes) * 1.048576 / seconds))
        start = Date()
        let back = try client.read(file, chunkSize: chunkSize, count: megabytes)
        seconds = Date().timeIntervalSince(start)
        log(String(format: "READ  %d MB in %.2f s: %.1f MB/s", megabytes, seconds, Double(megabytes) * 1.048576 / seconds))
        log(back == chunks ? "Data matches." : "DATA MISMATCH!")
        try client.remove(in: folder, name: "data.bin", isDirectory: false)

        // Small operations: round-trip latency, and where the time goes for small files.
        func time(_ count: Int, _ body: (Int) throws -> Void) rethrows -> Double {
            let start = Date()
            for index in 0..<count { try body(index) }
            return Date().timeIntervalSince(start) / Double(count) * 1000
        }
        let rtt = try time(500) { _ in try client.getAttributes(root) }
        log(String(format: "GETATTR round trip: %.2f ms", rtt))
        let small = Array("small file\n".utf8)
        var files: [[UInt8]] = []
        let create = try time(200) { i in files.append(try client.createFile(in: folder, name: "s\(i)")) }
        let write = try time(200) { i in try client.writeOnce(files[i], small) }
        let commit = try time(200) { i in try client.commit(files[i]) }
        let remove = try time(200) { i in try client.remove(in: folder, name: "s\(i)", isDirectory: false) }
        log(String(format: "Small files, per file: CREATE %.2f ms, WRITE %.2f ms, COMMIT (fsync) %.2f ms, REMOVE %.2f ms", create, write, commit, remove))
        try client.remove(in: root, name: folderName, isDirectory: true)
        log("REMOVE and RMDIR OK")
    } catch {
        fail("\(error)")
    }

case "serve":
    let port = option("--port").flatMap(UInt16.init) ?? NFSServer.defaultPort
    let remote = flag("--remote")
    let code = option("--code")
    guard let folder = arguments.first else { fail("serve needs a folder") }
    if remote, code == nil { fail("--remote needs --code") }
    let configuration = NFSServer.Configuration(
        rootURL: URL(fileURLWithPath: folder.expandingTildeInPath),
        port: port, allowRemoteClients: remote, accessCode: code,
        serviceName: remote ? Host.current().localizedName ?? "Mac" : nil
    )
    let server: NFSServer
    do { server = try NFSServer(configuration: configuration) } catch { fail("can't export \(folder): \(error)") }
    server.logHandler = log
    server.stateHandler = { state in
        switch state {
        case .ready(let port):
            log("Serving \(configuration.rootURL.path) on port \(port)\(remote ? " (remote clients allowed)" : " (local only)")")
            log("Mount with: mkdir -p /tmp/md && mount_nfs -o vers=3,tcp,port=\(port),mountport=\(port),locallocks 127.0.0.1:/ /tmp/md")
        case .failed(let message):
            fail(message)
        default:
            break
        }
    }
    server.start()
    let timer = DispatchSource.makeTimerSource(queue: .main)
    var last = server.statistics.snapshot
    timer.schedule(deadline: .now() + 5, repeating: 5)
    timer.setEventHandler {
        let now = server.statistics.snapshot
        if now != last {
            let read = Double(now.bytesRead - last.bytesRead) / 5 / 1_000_000
            let written = Double(now.bytesWritten - last.bytesWritten) / 5 / 1_000_000
            log(String(format: "connections %d, read %.1f MB/s, written %.1f MB/s", now.activeConnections, read, written))
            last = now
        }
    }
    timer.resume()
    dispatchMain()


default:
    print(usage)
    exit(1)
}

/// The device's free space in whole gigabytes, the default maximum size for a new image.
func defaultImageSizeGB(_ connection: DeviceConnection) -> UInt64 {
    max(connection.freeBytes / 1_000_000_000, 1)
}

extension String {
    var expandingTildeInPath: String { (self as NSString).expandingTildeInPath }
}
