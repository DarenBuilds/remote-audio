import Foundation
import Network
import Darwin

enum DuplexAddress {
    static let port: UInt16 = 48140

    // Accept only numeric Tailscale IPv4 addresses. No DNS, wildcard listener,
    // routable public host, subnet-router fallback or change to system routing.
    static func isTailnet(_ host: String) -> Bool {
        var ip = in_addr()
        guard !host.utf8.contains(0), inet_pton(AF_INET, host, &ip) == 1 else { return false }
        return UInt32(bigEndian: ip.s_addr) & 0xffc00000 == 0x64400000
    }

    static func localAddresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var results = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor?.pointee {
            cursor = item.ifa_next
            guard let addr = item.ifa_addr, addr.pointee.sa_family == AF_INET,
                  item.ifa_flags & UInt32(IFF_UP) != 0,
                  String(cString: item.ifa_name).hasPrefix("utun") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if isTailnet(ip) { results.insert(ip) }
        }
        return results.sorted()
    }

    static func isPrivatePeer(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint, case let .ipv4(ip) = host else { return false }
        return isTailnet(String(describing: ip).components(separatedBy: "%")[0])
    }

    static func privateListener(_ pairing: Pairing) throws -> NWListener {
        guard localAddresses().contains(pairing.host), pairing.port == port,
              let address = IPv4Address(pairing.host), let port = NWEndpoint.Port(rawValue: pairing.port) else {
            throw MicError.message("请开启 Tailscale，检查配对地址")
        }
        let parameters = try micParameters(pairing)
        parameters.includePeerToPeer = false
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(address), port: port)
        return try NWListener(using: parameters)
    }
}
