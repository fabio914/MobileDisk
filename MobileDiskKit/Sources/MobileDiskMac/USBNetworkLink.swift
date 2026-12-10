#if os(macOS)
import Foundation
import IOKit
import NFSServer

/// The USB network link: a plugged-in iPhone or iPad also brings up an Ethernet-over-USB (NCM)
/// interface to the Mac. Talking to the app over it skips usbmuxd, which carries every byte
/// in user space and limits throughput.
///
/// The app accepts connections on that link with its access code. The Mac learns the code,
/// and the device's link-local addresses, over usbmuxd (a trusted connection), then connects
/// to `<address>%<interface>`.
public enum USBNetworkLink {
    public struct Endpoint: Sendable, Equatable {
        /// A scoped link-local address, such as "fe80::1c:2d%en9".
        public let host: String
        public let interface: String
        public let accessCode: String
    }

    /// The Mac's network interfaces (BSD names) that belong to the USB device with this UDID.
    /// Skips the restricted interface Xcode's device tunnel uses (anri…).
    public static func interfaces(udid: String) -> [String] {
        let serial = udid.replacingOccurrences(of: "-", with: "").uppercased()
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOEthernetInterface"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var names: [String] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let name = property(service, "BSD Name") as? String, !name.hasPrefix("anri"),
                  usbSerial(above: service)?.uppercased() == serial else { continue }
            names.append(name)
        }
        return names.sorted()
    }

    /// The serial number of the USB device an interface hangs off, if any.
    private static func usbSerial(above service: io_object_t) -> String? {
        var entry = service
        IOObjectRetain(entry)
        defer { IOObjectRelease(entry) }
        for _ in 0..<12 {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
            IOObjectRelease(entry)
            entry = parent
            if IOObjectConformsTo(entry, "IOUSBHostDevice") != 0 {
                return property(entry, "USB Serial Number") as? String
            }
        }
        return nil
    }

    private static func property(_ entry: io_object_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// Asks the app over usbmuxd for its access code and addresses, then finds one that answers
    /// on the device's USB network interface. Nil if there's no such link (or an older app).
    public static func find(device: USBMux.Device, port: UInt16 = NFSServer.defaultPort,
                            status: MobileDiskControl.MacStatus = .init(connection: "usb")) -> Endpoint? {
        let interfaces = interfaces(udid: device.udid)
        guard !interfaces.isEmpty,
              let socket = try? USBMux.connect(deviceID: device.id, port: port) else { return nil }
        let client = NFSClient(socket: socket)
        guard (try? client.mount("/")) != nil,
              let state = try? client.exchange(status),
              let code = state.accessCode, !code.isEmpty,
              let addresses = state.linkAddresses, !addresses.isEmpty else { return nil }
        for interface in interfaces {
            for address in addresses {
                let host = "\(address)%\(interface)"
                if let fd = try? TCPConnection.open(host: host, port: port, timeout: 1) {
                    close(fd)
                    return Endpoint(host: host, interface: interface, accessCode: code)
                }
            }
        }
        return nil
    }
}
#endif
