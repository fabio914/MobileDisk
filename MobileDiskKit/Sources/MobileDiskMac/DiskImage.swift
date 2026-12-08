#if os(macOS)
import Foundation

/// The optional disk-image mode: an APFS sparse bundle stored on the device's share, attached on
/// the Mac as an ordinary removable disk.
///
/// The Mac's own APFS then handles files, folders, metadata and caching locally; only the image's
/// 8 MB band files cross the link. Small-file work (Xcode, git, node_modules) stays fast, and
/// extended attributes, Spotlight and file watching behave as on a local disk. On the device,
/// the image is a folder of band files, not individual files.
public enum DiskImage {
    public static let defaultName = "MobileDisk.sparsebundle"

    public struct Attached: Sendable, Equatable {
        /// The whole-disk device, such as /dev/disk8.
        public let device: String
        /// Where the volume is mounted, such as /Volumes/MobileDisk.
        public let mountPoint: String
    }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    /// Creates an empty APFS sparse bundle. `size` is its maximum size, in hdiutil's format
    /// (such as "200g"); it only takes space on the device as it fills.
    public static func create(at path: String, size: String, volumeName: String) throws {
        let result = Mounter.run("/usr/bin/hdiutil", [
            "create", "-type", "SPARSEBUNDLE", "-fs", "APFS", "-size", size,
            "-volname", volumeName, path,
        ])
        guard result.status == 0 else {
            throw Failure(description: "hdiutil create failed: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    public static func attach(_ path: String) throws -> Attached {
        // -noverify: checksumming the whole image over the link would take a long time.
        let result = Mounter.run("/usr/bin/hdiutil", ["attach", "-plist", "-noverify", path])
        guard result.status == 0,
              let start = result.output.range(of: "<?xml"),
              let data = String(result.output[start.lowerBound...]).data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else {
            throw Failure(description: "hdiutil attach failed: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        let devices = entities.compactMap { $0["dev-entry"] as? String }
        guard let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first,
              let whole = devices.min(by: { $0.count < $1.count }) else {
            throw Failure(description: "hdiutil attached the image but no volume was mounted")
        }
        return Attached(device: whole, mountPoint: mountPoint)
    }

    @discardableResult
    public static func detach(_ device: String, force: Bool) -> Bool {
        Mounter.run("/usr/bin/hdiutil", ["detach", device] + (force ? ["-force"] : [])).status == 0
    }

    /// Whether the image's volume is still mounted where it was.
    public static func isAttached(_ attached: Attached) -> Bool {
        Mounter.mountedFileSystemType(at: attached.mountPoint) != nil
    }

    /// A default maximum size: what's free on the device now, rounded down to whole gigabytes.
    public static func defaultSize(forShareAt path: String) -> String {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return "100g" }
        let available = UInt64(fs.f_bavail) * UInt64(fs.f_bsize)
        return "\(max(available / 1_000_000_000, 1))g"
    }
}
#endif
