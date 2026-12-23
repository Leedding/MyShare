import Foundation
import Network
import Security

protocol HostEvents: AnyObject {
    func ready()
    func event(_ message: String, file: URL?)
    func textEvent(_ message: String, text: String)
    func approval(name: String, code: String, reply: @escaping (Bool) -> Void)
    func progress(_ value: TransferProgress)
    func failedBatch(_ urls: [URL])
}

extension HostEvents {
    func textEvent(_ message: String, text: String) {}
    func failedBatch(_ urls: [URL]) {}
}

struct HostStatus {
    let name: String?
    let online: Bool
    let remaining: Int
    let supportsText: Bool

    init(name: String?, online: Bool, remaining: Int, supportsText: Bool = true) {
        self.name = name
        self.online = online
        self.remaining = remaining
        self.supportsText = supportsText
    }
}

private struct SendTask {
    let url: URL
    let sourceURL: URL
    let cleanupDir: URL?
    let batch: Batch

    func cleanup() {
        if let cleanupDir { try? FileManager.default.removeItem(at: cleanupDir) }
    }
}

private enum Outbound {
    case file(SendTask)
    case text(String)

    func cleanup() {
        if case .file(let task) = self { task.cleanup() }
    }
}

private final class Outbox {
    let channel: Channel
    let supportsText: Bool
    var items = [Outbound]()
    var userCancelled = false
    let wake = DispatchSemaphore(value: 0)
    init(_ channel: Channel, supportsText: Bool) {
        self.channel = channel
        self.supportsText = supportsText
    }
    func cancel() { channel.connection.forceCancel(); wake.signal() }
}

final class Host {
    private weak var ui: HostEvents?
    private let credentials: Credentials
    private let listener: NWListener
    private var discovery: Discovery?
    private let callbacks = DispatchQueue(label: "MyShare.tls", qos: .userInitiated)
    // All mutable pairing, session and queue state is protected by this lock.
    // File I/O and network waits run outside of it on connection workers.
    private let lock = NSLock()
    private var folderURL: URL
    private var phone: Phone?
    private var until = Date.distantPast
    private var pairing = false
    private var sessions = [ObjectIdentifier: NWConnection]()
    private var incomingConnections = [ObjectIdentifier: NWConnection]()
    private var outbox: Outbox?
    private var stopped = false

    var folder: URL {
        lock.withLock { folderURL }
    }

    func setFolder(_ url: URL) {
        lock.withLock { folderURL = url }
    }

    var status: HostStatus {
        lock.withLock {
            HostStatus(name: phone?.name, online: outbox != nil,
                       remaining: max(0, Int(ceil(until.timeIntervalSinceNow))),
                       supportsText: outbox?.supportsText ?? true)
        }
    }

    init(config: URL, folder: URL, ui: HostEvents, port: UInt16 = Wire.port, loopback: Bool = false) throws {
        self.ui = ui
        self.folderURL = folder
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
        if let box = outbox {
            box.userCancelled = true
            box.items.forEach { $0.cleanup() }
            box.items.removeAll()
            box.cancel()
        }
        outbox = nil
        sessions.values.forEach { $0.forceCancel() }
        incomingConnections.removeAll()
        until = .distantPast
    }

    func cancelSending() {
        let cancelled = lock.withLock { () -> Bool in
            guard let box = outbox else { return false }
            box.userCancelled = true
            box.items.forEach { $0.cleanup() }
            box.items.removeAll()
            box.cancel()
            return true
        }
        if cancelled {
            ui?.event("已取消发送，等待手机重新连接", file: nil)
        }
    }

    func cancelReceiving() {
        let targets = lock.withLock { () -> [NWConnection] in
            let list = Array(incomingConnections.values)
            incomingConnections.removeAll()
            return list
        }
        guard !targets.isEmpty else { return }
        targets.forEach { $0.forceCancel() }
        ui?.event("已取消接收", file: nil)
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

    private static func zipDirectory(_ directory: URL) throws -> (zip: URL, tempDir: URL) {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("myshare-zip-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let archiveName = safeName(directory.lastPathComponent) + ".zip"
        let zipURL = tempDir.appendingPathComponent(archiveName)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", directory.path, zipURL.path]
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0, fm.isReadableFile(atPath: zipURL.path) else {
                try? fm.removeItem(at: tempDir)
                throw ShareError("无法打包文件夹：\(directory.lastPathComponent)")
            }
            return (zipURL, tempDir)
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    func enqueue(_ files: [URL]) throws {
        guard !files.isEmpty else { return }
        guard files.count <= 2048 else { throw ShareError("请分批发送，每次最多选择 2048 个项目") }

        var prepared = [(sendURL: URL, sourceURL: URL, cleanupDir: URL?, size: Int64)]()
        var total: Int64 = 0
        do {
            for file in files {
                guard file.isFileURL, FileManager.default.isReadableFile(atPath: file.path),
                      let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]) else {
                    throw ShareError("无法读取项目：\(file.lastPathComponent)")
                }
                if values.isDirectory == true {
                    let archived = try Self.zipDirectory(file)
                    let zipValues = try archived.zip.resourceValues(forKeys: [.fileSizeKey])
                    guard let size = zipValues.fileSize, size >= 0, Int64(size) <= Int64.max - total else {
                        try? FileManager.default.removeItem(at: archived.tempDir)
                        throw ShareError("打包文件过大：\(file.lastPathComponent)")
                    }
                    total += Int64(size)
                    prepared.append((archived.zip, file, archived.tempDir, Int64(size)))
                } else if values.isRegularFile == true, let size = values.fileSize, size >= 0, Int64(size) <= Int64.max - total {
                    total += Int64(size)
                    prepared.append((file, file, nil, Int64(size)))
                } else {
                    throw ShareError("请选择可读取的文件或文件夹")
                }
            }
        } catch {
            prepared.forEach { if let dir = $0.cleanupDir { try? FileManager.default.removeItem(at: dir) } }
            throw error
        }

        var offset: Int64 = 0
        let tasks = prepared.enumerated().map { index, item in
            defer { offset += item.size }
            return Outbound.file(SendTask(
                url: item.sendURL,
                sourceURL: item.sourceURL,
                cleanupDir: item.cleanupDir,
                batch: Batch(index: Int32(index + 1), count: Int32(prepared.count), offset: offset, total: total)
            ))
        }
        do {
            try lock.withLock {
                guard let box = outbox else { throw ShareError("手机未在线，请在手机上开启接收") }
                guard tasks.count + box.items.count <= 2048 else { throw ShareError("发送队列已满，请分批发送") }
                box.items.append(contentsOf: tasks)
                let fileCount = box.items.reduce(0) { count, item in
                    if case .file = item { return count + 1 }
                    return count
                }
                ui?.event("待发送  ·  \(fileCount) 个文件", file: nil)
                for _ in tasks { box.wake.signal() }
            }
        } catch {
            tasks.forEach { $0.cleanup() }
            throw error
        }
    }

    func sendText(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { throw ShareError("发送内容不能为空") }
        guard text.utf8.count <= Wire.maxTextBytes else { throw ShareError("文本内容超过 1 MB 上限") }
        try lock.withLock {
            guard let box = outbox else { throw ShareError("手机未在线，请在手机上开启接收") }
            guard box.supportsText else { throw ShareError("手机端版本较旧，请升级后使用文本互传") }
            guard box.items.count < 2048 else { throw ShareError("发送队列已满，请稍后再试") }
            box.items.append(.text(text))
            box.wake.signal()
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
                self.lock.withLock {
                    self.sessions[key] = nil
                    self.incomingConnections[key] = nil
                }
                connection.cancel()
            }
            do { try self.handle(Channel(connection), key: key) }
            catch { /* Ignore incomplete or unrecognized requests before authentication. */ }
        }
    }

    private func handle(_ channel: Channel, key: ObjectIdentifier) throws {
        guard try channel.string() == Wire.hello else { return }
        let mode: UInt8 = try channel.readNumber()
        if mode == Wire.pair { try pair(channel); return }
        let candidate = try channel.string()
        guard lock.withLock({ phone?.accepts(candidate) == true }) else {
            try channel.reply(Wire.denied)
            return
        }
        channel.timeout = 60
        if mode == Wire.watch || mode == Wire.watchBatch || mode == Wire.watchV2 {
            try watch(channel, token: candidate,
                      batches: mode == Wire.watchBatch || mode == Wire.watchV2,
                      supportsText: mode == Wire.watchV2)
        } else if mode == Wire.upload || mode == Wire.uploadBatch {
            lock.withLock { incomingConnections[key] = channel.connection }
            try channel.reply(Wire.ok)
            let type: UInt8 = try channel.readNumber()
            guard type == Wire.file else { return }
            let batch = mode == Wire.uploadBatch ? try Batch.read(from: channel) : .single
            let meter = TransferMeter(sending: false, batch: batch, ui: ui)
            let destination = folder
            do {
                let target = try FileTransfer(channel: channel, meter: meter).receive(in: destination)
                meter.finish(true)
                ui?.event("已接收", file: target)
                try? channel.reply(Wire.ok)
            } catch {
                meter.finish(false)
                try? channel.reply(Wire.error)
                ui?.event("接收中断  ·  " + error.localizedDescription, file: nil)
            }
        } else if mode == Wire.uploadText {
            try channel.reply(Wire.ok)
            let type: UInt8 = try channel.readNumber()
            guard type == Wire.text else { return }
            do {
                let content = try channel.readTextPayload()
                ui?.textEvent("已接收文本", text: content)
                try? channel.reply(Wire.ok)
            } catch {
                try? channel.reply(Wire.error)
                ui?.event("接收文本失败  ·  " + error.localizedDescription, file: nil)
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

    private func watch(_ channel: Channel, token: String, batches: Bool, supportsText: Bool) throws {
        let box = Outbox(channel, supportsText: supportsText)
        let accepted = lock.withLock {
            guard !stopped, phone?.accepts(token) == true else { return false }
            outbox?.cancel()
            outbox = box
            return true
        }
        guard accepted else { return }
        var failedCurrent: SendTask?
        defer {
            let (remainingURLs, remainingCount, cancelled) = lock.withLock { () -> ([URL], Int, Bool) in
                if outbox === box { outbox = nil }
                var urls = [URL]()
                if let current = failedCurrent { urls.append(current.sourceURL) }
                let restFiles = box.items.compactMap { item -> URL? in
                    if case .file(let task) = item { return task.sourceURL }
                    return nil
                }
                urls.append(contentsOf: restFiles)
                box.items.forEach { $0.cleanup() }
                box.items.removeAll()
                return (urls, restFiles.count, box.userCancelled)
            }
            if !cancelled {
                if remainingCount > 0 {
                    ui?.event("连接断开，已取消剩余 \(remainingCount) 个文件", file: nil)
                }
                if !remainingURLs.isEmpty {
                    ui?.failedBatch(remainingURLs)
                }
            }
        }
        try channel.reply(Wire.ok)
        while true {
            let result = box.wake.wait(timeout: .now() + 20)
            let next: (Bool, Outbound?) = lock.withLock {
                guard outbox === box else { return (false, nil) }
                return (true, result == .success && !box.items.isEmpty ? box.items.removeFirst() : nil)
            }
            guard next.0 else { return }
            if let item = next.1 {
                switch item {
                case .file(let task):
                    defer { task.cleanup() }
                    let url = task.url
                    let meter = TransferMeter(sending: true, batch: task.batch, ui: ui)
                    channel.timeout = 60
                    do {
                        try FileTransfer(channel: channel, meter: meter).send(url, metadata: batches ? task.batch : nil)
                        meter.finish(true)
                        ui?.event("已发送", file: task.sourceURL)
                    } catch {
                        meter.finish(false)
                        if !lock.withLock({ box.userCancelled }) {
                            failedCurrent = task
                            ui?.event("发送失败  ·  \(url.lastPathComponent)  \(error.localizedDescription)", file: nil)
                        }
                        return
                    }
                case .text(let content):
                    channel.timeout = 30
                    do {
                        try channel.sendTextFrame(content)
                        try channel.check()
                        ui?.textEvent("已发送文本", text: content)
                    } catch {
                        if !lock.withLock({ box.userCancelled }) {
                            ui?.event("发送文本失败  ·  \(error.localizedDescription)", file: nil)
                        }
                        return
                    }
                }
            } else {
                channel.timeout = 10
                try channel.reply(Wire.ping)
                try channel.check()
            }
        }
    }
}
