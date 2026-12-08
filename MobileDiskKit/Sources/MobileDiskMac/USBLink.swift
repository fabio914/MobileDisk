#if os(macOS)
import Foundation
import IOKit

/// The USB link speed of a connected iPhone or iPad, from macOS's USB registry. (iOS gives apps
/// no way to read it, so the Mac reports it to the app.)
public enum USBLink {
    /// The link speed in bits per second of the device with this UDID, or nil if it isn't
    /// connected over USB. The USB serial number is the UDID without its dash.
    public static func speed(udid: String) -> Int64? {
        let serial = udid.replacingOccurrences(of: "-", with: "").uppercased()
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            let deviceSerial = IORegistryEntryCreateCFProperty(service, "USB Serial Number" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            guard deviceSerial?.uppercased() == serial else { continue }
            let speed = IORegistryEntryCreateCFProperty(service, "UsbLinkSpeed" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber
            return speed?.int64Value
        }
        return nil
    }

    /// Whether an Apple device that can do USB data (an iPhone or iPad, not a charger) is
    /// plugged into one of this Mac's USB-C ports without any USB data link: what a locked
    /// iPhone does. Read from the ports' USB Power Delivery state. Check it only when usbmuxd
    /// sees no USB device.
    public static func appleDeviceWithoutData() -> Bool {
        var ports: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleTCControllerType10"), &ports) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(ports) }
        while case let port = IOIteratorNext(ports), port != 0 {
            defer { IOObjectRelease(port) }
            guard (property(port, "ConnectionActive") as? Bool) == true else { continue }
            let transports = property(port, "TransportsActive") as? [String] ?? []
            guard !transports.contains("USB2"), !transports.contains("USB3") else { continue }
            if partnerIsAppleDataDevice(port) { return true }
        }
        return false
    }

    /// Looks at the port partner's USB-PD Discover Identity answer (the SOP component): its
    /// ID header VDO has the vendor ID in bits 0-15, and bit 30 set if it can do USB data as a
    /// device. Apple's power adapters don't set it.
    private static func partnerIsAppleDataDevice(_ port: io_object_t) -> Bool {
        var children: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(port, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &children) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(children) }
        while case let child = IOIteratorNext(children), child != 0 {
            defer { IOObjectRelease(child) }
            guard IOObjectConformsTo(child, "IOPortTransportComponentCCUSBPDSOP") != 0,
                  let metadata = property(child, "Metadata") as? [String: Any],
                  (metadata["Vendor ID"] as? NSNumber)?.intValue == 0x05AC,
                  let header = (metadata["VDOs"] as? [Data])?.first, header.count >= 4 else { continue }
            let vdo = header.prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
            if vdo & (1 << 30) != 0 { return true }
        }
        return false
    }

    private static func property(_ entry: io_object_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// Advice for a slow link, or nil if it's fine.
    public static func advice(for speed: Int64) -> String? {
        guard speed <= 480_000_000 else { return nil }
        return """
        The device is connected at USB 2 speed (480 Mb/s, about 35 MB/s at best). With a USB 3 \
        cable, try: unlock the device, unplug and plug it back in, and if it's still slow, turn \
        the plug over at the device end. Hubs, docks and monitor ports can also limit it.
        """
    }
}
#endif
