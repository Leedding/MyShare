import Foundation
import Network

struct PairVerificationRequest: Identifiable {
    let id = UUID()
    let ip: String
    let code: String
    let respond: (Bool) -> Void
}

struct ShareTargetOption: Identifiable, Equatable {
    var id: String { (isHost ? "host:" : "client:") + targetId }
    let isHost: Bool
    let targetId: String
    let name: String
    let subtitle: String
    let online: Bool
    let active: Bool
}

struct ExternalShareRequest: Identifiable {
    let id = UUID()
    let files: [URL]
    let text: String?
    let cleanupOnDone: Bool
    let targets: [ShareTargetOption]

    var summary: String {
        let hasText = !(text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if !files.isEmpty && hasText { return "\(files.count) 个文件 + 文本" }
        if !files.isEmpty { return "\(files.count) 个文件" }
        return "1 段文本"
    }
}

final class ShareClient: ObservableObject {
    static let maxPendingUploads = 500

    struct PendingItem {
        let files: [URL]?
        let text: String?
        let cleanupOnDone: Bool
        var count: Int { files?.count ?? 1 }
    }

    @Published private(set) var devices: [MacPeer] = []
    @Published private(set) var activeDevice: MacPeer?
    @Published private(set) var serviceActive: Bool = false
    @Published private(set) var online: Bool = false
    @Published private(set) var waitingForWiFi: Bool = false
    @Published private(set) var lastStatus: String = ""
    @Published private(set) var sending: TransferSnapshot?
    @Published private(set) var receiving: TransferSnapshot?
    @Published private(set) var history: [HistoryRecord] = []
    @Published private(set) var pendingCount: Int = 0
    @Published var toastMessage: String?
    @Published var verificationRequest: PairVerificationRequest?
    @Published var externalShareRequest: ExternalShareRequest?
    var preferHostTab: Bool = false

    let store: PeerStore
    let historyStore: HistoryStore
    let host: PhoneHost
    let configDir: URL
    let receiveFolder: URL
    let port: UInt16
    let includeLoopback: Bool
    let deviceModelName: String

    // Platform hooks injected by iOS App layer (keep screen awake & background task during active transfers)
    var onTransferActivityChanged: ((Bool) -> Void)?

    private let lock = NSLock()
    private var pendingByPin = [String: [PendingItem]]()
    private var connectedPin: String = ""
    private var generation: UInt64 = 0
    private var watchClient: WireClient?
    private var uploadClient: WireClient?
    private var cancelUploadRequested = false
    private var cancelReceiveRequested = false
    private var activeTransfers = 0
    private var retryWake = DispatchSemaphore(value: 0)
    private let uploadQueue = DispatchQueue(label: "cn.myshare.ios.uploads", qos: .userInitiated)
    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "cn.myshare.ios.network", qos: .utility)
    private var wifiAvailable = true
    private var toastWorkItem: DispatchWorkItem?

    init(configDir: URL, receiveFolder: URL, port: UInt16 = WireProtocol.port,
         includeLoopback: Bool = false, deviceModelName: String = "iPhone",
         enableWiFiMonitor: Bool = true) {
        self.configDir = configDir
        self.store = PeerStore(directory: configDir)
        self.historyStore = HistoryStore(directory: configDir)
        self.host = PhoneHost(configDir: configDir, receiveFolder: receiveFolder,
                              port: port, loopback: includeLoopback)
        self.receiveFolder = receiveFolder
        self.port = port
        self.includeLoopback = includeLoopback
        self.deviceModelName = deviceModelName

        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: receiveFolder, withIntermediateDirectories: true)

        self.devices = store.devices
        self.activeDevice = store.active
        self.history = historyStore.snapshot()
        self.pendingCount = pendingCountLocked(for: store.activePin)

        wireHostCallbacks()

        if enableWiFiMonitor {
            startWiFiMonitor()
        }
        if store.paired && store.enabled {
            startService()
        }
        if store.hostEnabled {
            DispatchQueue.global(qos: .userInitiated).async {
                try? self.host.start()
            }
        }
    }

    private func wireHostCallbacks() {
        host.onHistoryRecord = { [weak self] record in
            self?.recordHistory(record)
        }
        host.onProgressUpdate = { [weak self] snapshot, outgoing in
            guard let self else { return }
            DispatchQueue.main.async {
                if let snapshot {
                    if outgoing { self.sending = snapshot } else { self.receiving = snapshot }
                    if snapshot.stage == .complete {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                            if outgoing, self.sending?.id == snapshot.id { self.sending = nil }
                            if !outgoing, self.receiving?.id == snapshot.id { self.receiving = nil }
                        }
                    }
                } else {
                    if outgoing { self.sending = nil } else { self.receiving = nil }
                }
            }
        }
        host.onStatusMessage = { [weak self] msg in
            self?.setLast(msg)
        }
        host.onToast = { [weak self] msg in
            self?.showToast(msg)
        }
        host.onTransferActivityChanged = { [weak self] active in
            guard let self else { return }
            if active { self.beginTransferActivity() } else { self.endTransferActivity() }
        }
    }

    func toggleHost() {
        if host.running {
            store.hostEnabled = false
            host.stop()
            showToast("已关闭本机接收端")
        } else {
            store.hostEnabled = true
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try self.host.start()
                    self.showToast("本机接收端已开启")
                } catch {
                    self.store.hostEnabled = false
                    self.showToast(error.localizedDescription)
                }
            }
        }
    }

    // MARK: - External System Share Routing

    func availableShareTargets(preferHost: Bool? = nil) -> [ShareTargetOption] {
        let prefer = preferHost ?? preferHostTab
        let activeClientPin = store.activePin
        let currentConnectedPin = lock.synced { connectedPin }
        var list = [ShareTargetOption]()
        for dev in store.devices {
            let isOnline = !currentConnectedPin.isEmpty && currentConnectedPin == dev.pin
            let isActive = (dev.pin == activeClientPin)
            let addr = dev.ip.isEmpty ? "自动发现" : dev.ip
            let sub = "连接设备  ·  \(addr)  ·  " + (isOnline ? "在线" : "离线")
            list.append(ShareTargetOption(
                isHost: false, targetId: dev.pin, name: dev.name,
                subtitle: sub, online: isOnline, active: isActive
            ))
        }
        let hostSnap = host.currentDeviceSnapshots()
        if hostSnap.running || store.hostEnabled {
            for dev in hostSnap.devices {
                let sub = "本机接收端  ·  " + (dev.online ? "在线" : (hostSnap.running ? "离线" : "启动中"))
                list.append(ShareTargetOption(
                    isHost: true, targetId: dev.id, name: dev.name,
                    subtitle: sub, online: dev.online, active: dev.active
                ))
            }
        }
        list.sort { a, b in
            if a.online != b.online { return a.online }
            if a.isHost == prefer && b.isHost != prefer { return true }
            if b.isHost == prefer && a.isHost != prefer { return false }
            if a.active != b.active { return a.active }
            return false
        }
        return list
    }

    func handleExternalShare(files: [URL], text: String?, cleanupOnDone: Bool = true) {
        let cleanText = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveText = (cleanText?.isEmpty ?? true) ? nil : text
        guard !files.isEmpty || effectiveText != nil else { return }

        let targets = availableShareTargets()
        if targets.isEmpty {
            if cleanupOnDone { files.forEach { Self.cleanupStagedFile($0) } }
            showToast("请先配对电脑或手机后再发送")
            return
        }
        if targets.count == 1 {
            dispatchPayload(files: files, text: effectiveText, cleanupOnDone: cleanupOnDone, to: targets[0])
            return
        }
        let req = ExternalShareRequest(files: files, text: effectiveText, cleanupOnDone: cleanupOnDone, targets: targets)
        DispatchQueue.main.async {
            if let old = self.externalShareRequest, old.cleanupOnDone {
                old.files.forEach { Self.cleanupStagedFile($0) }
            }
            self.externalShareRequest = req
        }
    }

    func confirmExternalShare(target: ShareTargetOption) {
        guard let req = externalShareRequest else { return }
        externalShareRequest = nil
        dispatchPayload(files: req.files, text: req.text, cleanupOnDone: req.cleanupOnDone, to: target)
    }

    func cancelExternalShare() {
        guard let req = externalShareRequest else { return }
        externalShareRequest = nil
        if req.cleanupOnDone {
            req.files.forEach { Self.cleanupStagedFile($0) }
        }
    }

    private func dispatchPayload(files: [URL], text: String?, cleanupOnDone: Bool, to target: ShareTargetOption) {
        if target.isHost {
            if !host.isRunningNow {
                store.hostEnabled = true
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try self.host.start()
                    } catch {
                        self.showToast(error.localizedDescription)
                    }
                }
            }
            if !files.isEmpty {
                host.sendFiles(files, cleanupOnDone: cleanupOnDone, targetPhoneId: target.targetId)
            }
            if let text {
                host.sendText(text, targetPhoneId: target.targetId)
            }
        } else {
            if !files.isEmpty {
                sendFiles(files, cleanupOnDone: cleanupOnDone, targetPin: target.targetId)
            }
            if let text {
                sendText(text, targetPin: target.targetId)
            }
        }
        showToast("正在发送到 \(target.name)…")
    }

    deinit {
        host.shutdownForDeinit()
        let (oldWatch, oldUpload): (WireClient?, WireClient?) = lock.synced {
            generation = 0
            connectedPin = ""
            let w = watchClient
            let u = uploadClient
            watchClient = nil
            uploadClient = nil
            retryWake.signal()
            return (w, u)
        }
        oldWatch?.close()
        oldUpload?.close()
        pathMonitor?.cancel()
    }

    private func startWiFiMonitor() {
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let available = (path.status == .satisfied)
            let changed = self.lock.synced { () -> Bool in
                let prev = self.wifiAvailable
                self.wifiAvailable = available
                return prev != available
            }
            if changed {
                DispatchQueue.main.async {
                    self.waitingForWiFi = !available && self.serviceActive
                }
                if available {
                    self.wakeReconnect()
                } else {
                    self.lock.synced { self.watchClient?.close() }
                }
            }
        }
        monitor.start(queue: monitorQueue)
        pathMonitor = monitor
    }

    func onAppForeground() {
        if serviceActive {
            wakeReconnect()
        }
    }

    func wakeReconnect() {
        _ = lock.synced { retryWake.signal() }
    }

    func showToast(_ message: String) {
        DispatchQueue.main.async {
            self.toastWorkItem?.cancel()
            self.toastMessage = message
            let item = DispatchWorkItem { [weak self] in
                self?.toastMessage = nil
            }
            self.toastWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: item)
        }
    }

    private func publishState() {
        let snapshot = lock.synced { () -> ([MacPeer], MacPeer?, Bool, Bool, Bool, Int) in
            let active = store.active
            let pin = active?.pin ?? ""
            let isServiceOn = generation > 0 && active != nil
            let isOnline = !connectedPin.isEmpty && connectedPin == pin
            let waitWiFi = isServiceOn && !wifiAvailable
            return (store.devices, active, isServiceOn, isOnline, waitWiFi, pendingCountLocked(for: pin))
        }
        DispatchQueue.main.async {
            self.devices = snapshot.0
            self.activeDevice = snapshot.1
            self.serviceActive = snapshot.2
            self.online = snapshot.3
            self.waitingForWiFi = snapshot.4
            self.pendingCount = snapshot.5
        }
    }

    private func setLast(_ text: String) {
        DispatchQueue.main.async { self.lastStatus = text }
    }

    // MARK: - Pairing & Multi-Device Management

    func pair(ipInput: String, customName: String,
              onStatus: @escaping (String) -> Void,
              completion: @escaping (Result<MacPeer, Error>) -> Void) {
        let trimmedIP = ipInput.trimmingCharacters(in: .whitespacesAndNewlines)
        DispatchQueue.main.async {
            onStatus(trimmedIP.isEmpty ? "正在查找附近的设备…" : "正在连接…")
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let candidates: [String]
                if trimmedIP.isEmpty {
                    candidates = try MacDiscovery.discoverCandidates(
                        port: self.port,
                        expectedPin: "",
                        excludePin: self.host.pin,
                        includeLoopback: self.includeLoopback
                    )
                } else {
                    candidates = [try WireProtocol.validateAddress(trimmedIP)]
                }

                var connectedWire: WireClient?
                var connectedIP = ""
                var lastErr: Error?
                for cand in candidates {
                    do {
                        connectedWire = try WireClient.connect(
                            host: cand, port: self.port,
                            expectedPin: nil, mode: WireProtocol.pair, token: nil
                        )
                        connectedIP = cand
                        break
                    } catch {
                        lastErr = error
                    }
                }
                guard let wire = connectedWire else {
                    throw lastErr ?? ClientError("请先在对方设备上开启「允许新设备配对」")
                }
                let ip = connectedIP
                defer { wire.close() }
                wire.timeout = 90
                try wire.writeUTF(self.deviceModelName)
                let nonce = try wire.readUTF()
                guard WireProtocol.isHex(nonce, length: 6) else {
                    throw ClientError("配对码格式异常")
                }
                let code = WireProtocol.pairCode(pin: wire.pin, nonce: nonce)

                let gate = DispatchSemaphore(value: 0)
                var approved = false
                let decidedLock = NSLock()
                var decided = false

                DispatchQueue.main.async {
                    onStatus("请在两端核对配对码")
                    self.verificationRequest = PairVerificationRequest(ip: ip, code: code) { choice in
                        let shouldSignal = decidedLock.synced { () -> Bool in
                            if decided { return false }
                            decided = true
                            approved = choice
                            return true
                        }
                        if shouldSignal {
                            self.verificationRequest = nil
                            if choice { onStatus("等待对方同意…") }
                            gate.signal()
                        }
                    }
                }

                let waitResult = gate.wait(timeout: .now() + .seconds(85))
                DispatchQueue.main.async { self.verificationRequest = nil }
                guard waitResult == .success else { throw ClientError("配对超时，请重试") }
                guard approved else { throw ClientError("已取消配对") }

                try wire.reply(WireProtocol.ok)
                try wire.check()
                let token = try wire.readUTF()
                guard WireProtocol.isHex(token, length: 64) else {
                    throw ClientError("配对信息无效")
                }
                let peer = self.store.addOrUpdate(pin: wire.pin, token: token, ip: ip,
                                                  name: customName, setActive: true)
                self.restartService()
                DispatchQueue.main.async {
                    self.showToast("已配对并连接到 \(peer.name)")
                    completion(.success(peer))
                }
            } catch {
                DispatchQueue.main.async {
                    self.verificationRequest = nil
                    completion(.failure(error))
                }
            }
        }
    }

    func switchMac(to pin: String) {
        guard store.setActive(pin) else { return }
        let name = store.activeName
        restartService()
        showToast("已切换到 \(name)")
    }

    func renameMac(pin: String, to newName: String) {
        guard store.rename(pin: pin, to: newName) else { return }
        publishState()
        showToast("已更新设备名称")
    }

    func updateActiveIP(_ rawIP: String) throws {
        let valid = try WireProtocol.validateAddress(rawIP)
        guard let current = store.active else { throw ClientError("尚未配对设备") }
        store.updateIP(pin: current.pin, ip: valid)
        restartService()
        showToast("已更新设备地址")
    }

    func removeMac(pin: String) {
        let wasActive = (store.activePin == pin)
        let oldName = store.byPin(pin)?.name ?? "Mac"
        clearPendingUploads(for: pin)
        _ = store.remove(pin: pin)
        if !store.paired {
            stopService(persistDisabled: true)
            clearHistory()
            publishState()
            showToast("已移除 \(oldName)")
        } else if wasActive {
            restartService()
            showToast("已移除 \(oldName)，切换到 \(store.activeName)")
        } else {
            publishState()
            showToast("已移除 \(oldName)")
        }
    }

    // MARK: - Service Lifecycle

    func toggleService() {
        if serviceActive {
            stopService(persistDisabled: true)
        } else {
            store.enabled = true
            startService()
        }
    }

    func startService() {
        guard store.paired else { return }
        let gen: UInt64 = lock.synced {
            if generation > 0 { return 0 }
            generation &+= 1
            if generation == 0 { generation = 1 }
            retryWake = DispatchSemaphore(value: 0)
            return generation
        }
        guard gen > 0 else { return }
        publishState()
        DispatchQueue.global(qos: .userInitiated).async {
            self.watchLoop(generation: gen)
        }
    }

    func restartService() {
        stopService(persistDisabled: false)
        if store.paired {
            store.enabled = true
            startService()
        }
    }

    func stopService(persistDisabled: Bool) {
        if persistDisabled { store.enabled = false }
        let (oldWatch, oldUpload): (WireClient?, WireClient?) = lock.synced {
            generation = 0
            connectedPin = ""
            let w = watchClient
            let u = uploadClient
            watchClient = nil
            uploadClient = nil
            retryWake.signal()
            return (w, u)
        }
        oldWatch?.close()
        oldUpload?.close()
        DispatchQueue.main.async {
            self.sending = nil
            self.receiving = nil
        }
        publishState()
    }

    // MARK: - Pending Queue (per-Mac, survives switches/restarts, strict 500 cap)

    private func pendingCountLocked(for pin: String) -> Int {
        guard !pin.isEmpty, let list = pendingByPin[pin] else { return 0 }
        return list.reduce(0) { $0 + $1.count }
    }

    private func totalPendingCountLocked() -> Int {
        pendingByPin.values.reduce(0) { total, list in
            total + list.reduce(0) { $0 + $1.count }
        }
    }

    func pendingCount(for pin: String) -> Int {
        lock.synced { pendingCountLocked(for: pin) }
    }

    @discardableResult
    func enqueuePending(pin: String, files: [URL]?, text: String?, cleanupOnDone: Bool = false, front: Bool = false) -> Bool {
        guard !pin.isEmpty else { return false }
        let add = files?.count ?? (text != nil ? 1 : 0)
        guard add > 0 else { return false }
        let ok = lock.synced { () -> Bool in
            guard totalPendingCountLocked() + add <= Self.maxPendingUploads else { return false }
            let item = PendingItem(files: files, text: text, cleanupOnDone: cleanupOnDone)
            if front {
                pendingByPin[pin, default: []].insert(item, at: 0)
            } else {
                pendingByPin[pin, default: []].append(item)
            }
            return true
        }
        publishState()
        return ok
    }

    func clearPendingUploads(for pin: String? = nil) {
        let targetPin = pin ?? store.activePin
        guard !targetPin.isEmpty else { return }
        let (removed, count): ([PendingItem], Int) = lock.synced {
            let items = pendingByPin.removeValue(forKey: targetPin) ?? []
            let total = items.reduce(0) { $0 + $1.count }
            return (items, total)
        }
        for item in removed where item.cleanupOnDone {
            item.files?.forEach { Self.cleanupStagedFile($0) }
        }
        if count > 0 {
            setLast("已清空 \(count) 个待发暂存项目")
            showToast("已清空 \(count) 个待发项目")
        }
        publishState()
    }

    private func flushPendingUploads(for pin: String, generation gen: UInt64) {
        let (staged, total): ([PendingItem], Int) = lock.synced {
            guard generation == gen, let items = pendingByPin.removeValue(forKey: pin), !items.isEmpty else {
                return ([], 0)
            }
            return (items, items.reduce(0) { $0 + $1.count })
        }
        guard !staged.isEmpty else { return }
        setLast("对方已上线，自动发送暂存的 \(total) 个项目")
        publishState()
        for item in staged {
            if let text = item.text {
                uploadQueue.async { self.performSendText(targetPin: pin, text: text, generation: gen) }
            } else if let files = item.files, !files.isEmpty {
                uploadQueue.async { self.performSendBatch(targetPin: pin, files: files, cleanupOnDone: item.cleanupOnDone, generation: gen) }
            }
        }
    }

    // MARK: - Outbound API

    func sendFiles(_ files: [URL], cleanupOnDone: Bool = false, targetPin explicitPin: String? = nil) {
        guard !files.isEmpty else { return }
        let targetPin = (explicitPin?.isEmpty == false) ? explicitPin! : store.activePin
        guard !targetPin.isEmpty else {
            showToast("请先完成设备配对")
            return
        }
        if !serviceActive {
            store.enabled = true
            startService()
        }
        let isNonActiveExplicit = (explicitPin?.isEmpty == false && explicitPin != store.activePin)
        let (isOnline, gen) = lock.synced { (connectedPin == targetPin && generation > 0, generation) }
        if isOnline || isNonActiveExplicit {
            uploadQueue.async { self.performSendBatch(targetPin: targetPin, files: files, cleanupOnDone: cleanupOnDone, generation: gen) }
        } else {
            if enqueuePending(pin: targetPin, files: files, text: nil, cleanupOnDone: cleanupOnDone) {
                let msg = "对方暂未在线，已暂存 \(files.count) 个文件，上线后自动发送"
                setLast(msg)
                showToast(msg)
            } else {
                if cleanupOnDone { files.forEach { Self.cleanupStagedFile($0) } }
                let msg = "待发队列已满（上限 \(Self.maxPendingUploads) 个项目），未入队"
                setLast(msg)
                showToast(msg)
            }
        }
    }

    func sendText(_ text: String, targetPin explicitPin: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast("发送内容不能为空")
            return
        }
        guard text.utf8.count <= WireProtocol.maxTextBytes else {
            showToast("文本内容超过 1 MB 上限")
            return
        }
        let targetPin = (explicitPin?.isEmpty == false) ? explicitPin! : store.activePin
        guard !targetPin.isEmpty else {
            showToast("请先完成设备配对")
            return
        }
        if !serviceActive {
            store.enabled = true
            startService()
        }
        let isNonActiveExplicit = (explicitPin?.isEmpty == false && explicitPin != store.activePin)
        let (isOnline, gen) = lock.synced { (connectedPin == targetPin && generation > 0, generation) }
        if isOnline || isNonActiveExplicit {
            uploadQueue.async { self.performSendText(targetPin: targetPin, text: text, generation: gen) }
        } else {
            if enqueuePending(pin: targetPin, files: nil, text: text) {
                let msg = "对方暂未在线，已暂存文本，上线后自动发送"
                setLast(msg)
                showToast(msg)
            } else {
                let msg = "待发队列已满（上限 \(Self.maxPendingUploads) 个项目），未入队"
                setLast(msg)
                showToast(msg)
            }
        }
    }

    func cancelSending() {
        let target: WireClient? = lock.synced {
            cancelUploadRequested = true
            return uploadClient
        }
        DispatchQueue.main.async { self.sending = nil }
        setLast("已取消发送")
        target?.close()
        host.cancelSending()
    }

    func cancelReceiving() {
        let target: WireClient? = lock.synced {
            cancelReceiveRequested = true
            return watchClient
        }
        DispatchQueue.main.async { self.receiving = nil }
        setLast("已取消接收")
        target?.close()
        host.cancelReceiving()
    }

    func clearHistory() {
        let cleared = historyStore.clear()
        DispatchQueue.main.async {
            self.history = cleared
            self.lastStatus = ""
        }
    }

    // MARK: - Internal Networking

    private func connectPeer(pin: String, mode: UInt8) throws -> WireClient {
        guard let peer = store.byPin(pin) else {
            throw ClientError("目标设备已不在白名单中")
        }
        do {
            return try WireClient.connect(host: peer.ip, port: port, expectedPin: peer.pin, mode: mode, token: peer.token)
        } catch let firstErr {
            let discovered = try? MacDiscovery.discover(
                port: port, expectedPin: peer.pin, excludePin: host.pin, includeLoopback: includeLoopback
            )
            guard let next = discovered, next != peer.ip else { throw firstErr }
            let wire = try WireClient.connect(host: next, port: port, expectedPin: peer.pin, mode: mode, token: peer.token)
            store.updateIP(pin: peer.pin, ip: next)
            publishState()
            return wire
        }
    }

    private func beginTransferActivity() {
        let becameActive = lock.synced { () -> Bool in
            activeTransfers += 1
            return activeTransfers == 1
        }
        if becameActive {
            DispatchQueue.main.async { self.onTransferActivityChanged?(true) }
        }
    }

    private func endTransferActivity() {
        let becameIdle = lock.synced { () -> Bool in
            if activeTransfers > 0 { activeTransfers -= 1 }
            return activeTransfers == 0
        }
        if becameIdle {
            DispatchQueue.main.async { self.onTransferActivityChanged?(false) }
        }
    }

    private func watchLoop(generation gen: UInt64) {
        var delay: TimeInterval = 2
        while lock.synced({ generation == gen }) {
            let hasWiFi = lock.synced { wifiAvailable }
            if !hasWiFi {
                publishState()
                _ = retryWake.wait(timeout: .now() + .seconds(15))
                delay = 2
                continue
            }
            let targetPin = store.activePin
            guard !targetPin.isEmpty else { break }

            do {
                let wire = try connectPeer(pin: targetPin, mode: WireProtocol.watchV2)
                let accepted = lock.synced { () -> Bool in
                    guard generation == gen else { return false }
                    watchClient = wire
                    connectedPin = targetPin
                    cancelReceiveRequested = false
                    return true
                }
                guard accepted else { wire.close(); return }
                defer { wire.close() }
                delay = 2
                publishState()
                flushPendingUploads(for: targetPin, generation: gen)

                while lock.synced({ generation == gen }) {
                    let code: UInt8 = try wire.readNumber()
                    if code == WireProtocol.ping {
                        try wire.reply(WireProtocol.ok)
                    } else if code == WireProtocol.file {
                        beginTransferActivity()
                        defer { endTransferActivity() }
                        let batch = try wire.readBatch()
                        let meter = ClientTransferMeter(outgoing: false, batch: batch, name: "") { [weak self] snap in
                            self?.publishTransfer(snap, generation: gen)
                        }
                        let saved = try wire.receiveFile(in: receiveFolder, batch: batch, progress: meter)
                        guard lock.synced({ generation == gen }) else { return }
                        let suffix = batch.count > 1 ? "  (\(batch.index)/\(batch.count))" : ""
                        setLast("已接收  ·  \(saved.name)\(suffix)")
                        recordHistory(HistoryRecord(
                            sending: false, isText: false, title: saved.name,
                            meta: TransferSnapshot.formatBytes(saved.bytes),
                            filePath: saved.url.path
                        ))
                        meter.complete()
                    } else if code == WireProtocol.text {
                        let text = try wire.receiveText()
                        guard lock.synced({ generation == gen }) else { return }
                        let preview = Self.clipText(text)
                        setLast("已接收文本  ·  \(preview)")
                        recordHistory(HistoryRecord(
                            sending: false, isText: true, title: preview,
                            meta: "\(text.count) 字", textContent: text
                        ))
                    } else {
                        throw ClientError("连接响应异常", isNetworkDrop: true)
                    }
                }
            } catch {
                let (stillRunning, wasCancelled): (Bool, Bool) = lock.synced {
                    let active = (generation == gen)
                    let cancelled = cancelReceiveRequested
                    cancelReceiveRequested = false
                    if active {
                        watchClient = nil
                        connectedPin = ""
                    }
                    return (active, cancelled)
                }
                guard stillRunning else { return }
                DispatchQueue.main.async {
                    if !wasCancelled, let current = self.receiving, current.stage != .complete {
                        self.lastStatus = "接收失败  ·  \(error.localizedDescription)"
                    }
                    self.receiving = nil
                }
                publishState()
                let waitSec = wasCancelled ? 1.0 : delay
                let wakeResult = retryWake.wait(timeout: .now() + waitSec)
                if wakeResult == .success || wasCancelled {
                    delay = 2
                } else {
                    delay = min(delay * 2, 60)
                }
            }
        }
    }

    private func performSendText(targetPin: String, text: String, generation gen: UInt64) {
        guard lock.synced({ generation == gen }) else {
            if store.byPin(targetPin) != nil {
                _ = enqueuePending(pin: targetPin, files: nil, text: text, front: true)
            }
            return
        }
        setLast("正在发送文本…")
        do {
            let wire = try connectPeer(pin: targetPin, mode: WireProtocol.uploadText)
            defer {
                lock.synced { if uploadClient === wire { uploadClient = nil } }
                wire.close()
            }
            lock.synced { uploadClient = wire }
            try wire.sendText(text)
            let preview = Self.clipText(text)
            setLast("已发送文本  ·  \(preview)")
            recordHistory(HistoryRecord(
                sending: true, isText: true, title: preview,
                meta: "\(text.count) 字", textContent: text
            ))
            showToast("文本已发送")
        } catch {
            let isDrop = (error as? ClientError)?.isNetworkDrop ?? true
            let stillOnline = lock.synced { connectedPin == targetPin && generation == gen }
            if !stillOnline && isDrop && store.byPin(targetPin) != nil {
                if enqueuePending(pin: targetPin, files: nil, text: text, front: true) {
                    setLast("对方暂未在线，已暂存文本，上线后自动发送")
                } else {
                    let msg = "待发队列已满（上限 \(Self.maxPendingUploads) 个项目），未入队"
                    setLast(msg)
                    showToast(msg)
                }
            } else {
                setLast("发送文本失败  ·  \(error.localizedDescription)")
            }
        }
    }

    private func performSendBatch(targetPin: String, files: [URL], cleanupOnDone: Bool, generation gen: UInt64) {
        guard lock.synced({ generation == gen }) else {
            if store.byPin(targetPin) != nil {
                _ = enqueuePending(pin: targetPin, files: files, text: nil, cleanupOnDone: cleanupOnDone, front: true)
            }
            return
        }
        lock.synced { cancelUploadRequested = false }
        setLast("正在准备 \(files.count) 个文件")

        var sizes = [Int64]()
        var total: Int64 = 0
        for file in files {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
            sizes.append(size)
            if total < 0 || size < 0 || size > Int64.max - total { total = -1 } else { total += size }
        }

        var done = 0
        var failed = 0
        var offset: Int64 = 0
        var lastError = ""
        beginTransferActivity()
        defer { endTransferActivity() }

        for (index, file) in files.enumerated() {
            if lock.synced({ generation != gen || cancelUploadRequested }) { break }
            let batch = WireBatch(index: Int32(index + 1), count: Int32(files.count), offset: offset, total: total)
            let meter = ClientTransferMeter(outgoing: true, batch: batch, name: file.lastPathComponent) { [weak self] snap in
                self?.publishTransfer(snap, generation: gen)
            }
            let accessed = file.startAccessingSecurityScopedResource()
            defer { if accessed { file.stopAccessingSecurityScopedResource() } }

            do {
                let wire = try connectPeer(pin: targetPin, mode: WireProtocol.uploadBatch)
                defer {
                    lock.synced { if uploadClient === wire { uploadClient = nil } }
                    wire.close()
                }
                lock.synced { uploadClient = wire }
                let sentBytes = try wire.sendFile(url: file, batch: batch, progress: meter)
                done += 1
                offset += sentBytes
                let recordedPath = cleanupOnDone ? nil : file.path
                recordHistory(HistoryRecord(
                    sending: true, isText: false, title: file.lastPathComponent,
                    meta: TransferSnapshot.formatBytes(sentBytes), filePath: recordedPath
                ))
                meter.complete()
                if cleanupOnDone { Self.cleanupStagedFile(file) }
            } catch {
                DispatchQueue.main.async { self.sending = nil }
                if lock.synced({ cancelUploadRequested }) {
                    setLast("已取消发送（已完成 \(done) 个）")
                    return
                }
                lastError = error.localizedDescription
                failed += 1
                let isDrop = (error as? ClientError)?.isNetworkDrop ?? true
                if !isDrop {
                    let remainingCount = files.count - index - 1
                    if cleanupOnDone {
                        for k in index..<files.count { Self.cleanupStagedFile(files[k]) }
                    }
                    let suffix = remainingCount > 0 ? "（已中止同批其余 \(remainingCount) 个文件）" : ""
                    let msg = "发送失败  ·  \(file.lastPathComponent)  \(lastError)\(suffix)"
                    setLast(msg)
                    showToast(msg)
                    return
                }
                let stillOnline = lock.synced { connectedPin == targetPin && generation == gen }
                if !stillOnline && isDrop && store.byPin(targetPin) != nil {
                    let remaining = Array(files[index...])
                    if enqueuePending(pin: targetPin, files: remaining, text: nil, cleanupOnDone: cleanupOnDone, front: true) {
                        setLast("对方暂未在线，剩余 \(remaining.count) 个文件已暂存，上线后自动续发")
                    } else {
                        let msg = "待发队列已满（上限 \(Self.maxPendingUploads) 个项目），剩余 \(remaining.count) 个文件未入队"
                        setLast(msg)
                        showToast(msg)
                    }
                    return
                }
            }
        }

        if lock.synced({ cancelUploadRequested }) {
            setLast("已取消发送（已完成 \(done) 个）")
        } else {
            let suffix = failed == 0 ? "" : "，失败 \(failed) 个 · \(lastError)"
            setLast("已发送 \(done) 个文件\(suffix)")
        }
    }

    private func publishTransfer(_ snapshot: TransferSnapshot, generation gen: UInt64) {
        DispatchQueue.main.async {
            guard self.lock.synced({ self.generation == gen }) else { return }
            if snapshot.outgoing { self.sending = snapshot } else { self.receiving = snapshot }
            if snapshot.stage == .complete {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                    if snapshot.outgoing, self.sending?.id == snapshot.id { self.sending = nil }
                    if !snapshot.outgoing, self.receiving?.id == snapshot.id { self.receiving = nil }
                }
            }
        }
    }

    private func recordHistory(_ item: HistoryRecord) {
        let updated = historyStore.add(item)
        DispatchQueue.main.async { self.history = updated }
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
