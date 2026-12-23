import Foundation
import Network
import Security

protocol HostEvents: AnyObject {
    func ready()
    func event(_ message: String, file: URL?)
    func approval(name: String, code: String, reply: @escaping (Bool) -> Void)
    func progress(_ value: TransferProgress)
}

struct HostStatus {
    let name: String?
    let online: Bool
    let remaining: Int
}

private struct SendTask {
    let url: URL
    let batch: Batch
}

private final class Outbox {
    let channel: Channel
    var files = [SendTask]()
    let wake = DispatchSemaphore(value: 0)
    init(_ channel: Channel) { self.channel = channel }
    func cancel() { channel.connection.forceCancel(); wake.signal() }
}

final class Host {
    private weak var ui: HostEvents?
    private let credentials: Credentials
    private let folder: URL
    private let listener: NWListener
    private var discovery: Discovery?
    private let callbacks = DispatchQueue(label: "MyShare.tls", qos: .userInitiated)
    // All mutable pairing, session and queue state is protected by this lock.
    // File I/O and network waits run outside of it on connection workers.
    private let lock = NSLock()
    private var phone: Phone?
    private var until = Date.distantPast
    private var pairing = false
    private var sessions = [ObjectIdentifier: NWConnection]()
    private var outbox: Outbox?
    private var stopped = false

    var status: HostStatus {
        lock.withLock {
            HostStatus(name: phone?.name, online: outbox != nil,
                       remaining: max(0, Int(ceil(until.timeIntervalSinceNow))))
        }
    }

    init(config: URL, folder: URL, ui: HostEvents, port: UInt16 = Wire.port, loopback: Bool = false) throws {
        self.ui = ui
        self.folder = folder
        credentials = try Credentials(directory: config)
        phone = credentials.savedPhone
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, credentials.identity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(loopback ? .loopback : .any),
                                                      port: NWEndpoint.Port(rawValue: port)!)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.ui?.ready()
            case .failed(let error):
                self.ui?.event("监听失败，请检查端口 \(port)  ·  \(error.localizedDescription)", file: nil)
            default: break
            }
        }
        do {
            discovery = try Discovery(port: port, loopback: loopback, pin: credentials.pin) { [weak self] in
                guard let state = self?.status else { return false }
                return state.name != nil || state.remaining > 0
            }
        } catch { ui.event(error.localizedDescription, file: nil) }
        listener.start(queue: callbacks)
    }

    func setPairing(_ open: Bool) {
        lock.withLock { until = open && phone == nil ? Date().addingTimeInterval(120) : .distantPast }
    }

    private func closeSessions() {
        outbox?.cancel()
        outbox = nil
        sessions.values.forEach { $0.forceCancel() }
        until = .distantPast
    }

    func revoke() throws {
        try lock.withLock {
            if FileManager.default.fileExists(atPath: credentials.phoneFile.path) {
                try FileManager.default.removeItem(at: credentials.phoneFile)
            }
            phone = nil
            closeSessions()
        }
        ui?.event("已解除配对", file: nil)
    }

    func stop() {
        lock.withLock { stopped = true; closeSessions() }
        listener.cancel()
        discovery = nil
    }

    func enqueue(_ files: [URL]) throws {
        guard !files.isEmpty else { return }
        guard files.count <= 2048 else { throw ShareError("请分批发送，每次最多选择 2048 个文件") }
        var total: Int64 = 0
        let sizes: [Int64] = try files.map { file in
            guard file.isFileURL, FileManager.default.isReadableFile(atPath: file.path),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, let size = values.fileSize, size >= 0,
                  Int64(size) <= Int64.max - total else {
                throw ShareError("请选择可读取的文件，文件夹请先压缩")
            }
            total += Int64(size)
            return Int64(size)
        }
        var offset: Int64 = 0
        let tasks = files.enumerated().map { index, url in
            defer { offset += sizes[index] }
            return SendTask(url: url, batch: Batch(index: Int32(index + 1), count: Int32(files.count),
                                                   offset: offset, total: total))
        }
        try lock.withLock {
            guard let box = outbox else { throw ShareError("手机未在线，请在手机上开启接收") }
            guard files.count + box.files.count <= 2048 else { throw ShareError("发送队列已满，请分批发送") }
            box.files.append(contentsOf: tasks)
            ui?.event("待发送  ·  \(box.files.count) 个文件", file: nil)
            for _ in files { box.wake.signal() }
        }
    }

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        let allowed = lock.withLock {
            guard !stopped, LAN.accepts(connection.endpoint), sessions.count < 12 else { return false }
            sessions[key] = connection
            return true
        }
        guard allowed else { connection.cancel(); return }
        connection.start(queue: callbacks)
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                self.lock.withLock { self.sessions[key] = nil }
                connection.cancel()
            }
            do { try self.handle(Channel(connection)) }
            catch { /* Ignore incomplete or unrecognized requests before authentication. */ }
        }
    }

    private func handle(_ channel: Channel) throws {
        guard try channel.string() == Wire.hello else { return }
        let mode: UInt8 = try channel.readNumber()
        if mode == Wire.pair { try pair(channel); return }
        let candidate = try channel.string()
        guard lock.withLock({ phone?.accepts(candidate) == true }) else {
            try channel.reply(Wire.denied)
            return
        }
        channel.timeout = 60
        if mode == Wire.watch || mode == Wire.watchBatch {
            try watch(channel, token: candidate, batches: mode == Wire.watchBatch)
        } else if mode == Wire.upload || mode == Wire.uploadBatch {
            try channel.reply(Wire.ok)
            let type: UInt8 = try channel.readNumber()
            guard type == Wire.file else { return }
            let batch = mode == Wire.uploadBatch ? try Batch.read(from: channel) : .single
            let meter = TransferMeter(sending: false, batch: batch, ui: ui)
            do {
                let target = try FileTransfer(channel: channel, meter: meter).receive(in: folder)
                meter.finish(true)
                ui?.event("已接收", file: target)
                try? channel.reply(Wire.ok)
            } catch {
                meter.finish(false)
                try? channel.reply(Wire.error)
                ui?.event("接收中断  ·  " + error.localizedDescription, file: nil)
            }
        }
    }

    private func pair(_ channel: Channel) throws {
        let allowed = lock.withLock {
            guard !pairing, until > Date(), phone == nil else { return false }
            pairing = true
            return true
        }
        guard allowed else { try channel.reply(Wire.denied); return }
        defer { lock.withLock { pairing = false } }
        try channel.reply(Wire.ok)
        let name = String(safeName(try channel.string()).prefix(60))
        let nonce = try randomHex(3)
        try channel.send(Wire.encode(nonce))
        let pin = credentials.pin
        let code = [pin.prefix(4), pin.dropFirst(4).prefix(4), pin.dropFirst(8).prefix(4)]
            .joined(separator: " ") + "  ·  " + nonce
        let gate = DispatchSemaphore(value: 0)
        var approved = false
        ui?.approval(name: name, code: code) { choice in approved = choice; gate.signal() }
        guard gate.wait(timeout: .now() + 90) == .success, approved else {
            try channel.reply(Wire.denied)
            return
        }
        channel.timeout = 90
        try channel.check()
        let paired = Phone(token: try randomHex(32), name: name)
        let saved = try lock.withLock {
            guard !stopped, until > Date(), phone == nil else { return false }
            try credentials.save(paired)
            phone = paired
            until = .distantPast
            return true
        }
        guard saved else { try channel.reply(Wire.denied); return }
        try channel.send(Data([Wire.ok]) + Wire.encode(paired.token))
        ui?.event("已加入白名单  ·  " + name, file: nil)
    }

    private func watch(_ channel: Channel, token: String, batches: Bool) throws {
        let box = Outbox(channel)
        let accepted = lock.withLock {
            guard !stopped, phone?.accepts(token) == true else { return false }
            outbox?.cancel()
            outbox = box
            return true
        }
        guard accepted else { return }
        defer {
            lock.withLock {
                if outbox === box { outbox = nil }
                if !box.files.isEmpty {
                    ui?.event("连接断开，已取消剩余 \(box.files.count) 个文件", file: nil)
                }
            }
        }
        try channel.reply(Wire.ok)
        while true {
            let result = box.wake.wait(timeout: .now() + 20)
            let next: (Bool, SendTask?) = lock.withLock {
                guard outbox === box else { return (false, nil) }
                return (true, result == .success && !box.files.isEmpty ? box.files.removeFirst() : nil)
            }
            guard next.0 else { return }
            if let task = next.1 {
                let url = task.url
                let meter = TransferMeter(sending: true, batch: task.batch, ui: ui)
                channel.timeout = 60
                do {
                    try FileTransfer(channel: channel, meter: meter).send(url, metadata: batches ? task.batch : nil)
                    meter.finish(true)
                    ui?.event("已发送", file: url)
                } catch {
                    meter.finish(false)
                    ui?.event("发送失败  ·  \(url.lastPathComponent)  \(error.localizedDescription)", file: nil)
                    return
                }
            } else {
                channel.timeout = 10
                try channel.reply(Wire.ping)
                try channel.check()
            }
        }
    }
}
