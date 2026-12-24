import Foundation
import Network
import Security
import CryptoKit

extension NSLock {
    @discardableResult
    func synced<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

enum WireProtocol {
    static let port: UInt16 = 45839
    static let hello = "MyShare/1"
    static let find = "MyShare/1 find"
    static let here = "MyShare/1 here"
    static let pair: UInt8 = 1
    static let watch: UInt8 = 2
    static let upload: UInt8 = 3
    static let file: UInt8 = 4
    static let ping: UInt8 = 5
    static let ok: UInt8 = 6
    static let denied: UInt8 = 7
    static let error: UInt8 = 8
    static let watchBatch: UInt8 = 9
    static let uploadBatch: UInt8 = 10
    static let watchV2: UInt8 = 11
    static let uploadText: UInt8 = 12
    static let text: UInt8 = 13
    static let block = 65536
    static let maxTextBytes = 1_048_576
    static let minFreeSpaceBytes: Int64 = 1_073_741_824 // 1 GiB

    static func hasEnoughSpace(availableBytes: Int64, requiredBytes: Int64,
                               reserveBytes: Int64 = minFreeSpaceBytes) -> Bool {
        guard availableBytes >= reserveBytes else { return false }
        let needed = max(Int64(0), requiredBytes)
        return (availableBytes - reserveBytes) >= needed
    }

    static func availableSpace(at folder: URL) -> Int64? {
        if let vals = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = vals.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let vals = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let regular = vals.volumeAvailableCapacity {
            return Int64(regular)
        }
        return nil
    }

    static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02X", $0) }.joined()
    }

    static func pairCode(pin: String, nonce: String) -> String {
        let p = Array(pin)
        guard p.count >= 12 else { return pin + "  ·  " + nonce }
        return "\(String(p[0..<4])) \(String(p[4..<8])) \(String(p[8..<12]))  ·  \(nonce)"
    }

    static func isHex(_ value: String, length: Int) -> Bool {
        guard value.utf8.count == length else { return false }
        return value.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 70)
        }
    }

    static func isLocalIPv4(_ host: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, host, &addr) == 1 else { return false }
        let ip = UInt32(bigEndian: addr.s_addr)
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF
        if a == 127 { return true }
        if a == 10 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        if a == 169 && b == 254 { return true }
        return false
    }

    static func validateAddress(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ClientError("请输入局域网 IPv4 地址") }
        guard isLocalIPv4(trimmed) else { throw ClientError("请输入同一局域网内的 IPv4 地址") }
        return trimmed
    }

    static func safeName(_ raw: String) -> String {
        let blocked = CharacterSet.controlCharacters.union(
            CharacterSet(charactersIn: "/\\:*?\"<>|\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}")
        )
        var name = raw.components(separatedBy: blocked).joined(separator: "_").trimmingCharacters(in: .whitespaces)
        name = String(name.drop(while: { $0 == "." || $0 == " " }))
        if name.isEmpty { return "file" }
        if name.utf8.count <= 200 { return name }
        let ext = (name as NSString).pathExtension
        return String(name.unicodeScalars.prefix(32)) + (ext.isEmpty || ext.utf16.count > 15 ? "" : "." + ext)
    }

    // Java DataOutputStream.writeUTF modified UTF-8 encoding (matches Mac & Android byte-for-byte)
    static func encodeUTF(_ value: String) throws -> Data {
        var bytes = Data([0, 0])
        for u in value.utf16 {
            if u >= 1 && u < 128 {
                bytes.append(UInt8(u))
            } else if u < 2048 {
                bytes.append(UInt8(192 | (u >> 6)))
                bytes.append(UInt8(128 | (u & 63)))
            } else {
                bytes.append(UInt8(224 | (u >> 12)))
                bytes.append(UInt8(128 | ((u >> 6) & 63)))
                bytes.append(UInt8(128 | (u & 63)))
            }
        }
        guard let n = UInt16(exactly: bytes.count - 2) else { throw ClientError("名称过长") }
        bytes[0] = UInt8(n >> 8)
        bytes[1] = UInt8(n & 255)
        return bytes
    }

    static func decodeUTF(_ bytes: Data) throws -> String {
        var it = bytes.makeIterator()
        func continuation() throws -> UInt16 {
            guard let b = it.next(), (b & 192) == 128 else { throw ClientError("文件名编码错误") }
            return UInt16(b & 63)
        }
        var units = [UInt16]()
        while let b = it.next() {
            switch b {
            case 0...127: units.append(UInt16(b))
            case 192...223: units.append(try (UInt16(b & 31) << 6) | continuation())
            case 224...239:
                let high = UInt16(b & 15) << 12
                units.append(try high | (continuation() << 6) | continuation())
            default: throw ClientError("文件名编码错误")
            }
        }
        return String(decoding: units, as: UTF16.self)
    }
}

struct ClientError: LocalizedError {
    let errorDescription: String?
    let isNetworkDrop: Bool
    init(_ message: String, isNetworkDrop: Bool = false) {
        self.errorDescription = message
        self.isNetworkDrop = isNetworkDrop
    }
}

struct WireBatch: Equatable {
    let index: Int32
    let count: Int32
    let offset: Int64
    let total: Int64

    static let single = WireBatch(index: 1, count: 1, offset: 0, total: -1)

    func write(to data: inout Data) {
        data.appendBE(index)
        data.appendBE(count)
        data.appendBE(offset)
        data.appendBE(total)
    }

    static func read(from channel: WireClient) throws -> WireBatch {
        let index: Int32 = try channel.readNumber()
        let count: Int32 = try channel.readNumber()
        let offset: Int64 = try channel.readNumber()
        let total: Int64 = try channel.readNumber()
        guard count > 0, index >= 1, index <= count, offset >= 0, total >= -1 else {
            throw ClientError("批次进度信息无效")
        }
        return WireBatch(index: index, count: count, offset: offset, total: total)
    }
}

private extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ number: T) {
        Swift.withUnsafeBytes(of: number.bigEndian) { append(contentsOf: $0) }
    }
}

protocol WireProgressDelegate: AnyObject {
    func started(name: String, size: Int64)
    func update(bytes: Int64, size: Int64)
    func finishing(bytes: Int64, size: Int64)
}

final class WireClient {
    let connection: NWConnection
    let pin: String
    var mode: UInt8
    var timeout: Int = 15
    private var buffered = Data()
    private let ioQueue = DispatchQueue(label: "cn.myshare.ios.wire", qos: .userInitiated)
    private let stateLock = NSLock()
    private var closed = false

    private init(connection: NWConnection, pin: String, mode: UInt8) {
        self.connection = connection
        self.pin = pin
        self.mode = mode
    }

    static func accepted(_ connection: NWConnection, pin: String) -> WireClient {
        WireClient(connection: connection, pin: pin, mode: 0)
    }

    static func connect(host: String, port: UInt16 = WireProtocol.port,
                        expectedPin: String?, mode: UInt8, token: String?) throws -> WireClient {
        let validHost = try WireProtocol.validateAddress(host)
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)

        let verifyQueue = DispatchQueue(label: "cn.myshare.ios.tlsverify", qos: .userInitiated)
        let pinBox = PinCapture()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, completion in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                  let leaf = chain.first else {
                pinBox.setError(ClientError("无法获取 Mac 证书"))
                completion(false)
                return
            }
            let der = SecCertificateCopyData(leaf) as Data
            let digest = WireProtocol.hex(SHA256.hash(data: der))
            pinBox.setPin(digest)
            if let expectedPin, !expectedPin.isEmpty {
                let matched = digest.caseInsensitiveCompare(expectedPin) == .orderedSame
                if !matched {
                    pinBox.setError(ClientError("无法验证 Mac，请检查地址和配对"))
                }
                completion(matched)
            } else {
                completion(true)
            }
        }, verifyQueue)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        let params = NWParameters(tls: tls, tcp: tcp)
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(validHost),
                                           port: NWEndpoint.Port(rawValue: port)!)
        let connection = NWConnection(to: endpoint, using: params)

        let readyGate = DispatchSemaphore(value: 0)
        let connState = ConnResultBox()
        let queue = DispatchQueue(label: "cn.myshare.ios.conn", qos: .userInitiated)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if connState.complete(.success(())) { readyGate.signal() }
            case .failed(let error):
                if connState.complete(.failure(error)) { readyGate.signal() }
            case .waiting(let error):
                if case .posix(let code) = error, code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH {
                    if connState.complete(.failure(error)) { readyGate.signal() }
                }
            case .cancelled:
                if connState.complete(.failure(ClientError("连接已取消", isNetworkDrop: true))) { readyGate.signal() }
            default:
                break
            }
        }
        connection.start(queue: queue)
        let waited = readyGate.wait(timeout: .now() + .seconds(8))
        connection.stateUpdateHandler = nil
        if waited != .success {
            connection.forceCancel()
            throw ClientError("连接超时，请检查两端网络", isNetworkDrop: true)
        }
        do {
            try connState.get()
        } catch {
            connection.forceCancel()
            if let verifyErr = pinBox.error { throw verifyErr }
            throw Self.mapError(error)
        }
        guard let capturedPin = pinBox.pin else {
            connection.forceCancel()
            throw ClientError("无法验证 Mac 证书")
        }

        let client = WireClient(connection: connection, pin: capturedPin, mode: mode)
        do {
            client.timeout = 15
            var header = try WireProtocol.encodeUTF(WireProtocol.hello)
            header.append(mode)
            if mode != WireProtocol.pair {
                guard let token, !token.isEmpty else { throw ClientError("缺少配对令牌") }
                header += try WireProtocol.encodeUTF(token)
            }
            try client.send(header)
            let answer: UInt8 = try client.readNumber()
            if answer == WireProtocol.ok {
                client.timeout = (mode == WireProtocol.watch || mode == WireProtocol.watchBatch || mode == WireProtocol.watchV2) ? 35 : 60
                return client
            }
            if answer == WireProtocol.denied {
                client.close()
                if mode == WireProtocol.pair {
                    throw ClientError("请先在对方设备上点击「允许配对」或「添加设备」")
                }
                throw ClientError("未获授权，请检查两端配对状态")
            }
            client.close()
            if mode == WireProtocol.watchV2 {
                return try connect(host: host, port: port, expectedPin: expectedPin, mode: WireProtocol.watchBatch, token: token)
            }
            if mode == WireProtocol.watchBatch {
                return try connect(host: host, port: port, expectedPin: expectedPin, mode: WireProtocol.watch, token: token)
            }
            if mode == WireProtocol.uploadBatch {
                return try connect(host: host, port: port, expectedPin: expectedPin, mode: WireProtocol.upload, token: token)
            }
            throw ClientError("连接被拒绝，请检查两端版本")
        } catch {
            client.close()
            throw error
        }
    }

    func close() {
        let shouldCancel = stateLock.synced { () -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        if shouldCancel {
            connection.forceCancel()
        }
    }

    deinit {
        close()
    }

    private func awaitIO<T>(_ perform: (@escaping (Result<T, Error>) -> Void) -> Void) throws -> T {
        let gate = DispatchSemaphore(value: 0)
        var result: Result<T, Error>?
        perform { value in
            result = value
            gate.signal()
        }
        guard gate.wait(timeout: .now() + .seconds(timeout)) == .success, let result else {
            close()
            throw ClientError("连接超时，请检查两端网络", isNetworkDrop: true)
        }
        do {
            return try result.get()
        } catch {
            throw Self.mapError(error)
        }
    }

    func send(_ bytes: Data) throws {
        let _: Void = try awaitIO { done in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error { done(.failure(error)) } else { done(.success(())) }
            })
        }
    }

    func reply(_ byte: UInt8) throws {
        try send(Data([byte]))
    }

    func read(_ count: Int) throws -> Data {
        while buffered.count < count {
            let part: Data = try awaitIO { done in
                connection.receive(minimumIncompleteLength: 1, maximumLength: WireProtocol.block) { data, _, isComplete, error in
                    if let data, !data.isEmpty { done(.success(data)) }
                    else if let error { done(.failure(error)) }
                    else if isComplete { done(.failure(ClientError("连接已断开", isNetworkDrop: true))) }
                    else { done(.failure(ClientError("连接已断开", isNetworkDrop: true))) }
                }
            }
            if buffered.isEmpty { buffered = part } else { buffered.append(part) }
        }
        if buffered.count == count {
            defer { buffered = Data() }
            return buffered
        }
        defer { buffered.removeFirst(count) }
        return buffered.prefix(count)
    }

    func readNumber<T: FixedWidthInteger>() throws -> T {
        let bytes = try read(MemoryLayout<T>.size)
        return bytes.withUnsafeBytes { $0.loadUnaligned(as: T.self).bigEndian }
    }

    func readUTF() throws -> String {
        let n: UInt16 = try readNumber()
        return try WireProtocol.decodeUTF(read(Int(n)))
    }

    func writeUTF(_ value: String) throws {
        try send(try WireProtocol.encodeUTF(value))
    }

    func check() throws {
        let result: UInt8 = try readNumber()
        if result == WireProtocol.ok { return }
        if result == WireProtocol.denied { throw ClientError("未获授权，请检查两端配对状态", isNetworkDrop: false) }
        throw ClientError("对方未能保存文件，请检查可用空间（需保留 1 GB 以上）和目录权限", isNetworkDrop: false)
    }

    private func probeEarlyRejection() -> ClientError? {
        if let first = buffered.first {
            if first == WireProtocol.denied { return ClientError("未获授权，请检查两端配对状态", isNetworkDrop: false) }
            if first == WireProtocol.error { return ClientError("对方未能保存文件，请检查可用空间（需保留 1 GB 以上）和目录权限", isNetworkDrop: false) }
            return nil
        }
        let gate = DispatchSemaphore(value: 0)
        var byte: UInt8?
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, _ in
            if let data, let first = data.first { byte = first }
            gate.signal()
        }
        guard gate.wait(timeout: .now() + .milliseconds(250)) == .success, let code = byte else {
            return nil
        }
        if code == WireProtocol.denied { return ClientError("未获授权，请检查两端配对状态", isNetworkDrop: false) }
        if code == WireProtocol.error { return ClientError("对方未能保存文件，请检查可用空间（需保留 1 GB 以上）和目录权限", isNetworkDrop: false) }
        return nil
    }

    func readBatch() throws -> WireBatch {
        if mode == WireProtocol.watchBatch || mode == WireProtocol.watchV2 || mode == WireProtocol.uploadBatch {
            return try WireBatch.read(from: self)
        }
        return .single
    }

    func sendText(_ text: String) throws {
        let payload = Data(text.utf8)
        guard !payload.isEmpty else { throw ClientError("发送内容不能为空") }
        guard payload.count <= WireProtocol.maxTextBytes else { throw ClientError("文本内容超过 1 MB 上限") }
        var frame = Data([WireProtocol.text])
        frame.appendBE(UInt32(payload.count))
        frame += payload
        try send(frame)
        try check()
    }

    func receiveText() throws -> String {
        let length: UInt32 = try readNumber()
        guard length > 0, Int(length) <= WireProtocol.maxTextBytes else {
            throw ClientError("文本长度异常")
        }
        let payload = try read(Int(length))
        guard let text = String(data: payload, encoding: .utf8) else {
            throw ClientError("文本编码无效")
        }
        try reply(WireProtocol.ok)
        return text
    }

    func sendFile(url: URL, displayName: String? = nil, batch: WireBatch, progress: WireProgressDelegate?) throws -> Int64 {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let total = Int64(try input.seekToEnd())
        try input.seek(toOffset: 0)

        let name = WireProtocol.safeName(displayName ?? url.lastPathComponent)
        var frame = Data([WireProtocol.file])
        if mode == WireProtocol.uploadBatch || mode == WireProtocol.watchBatch || mode == WireProtocol.watchV2 {
            batch.write(to: &frame)
        }
        frame += try WireProtocol.encodeUTF(name)
        frame.appendBE(total)
        progress?.started(name: name, size: total)

        var done: Int64 = 0
        do {
            while let chunk = try input.read(upToCount: WireProtocol.block), !chunk.isEmpty {
                frame.appendBE(UInt32(chunk.count))
                frame += chunk
                try send(frame)
                frame.removeAll(keepingCapacity: true)
                done += Int64(chunk.count)
                progress?.update(bytes: done, size: total)
            }
            frame.appendBE(UInt32(0))
            try send(frame)
        } catch {
            if let rejected = probeEarlyRejection() { throw rejected }
            throw error
        }
        progress?.finishing(bytes: done, size: total)
        try check()
        return done
    }

    func receiveFile(in folder: URL, batch: WireBatch = .single, progress: WireProgressDelegate?,
                     authorize: (() -> Bool)? = nil,
                     freeSpaceReserve: Int64 = WireProtocol.minFreeSpaceBytes) throws -> (url: URL, name: String, bytes: Int64) {
        let name = WireProtocol.safeName(try readUTF())
        let total: Int64 = try readNumber()
        let batchRemaining: Int64 = (batch.total >= 0 && batch.offset >= 0 && batch.total >= batch.offset)
            ? (batch.total - batch.offset) : -1
        let requiredBytes = max(batchRemaining, total)

        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if let avail = WireProtocol.availableSpace(at: folder),
           !WireProtocol.hasEnoughSpace(availableBytes: avail, requiredBytes: requiredBytes, reserveBytes: freeSpaceReserve) {
            try? reply(WireProtocol.error)
            throw ClientError("本机可用存储空间不足（需预留 1 GB 以上）", isNetworkDrop: false)
        }
        progress?.started(name: name, size: total)

        let temp = folder.appendingPathComponent(".myshare-\(UUID().uuidString).part")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            try? reply(WireProtocol.error)
            throw ClientError("无法在接收目录创建文件")
        }
        var committed = false
        defer { if !committed { try? fm.removeItem(at: temp) } }

        do {
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var done: Int64 = 0
            while true {
                let size: UInt32 = try readNumber()
                if size == 0 { break }
                guard size <= WireProtocol.block, total < 0 || done <= total - Int64(size) else {
                    throw ClientError("文件长度异常")
                }
                let data = try read(Int(size))
                try output.write(contentsOf: data)
                done += Int64(size)
                progress?.update(bytes: done, size: total)
            }
            guard total < 0 || total == done else { throw ClientError("文件未传完") }
            if let authorize, !authorize() {
                try? reply(WireProtocol.denied)
                throw ClientError("设备已移除")
            }
            progress?.finishing(bytes: done, size: total)
            try output.close()

            let target = try Self.uniqueDestination(in: folder, name: name, temp: temp)
            committed = true
            try reply(WireProtocol.ok)
            return (target, target.lastPathComponent, done)
        } catch {
            try? reply(WireProtocol.error)
            throw error
        }
    }

    private static func uniqueDestination(in folder: URL, name: String, temp: URL) throws -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for index in 0..<10000 {
            let candidate = index == 0 ? name : "\(base) (\(index))" + (ext.isEmpty ? "" : "." + ext)
            let target = folder.appendingPathComponent(candidate)
            if link(temp.path, target.path) == 0 {
                try? FileManager.default.removeItem(at: temp)
                return target
            }
            if errno == EEXIST { continue }
            if !FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.moveItem(at: temp, to: target)
                return target
            }
        }
        throw ClientError("同名文件过多")
    }

    static func mapError(_ error: Error) -> ClientError {
        if let ce = error as? ClientError { return ce }
        if let nw = error as? NWError {
            switch nw {
            case .tls:
                return ClientError("无法验证对方设备，请检查地址和配对")
            case .posix(let code):
                if code == .ETIMEDOUT { return ClientError("连接超时，请检查两端网络", isNetworkDrop: true) }
                return ClientError("连接中断，请检查对方设备是否在线", isNetworkDrop: true)
            default:
                return ClientError("连接中断，请检查对方设备是否在线", isNetworkDrop: true)
            }
        }
        return ClientError(error.localizedDescription, isNetworkDrop: true)
    }
}

private final class PinCapture {
    private let lock = NSLock()
    private var _pin: String?
    private var _error: ClientError?
    var pin: String? { lock.synced { _pin } }
    var error: ClientError? { lock.synced { _error } }
    func setPin(_ v: String) { lock.synced { _pin = v } }
    func setError(_ e: ClientError) { lock.synced { _error = e } }
}

private final class ConnResultBox {
    private let lock = NSLock()
    private var finished = false
    private var result: Result<Void, Error> = .failure(ClientError("连接失败", isNetworkDrop: true))
    func complete(_ value: Result<Void, Error>) -> Bool {
        lock.synced {
            if finished { return false }
            finished = true
            result = value
            return true
        }
    }
    func get() throws {
        try lock.synced { try result.get() }
    }
}
