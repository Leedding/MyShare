import Foundation
import Darwin

enum MacDiscovery {
    static func discover(port: UInt16 = WireProtocol.port, expectedPin: String = "",
                         excludePin: String = "", includeLoopback: Bool = false,
                         timeoutSeconds: TimeInterval = 1.8) throws -> String {
        let candidates = try discoverCandidates(
            port: port,
            expectedPin: expectedPin,
            excludePin: excludePin,
            includeLoopback: includeLoopback,
            timeoutSeconds: timeoutSeconds
        )
        guard let first = candidates.first else {
            throw ClientError("没有发现对方设备，请检查局域网或输入 IP", isNetworkDrop: true)
        }
        return first
    }

    static func discoverCandidates(port: UInt16 = WireProtocol.port, expectedPin: String = "",
                                   excludePin: String = "", includeLoopback: Bool = false,
                                   timeoutSeconds: TimeInterval = 1.2) throws -> [String] {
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
        var seen = Set<String>()
        var found = [String]()
        while Date() < deadline {
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(fd, &buf, buf.count, 0, sa, &fromLen)
                }
            }
            if count <= 0 {
                if expectedPin.isEmpty && !found.isEmpty { break }
                continue
            }
            var hostBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddr = from.sin_addr
            guard inet_ntop(AF_INET, &sinAddr, &hostBuf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let ip = String(cString: hostBuf)
            guard WireProtocol.isLocalIPv4(ip) else { continue }
            guard let text = String(bytes: buf.prefix(count), encoding: .utf8),
                  text.hasPrefix(WireProtocol.here + " ") else { continue }
            let replyPin = String(text.dropFirst(WireProtocol.here.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !excludePin.isEmpty && replyPin.caseInsensitiveCompare(excludePin) == .orderedSame {
                continue
            }
            if !expectedPin.isEmpty {
                if replyPin.caseInsensitiveCompare(expectedPin) == .orderedSame {
                    return [ip]
                }
            } else if seen.insert(ip).inserted {
                found.append(ip)
            }
        }
        guard !found.isEmpty else {
            throw ClientError("没有发现对方设备，请检查局域网或输入 IP", isNetworkDrop: true)
        }
        return found
    }

    static func lanAddresses() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(first) }
        var pairs = [(String, String)]()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var hostBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin, &hostBuf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let ip = String(cString: hostBuf)
            guard WireProtocol.isLocalIPv4(ip), !ip.hasPrefix("127.") else { continue }
            let name = String(cString: current.pointee.ifa_name)
            pairs.append((name, ip))
        }
        pairs.sort { a, b in
            let aw = a.0.hasPrefix("en")
            let bw = b.0.hasPrefix("en")
            return aw == bw ? a.0 < b.0 : aw
        }
        var result = [String]()
        for (_, ip) in pairs {
            if !result.contains(ip) { result.append(ip) }
            if result.count >= 3 { break }
        }
        return result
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
