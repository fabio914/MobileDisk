#if os(macOS)
import Foundation

extension DiskImage {
    /// Gives space freed inside the image back to the device. The image must not be attached.
    /// Returns hdiutil's summary.
    public static func compact(_ path: String) -> (ok: Bool, summary: String) {
        let result = Mounter.run("/usr/bin/hdiutil", ["compact", path, "-batteryallowed"])
        let lines = result.output.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        let summary = lines.last(where: { $0.localizedCaseInsensitiveContains("reclaimed") }) ?? lines.last ?? ""
        return (result.status == 0, summary.trimmingCharacters(in: .whitespaces))
    }

    /// The file name for an image called `name`: "Projects" → "Projects.sparsebundle".
    public static func fileName(for name: String) -> String {
        name.hasSuffix(".sparsebundle") ? name : name + ".sparsebundle"
    }

    /// Whether `fileName` is a usable image file name (no paths, no AppleDouble files).
    public static func isValidFileName(_ fileName: String) -> Bool {
        fileName.hasSuffix(".sparsebundle") && !fileName.hasPrefix("._") && !fileName.hasPrefix(".")
            && !fileName.contains("/") && fileName.count > ".sparsebundle".count
    }
}

public enum TCPConnection {
    /// A connected TCP socket to an IPv4 address.
    public static func open(host: String, port: UInt16) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr(host)
        address.sin_port = port.bigEndian
        // Don't wait long for a device that has gone away.
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else {
            close(fd)
            throw Mounter.Failure(description: "can't connect to \(host):\(port)")
        }
        return fd
    }
}
#endif
