import Foundation

/// A small RPC program next to NFS on the same port, for the Mac tool and the app to talk:
/// the Mac reports what it's doing (link speed, disk image attached), and the app answers with
/// its settings and any request (such as "compact the disk image").
///
/// One procedure, EXCHANGE: the argument is the Mac's status as JSON (opaque), the reply is a
/// status word (0 = OK, 1 = refused) and the app's state as JSON (opaque). The Mac calls it every
/// couple of seconds while it has the disk mounted.
///
/// Clients on the USB link are trusted; Wi-Fi clients must include the access code.
public enum MobileDiskControl {
    public static let program: UInt32 = 0x2000_4D44
    public static let version: UInt32 = 1
    public static let procedureExchange: UInt32 = 1

    public struct MacStatus: Codable, Equatable, Sendable {
        public enum Mode: String, Codable, Sendable { case share, image }

        /// "usb" or "wifi".
        public var connection: String
        /// The USB link speed in bits per second, when connected over USB.
        public var linkSpeed: Int64?
        public var mode: Mode
        /// The sparse bundle attached on the Mac, if any (a file name in Documents).
        public var attachedImage: String?
        /// Something the Mac is doing for the app right now, such as "Compacting…".
        public var activity: String?
        /// The last request the Mac finished, and how it went.
        public var completedRequestID: String?
        public var completedRequestResult: String?
        /// Required for Wi-Fi clients.
        public var accessCode: String?

        public init(connection: String, linkSpeed: Int64? = nil, mode: Mode, attachedImage: String? = nil,
                    activity: String? = nil, completedRequestID: String? = nil,
                    completedRequestResult: String? = nil, accessCode: String? = nil) {
            self.connection = connection
            self.linkSpeed = linkSpeed
            self.mode = mode
            self.attachedImage = attachedImage
            self.activity = activity
            self.completedRequestID = completedRequestID
            self.completedRequestResult = completedRequestResult
            self.accessCode = accessCode
        }
    }

    public struct Request: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case compact }

        public var id: String
        public var kind: Kind
        /// The sparse bundle's file name in Documents.
        public var image: String

        public init(id: String = UUID().uuidString, kind: Kind, image: String) {
            self.id = id
            self.kind = kind
            self.image = image
        }
    }

    public struct AppState: Codable, Equatable, Sendable {
        /// Maximum size for a new disk image, in gigabytes (nil: the device's free space).
        public var newImageSizeGB: Int?
        public var compactOnEject: Bool
        public var request: Request?

        public init(newImageSizeGB: Int? = nil, compactOnEject: Bool = false, request: Request? = nil) {
            self.newImageSizeGB = newImageSizeGB
            self.compactOnEject = compactOnEject
            self.request = request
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
