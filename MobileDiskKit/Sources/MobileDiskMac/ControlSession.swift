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
    /// A connected TCP socket to a numeric IPv4 or IPv6 address (scoped link-local addresses
    /// such as `fe80::1%en9` work).
    public static func open(host: String, port: UInt16) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let address = info else {
            throw Mounter.Failure(description: "bad address \(host)")
        }
        defer { freeaddrinfo(info) }
        let fd = Darwin.socket(address.pointee.ai_family, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Mounter.Failure(description: "can't create a socket") }
        // Don't wait long for a device that has gone away.
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard Darwin.connect(fd, address.pointee.ai_addr, address.pointee.ai_addrlen) == 0 else {
            close(fd)
            throw Mounter.Failure(description: "can't connect to \(host) port \(port)")
        }
        return fd
    }
}
#endif
