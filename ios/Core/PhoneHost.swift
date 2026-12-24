import Foundation
import Network
import Security
import Darwin

struct HostPhone: Codable, Identifiable, Equatable {
    let id: String
    let token: String
    var name: String

    init(id: String? = nil, token: String, name: String) {
        self.id = id ?? String(token.prefix(16))
        self.token = token
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed.isEmpty ? "手机" : trimmed
    }

    func accepts(_ candidate: String) -> Bool {
        let bytes = Array(candidate.utf8)
        guard bytes.count == 64 else { return false }
        return zip(bytes, token.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

struct HostDeviceSnapshot: Identifiable, Equatable {
    let id: String
    let name: String
    let online: Bool
    let active: Bool
}

struct HostApprovalRequest: Identifiable {
    let id = UUID()
    let deviceName: String
    let code: String
    let respond: (Bool) -> Void
}

private struct HostPhonesPayload: Codable {
    var activeId: String?
    var phones: [HostPhone]
}

/// Native iOS 15+ MyShare/1 TLS host enabling direct phone-to-phone transfer
/// (iOS <-> iOS, iOS <-> Android) using the exact same protocol as Mac Host.
final class PhoneHost: ObservableObject {
    static let maxPending = 500
    private static let maxSessions = 12

    private struct PendingItem {
        let files: [URL]?
        let text: String?
        let cleanupOnDone: Bool
        var count: Int { files?.count ?? 1 }
    }

    private struct FileTask {
        let url: URL
        let batch: WireBatch
        let batchId: UInt64
        let cleanupOnDone: Bool
    }

    private enum OutboundItem {
        case file(FileTask)
        case text(String)
    }

    private final class Outbox {
        let wire: WireClient
        let batches: Bool
        let supportsText: Bool
        var items = [OutboundItem]()
        var inFlight: OutboundItem?
        var userCancelled = false
        var transferred = false
        var connectionFailed = false
        let wake = DispatchSemaphore(value: 0)

        init(wire: WireClient, batches: Bool, supportsText: Bool) {
            self.wire = wire
            self.batches = batches
            self.supportsText = supportsText
        }

        func cancel() {
            wire.close()
            wake.signal()
        }
    }

    @Published private(set) var running: Bool = false
    @Published private(set) var addresses: [String] = []
    @Published private(set) var devices: [HostDeviceSnapshot] = []
    @Published private(set) var activeName: String?
    @Published private(set) var activeId: String?
    @Published private(set) var online: Bool = false
    @Published private(set) var pairingRemaining: Int = 0
    @Published private(set) var pendingCount: Int = 0
    @Published var approvalRequest: HostApprovalRequest?

    let configDir: URL
    let receiveFolder: URL
    let port: UInt16
    let loopback: Bool

    // Hooks wired to ShareClient so history, progress bars, toasts and wake lock are shared seamlessly.
    var onHistoryRecord: ((HistoryRecord) -> Void)?
    var onProgressUpdate: ((TransferSnapshot?, Bool) -> Void)?
    var onStatusMessage: ((String) -> Void)?
    var onToast: ((String) -> Void)?
    var onTransferActivityChanged: ((Bool) -> Void)?

    private let lock = NSLock()
    private let netQueue = DispatchQueue(label: "cn.myshare.ios.host.net", qos: .userInitiated)
    private let discoveryQueue = DispatchQueue(label: "cn.myshare.ios.host.disc", qos: .utility)

    private var identity: LocalIdentity?
    private var listener: NWListener?
    private var discoverySource: DispatchSourceRead?
    private var phones = [HostPhone]()
    private var currentActiveId: String?
    private var nextBatchId: UInt64 = 1
    private var pairingUntil = Date.distantPast
    private var pairingBusy = false
    private var isStarting = false
    private var isStopped = true

    private var sessions = [ObjectIdentifier: NWConnection]()
    private var sessionOwners = [ObjectIdentifier: String]()
    private var incomingConnections = [ObjectIdentifier: NWConnection]()
    private var outboxes = [String: Outbox]()
    private var pendingByPhone = [String: [PendingItem]]()
    private var activeTransfers = 0
    private var countdownTimer: DispatchSourceTimer?

    private var phonesFileURL: URL { configDir.appendingPathComponent("host_phones.json") }

    var pin: String {
        lock.synced { identity?.pin ?? LocalIdentity.peekPin(directory: configDir) }
    }

    init(configDir: URL, receiveFolder: URL, port: UInt16 = WireProtocol.port, loopback: Bool = false) {
        self.configDir = configDir
        self.receiveFolder = receiveFolder
        self.port = port
        self.loopback = loopback
        loadPhones()
        let initial = currentStateSnapshot()
        self.running = initial.running
        self.addresses = initial.addresses
        self.devices = initial.devices
        self.activeName = initial.activeName
        self.activeId = initial.activeId
        self.online = initial.online
        self.pairingRemaining = initial.pairingRemaining
        self.pendingCount = initial.pendingCount
    }

    var isRunningNow: Bool {
        lock.synced { !isStopped && listener != nil }
    }

    func currentDeviceSnapshots() -> (running: Bool, devices: [HostDeviceSnapshot]) {
        lock.synced {
            let isOn = !isStopped && listener != nil
            let active = activePhoneLocked
            let list = phones.map { p in
                HostDeviceSnapshot(
                    id: p.id,
                    name: p.name,
                    online: outboxes[p.id] != nil,
                    active: p.id == active?.id
                )
            }
            return (isOn, list)
        }
    }

    deinit {
        shutdownForDeinit()
    }

    func shutdownForDeinit() {
        performStop(publish: false)
    }

    func start() throws {
        let canStart = lock.synced { () -> Bool in
            if (!isStopped && listener != nil) || isStarting { return false }
            isStarting = true
            return true
        }
        if !canStart { return }
        defer { lock.synced { isStarting = false } }

        let id = try LocalIdentity.loadOrCreate(directory: configDir)

        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, id.identity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: tls, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(
            host: .ipv4(loopback ? .loopback : .any),
            port: NWEndpoint.Port(rawValue: port)!
        )
        let nwListener = try NWListener(using: params)
        nwListener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        let readyGate = DispatchSemaphore(value: 0)
        var startError: Error?
        let signaledLock = NSLock()
        var signaled = false

        nwListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                let shouldSignal = signaledLock.synced { () -> Bool in
                    if signaled { return false }
                    signaled = true
                    return true
                }
                if shouldSignal { readyGate.signal() }
                self?.publishState()
            case .failed(let error):
                let shouldSignal = signaledLock.synced { () -> Bool in
                    if signaled { return false }
                    signaled = true
                    startError = error
                    return true
                }
                if shouldSignal { readyGate.signal() }
                self?.onStatusMessage?("监听失败，请检查端口 \(self?.port ?? WireProtocol.port)")
                self?.stop()
            default:
                break
            }
        }

        lock.synced {
            self.identity = id
            self.listener = nwListener
            self.isStopped = false
        }
        nwListener.start(queue: netQueue)

        let waitRes = readyGate.wait(timeout: .now() + .seconds(5))
        if waitRes != .success {
            stop()
            throw ClientError("启动本机接收端超时")
        }
        if let err = startError {
            stop()
            throw ClientError("启动本机接收端失败：\(err.localizedDescription)")
        }

        startDiscovery(pin: id.pin)
        publishState()
    }

    func stop() {
        performStop(publish: true)
    }

    private func performStop(publish: Bool) {
        let (oldListener, oldDisc, oldTimer, toCancel): (NWListener?, DispatchSourceRead?, DispatchSourceTimer?, [NWConnection]) = lock.synced {
            isStopped = true
            pairingUntil = .distantPast
            let l = listener
            let d = discoverySource
            let t = countdownTimer
            listener = nil
            discoverySource = nil
            countdownTimer = nil
            for box in outboxes.values {
                box.userCancelled = true
                box.items.removeAll()
                box.cancel()
            }
            outboxes.removeAll()
            let conns = Array(sessions.values)
            sessions.removeAll()
            sessionOwners.removeAll()
            incomingConnections.removeAll()
            return (l, d, t, conns)
        }
        oldTimer?.cancel()
        oldDisc?.cancel()
        oldListener?.cancel()
        toCancel.forEach { $0.forceCancel() }
        if publish {
            DispatchQueue.main.async { self.approvalRequest = nil }
            publishState()
        }
    }

    func setPairing(_ open: Bool) {
        lock.synced {
            pairingUntil = open ? Date().addingTimeInterval(120) : .distantPast
            countdownTimer?.cancel()
            countdownTimer = nil
            if open && !isStopped {
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + 1, repeating: 1)
                timer.setEventHandler { [weak self] in
                    guard let self else { return }
                    let remain = self.lock.synced { max(0, Int(ceil(self.pairingUntil.timeIntervalSinceNow))) }
                    self.publishState()
                    if remain <= 0 {
                        self.lock.synced {
                            self.countdownTimer?.cancel()
                            self.countdownTimer = nil
                        }
                    }
                }
                countdownTimer = timer
                timer.resume()
            }
        }
        publishState()
    }

    func selectPhone(_ id: String) {
        let selected: String? = lock.synced {
            guard let found = phones.first(where: { $0.id == id }) else { return nil }
            guard currentActiveId != id else { return nil }
            currentActiveId = id
            savePhonesLocked()
            return found.name
        }
        if let selected {
            onStatusMessage?("已切换目标手机  ·  \(selected)")
            onToast?("已切换到 \(selected)")
            publishState()
        }
    }

    func removePhone(_ id: String) {
        let (removed, toCancel): (HostPhone?, [NWConnection]) = lock.synced {
            guard let idx = phones.firstIndex(where: { $0.id == id }) else { return (nil, []) }
            let target = phones.remove(at: idx)
            if let box = outboxes.removeValue(forKey: id) {
                box.userCancelled = true
                box.items.removeAll()
                box.cancel()
            }
            var conns = [NWConnection]()
            for (k, owner) in sessionOwners where owner == id {
                if let c = sessions[k] { conns.append(c) }
                incomingConnections[k] = nil
            }
            let pending = pendingByPhone.removeValue(forKey: id) ?? []
            for p in pending where p.cleanupOnDone {
                p.files?.forEach { Self.cleanupStagedFile($0) }
            }
            if currentActiveId == id {
                currentActiveId = phones.first?.id
            }
            savePhonesLocked()
            return (target, conns)
        }
        toCancel.forEach { $0.forceCancel() }
        if let removed {
            onStatusMessage?("已移除配对手机  ·  \(removed.name)")
            onToast?("已移除 \(removed.name)")
            publishState()
        }
    }

    func revokeAll() {
        let toCancel: [NWConnection] = lock.synced {
            phones.removeAll()
            currentActiveId = nil
            pairingUntil = .distantPast
            for list in pendingByPhone.values {
                for p in list where p.cleanupOnDone {
                    p.files?.forEach { Self.cleanupStagedFile($0) }
                }
            }
            pendingByPhone.removeAll()
            for box in outboxes.values {
                box.userCancelled = true
                box.items.removeAll()
                box.cancel()
            }
            outboxes.removeAll()
            let conns = Array(sessions.values)
            incomingConnections.removeAll()
            savePhonesLocked()
            return conns
        }
        toCancel.forEach { $0.forceCancel() }
        onStatusMessage?("已清空本机接收端白名单")
        onToast?("已清空配对手机")
        publishState()
    }

    func clearPendingQueue() {
        let (removed, count): ([PendingItem], Int) = lock.synced {
            guard let active = activePhoneLocked else { return ([], 0) }
            let items = pendingByPhone.removeValue(forKey: active.id) ?? []
            let total = items.reduce(0) { $0 + $1.count }
            return (items, total)
        }
        for p in removed where p.cleanupOnDone {
            p.files?.forEach { Self.cleanupStagedFile($0) }
        }
        if count > 0 {
            onStatusMessage?("已清空 \(count) 个待发暂存项目")
            onToast?("已清空 \(count) 个待发项目")
        }
        publishState()
    }

    func cancelSending() {
        let cancelled = lock.synced { () -> Bool in
            guard let id = activePhoneLocked?.id, let box = outboxes[id] else { return false }
            box.userCancelled = true
            box.items.removeAll()
            box.cancel()
            return true
        }
        if cancelled {
            onProgressUpdate?(nil, true)
            onStatusMessage?("已取消发送，等待对方手机重连")
        }
    }

    func cancelReceiving() {
        let targets: [NWConnection] = lock.synced {
            let list = Array(incomingConnections.values)
            incomingConnections.removeAll()
            return list
        }
        guard !targets.isEmpty else { return }
        targets.forEach { $0.forceCancel() }
        onProgressUpdate?(nil, false)
        onStatusMessage?("已取消接收")
    }

    @discardableResult
    func sendFiles(_ files: [URL], cleanupOnDone: Bool = false, targetPhoneId: String? = nil) -> Bool {
        guard !files.isEmpty else { return false }
        let result: Result<Bool, ClientError> = lock.synced {
            let target = resolveTargetLocked(targetPhoneId)
            guard let target else {
                return .failure(ClientError("尚未有已配对的手机"))
            }
            guard let box = outboxes[target.id] else {
                guard totalPendingLocked() + files.count <= Self.maxPending else {
                    return .failure(ClientError("待发队列已满（上限 \(Self.maxPending) 个项目），未入队"))
                }
                pendingByPhone[target.id, default: []].append(
                    PendingItem(files: files, text: nil, cleanupOnDone: cleanupOnDone)
                )
                return .success(true)
            }
            guard box.items.count + files.count <= Self.maxPending else {
                return .failure(ClientError("发送队列已满，请分批发送"))
            }
            enqueuePreparedFilesLocked(box, files: files, cleanupOnDone: cleanupOnDone)
            return .success(false)
        }
        switch result {
        case .success(let queued):
            if queued {
                let msg = "对方手机暂未在线，已暂存 \(files.count) 个文件，上线后自动发送"
                onStatusMessage?(msg)
                onToast?(msg)
            } else {
                onStatusMessage?("待发送  ·  \(files.count) 个文件")
            }
            publishState()
            return queued
        case .failure(let err):
            if cleanupOnDone { files.forEach { Self.cleanupStagedFile($0) } }
            let msg = err.localizedDescription
            onStatusMessage?(msg)
            onToast?(msg)
            return false
        }
    }

    @discardableResult
    func sendText(_ text: String, targetPhoneId: String? = nil) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onToast?("发送内容不能为空")
            return false
        }
        guard text.utf8.count <= WireProtocol.maxTextBytes else {
            onToast?("文本内容超过 1 MB 上限")
            return false
        }
        let result: Result<Bool, ClientError> = lock.synced {
            let target = resolveTargetLocked(targetPhoneId)
            guard let target else {
                return .failure(ClientError("尚未有已配对的手机"))
            }
            guard let box = outboxes[target.id] else {
                guard totalPendingLocked() + 1 <= Self.maxPending else {
                    return .failure(ClientError("待发队列已满（上限 \(Self.maxPending) 个项目），未入队"))
                }
                pendingByPhone[target.id, default: []].append(
                    PendingItem(files: nil, text: text, cleanupOnDone: false)
                )
                return .success(true)
            }
            guard box.supportsText else {
                return .failure(ClientError("对方版本较旧，不支持文本互传"))
            }
            guard box.items.count < Self.maxPending else {
                return .failure(ClientError("发送队列已满，请稍后再试"))
            }
            box.items.append(.text(text))
            box.wake.signal()
            return .success(false)
        }
        switch result {
        case .success(let queued):
            if queued {
                let msg = "对方手机暂未在线，已暂存文本，上线后自动发送"
                onStatusMessage?(msg)
                onToast?(msg)
            }
            publishState()
            return queued
        case .failure(let err):
            let msg = err.localizedDescription
            onStatusMessage?(msg)
            onToast?(msg)
            return false
        }
    }

    // MARK: - Discovery Responder

    private func startDiscovery(pin: String) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = port.bigEndian
        local.sin_addr.s_addr = loopback ? inet_addr("127.0.0.1") : INADDR_ANY
        let bindRes = withUnsafePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd)
            return
        }
        let reply = Data("\(WireProtocol.here) \(pin)".utf8)
        let query = Array(WireProtocol.find.utf8)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: discoveryQueue)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var packet = [UInt8](repeating: 0, count: 128)
            var peer = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &packet, 128, 0, $0, &length)
                }
            }
            guard n == query.count, packet.prefix(n).elementsEqual(query) else { return }
            var hostBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddr = peer.sin_addr
            guard inet_ntop(AF_INET, &sinAddr, &hostBuf, socklen_t(INET_ADDRSTRLEN)) != nil,
                  WireProtocol.isLocalIPv4(String(cString: hostBuf)) else { return }
            let enabled = self.lock.synced {
                !self.isStopped && (!self.phones.isEmpty || self.pairingUntil > Date())
            }
            guard enabled else { return }
            _ = withUnsafePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { dest in
                    reply.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, dest, length) }
                }
            }
        }
        lock.synced { discoverySource = source }
        source.resume()
    }

    // MARK: - Connection Handling

    private func acceptsEndpoint(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        let ipString: String
        switch host {
        case .ipv4(let v4):
            ipString = v4.debugDescription
        case .ipv6(let v6):
            if let v4 = v6.asIPv4 { ipString = v4.debugDescription } else { return false }
        default:
            return false
        }
        return WireProtocol.isLocalIPv4(ipString)
    }

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        let allowed = lock.synced { () -> Bool in
            guard !isStopped, acceptsEndpoint(connection.endpoint), sessions.count < Self.maxSessions else {
                return false
            }
            sessions[key] = connection
            return true
        }
        guard allowed else { connection.cancel(); return }
        connection.start(queue: netQueue)
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                self.lock.synced {
                    self.sessions[key] = nil
                    self.sessionOwners[key] = nil
                    self.incomingConnections[key] = nil
                }
                connection.cancel()
            }
            do {
                let wire = WireClient.accepted(connection, pin: self.pin)
                try self.handle(wire, key: key)
            } catch {
                // Ignore unrecognized or dropped connections
            }
        }
    }

    private func handle(_ wire: WireClient, key: ObjectIdentifier) throws {
        wire.timeout = 15
        guard try wire.readUTF() == WireProtocol.hello else { return }
        let mode: UInt8 = try wire.readNumber()
        wire.mode = mode
        if mode == WireProtocol.pair {
            try handlePair(wire)
            return
        }
        let candidate = try wire.readUTF()
        guard let matched: HostPhone = lock.synced({
            guard let found = matchPhoneLocked(candidate) else { return nil }
            sessionOwners[key] = found.id
            return found
        }) else {
            try wire.reply(WireProtocol.denied)
            return
        }
        wire.timeout = 60
        if mode == WireProtocol.watch || mode == WireProtocol.watchBatch || mode == WireProtocol.watchV2 {
            try handleWatch(
                wire,
                phoneId: matched.id,
                phoneName: matched.name,
                batches: mode == WireProtocol.watchBatch || mode == WireProtocol.watchV2,
                supportsText: mode == WireProtocol.watchV2
            )
        } else if mode == WireProtocol.upload || mode == WireProtocol.uploadBatch {
            lock.synced { incomingConnections[key] = wire.connection }
            guard isAuthorized(matched.id) else {
                try? wire.reply(WireProtocol.denied)
                return
            }
            try wire.reply(WireProtocol.ok)
            let type: UInt8 = try wire.readNumber()
            guard type == WireProtocol.file else { return }
            let batch = try wire.readBatch()
            beginTransferActivity()
            defer { endTransferActivity() }
            let meter = ClientTransferMeter(outgoing: false, batch: batch, name: "") { [weak self] snap in
                self?.onProgressUpdate?(snap, false)
            }
            do {
                let saved = try wire.receiveFile(in: receiveFolder, batch: batch, progress: meter) { [weak self] in
                    self?.isAuthorized(matched.id) ?? false
                }
                let suffix = batch.count > 1 ? "  (\(batch.index)/\(batch.count))" : ""
                onStatusMessage?("已接收  ·  \(saved.name)\(suffix)")
                onHistoryRecord?(HistoryRecord(
                    sending: false, isText: false, title: saved.name,
                    meta: TransferSnapshot.formatBytes(saved.bytes),
                    filePath: saved.url.path
                ))
                meter.complete()
            } catch {
                onProgressUpdate?(nil, false)
                onStatusMessage?("接收中断  ·  \(error.localizedDescription)")
            }
        } else if mode == WireProtocol.uploadText {
            guard isAuthorized(matched.id) else {
                try? wire.reply(WireProtocol.denied)
                return
            }
            try wire.reply(WireProtocol.ok)
            let type: UInt8 = try wire.readNumber()
            guard type == WireProtocol.text else { return }
            do {
                let content = try wire.receiveText()
                guard isAuthorized(matched.id) else { return }
                let preview = Self.clipText(content)
                onStatusMessage?("已接收文本  ·  \(preview)")
                onHistoryRecord?(HistoryRecord(
                    sending: false, isText: true, title: preview,
                    meta: "\(content.count) 字", textContent: content
                ))
            } catch {
                onStatusMessage?("接收文本失败  ·  \(error.localizedDescription)")
            }
        }
    }

    private func handlePair(_ wire: WireClient) throws {
        let allowed = lock.synced { () -> Bool in
            guard !pairingBusy, pairingUntil > Date() else { return false }
            pairingBusy = true
            return true
        }
        guard allowed else {
            try wire.reply(WireProtocol.denied)
            return
        }
        defer { lock.synced { pairingBusy = false } }

        try wire.reply(WireProtocol.ok)
        let name = String(WireProtocol.safeName(try wire.readUTF()).prefix(60))
        let nonce = Self.randomHex(3)
        try wire.writeUTF(nonce)
        let code = WireProtocol.pairCode(pin: pin, nonce: nonce)

        let gate = DispatchSemaphore(value: 0)
        var approved = false
        let decidedLock = NSLock()
        var decided = false

        DispatchQueue.main.async {
            self.approvalRequest = HostApprovalRequest(deviceName: name, code: code) { choice in
                let shouldSignal = decidedLock.synced { () -> Bool in
                    if decided { return false }
                    decided = true
                    approved = choice
                    return true
                }
                if shouldSignal {
                    self.approvalRequest = nil
                    gate.signal()
                }
            }
        }

        let waited = gate.wait(timeout: .now() + .seconds(90))
        DispatchQueue.main.async { self.approvalRequest = nil }
        guard waited == .success, approved else {
            try wire.reply(WireProtocol.denied)
            return
        }

        wire.timeout = 90
        try wire.check()
        let token = Self.randomHex(32)
        let phone = HostPhone(token: token, name: name)
        let saved = lock.synced { () -> Bool in
            guard !isStopped, pairingUntil > Date() else { return false }
            phones.append(phone)
            currentActiveId = phone.id
            savePhonesLocked()
            pairingUntil = .distantPast
            countdownTimer?.cancel()
            countdownTimer = nil
            return true
        }
        guard saved else {
            try wire.reply(WireProtocol.denied)
            return
        }
        try wire.send(Data([WireProtocol.ok]) + (try WireProtocol.encodeUTF(token)))
        onStatusMessage?("已加入接收端白名单  ·  \(name)")
        onToast?("已配对手机：\(name)")
        publishState()
    }

    private func handleWatch(_ wire: WireClient, phoneId: String, phoneName: String,
                             batches: Bool, supportsText: Bool) throws {
        let box = Outbox(wire: wire, batches: batches, supportsText: supportsText)
        let (accepted, oldBox, carriedCount): (Bool, Outbox?, Int) = lock.synced {
            guard !isStopped, isAuthorizedLocked(phoneId) else { return (false, nil, 0) }
            let previous = outboxes[phoneId]
            outboxes[phoneId] = box
            if currentActiveId == nil { currentActiveId = phoneId }
            var carried = 0
            if let previous {
                previous.connectionFailed = true
                if !previous.userCancelled && !previous.transferred {
                    previous.transferred = true
                    if let activeItem = previous.inFlight {
                        if case .text = activeItem, !box.supportsText {
                            // skip unsupported text
                        } else {
                            box.items.append(activeItem)
                            box.wake.signal()
                            carried += 1
                        }
                        previous.inFlight = nil
                    }
                    for item in previous.items {
                        if case .text = item, !box.supportsText { continue }
                        box.items.append(item)
                        box.wake.signal()
                        carried += 1
                    }
                    previous.items.removeAll()
                } else {
                    previous.inFlight = nil
                    previous.items.removeAll()
                }
            }
            return (true, previous, carried)
        }
        guard accepted else { return }
        oldBox?.cancel()

        wire.connection.stateUpdateHandler = { [weak self, weak box] state in
            guard let self, let box else { return }
            switch state {
            case .failed, .cancelled:
                self.lock.synced { box.connectionFailed = true }
                box.wake.signal()
            default:
                break
            }
        }

        defer {
            wire.connection.stateUpdateHandler = nil
            let requeued: Int = lock.synced {
                if outboxes[phoneId] === box { outboxes[phoneId] = nil }
                let stillPaired = !isStopped && isAuthorizedLocked(phoneId)
                if box.userCancelled || box.transferred || !stillPaired {
                    box.inFlight = nil
                    box.items.removeAll()
                    return 0
                }
                var remaining = [OutboundItem]()
                if let current = box.inFlight {
                    remaining.append(current)
                    box.inFlight = nil
                }
                remaining.append(contentsOf: box.items)
                box.items.removeAll()
                if let newer = outboxes[phoneId], newer !== box, !newer.connectionFailed {
                    var moved = 0
                    for item in remaining.reversed() {
                        if case .text = item, !newer.supportsText { continue }
                        newer.items.insert(item, at: 0)
                        newer.wake.signal()
                        moved += 1
                    }
                    return moved
                }
                return requeueOutboundLocked(phoneId: phoneId, items: remaining)
            }
            if requeued > 0 {
                onStatusMessage?("连接已断开，已将 \(requeued) 个项目转入待发队列，上线后自动续发")
            }
            publishState()
        }

        try wire.reply(WireProtocol.ok)
        publishState()

        // Flush pending offline items
        let stagedCount: Int = lock.synced {
            guard outboxes[phoneId] === box, let staged = pendingByPhone.removeValue(forKey: phoneId), !staged.isEmpty else {
                return 0
            }
            var total = 0
            for item in staged {
                total += item.count
                if let text = item.text {
                    if box.supportsText {
                        box.items.append(.text(text))
                        box.wake.signal()
                    }
                } else if let files = item.files, !files.isEmpty {
                    let valid = files.filter { FileManager.default.fileExists(atPath: $0.path) }
                    if !valid.isEmpty {
                        enqueuePreparedFilesLocked(box, files: valid, cleanupOnDone: item.cleanupOnDone)
                    }
                }
            }
            return total
        }
        if stagedCount > 0 {
            onStatusMessage?("\(phoneName) 已上线，自动发送暂存的 \(stagedCount) 个项目")
            publishState()
        } else if carriedCount > 0 {
            onStatusMessage?("\(phoneName) 已重连，继续发送未完成的 \(carriedCount) 个项目")
            publishState()
        }

        while true {
            let waited = box.wake.wait(timeout: .now() + .seconds(20))
            let (keepGoing, nextItem): (Bool, OutboundItem?) = lock.synced {
                guard !isStopped, outboxes[phoneId] === box, !box.connectionFailed else {
                    return (false, nil)
                }
                if waited == .success && !box.items.isEmpty {
                    let popped = box.items.removeFirst()
                    box.inFlight = popped
                    return (true, popped)
                }
                return (true, nil)
            }
            guard keepGoing else { return }

            guard let item = nextItem else {
                wire.timeout = 12
                try wire.reply(WireProtocol.ping)
                try wire.check()
                continue
            }

            switch item {
            case .file(let task):
                beginTransferActivity()
                defer { endTransferActivity() }
                let meter = ClientTransferMeter(outgoing: true, batch: task.batch, name: task.url.lastPathComponent) { [weak self] snap in
                    self?.onProgressUpdate?(snap, true)
                }
                let accessed = task.url.startAccessingSecurityScopedResource()
                defer { if accessed { task.url.stopAccessingSecurityScopedResource() } }
                wire.timeout = 60
                do {
                    let sentBytes = try wire.sendFile(url: task.url, batch: task.batch, progress: meter)
                    lock.synced { box.inFlight = nil }
                    let recordedPath = task.cleanupOnDone ? nil : task.url.path
                    onStatusMessage?("已发送  ·  \(task.url.lastPathComponent)")
                    onHistoryRecord?(HistoryRecord(
                        sending: true, isText: false, title: task.url.lastPathComponent,
                        meta: TransferSnapshot.formatBytes(sentBytes), filePath: recordedPath
                    ))
                    meter.complete()
                    if task.cleanupOnDone { Self.cleanupStagedFile(task.url) }
                } catch {
                    onProgressUpdate?(nil, true)
                    if let ce = error as? ClientError, !ce.isNetworkDrop {
                        var droppedCleanup = [URL]()
                        let droppedRest: Int = lock.synced {
                            box.inFlight = nil
                            var removedCount = 0
                            box.items.removeAll { pendingItem in
                                if case .file(let t) = pendingItem, t.batchId == task.batchId {
                                    if t.cleanupOnDone { droppedCleanup.append(t.url) }
                                    removedCount += 1
                                    return true
                                }
                                return false
                            }
                            return removedCount
                        }
                        if task.cleanupOnDone { Self.cleanupStagedFile(task.url) }
                        droppedCleanup.forEach { Self.cleanupStagedFile($0) }
                        let suffix = droppedRest > 0 ? "（已中止同批其余 \(droppedRest) 个文件）" : ""
                        let msg = "发送失败  ·  \(task.url.lastPathComponent)  \(ce.localizedDescription)\(suffix)"
                        onStatusMessage?(msg)
                        onToast?(msg)
                    }
                    throw error
                }
            case .text(let content):
                wire.timeout = 30
                do {
                    try wire.sendText(content)
                    lock.synced { box.inFlight = nil }
                    let preview = Self.clipText(content)
                    onStatusMessage?("已发送文本  ·  \(preview)")
                    onHistoryRecord?(HistoryRecord(
                        sending: true, isText: true, title: preview,
                        meta: "\(content.count) 字", textContent: content
                    ))
                } catch {
                    if let ce = error as? ClientError, !ce.isNetworkDrop {
                        lock.synced { box.inFlight = nil }
                        let msg = "发送文本失败  ·  \(ce.localizedDescription)"
                        onStatusMessage?(msg)
                        onToast?(msg)
                    }
                    throw error
                }
            }
        }
    }

    // MARK: - Helpers

    private func enqueuePreparedFilesLocked(_ box: Outbox, files: [URL], cleanupOnDone: Bool) {
        let batchId = nextBatchId
        nextBatchId &+= 1
        if nextBatchId == 0 { nextBatchId = 1 }
        var total: Int64 = 0
        var sizes = [Int64]()
        for f in files {
            let sz = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
            sizes.append(sz)
            if total < 0 || sz < 0 || sz > Int64.max - total { total = -1 } else { total += sz }
        }
        var offset: Int64 = 0
        for (i, f) in files.enumerated() {
            let batch = WireBatch(index: Int32(i + 1), count: Int32(files.count), offset: offset, total: total)
            box.items.append(.file(FileTask(url: f, batch: batch, batchId: batchId, cleanupOnDone: cleanupOnDone)))
            box.wake.signal()
            if sizes[i] > 0 && offset <= Int64.max - sizes[i] { offset += sizes[i] }
        }
    }

    private func requeueOutboundLocked(phoneId: String, items: [OutboundItem]) -> Int {
        guard !items.isEmpty else { return 0 }
        var coalesced = [PendingItem]()
        var fileGroup = [URL]()
        var groupCleanup = false
        func flushFiles() {
            if !fileGroup.isEmpty {
                coalesced.append(PendingItem(files: fileGroup, text: nil, cleanupOnDone: groupCleanup))
                fileGroup.removeAll(keepingCapacity: true)
            }
        }
        for item in items {
            switch item {
            case .file(let task):
                if !fileGroup.isEmpty && groupCleanup != task.cleanupOnDone { flushFiles() }
                groupCleanup = task.cleanupOnDone
                fileGroup.append(task.url)
            case .text(let content):
                flushFiles()
                coalesced.append(PendingItem(files: nil, text: content, cleanupOnDone: false))
            }
        }
        flushFiles()

        let addCount = coalesced.reduce(0) { $0 + $1.count }
        guard addCount > 0, totalPendingLocked() + addCount <= Self.maxPending else { return 0 }
        pendingByPhone[phoneId, default: []].insert(contentsOf: coalesced, at: 0)
        return addCount
    }

    private var activePhoneLocked: HostPhone? {
        if let id = currentActiveId, let found = phones.first(where: { $0.id == id }) { return found }
        return phones.first
    }

    private func resolveTargetLocked(_ explicitId: String?) -> HostPhone? {
        if let explicitId, !explicitId.isEmpty {
            return phones.first(where: { $0.id == explicitId })
        }
        return activePhoneLocked
    }

    private func matchPhoneLocked(_ candidate: String) -> HostPhone? {
        var matched: HostPhone?
        for p in phones {
            if p.accepts(candidate) { matched = p }
        }
        return matched
    }

    private func isAuthorized(_ phoneId: String) -> Bool {
        lock.synced { !isStopped && isAuthorizedLocked(phoneId) }
    }

    private func isAuthorizedLocked(_ phoneId: String) -> Bool {
        phones.contains(where: { $0.id == phoneId })
    }

    private func pendingCountLocked(for phoneId: String?) -> Int {
        guard let phoneId, let list = pendingByPhone[phoneId] else { return 0 }
        return list.reduce(0) { $0 + $1.count }
    }

    private func totalPendingLocked() -> Int {
        pendingByPhone.values.reduce(0) { acc, list in
            acc + list.reduce(0) { $0 + $1.count }
        }
    }

    private func beginTransferActivity() {
        let became = lock.synced { () -> Bool in
            activeTransfers += 1
            return activeTransfers == 1
        }
        if became { DispatchQueue.main.async { self.onTransferActivityChanged?(true) } }
    }

    private func endTransferActivity() {
        let became = lock.synced { () -> Bool in
            if activeTransfers > 0 { activeTransfers -= 1 }
            return activeTransfers == 0
        }
        if became { DispatchQueue.main.async { self.onTransferActivityChanged?(false) } }
    }

    private func currentStateSnapshot() -> (running: Bool, addresses: [String], devices: [HostDeviceSnapshot],
                                            activeName: String?, activeId: String?, online: Bool,
                                            pairingRemaining: Int, pendingCount: Int) {
        lock.synced {
            let isOn = !isStopped && listener != nil
            let active = activePhoneLocked
            let isOnline = active.map { outboxes[$0.id] != nil } ?? false
            let list = phones.map { p in
                HostDeviceSnapshot(
                    id: p.id,
                    name: p.name,
                    online: outboxes[p.id] != nil,
                    active: p.id == active?.id
                )
            }
            let remain = max(0, Int(ceil(pairingUntil.timeIntervalSinceNow)))
            let pCount = pendingCountLocked(for: active?.id)
            return (isOn, isOn ? MacDiscovery.lanAddresses() : [], list, active?.name, active?.id, isOnline, remain, pCount)
        }
    }

    private func publishState() {
        let snap = currentStateSnapshot()
        DispatchQueue.main.async {
            self.running = snap.running
            self.addresses = snap.addresses
            self.devices = snap.devices
            self.activeName = snap.activeName
            self.activeId = snap.activeId
            self.online = snap.online
            self.pairingRemaining = snap.pairingRemaining
            self.pendingCount = snap.pendingCount
        }
    }

    private func loadPhones() {
        lock.synced {
            guard let data = try? Data(contentsOf: phonesFileURL),
                  let decoded = try? JSONDecoder().decode(HostPhonesPayload.self, from: data) else {
                phones = []
                currentActiveId = nil
                return
            }
            phones = decoded.phones.filter { WireProtocol.isHex($0.token, length: 64) && !$0.name.isEmpty }
            currentActiveId = decoded.activeId ?? phones.first?.id
        }
    }

    private func savePhonesLocked() {
        let fm = FileManager.default
        if phones.isEmpty {
            try? fm.removeItem(at: phonesFileURL)
            return
        }
        try? fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        let payload = HostPhonesPayload(activeId: currentActiveId, phones: phones)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: phonesFileURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: phonesFileURL.path)
        }
    }

    private static func randomHex(_ count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return WireProtocol.hex(bytes)
    }

    private static func cleanupStagedFile(_ url: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        let parent = url.deletingLastPathComponent()
        let grandParent = parent.deletingLastPathComponent().lastPathComponent
        if grandParent == "Outbound" || grandParent == "Handoff" {
            if let contents = try? fm.contentsOfDirectory(atPath: parent.path), contents.isEmpty {
                try? fm.removeItem(at: parent)
            }
        }
    }

    private static func clipText(_ text: String) -> String {
        let single = text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return single.count > 44 ? String(single.prefix(44)) + "…" : single
    }
}
