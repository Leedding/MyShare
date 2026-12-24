import Foundation
import Network

enum Wire {
    static let port: UInt16 = 45839
    static let hello = "MyShare/1"
    static let pair: UInt8 = 1, watch: UInt8 = 2, upload: UInt8 = 3
    static let file: UInt8 = 4, ping: UInt8 = 5, ok: UInt8 = 6, denied: UInt8 = 7, error: UInt8 = 8
    static let watchBatch: UInt8 = 9, uploadBatch: UInt8 = 10
    static let watchV2: UInt8 = 11, uploadText: UInt8 = 12, text: UInt8 = 13
    static let block = 65536
    static let maxTextBytes = 1_048_576
    static let minFreeSpaceBytes: Int64 = 1_073_741_824 // 1 GiB

    static func hasEnoughSpace(at folder: URL, requiredBytes: Int64) -> Bool {
        let avail: Int64?
        if let vals = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = vals.volumeAvailableCapacityForImportantUsage, important > 0 {
            avail = important
        } else if let vals = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
                  let regular = vals.volumeAvailableCapacity {
            avail = Int64(regular)
        } else {
            avail = nil
        }
        guard let available = avail else { return true }
        guard available >= minFreeSpaceBytes else { return false }
        return (available - minFreeSpaceBytes) >= max(Int64(0), requiredBytes)
    }

    // Java DataOutputStream.writeUTF uses modified UTF-8 over UTF-16 code units.
    // Supplementary characters such as emoji occupy two 3-byte sequences.
    static func encode(_ value: String) throws -> Data {
        var bytes = Data([0, 0])
        for u in value.utf16 {
            if u >= 1 && u < 128 {
                bytes.append(UInt8(u))
            } else if u < 2048 {
                bytes.append(UInt8(192 | u >> 6))
                bytes.append(UInt8(128 | u & 63))
            } else {
                bytes.append(UInt8(224 | u >> 12))
                bytes.append(UInt8(128 | (u >> 6) & 63))
                bytes.append(UInt8(128 | u & 63))
            }
        }
        guard let n = UInt16(exactly: bytes.count - 2) else { throw ShareError("名称过长") }
        bytes[0] = UInt8(n >> 8)
        bytes[1] = UInt8(n & 255)
        return bytes
    }

    static func decode(_ bytes: Data) throws -> String {
        var it = bytes.makeIterator()
        func continuation() throws -> UInt16 {
            guard let b = it.next(), b & 192 == 128 else { throw ShareError("文件名编码错误") }
            return UInt16(b & 63)
        }
        var units = [UInt16]()
        while let b = it.next() {
            switch b {
            case 0...127: units.append(UInt16(b))
            case 192...223: units.append(try UInt16(b & 31) << 6 | continuation())
            case 224...239:
                let high = UInt16(b & 15) << 12
                units.append(try high | continuation() << 6 | continuation())
            default: throw ShareError("文件名编码错误")
            }
        }
        return String(decoding: units, as: UTF16.self)
    }
}

extension Data {
    mutating func put<T: FixedWidthInteger>(_ number: T) {
        Swift.withUnsafeBytes(of: number.bigEndian) { append(contentsOf: $0) }
    }
}

struct PeerRejectedError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// One worker per accepted connection. Network callbacks never run on that worker.
final class Channel {
    let connection: NWConnection
    var timeout = 10
    private var buffered = Data()
    init(_ connection: NWConnection) { self.connection = connection }

    private func awaitIO<T>(_ perform: (@escaping (Result<T, Error>) -> Void) -> Void) throws -> T {
        let gate = DispatchSemaphore(value: 0)
        var result: Result<T, Error>?
        perform { value in result = value; gate.signal() }
        guard gate.wait(timeout: .now() + .seconds(timeout)) == .success, let result else {
            connection.forceCancel()
            throw ShareError("连接超时")
        }
        return try result.get()
    }

    func send(_ bytes: Data) throws {
        let _: Void = try awaitIO { done in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error { done(.failure(error)) } else { done(.success(())) }
            })
        }
    }
    func reply(_ byte: UInt8) throws { try send(Data([byte])) }
    func check() throws {
        let result: UInt8 = try readNumber()
        guard result == Wire.ok else { throw PeerRejectedError("手机未确认保存，请检查可用空间（需保留 1 GB 以上）和目录权限") }
    }
    func probeEarlyRejection() -> PeerRejectedError? {
        if let first = buffered.first {
            if first != Wire.ok { return PeerRejectedError("手机未确认保存，请检查可用空间（需保留 1 GB 以上）和目录权限") }
            return nil
        }
        let gate = DispatchSemaphore(value: 0)
        var byte: UInt8?
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, _ in
            if let data, let first = data.first { byte = first }
            gate.signal()
        }
        guard gate.wait(timeout: .now() + .milliseconds(250)) == .success, let code = byte, code != Wire.ok else {
            return nil
        }
        return PeerRejectedError("手机未确认保存，请检查可用空间（需保留 1 GB 以上）和目录权限")
    }
    func read(_ count: Int) throws -> Data {
        while buffered.count < count {
            let part: Data = try awaitIO { done in
                connection.receive(minimumIncompleteLength: 1, maximumLength: Wire.block) { data, _, _, error in
                    if let data, !data.isEmpty { done(.success(data)) }
                    else if let error { done(.failure(error)) }
                    else { done(.failure(ShareError("连接已断开"))) }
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
    func string() throws -> String {
        let n: UInt16 = try readNumber()
        return try Wire.decode(read(Int(n)))
    }
    func sendTextFrame(_ text: String) throws {
        let payload = Data(text.utf8)
        guard !payload.isEmpty else { throw ShareError("发送内容不能为空") }
        guard payload.count <= Wire.maxTextBytes else { throw ShareError("文本内容超过 1 MB 上限") }
        var frame = Data([Wire.text])
        frame.put(UInt32(payload.count))
        frame += payload
        try send(frame)
    }
    func readTextPayload() throws -> String {
        let length: UInt32 = try readNumber()
        guard length > 0, Int(length) <= Wire.maxTextBytes else { throw ShareError("文本长度异常") }
        let payload = try read(Int(length))
        guard let text = String(data: payload, encoding: .utf8) else { throw ShareError("文本编码无效") }
        return text
    }
}

func safeName(_ raw: String) -> String {
    let blocked = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:*?\"<>|\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"))
    var name = raw.components(separatedBy: blocked).joined(separator: "_").trimmingCharacters(in: .whitespaces)
    name = String(name.drop(while: { $0 == "." || $0 == " " }))
    if name.isEmpty { return "file" }
    if name.utf8.count <= 200 { return name }
    let ext = (name as NSString).pathExtension
    return String(name.unicodeScalars.prefix(32)) + (ext.isEmpty || ext.utf16.count > 15 ? "" : "." + ext)
}

struct FileTransfer {
    let channel: Channel
    let meter: TransferMeter

    func send(_ file: URL, metadata: Batch?) throws {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let total = Int64(try input.seekToEnd())
        try input.seek(toOffset: 0)
        var frame = Data([Wire.file])
        if let metadata { metadata.write(to: &frame) }
        let name = file.lastPathComponent
        frame += try Wire.encode(safeName(name))
        meter.update(name, 0, total, .moving)
        frame.put(total)
        var done: Int64 = 0
        do {
            while let block = try input.read(upToCount: Wire.block), !block.isEmpty {
                frame.put(UInt32(block.count))
                frame += block
                try channel.send(frame)
                frame.removeAll(keepingCapacity: true)
                done += Int64(block.count)
                meter.update(name, done, total, .moving)
            }
            frame.put(UInt32(0))
            try channel.send(frame)
        } catch {
            if let rejected = channel.probeEarlyRejection() { throw rejected }
            throw error
        }
        meter.update(name, done, total, .saving)
        try channel.check()
    }

    func receive(in folder: URL, batch: Batch = .single, isAuthorized: () -> Bool = { true }) throws -> URL {
        let name = safeName(try channel.string())
        let total: Int64 = try channel.readNumber()
        let batchRemaining: Int64 = (batch.total >= 0 && batch.offset >= 0 && batch.total >= batch.offset)
            ? (batch.total - batch.offset) : -1
        let requiredBytes = max(batchRemaining, total)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw ShareError("接收目录不能是符号链接")
        }
        guard Wire.hasEnoughSpace(at: folder, requiredBytes: requiredBytes) else {
            throw ShareError("本机可用存储空间不足（需预留 1 GB 以上）")
        }
        meter.update(name, 0, total, .moving)
        let temp = folder.appendingPathComponent(".myshare-\(UUID().uuidString).part")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ShareError("无法在下载目录创建文件") }
        defer { try? fm.removeItem(at: temp) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var done: Int64 = 0
        while true {
            guard isAuthorized() else { throw ShareError("设备已从白名单移除") }
            let size: UInt32 = try channel.readNumber()
            if size == 0 { break }
            guard size <= Wire.block, total < 0 || done <= total - Int64(size) else {
                throw ShareError("文件长度异常")
            }
            try output.write(contentsOf: channel.read(Int(size)))
            done += Int64(size)
            meter.update(name, done, total, .moving)
        }
        guard total < 0 || total == done else { throw ShareError("文件未传完") }
        guard isAuthorized() else { throw ShareError("设备已从白名单移除") }
        meter.update(name, done, total, .saving)
        try output.close()

        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for index in 0..<10000 {
            guard isAuthorized() else { throw ShareError("设备已从白名单移除") }
            let next = index == 0 ? name : "\(base) (\(index))" + (ext.isEmpty ? "" : "." + ext)
            let target = folder.appendingPathComponent(next)
            if link(temp.path, target.path) == 0 { return target }
            guard errno == EEXIST else { throw ShareError("无法保存到下载目录") }
        }
        throw ShareError("同名文件过多")
    }
}
