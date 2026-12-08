#if os(macOS)
import Foundation

/// Listens on a local TCP port on the Mac and forwards each connection to a port on the device,
/// over USB through usbmuxd. The Mac's NFS client then mounts 127.0.0.1:<local port>.
public final class PortForwarder {
    public let deviceID: Int
    public let devicePort: UInt16
    public private(set) var localPort: UInt16 = 0
    public var log: (String) -> Void = { print($0) }

    private var listenFD: Int32 = -1

    public init(deviceID: Int, devicePort: UInt16) {
        self.deviceID = deviceID
        self.devicePort = devicePort
    }

    public func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posixError("socket") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0 // any free port
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw posixError("bind")
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &length) }
        }
        localPort = UInt16(bigEndian: address.sin_port)
        listenFD = fd

        Thread.detachNewThread { [self] in acceptLoop() }
    }

    /// Stops accepting connections. Connections already open carry on until they close.
    public func stop() {
        guard listenFD >= 0 else { return }
        let fd = listenFD
        listenFD = -1
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    private func acceptLoop() {
        while true {
            let fd = listenFD
            guard fd >= 0 else { return }
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            var yes: Int32 = 1
            setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            let device: Int32
            do {
                device = try USBMux.connect(deviceID: deviceID, port: devicePort)
            } catch {
                log("Can't reach the device: \(error)")
                close(client)
                continue
            }
            setsockopt(device, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            let pair = SocketPair(a: client, b: device)
            Thread.detachNewThread { pair.pump(from: client, to: device) }
            Thread.detachNewThread { pair.pump(from: device, to: client) }
        }
    }

    private func posixError(_ call: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
            NSLocalizedDescriptionKey: "\(call): \(String(cString: strerror(errno)))",
        ])
    }
}

/// Two sockets joined together. When either direction ends, both sockets are closed.
private final class SocketPair {
    let a: Int32
    let b: Int32
    private let lock = NSLock()
    private var finished = 0

    init(a: Int32, b: Int32) {
        self.a = a
        self.b = b
    }

    func pump(from source: Int32, to destination: Int32) {
        let size = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        loop: while true {
            let n = read(source, buffer, size)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { break }
            var sent = 0
            while sent < n {
                let m = write(destination, buffer + sent, n - sent)
                if m < 0, errno == EINTR { continue }
                if m <= 0 { break loop }
                sent += m
            }
        }
        // Wake the other direction, then close once both are done.
        shutdown(source, SHUT_RDWR)
        shutdown(destination, SHUT_RDWR)
        lock.lock()
        finished += 1
        let done = finished == 2
        lock.unlock()
        if done {
            close(a)
            close(b)
        }
    }
}
#endif
