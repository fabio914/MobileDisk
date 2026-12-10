import Foundation

/// A small RPC program next to NFS on the same port, for the Mac and the app to talk: the Mac
/// reports what it's doing (link speed, disk image attached), and the app answers with a little
/// about itself (its name).
///
/// One procedure, EXCHANGE: the argument is the Mac's status as JSON (opaque), the reply is a
/// status word (0 = OK, 1 = refused) and the app's state as JSON (opaque). The Mac calls it every
/// couple of seconds while it's connected.
///
/// Clients on the device itself (USB through usbmuxd) are trusted; others (the USB network link,
/// Wi-Fi) must include the access code.
public enum MobileDiskControl {
    public static let program: UInt32 = 0x2000_4D44
    public static let version: UInt32 = 1
    public static let procedureExchange: UInt32 = 1

    public struct MacStatus: Codable, Equatable, Sendable {
        /// "usb" or "wifi".
        public var connection: String
        /// The USB link speed in bits per second, when connected over USB.
        public var linkSpeed: Int64?
        /// Whether the Documents folder is mounted in Finder.
        public var documentsMounted: Bool?
        /// The sparse bundle attached on the Mac, if any (a file name in Documents).
        public var attachedImage: String?
        /// Something the Mac is doing right now, such as "Compacting…".
        public var activity: String?
        /// Required for Wi-Fi clients.
        public var accessCode: String?

        public init(connection: String, linkSpeed: Int64? = nil, documentsMounted: Bool? = nil,
                    attachedImage: String? = nil, activity: String? = nil, accessCode: String? = nil) {
            self.connection = connection
            self.linkSpeed = linkSpeed
            self.documentsMounted = documentsMounted
            self.attachedImage = attachedImage
            self.activity = activity
            self.accessCode = accessCode
        }
    }

    public struct AppState: Codable, Equatable, Sendable {
        /// The device's name, for the Mac to show.
        public var deviceName: String?
        /// For the Mac to use the USB network link instead of usbmuxd: the access code that
        /// connection needs, and the device's IPv6 link-local addresses (without a scope). Only
        /// sent to clients on the device itself (usbmuxd delivers USB connections there).
        public var accessCode: String?
        public var linkAddresses: [String]?

        public init(deviceName: String? = nil, accessCode: String? = nil, linkAddresses: [String]? = nil) {
            self.deviceName = deviceName
            self.accessCode = accessCode
            self.linkAddresses = linkAddresses
        }
    }

    /// A readable name for a USB link speed: "USB 3 · 10 Gb/s".
    public static func describe(linkSpeed: Int64) -> String {
        let generation = linkSpeed <= 12_000_000 ? "USB 1" : linkSpeed <= 480_000_000 ? "USB 2" : linkSpeed <= 20_000_000_000 ? "USB 3" : "USB4"
        let rate = linkSpeed >= 1_000_000_000
            ? String(format: "%g Gb/s", Double(linkSpeed) / 1_000_000_000)
            : String(format: "%g Mb/s", Double(linkSpeed) / 1_000_000)
        return "\(generation) · \(rate)"
    }
}
