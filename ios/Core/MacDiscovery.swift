import Foundation
import Darwin

enum MacDiscovery {
    static func discover(port: UInt16 = WireProtocol.port, expectedPin: String = "",
                         includeLoopback: Bool = false, timeoutSeconds: TimeInterval = 1.8) throws -> String {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw ClientError("无法创建局域网发现套接字", isNetworkDrop: true) }
        defer { close(fd) }

        var broadcast: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 350_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let targets = broadcastTargets(includeLoopback: includeLoopback)
        let payload = Array(WireProtocol.find.utf8)
        for ip in targets {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            if inet_pton(AF_INET, ip, &addr.sin_addr) == 1 {
                withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        _ = sendto(fd, payload, payload.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var buf = [UInt8](repeating: 0, count: 256)
        while Date() < deadline {
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(fd, &buf, buf.count, 0, sa, &fromLen)
                }
            }
            if count <= 0 { continue }
            var hostBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddr = from.sin_addr
            guard inet_ntop(AF_INET, &sinAddr, &hostBuf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let ip = String(cString: hostBuf)
            guard WireProtocol.isLocalIPv4(ip) else { continue }
            if let text = String(bytes: buf.prefix(count), encoding: .utf8),
               text.hasPrefix(WireProtocol.here + " ") {
                if expectedPin.isEmpty || text == WireProtocol.here + " " + expectedPin {
                    return ip
                }
            }
        }
        throw ClientError("没有发现 Mac，请检查局域网或输入 IP", isNetworkDrop: true)
    }

    private static func broadcastTargets(includeLoopback: Bool) -> [String] {
        var seen = Set<String>()
        var result = [String]()
        func add(_ ip: String) {
            if seen.insert(ip).inserted { result.append(ip) }
        }
        if includeLoopback { add("127.0.0.1") }
        add("255.255.255.255")

        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  let broad = current.pointee.ifa_dstaddr, broad.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var hostBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard inet_ntop(AF_INET, &sin, &hostBuf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let localIP = String(cString: hostBuf)
            guard WireProtocol.isLocalIPv4(localIP) else { continue }

            var bBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var bSin = broad.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if inet_ntop(AF_INET, &bSin, &bBuf, socklen_t(INET_ADDRSTRLEN)) != nil {
                add(String(cString: bBuf))
            }
        }
        return result
    }
}
