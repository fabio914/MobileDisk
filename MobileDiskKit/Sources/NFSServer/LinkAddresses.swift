import Foundation

/// This device's IPv6 link-local addresses, which the Mac uses to reach the app over the USB
/// network link (the Ethernet-over-USB interface iOS brings up when plugged into a Mac).
public enum LinkAddresses {
    /// Link-local addresses ("fe80::…", without a scope), skipping interfaces that can't be the
    /// USB link (loopback, tunnels, cellular, peer-to-peer Wi-Fi). Wi-Fi (en0) comes last.
    public static func linkLocalIPv6() -> [String] {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return [] }
        defer { freeifaddrs(addresses) }
        let skipped = ["lo", "utun", "ipsec", "pdp_ip", "awdl", "llw", "gif", "stf", "bridge", "ap", "nan"]
        var found: [(name: String, address: String)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET6),
                  interface.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: interface.ifa_name)
            guard !skipped.contains(where: { name.hasPrefix($0) }) else { continue }
            let isLinkLocal = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                $0.pointee.sin6_addr.__u6_addr.__u6_addr8.0 == 0xfe && $0.pointee.sin6_addr.__u6_addr.__u6_addr8.1 & 0xc0 == 0x80
            }
            guard isLinkLocal else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            var text = String(cString: host)
            if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
            if !found.contains(where: { $0.address == text }) { found.append((name, text)) }
        }
        return found.filter { $0.name != "en0" }.map(\.address) + found.filter { $0.name == "en0" }.map(\.address)
    }
}
