import Foundation
import NFSServer

let usage = """
mobiledisk: use the MobileDisk app on an iPhone, iPad or Vision Pro as a disk on this Mac.

Usage:
  mobiledisk devices
      List iPhones and iPads that usbmuxd can see.

  mobiledisk mount [--device <UDID>] [--at <folder>] [--no-open]
      Mount over USB. Keep this running while you use the disk; Ctrl-C unmounts it.

  mobiledisk mount --image [--size <size>] [--name <volume name>] [--image-file <x.sparsebundle>] ...
      Disk-image mode: keep an APFS disk image (sparse bundle) on the device and attach it as a
      removable disk in /Volumes. Much faster for many small files (projects, git), and it
      behaves exactly like a local disk. The first run creates the image; --size sets its
      maximum (such as 200g; default: the device's free space). Works with --wifi too.

  mobiledisk mount --wifi --code <code> [--host <address>] [--port <port>] [--at <folder>] [--no-open]
      Mount over Wi-Fi. Without --host, finds the app with Bonjour. The code is shown in the app.

  mobiledisk check [--device <UDID>] [--mb <size>]
      Talk NFS straight to the app over USB (no mount): create a folder and a file, write and
      read back <size> MB (default 256) with timings, then clean up.

  mobiledisk serve <folder> [--port <port>] [--remote --code <code>]
      Run the server on this Mac and export <folder>, for testing without a device.

The default mount point is ~/MobileDisk. In disk-image mode the share is mounted, hidden, at
~/.mobiledisk/share and the disk appears in /Volumes.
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
        for device in devices {
            print("\(device.udid)  \(device.connectionType)  (usbmux id \(device.id))")
        }
    } catch {
        fail("\(error)")
    }

case "mount":
    let wifi = flag("--wifi")
    let noOpen = flag("--no-open")
    let imageMode = flag("--image")
    let imageSize = option("--size")
    let volumeName = option("--name") ?? "MobileDisk"
    let imageFile = option("--image-file") ?? DiskImage.defaultName
    let explicitMountPoint = option("--at")
    // In disk-image mode the share only holds the image, so it's mounted out of sight.
    let mountPoint = (explicitMountPoint ?? (imageMode ? "~/.mobiledisk/share" : "~/MobileDisk")).expandingTildeInPath
    let port = option("--port").flatMap(UInt16.init) ?? NFSServer.defaultPort

    if Mounter.isMounted(mountPoint) { fail("something is already mounted at \(mountPoint)") }

    var usbDevice: USBMux.Device?
    let host: String
    let localPort: UInt16
    let exportPath: String

    if wifi {
        guard let code = option("--code") else { fail("--wifi needs --code (shown in the app)") }
        exportPath = "/" + code
        if let explicitHost = option("--host") {
            host = explicitHost
            localPort = port
        } else {
            log("Looking for MobileDisk on the network…")
            let services = WiFiDiscovery.find()
            guard let service = services.first else {
                fail("no MobileDisk found over Wi-Fi. Is the app open with Wi-Fi sharing on, on the same network?")
            }
            log("Found \"\(service.name)\" at \(service.host):\(service.port)")
            host = service.host
            localPort = service.port
        }
    } else {
        let wanted = option("--device")
        let devices: [USBMux.Device]
        do { devices = try USBMux.listDevices().filter(\.isUSB) } catch { fail("\(error)") }
        guard let device = devices.first(where: { wanted == nil || $0.udid == wanted }) else {
            fail(wanted == nil ? "no device connected over USB. Connect it with a cable and trust this Mac."
                               : "device \(wanted!) is not connected over USB")
        }
        usbDevice = device
        // Check that the app is listening before involving the NFS client.
        do {
            let probe = try USBMux.connect(deviceID: device.id, port: port)
            close(probe)
        } catch {
            fail("\(error)")
        }
        let forwarder = PortForwarder(deviceID: device.id, devicePort: port)
        forwarder.log = log
        do { try forwarder.start() } catch { fail("can't start the USB forwarder: \(error)") }
        log("USB: device \(device.udid), port \(port) forwarded to 127.0.0.1:\(forwarder.localPort)")
        host = "127.0.0.1"
        localPort = forwarder.localPort
        exportPath = "/"
        Forwarders.keep(forwarder)
    }

    do {
        try Mounter.mount(host: host, port: localPort, exportPath: exportPath, at: mountPoint, browse: !imageMode)
    } catch {
        fail("\(error)")
    }

    var image: DiskImage.Attached?
    if imageMode {
        log("Share mounted at \(mountPoint).")
        let imagePath = mountPoint + "/" + imageFile
        do {
            if !FileManager.default.fileExists(atPath: imagePath) {
                let size = imageSize ?? DiskImage.defaultSize(forShareAt: mountPoint)
                log("Creating \(imageFile) on the device (up to \(size); it grows as you fill it)…")
                try DiskImage.create(at: imagePath, size: size, volumeName: volumeName)
            }
            log("Attaching the disk image…")
            image = try DiskImage.attach(imagePath)
        } catch {
            _ = Mounter.unmount(mountPoint)
            fail("\(error)")
        }
        log("Disk attached at \(image!.mountPoint) (\(image!.device)). Press Ctrl-C to eject.")
        if !noOpen { Mounter.run("/usr/bin/open", [image!.mountPoint]) }
    } else {
        log("Mounted at \(mountPoint). Press Ctrl-C to unmount.")
        if !noOpen { Mounter.run("/usr/bin/open", [mountPoint]) }
    }

    /// Unmounts and exits. Returns only if the disk is busy and couldn't be ejected.
    func finish(_ reason: String, force: Bool) {
        log(reason)
        if force {
            // The device is gone: drop the share first so the image's pending I/O fails instead
            // of waiting forever, then drop the image.
            if Mounter.isMounted(mountPoint) { _ = Mounter.unmount(mountPoint, force: true) }
            if let image { DiskImage.detach(image.device, force: true) }
            log("Force-unmounted. Data the Mac hadn't written yet may be lost.")
            exit(1)
        }
        // Normal order: eject the image (which writes out everything), then the share.
        if let image, DiskImage.isAttached(image) {
            if DiskImage.detach(image.device, force: false) {
                log("Ejected \(image.mountPoint).")
            } else {
                log("Couldn't eject \(image.mountPoint): something is still using it. Close it and press Ctrl-C again, or eject it in Finder.")
                return
            }
        }
        if Mounter.isMounted(mountPoint) {
            if Mounter.unmount(mountPoint) || Mounter.unmount(mountPoint, force: true) {
                log("Unmounted.")
            } else {
                log("Couldn't unmount \(mountPoint); something may still be using it. Try: diskutil unmount force \(mountPoint)")
            }
        }
        exit(0)
    }

    func monitor() -> Never {
        while true {
            Thread.sleep(forTimeInterval: 2)
            if let image, !DiskImage.isAttached(image) {
                finish("The disk was ejected; unmounting the share.", force: false)
            }
            if !Mounter.isMounted(mountPoint) {
                if let image { DiskImage.detach(image.device, force: true) }
                log("The share was unmounted (ejected in Finder?).")
                exit(0)
            }
            if let usbDevice {
                let stillThere = (try? USBMux.listDevices().contains { $0.id == usbDevice.id }) ?? true
                if !stillThere {
                    finish("The device was disconnected; force-unmounting so the Mac doesn't hang.", force: true)
                }
            }
        }
    }

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let signalQueue = DispatchQueue(label: "signals")
    let sources = [SIGINT, SIGTERM].map { number in
        let source = DispatchSource.makeSignalSource(signal: number, queue: signalQueue)
        source.setEventHandler { finish("Unmounting…", force: false) }
        source.resume()
        return source
    }
    withExtendedLifetime(sources) { monitor() }

case "check":
    let megabytes = option("--mb").flatMap(Int.init) ?? 256
    let port = option("--port").flatMap(UInt16.init) ?? NFSServer.defaultPort
    let viaPort = option("--via").flatMap(UInt16.init)
    let wanted = option("--device")
    let devices: [USBMux.Device]
    do { devices = try USBMux.listDevices().filter(\.isUSB) } catch { fail("\(error)") }
    guard let device = devices.first(where: { wanted == nil || $0.udid == wanted }) else {
        fail("no device connected over USB")
    }
    do {
        let socket: Int32
        if let tcpPort = viaPort {
            // Through a local TCP port (such as a running mount's USB forwarder).
            socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = tcpPort.bigEndian
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard result == 0 else { fail("can't connect to 127.0.0.1:\(tcpPort)") }
        } else {
            socket = try USBMux.connect(deviceID: device.id, port: port)
        }
        let client = NFSClient(socket: socket)
        let root = try client.mount("/")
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

enum Forwarders {
    static var all: [PortForwarder] = []
    static func keep(_ forwarder: PortForwarder) { all.append(forwarder) }
}

extension String {
    var expandingTildeInPath: String { (self as NSString).expandingTildeInPath }
}
