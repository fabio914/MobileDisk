#if os(macOS)
import Foundation
import Network

/// Mounts and unmounts the disk with the Mac's built-in NFS client.
public enum Mounter {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        public init(description: String) { self.description = description }
    }

    /// `browse: false` hides the mount from Finder (used when it only holds the disk image).
    public static func mount(host: String, port: UInt16, exportPath: String, at mountPoint: String, browse: Bool = true) throws {
        try FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
        let options = ([
            "vers=3", "tcp", "port=\(port)", "mountport=\(port)",
            // File locks are kept on the Mac (the server has no lock manager).
            "locallocks",
            "rsize=1048576", "wsize=1048576", "dsize=65536", "readahead=128",
            // Operations can be interrupted (Ctrl-C) if the device goes away.
            "intr",
        ] + (browse ? [] : ["nobrowse"])).joined(separator: ",")
        let server = host.contains(":") ? "[\(host)]" : host // IPv6
        let result = run("/sbin/mount_nfs", ["-o", options, "\(server):\(exportPath)", mountPoint])
        guard result.status == 0 else {
            throw Failure(description: "mount_nfs failed (\(result.status)): \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    /// Unmounts with diskutil, which (unlike umount) works for the user who mounted it.
    public static func unmount(_ mountPoint: String, force: Bool = false) -> Bool {
        run("/usr/sbin/diskutil", ["unmount"] + (force ? ["force"] : []) + [mountPoint]).status == 0
    }

    /// Whether an NFS file system is mounted exactly at `mountPoint`.
    public static func isMounted(_ mountPoint: String) -> Bool {
        mountedFileSystemType(at: mountPoint) == "nfs"
    }

    /// The type of the file system mounted exactly at `mountPoint` ("nfs", "apfs"…), or nil if
    /// nothing is mounted there.
    public static func mountedFileSystemType(at mountPoint: String) -> String? {
        var fs = statfs()
        guard statfs(mountPoint, &fs) == 0 else { return nil }
        let onName = withUnsafeBytes(of: fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let typeName = withUnsafeBytes(of: fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let resolved = URL(fileURLWithPath: mountPoint).resolvingSymlinksInPath().path
        return onName == mountPoint || onName == resolved ? typeName : nil
    }

    @discardableResult
    public static func run(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, "\(error)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

/// Finds MobileDisk apps on the local network (Wi-Fi) with Bonjour.
public enum WiFiDiscovery {
    public struct Service: Sendable, Equatable {
        public let name: String
        public let host: String
        public let port: UInt16

        public init(name: String, host: String, port: UInt16) {
            self.name = name
            self.host = host
            self.port = port
        }
    }

    /// Browses for `timeout` seconds and resolves each service to an IPv4 address and port.
    public static func find(timeout: TimeInterval = 3) -> [Service] {
        let queue = DispatchQueue(label: "discovery")
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjour(type: "_mobiledisk._tcp", domain: nil), using: parameters)
        let lock = NSLock()
        var services: [Service] = []
        var connections: [NWConnection] = []
        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                guard case .service(let name, _, _, _) = result.endpoint else { continue }
                let tcp = NWParameters.tcp
                if let ip = tcp.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
                    ip.version = .v4
                }
                let connection = NWConnection(to: result.endpoint, using: tcp)
                connection.stateUpdateHandler = { state in
                    guard case .ready = state else { return }
                    if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                        var address = "\(host)"
                        if let percent = address.firstIndex(of: "%") { address = String(address[..<percent]) }
                        lock.lock()
                        if !services.contains(where: { $0.name == name }) {
                            services.append(Service(name: name, host: address, port: port.rawValue))
                        }
                        lock.unlock()
                    }
                    connection.cancel()
                }
                lock.lock()
                connections.append(connection)
                lock.unlock()
                connection.start(queue: queue)
            }
        }
        browser.start(queue: queue)
        Thread.sleep(forTimeInterval: timeout)
        browser.cancel()
        lock.lock()
        defer { lock.unlock() }
        connections.forEach { $0.cancel() }
        return services
    }
}
#endif
