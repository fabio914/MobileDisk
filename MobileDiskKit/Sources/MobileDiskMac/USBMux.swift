#if os(macOS)
import Foundation

/// A client for usbmuxd, the Mac daemon that talks to iPhones and iPads over USB. It can open a
/// TCP connection to a port on the device, carried over the cable. Xcode, iproxy and PeerTalk use
/// the same mechanism.
///
/// Messages are a 16-byte little-endian header (length, version 1, type 8 = plist, tag) followed
/// by an XML property list.
public enum USBMux {
    public static let socketPath = "/var/run/usbmuxd"

    public struct Device: Sendable {
        public let id: Int
        public let udid: String
        public let connectionType: String
        public let productID: Int?

        public var isUSB: Bool { connectionType == "USB" }
    }

    public enum Failure: Error, CustomStringConvertible {
        case socket(String)
        case protocolError(String)
        case connectRefused(port: UInt16)
        case result(Int)

        public var description: String {
            switch self {
            case .socket(let message): return "usbmuxd: \(message)"
            case .protocolError(let message): return "usbmuxd protocol error: \(message)"
            case .connectRefused(let port):
                return "the device refused a connection on port \(port). Is MobileDisk open, in the foreground, with sharing on?"
            case .result(let code): return "usbmuxd returned error \(code)"
            }
        }
    }

    public static func listDevices() throws -> [Device] {
        let fd = try openSocket()
        defer { close(fd) }
        try send(fd, ["MessageType": "ListDevices"], tag: 1)
        let reply = try receive(fd)
        guard let list = reply["DeviceList"] as? [[String: Any]] else {
            throw Failure.protocolError("no DeviceList in reply")
        }
        return list.compactMap { entry in
            guard let properties = entry["Properties"] as? [String: Any],
                  let id = (properties["DeviceID"] as? Int) ?? (entry["DeviceID"] as? Int) else { return nil }
            return Device(
                id: id,
                udid: properties["SerialNumber"] as? String ?? "?",
                connectionType: properties["ConnectionType"] as? String ?? "?",
                productID: properties["ProductID"] as? Int
            )
        }
    }

    /// Opens a connection to `port` on the device. The returned socket carries raw TCP data.
    public static func connect(deviceID: Int, port: UInt16) throws -> Int32 {
        let fd = try openSocket()
        do {
            try send(fd, [
                "MessageType": "Connect",
                "DeviceID": deviceID,
                "PortNumber": Int(port.bigEndian), // network byte order
            ], tag: 2)
            let reply = try receive(fd)
            let number = reply["Number"] as? Int ?? -1
            switch number {
            case 0: return fd
            case 3: throw Failure.connectRefused(port: port)
            default: throw Failure.result(number)
            }
        } catch {
            close(fd)
            throw error
        }
    }

    // MARK: - Wire format

    private static func openSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.socket(String(cString: strerror(errno))) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            let bytes = Array(socketPath.utf8)
            buffer.copyBytes(from: bytes.prefix(buffer.count - 1))
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw Failure.socket("can't connect to \(socketPath): \(message)")
        }
        return fd
    }

    private static func send(_ fd: Int32, _ message: [String: Any], tag: UInt32) throws {
        var dictionary = message
        dictionary["ClientVersionString"] = "mobiledisk"
        dictionary["ProgName"] = "mobiledisk"
        let body = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
        var packet = Data()
        for value in [UInt32(16 + body.count), 1, 8, tag] {
            withUnsafeBytes(of: value.littleEndian) { packet.append(contentsOf: $0) }
        }
        packet.append(body)
        try writeAll(fd, packet)
    }

    private static func receive(_ fd: Int32) throws -> [String: Any] {
        let header = try readExactly(fd, 16)
        let length = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        guard length >= 16, length < 1 << 24 else { throw Failure.protocolError("bad length \(length)") }
        let body = try readExactly(fd, Int(length) - 16)
        guard let plist = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any] else {
            throw Failure.protocolError("reply is not a dictionary")
        }
        return plist
    }

    private static func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
        var data = Data(count: count)
        var total = 0
        while total < count {
            let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + total, count - total) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw Failure.socket("connection closed") }
            total += n
        }
        return data
    }

    private static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            var total = 0
            while total < buffer.count {
                let n = write(fd, buffer.baseAddress! + total, buffer.count - total)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw Failure.socket(String(cString: strerror(errno))) }
                total += n
            }
        }
    }
}
#endif
