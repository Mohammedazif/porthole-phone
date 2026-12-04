import Darwin
import Foundation

/// The iPhone answers for its name (Settings › General › About › Name) only on
/// its Wi-Fi network. Connected over Tailscale, the PC sees another address, so
/// the iPhone tells it the Wi-Fi one to ask at.
enum WiFiAddress {
    /// "WIFI <address>\n", or "" without a Wi-Fi IPv4 address.
    static func line() -> String {
        current().map { "WIFI \($0)\n" } ?? ""
    }

    /// The IPv4 address of the Wi-Fi interface (en0).
    static func current() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        for item in sequence(first: interfaces, next: { $0.pointee.ifa_next }) {
            let info = item.pointee
            guard String(cString: info.ifa_name) == "en0", info.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = info.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }
}
