import Foundation
import Network
import Security

protocol HostEvents: AnyObject {
    func ready()
    func event(_ message: String, file: URL?)
    func textEvent(_ message: String, text: String)
    func approval(name: String, code: String, reply: @escaping (Bool) -> Void)
    func progress(_ value: TransferProgress)
    func failedBatch(_ urls: [URL], phoneId: String)
    func stateChanged()
}

extension HostEvents {
    func textEvent(_ message: String, text: String) {}
    func failedBatch(_ urls: [URL], phoneId: String) {}
    func stateChanged() {}
}

struct PairedDevice: Equatable, Identifiable {
    let id: String
    let name: String
    let online: Bool
    let active: Bool
}

struct HostStatus {
    let name: String?
    let online: Bool
    let remaining: Int
    let supportsText: Bool
    let pendingCount: Int
    let devices: [PairedDevice]
    let activeId: String?

    init(name: String?, online: Bool, remaining: Int, supportsText: Bool = true,
         pendingCount: Int = 0, devices: [PairedDevice] = [], activeId: String? = nil) {
        self.name = name
        self.online = online
        self.remaining = remaining
        self.supportsText = supportsText
        self.pendingCount = pendingCount
        self.devices = devices
        self.activeId = activeId
    }
}

private enum PendingOutbound {
    case files([URL])
    case text(String)

    var itemCount: Int {
        switch self {
        case .files(let urls): return urls.count
        case .text: return 1
        }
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
    var connectionFailed = false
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
    private var phones = [Phone]()
    private var activePhoneId: String?
    private var until = Date.distantPast
    private var pairing = false
    private var sessions = [ObjectIdentifier: NWConnection]()
    private var sessionOwners = [ObjectIdentifier: String]()
    private var incomingConnections = [ObjectIdentifier: NWConnection]()
    private var outboxes = [String: Outbox]()
    private var pendingQueues = [String: [PendingOutbound]]()
    private var stopped = false

    private func isPhoneAuthorized(_ id: String) -> Bool {
        lock.withLock { !stopped && phones.contains(where: { $0.id == id }) }
    }

    private var activePhoneLocked: Phone? {
        if let id = activePhoneId, let found = phones.first(where: { $0.id == id }) {
            return found
        }
        return phones.first
    }

    private func matchPhoneLocked(_ candidate: String) -> Phone? {
        var matched: Phone?
        for item in phones {
            if item.accepts(candidate) { matched = item }
        }
        return matched
    }

    private func pendingItemCountLocked(for phoneId: String?) -> Int {
        guard let phoneId, let items = pendingQueues[phoneId] else { return 0 }
        return items.reduce(0) { $0 + $1.itemCount }
    }

    var folder: URL {
        lock.withLock { folderURL }
    }

    func setFolder(_ url: URL) {
        lock.withLock { folderURL = url }
    }

    var status: HostStatus {
        lock.withLock {
            let active = activePhoneLocked
            let activeBox = active.flatMap { outboxes[$0.id] }
            let list = phones.map { item in
                PairedDevice(
                    id: item.id,
                    name: item.name,
                    online: outboxes[item.id] != nil,
                    active: item.id == active?.id
                )
            }
            return HostStatus(
                name: active?.name,
                online: activeBox != nil,
                remaining: max(0, Int(ceil(until.timeIntervalSinceNow))),
                supportsText: activeBox?.supportsText ?? true,
                pendingCount: pendingItemCountLocked(for: active?.id),
                devices: list,
                activeId: active?.id
            )
        }
    }

    init(config: URL, folder: URL, ui: HostEvents, port: UInt16 = Wire.port, loopback: Bool = false) throws {
        self.ui = ui
        self.folderURL = folder
        credentials = try Credentials(directory: config)
        phones = credentials.savedPhones
        activePhoneId = credentials.savedActivePhoneId ?? phones.first?.id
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
        lock.withLock { until = open ? Date().addingTimeInterval(120) : .distantPast }
    }

    private func closeSessions() {
        for box in outboxes.values {
            box.userCancelled = true
            box.items.forEach { $0.cleanup() }
            box.items.removeAll()
            box.cancel()
        }
        outboxes.removeAll()
        pendingQueues.removeAll()
        sessions.values.forEach { $0.forceCancel() }
        sessionOwners.removeAll()
        incomingConnections.removeAll()
        until = .distantPast
    }

    func clearPendingQueue() {
        let count = lock.withLock { () -> Int in
            guard let id = activePhoneLocked?.id else { return 0 }
            let n = pendingItemCountLocked(for: id)
            pendingQueues[id] = nil
            return n
        }
        if count > 0 {
            ui?.event("已清空 \(count) 个待发暂存项目", file: nil)
        }
    }

    func cancelSending() {
        let cancelled = lock.withLock { () -> Bool in
            guard let id = activePhoneLocked?.id, let box = outboxes[id] else { return false }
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

    func selectPhone(_ id: String) throws {
        let name: String? = try lock.withLock {
            guard let found = phones.first(where: { $0.id == id }) else { return nil }
            guard activePhoneId != id else { return nil }
            activePhoneId = id
            try credentials.savePhones(phones, activeId: activePhoneId)
            return found.name
        }
        if let name {
            ui?.event("已切换目标设备  ·  \(name)", file: nil)
        }
    }

    func removePhone(_ id: String) throws {
        let (removed, connectionsToCancel): (Phone?, [NWConnection]) = try lock.withLock {
            guard let index = phones.firstIndex(where: { $0.id == id }) else { return (nil, []) }
            let target = phones.remove(at: index)
            if let box = outboxes.removeValue(forKey: id) {
                box.userCancelled = true
                box.items.forEach { $0.cleanup() }
                box.items.removeAll()
                box.cancel()
            }
            var toCancel = [NWConnection]()
            for (key, owner) in sessionOwners where owner == id {
                if let conn = sessions[key] { toCancel.append(conn) }
                incomingConnections[key] = nil
            }
            pendingQueues[id] = nil
            if activePhoneId == id {
                activePhoneId = phones.first?.id
            }
            try credentials.savePhones(phones, activeId: activePhoneId)
            return (target, toCancel)
        }
        connectionsToCancel.forEach { $0.forceCancel() }
        if let removed {
            ui?.event("已移除设备  ·  \(removed.name)", file: nil)
            ui?.stateChanged()
        }
    }

    func revoke() throws {
        try lock.withLock {
            phones.removeAll()
            activePhoneId = nil
            try credentials.savePhones([], activeId: nil)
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

    private static func validateFiles(_ files: [URL]) throws {
        for file in files {
            guard file.isFileURL, FileManager.default.isReadableFile(atPath: file.path),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]),
                  (values.isDirectory == true || (values.isRegularFile == true && (values.fileSize ?? -1) >= 0)) else {
                throw ShareError("无法读取项目：\(file.lastPathComponent)")
            }
        }
    }

    private static func prepareFiles(_ files: [URL]) throws -> [Outbound] {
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
        return prepared.enumerated().map { index, item in
            defer { offset += item.size }
            return Outbound.file(SendTask(
                url: item.sendURL,
                sourceURL: item.sourceURL,
                cleanupDir: item.cleanupDir,
                batch: Batch(index: Int32(index + 1), count: Int32(prepared.count), offset: offset, total: total)
            ))
        }
    }

    private static func coalesceToPending(_ items: [Outbound]) -> [PendingOutbound] {
        var result = [PendingOutbound]()
        var fileGroup = [URL]()
        func flushFiles() {
            if !fileGroup.isEmpty {
                result.append(.files(fileGroup))
                fileGroup.removeAll(keepingCapacity: true)
            }
        }
        for item in items {
            switch item {
            case .file(let task):
                fileGroup.append(task.sourceURL)
            case .text(let content):
                flushFiles()
                result.append(.text(content))
            }
        }
        flushFiles()
        return result
    }

    @discardableResult
    func enqueue(_ files: [URL], targetPhoneId: String? = nil) throws -> Bool {
        guard !files.isEmpty else { return false }
        guard files.count <= 2048 else { throw ShareError("请分批发送，每次最多选择 2048 个项目") }

        let (targetId, isOnline): (String?, Bool) = lock.withLock {
            let target: Phone?
            if let explicitId = targetPhoneId {
                target = phones.first(where: { $0.id == explicitId })
            } else {
                target = activePhoneLocked
            }
            guard let target else { return (nil, false) }
            return (target.id, outboxes[target.id] != nil)
        }
        guard let targetId else {
            throw ShareError(targetPhoneId != nil ? "原目标设备已不在白名单中" : "尚未配对手机")
        }

        if !isOnline {
            try Self.validateFiles(files)
            let queued = try lock.withLock { () -> Bool in
                guard phones.contains(where: { $0.id == targetId }) else {
                    throw ShareError(targetPhoneId != nil ? "原目标设备已不在白名单中" : "尚未配对手机")
                }
                if outboxes[targetId] != nil { return false }
                guard pendingItemCountLocked(for: targetId) + files.count <= 2048 else {
                    throw ShareError("待发队列已满，请分批发送")
                }
                pendingQueues[targetId, default: []].append(.files(files))
                ui?.event("手机未在线，已暂存 \(files.count) 个项目，上线后自动发送", file: nil)
                return true
            }
            if queued {
                ui?.stateChanged()
                return true
            }
        }

        let tasks = try Self.prepareFiles(files)
        do {
            let queued = try lock.withLock { () -> Bool in
                guard phones.contains(where: { $0.id == targetId }) else {
                    throw ShareError(targetPhoneId != nil ? "原目标设备已不在白名单中" : "尚未配对手机")
                }
                guard let box = outboxes[targetId] else {
                    tasks.forEach { $0.cleanup() }
                    guard pendingItemCountLocked(for: targetId) + files.count <= 2048 else {
                        throw ShareError("待发队列已满，请分批发送")
                    }
                    pendingQueues[targetId, default: []].append(.files(files))
                    ui?.event("手机未在线，已暂存 \(files.count) 个项目，上线后自动发送", file: nil)
                    return true
                }
                guard tasks.count + box.items.count <= 2048 else { throw ShareError("发送队列已满，请分批发送") }
                box.items.append(contentsOf: tasks)
                let fileCount = box.items.reduce(0) { count, item in
                    if case .file = item { return count + 1 }
                    return count
                }
                ui?.event("待发送  ·  \(fileCount) 个文件", file: nil)
                for _ in tasks { box.wake.signal() }
                return false
            }
            if queued { ui?.stateChanged() }
            return queued
        } catch {
            tasks.forEach { $0.cleanup() }
            throw error
        }
    }

    @discardableResult
    func sendText(_ text: String, targetPhoneId: String? = nil) throws -> Bool {
        let trimmed = text.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { throw ShareError("发送内容不能为空") }
        guard text.utf8.count <= Wire.maxTextBytes else { throw ShareError("文本内容超过 1 MB 上限") }
        let queued = try lock.withLock { () -> Bool in
            let target: Phone?
            if let explicitId = targetPhoneId {
                target = phones.first(where: { $0.id == explicitId })
            } else {
                target = activePhoneLocked
            }
            guard let target else {
                throw ShareError(targetPhoneId != nil ? "原目标设备已不在白名单中" : "尚未配对手机")
            }
            guard let box = outboxes[target.id] else {
                guard pendingItemCountLocked(for: target.id) < 2048 else { throw ShareError("待发队列已满，请稍后再试") }
                pendingQueues[target.id, default: []].append(.text(text))
                ui?.event("手机未在线，已暂存文本，上线后自动发送", file: nil)
                return true
            }
            guard box.supportsText else { throw ShareError("手机端版本较旧，请升级后使用文本互传") }
            guard box.items.count < 2048 else { throw ShareError("发送队列已满，请稍后再试") }
            box.items.append(.text(text))
            box.wake.signal()
            return false
        }
        if queued { ui?.stateChanged() }
        return queued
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
                    self.sessionOwners[key] = nil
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
        guard let matched = lock.withLock({ () -> Phone? in
            guard let found = matchPhoneLocked(candidate) else { return nil }
            sessionOwners[key] = found.id
            return found
        }) else {
            try channel.reply(Wire.denied)
            return
        }
        channel.timeout = 60
        if mode == Wire.watch || mode == Wire.watchBatch || mode == Wire.watchV2 {
            try watch(channel, phoneId: matched.id, token: candidate,
                      batches: mode == Wire.watchBatch || mode == Wire.watchV2,
                      supportsText: mode == Wire.watchV2)
        } else if mode == Wire.upload || mode == Wire.uploadBatch {
            lock.withLock { incomingConnections[key] = channel.connection }
            guard isPhoneAuthorized(matched.id) else {
                try? channel.reply(Wire.denied)
                return
            }
            try channel.reply(Wire.ok)
            let type: UInt8 = try channel.readNumber()
            guard type == Wire.file else { return }
            let batch = mode == Wire.uploadBatch ? try Batch.read(from: channel) : .single
            let meter = TransferMeter(sending: false, batch: batch, ui: ui)
            let destination = folder
            do {
                let target = try FileTransfer(channel: channel, meter: meter).receive(in: destination) { [weak self] in
                    self?.isPhoneAuthorized(matched.id) ?? false
                }
                meter.finish(true)
                ui?.event("已接收", file: target)
                try? channel.reply(Wire.ok)
            } catch {
                meter.finish(false)
                try? channel.reply(Wire.error)
                ui?.event("接收中断  ·  " + error.localizedDescription, file: nil)
            }
        } else if mode == Wire.uploadText {
            guard isPhoneAuthorized(matched.id) else {
                try? channel.reply(Wire.denied)
                return
            }
            try channel.reply(Wire.ok)
            let type: UInt8 = try channel.readNumber()
            guard type == Wire.text else { return }
            do {
                let content = try channel.readTextPayload()
                guard isPhoneAuthorized(matched.id) else {
                    try? channel.reply(Wire.denied)
                    return
                }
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
            guard !pairing, until > Date() else { return false }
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
            guard !stopped, until > Date() else { return false }
            phones.append(paired)
            activePhoneId = paired.id
            try credentials.savePhones(phones, activeId: activePhoneId)
            until = .distantPast
            return true
        }
        guard saved else { try channel.reply(Wire.denied); return }
        try channel.send(Data([Wire.ok]) + Wire.encode(paired.token))
        ui?.event("已加入白名单  ·  " + name, file: nil)
    }

    private func watch(_ channel: Channel, phoneId: String, token: String, batches: Bool, supportsText: Bool) throws {
        let box = Outbox(channel, supportsText: supportsText)
        let accepted = lock.withLock {
            guard !stopped, let matched = matchPhoneLocked(token), matched.id == phoneId else { return false }
            outboxes[phoneId]?.cancel()
            outboxes[phoneId] = box
            if activePhoneId == nil { activePhoneId = phoneId }
            return true
        }
        guard accepted else { return }
        channel.connection.stateUpdateHandler = { [weak self, weak box] state in
            guard let self, let box else { return }
            switch state {
            case .failed, .cancelled:
                self.lock.withLock { box.connectionFailed = true }
                box.wake.signal()
            default: break
            }
        }
        var peerRejectedCurrent: SendTask?
        var requeueCurrent: Outbound?
        defer {
            channel.connection.stateUpdateHandler = nil
            let (rejectedURLs, requeuedCount, cancelled) = lock.withLock { () -> ([URL], Int, Bool) in
                if outboxes[phoneId] === box { outboxes[phoneId] = nil }
                let stillPaired = !stopped && phones.contains(where: { $0.id == phoneId })
                if box.userCancelled || !stillPaired {
                    requeueCurrent?.cleanup()
                    peerRejectedCurrent?.cleanup()
                    box.items.forEach { $0.cleanup() }
                    box.items.removeAll()
                    return ([], 0, true)
                }
                if let rejected = peerRejectedCurrent {
                    var urls = [rejected.sourceURL]
                    let restFiles = box.items.compactMap { item -> URL? in
                        if case .file(let task) = item { return task.sourceURL }
                        return nil
                    }
                    urls.append(contentsOf: restFiles)
                    rejected.cleanup()
                    box.items.forEach { $0.cleanup() }
                    box.items.removeAll()
                    return (urls, 0, false)
                }
                var toRequeue = [Outbound]()
                if let current = requeueCurrent { toRequeue.append(current) }
                toRequeue.append(contentsOf: box.items)
                box.items.removeAll()
                let pendingEntries = Self.coalesceToPending(toRequeue)
                let existingCount = pendingItemCountLocked(for: phoneId)
                let addCount = pendingEntries.reduce(0) { $0 + $1.itemCount }
                var actuallyRequeued = 0
                if !pendingEntries.isEmpty, existingCount + addCount <= 2048 {
                    pendingQueues[phoneId, default: []].insert(contentsOf: pendingEntries, at: 0)
                    actuallyRequeued = addCount
                }
                toRequeue.forEach { $0.cleanup() }
                return ([], actuallyRequeued, false)
            }
            if !cancelled {
                if requeuedCount > 0 {
                    ui?.event("连接已断开，已将 \(requeuedCount) 个项目转入待发队列，手机上线后自动续发", file: nil)
                }
                if !rejectedURLs.isEmpty {
                    ui?.failedBatch(rejectedURLs, phoneId: phoneId)
                }
            }
            ui?.stateChanged()
        }
        try channel.reply(Wire.ok)
        ui?.stateChanged()
        let staged = lock.withLock { () -> [PendingOutbound] in
            guard outboxes[phoneId] === box, let items = pendingQueues[phoneId], !items.isEmpty else { return [] }
            pendingQueues[phoneId] = nil
            return items
        }
        if !staged.isEmpty {
            let totalStaged = staged.reduce(0) { $0 + $1.itemCount }
            ui?.event("手机已上线，自动发送暂存的 \(totalStaged) 个项目", file: nil)
            ui?.stateChanged()
            var preparedItems = [Outbound]()
            for item in staged {
                switch item {
                case .files(let urls):
                    let existing = urls.filter { FileManager.default.isReadableFile(atPath: $0.path) }
                    if existing.count < urls.count {
                        ui?.event("部分暂存文件已移动或删除，已跳过", file: nil)
                    }
                    if !existing.isEmpty {
                        do {
                            let tasks = try Self.prepareFiles(existing)
                            preparedItems.append(contentsOf: tasks)
                        } catch {
                            ui?.event("暂存文件准备失败  ·  \(error.localizedDescription)", file: nil)
                        }
                    }
                case .text(let content):
                    if box.supportsText {
                        preparedItems.append(.text(content))
                    } else {
                        ui?.event("手机端版本较旧，已跳过暂存文本", file: nil)
                    }
                }
            }
            if !preparedItems.isEmpty {
                let inserted = lock.withLock { () -> Bool in
                    guard outboxes[phoneId] === box, !box.connectionFailed else { return false }
                    box.items.append(contentsOf: preparedItems)
                    for _ in preparedItems { box.wake.signal() }
                    return true
                }
                if !inserted {
                    preparedItems.forEach { $0.cleanup() }
                    lock.withLock {
                        pendingQueues[phoneId, default: []].insert(contentsOf: staged, at: 0)
                    }
                    return
                }
            }
        }
        while true {
            let result = box.wake.wait(timeout: .now() + 20)
            let next: (Bool, Outbound?) = lock.withLock {
                guard outboxes[phoneId] === box, !box.connectionFailed else { return (false, nil) }
                return (true, result == .success && !box.items.isEmpty ? box.items.removeFirst() : nil)
            }
            guard next.0 else { return }
            if let item = next.1 {
                switch item {
                case .file(let task):
                    let url = task.url
                    let meter = TransferMeter(sending: true, batch: task.batch, ui: ui)
                    channel.timeout = 60
                    do {
                        try FileTransfer(channel: channel, meter: meter).send(url, metadata: batches ? task.batch : nil)
                        task.cleanup()
                        meter.finish(true)
                        ui?.event("已发送", file: task.sourceURL)
                    } catch {
                        meter.finish(false)
                        if lock.withLock({ box.userCancelled }) {
                            task.cleanup()
                        } else if error is PeerRejectedError {
                            peerRejectedCurrent = task
                            ui?.event("发送失败  ·  \(url.lastPathComponent)  \(error.localizedDescription)", file: nil)
                        } else {
                            requeueCurrent = .file(task)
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
                            if error is PeerRejectedError {
                                ui?.event("发送文本失败  ·  \(error.localizedDescription)", file: nil)
                            } else {
                                requeueCurrent = .text(content)
                            }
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
