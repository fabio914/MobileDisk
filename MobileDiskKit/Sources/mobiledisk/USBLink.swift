import Foundation
import IOKit

/// The USB link speed of a connected iPhone or iPad, from macOS's USB registry. (iOS gives apps
/// no way to read it, so the Mac reports it to the app.)
enum USBLink {
    /// The link speed in bits per second of the device with this UDID, or nil if it isn't
    /// connected over USB. The USB serial number is the UDID without its dash.
    static func speed(udid: String) -> Int64? {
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

    /// Advice for a slow link, or nil if it's fine.
    static func advice(for speed: Int64) -> String? {
        guard speed <= 480_000_000 else { return nil }
        return """
        The device is connected at USB 2 speed (480 Mb/s, about 35 MB/s at best). With a USB 3 \
        cable, try: unlock the device, unplug and plug it back in, and if it's still slow, turn \
        the plug over at the device end. Hubs, docks and monitor ports can also limit it.
        """
    }
}
