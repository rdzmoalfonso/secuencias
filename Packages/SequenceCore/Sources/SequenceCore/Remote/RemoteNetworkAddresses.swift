import Darwin
import Foundation

/// Descubrimiento de direcciones locales (LAN y loopback) sin tráfico de red ni dependencias externas.
public enum RemoteNetworkAddresses {
    public struct DiscoveredAddresses: Equatable, Sendable {
        public let lanIPv4: [String]
        public let localHostname: String?

        public init(lanIPv4: [String], localHostname: String?) {
            self.lanIPv4 = lanIPv4
            self.localHostname = localHostname
        }
    }

    /// Devuelve direcciones IPv4 activas de red local y el nombre `.local` del equipo.
    public static func discover() -> DiscoveredAddresses {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        var privateWiFiOrEthernet: [String] = []
        var otherLAN: [String] = []

        if getifaddrs(&ifaddrPointer) == 0, let first = ifaddrPointer {
            defer { freeifaddrs(first) }
            var current: UnsafeMutablePointer<ifaddrs>? = first
            while let ptr = current {
                let interface = ptr.pointee
                let flags = Int32(interface.ifa_flags)
                let isUp = (flags & IFF_UP) != 0
                let isRunning = (flags & IFF_RUNNING) != 0
                let isLoopback = (flags & IFF_LOOPBACK) != 0

                if isUp && isRunning && !isLoopback,
                   let addr = interface.ifa_addr,
                   addr.pointee.sa_family == UInt8(AF_INET) {
                    var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let result = getnameinfo(
                        addr,
                        socklen_t(addr.pointee.sa_len),
                        &hostBuffer,
                        socklen_t(hostBuffer.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    if result == 0 {
                        let ip = hostBuffer.withUnsafeBufferPointer { buf -> String in
                            guard let base = buf.baseAddress else { return "" }
                            return String(cString: base)
                        }
                        if !ip.isEmpty && !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") {
                            let ifName = interface.ifa_name.map { String(cString: $0) } ?? ""
                            if ifName.hasPrefix("en") && isRFC1918PrivateIPv4(ip) {
                                if !privateWiFiOrEthernet.contains(ip) {
                                    privateWiFiOrEthernet.append(ip)
                                }
                            } else if !otherLAN.contains(ip) && !privateWiFiOrEthernet.contains(ip) {
                                otherLAN.append(ip)
                            }
                        }
                    }
                }
                current = interface.ifa_next
            }
        }

        let orderedIPv4 = privateWiFiOrEthernet + otherLAN

        var hostBuf = [CChar](repeating: 0, count: 256)
        var localHostname: String?
        if gethostname(&hostBuf, hostBuf.count) == 0 {
            let raw = hostBuf.withUnsafeBufferPointer { buf -> String in
                guard let base = buf.baseAddress else { return "" }
                return String(cString: base)
            }.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty {
                localHostname = raw.lowercased()
            }
        }

        return DiscoveredAddresses(lanIPv4: orderedIPv4, localHostname: localHostname)
    }

    private static func isRFC1918PrivateIPv4(_ ip: String) -> Bool {
        if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") {
            return true
        }
        if ip.hasPrefix("172.") {
            let parts = ip.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        return false
    }
}
