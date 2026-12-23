import Darwin
import Foundation
import Network

enum LAN {
    static func contains(_ address: in_addr) -> Bool {
        let ip = UInt32(bigEndian: address.s_addr)
        return ip >> 24 == 10 || ip >> 24 == 127 || ip >> 20 == 0xac1 ||
               ip >> 16 == 0xc0a8 || ip >> 16 == 0xa9fe
    }

    static func accepts(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        let v4: IPv4Address?
        switch host {
        case .ipv4(let address): v4 = address
        case .ipv6(let address): v4 = address.asIPv4
        default: v4 = nil
        }
        guard let v4 else { return false }
        return contains(v4.rawValue.withUnsafeBytes { $0.loadUnaligned(as: in_addr.self) })
    }

    static func addresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var output = [(String, String)]()
        var node = first
        while let item = node?.pointee {
            node = item.ifa_next
            guard item.ifa_flags & UInt32(IFF_UP) != 0, item.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let sa = item.ifa_addr, sa.pointee.sa_family == AF_INET else { continue }
            var address = UnsafeRawPointer(sa).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if contains(address), inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count)) != nil {
                output.append((String(cString: item.ifa_name), String(cString: buffer)))
            }
        }
        return output.sorted { a,b in
            let x = a.0.hasPrefix("en"), y = b.0.hasPrefix("en")
            return x == y ? a.0 < b.0 : x
        }.prefix(3).map(\.1)
    }
}

final class Discovery {
    private let source: DispatchSourceRead

    init(port: UInt16, loopback: Bool, pin: String, enabled: @escaping () -> Bool) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw ShareError("无法创建发现服务") }
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = port.bigEndian
        local.sin_addr.s_addr = loopback ? inet_addr("127.0.0.1") : INADDR_ANY
        let result = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd)
            throw ShareError("自动发现不可用，请手动输入 IP")
        }
        let reply = Data("\(Wire.hello) here \(pin)".utf8)
        let query = Array("\(Wire.hello) find".utf8)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "MyShare.discovery"))
        source.setCancelHandler { close(fd) }
        source.setEventHandler {
            var packet = [UInt8](repeating: 0, count: 128)
            var peer = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &packet, 128, 0, $0, &length)
                }
            }
            guard n == query.count, LAN.contains(peer.sin_addr),
                  packet.prefix(n).elementsEqual(query), enabled() else { return }
            _ = withUnsafePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { dest in
                    reply.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, dest, length) }
                }
            }
        }
        source.resume()
    }
    deinit { source.cancel() }
}
