import Foundation

@main
struct TestIOSCore {
    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("ASSERTION FAILED: \(message)\n", stderr)
            exit(1)
        }
    }

    static func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        }
        return predicate()
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("myshare-ios-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let macCfg = root.appendingPathComponent("mac-cfg", isDirectory: true)
        let macFolder = root.appendingPathComponent("mac-inbox", isDirectory: true)
        let iosCfg = root.appendingPathComponent("ios-cfg", isDirectory: true)
        let iosInbox = root.appendingPathComponent("ios-inbox", isDirectory: true)
        let port: UInt16 = 45859

        let hostEvents = MiniHostEvents()
        let host = try Host(config: macCfg, folder: macFolder, ui: hostEvents, port: port, loopback: true)
        defer { host.stop() }
        check(hostEvents.readySem.wait(timeout: .now() + 5) == .success, "Mac Host started")

        // 1. UDP Discovery from iOS Core
        host.setPairing(true)
        let discoveredIP = try MacDiscovery.discover(port: port, expectedPin: "", includeLoopback: true)
        check(discoveredIP == "127.0.0.1", "UDP discovered 127.0.0.1, got \(discoveredIP)")

        // 2. Pair iOS ShareClient <-> real Mac Host with TLS cert pinning & verification code match
        let client = ShareClient(
            configDir: iosCfg, receiveFolder: iosInbox,
            port: port, includeLoopback: true,
            deviceModelName: "iPhone 13 Pro",
            enableWiFiMonitor: false
        )
        defer { client.stopService(persistDisabled: false) }

        let pairDone = DispatchSemaphore(value: 0)
        var pairResult: Result<MacPeer, Error>?
        hostEvents.shouldApprove = true
        client.pair(ipInput: "", customName: "公司 Mac", onStatus: { _ in }, completion: { res in
            pairResult = res
            pairDone.signal()
        })

        check(waitUntil(timeout: 5) { client.verificationRequest != nil }, "iOS verification dialog shown")
        let req = client.verificationRequest!
        check(req.code == hostEvents.lastCode, "Pair codes match exactly: \(req.code) vs \(hostEvents.lastCode)")
        req.respond(true)

        check(waitUntil(timeout: 5) { pairDone.wait(timeout: .now()) == .success }, "Pairing finished")
        let peer = try pairResult!.get()
        check(peer.name == "公司 Mac", "Custom Mac name saved")
        check(waitUntil(timeout: 5) { client.online && host.status.online }, "iOS & Mac online after pair")

        // 3. Bidirectional file transfer (iOS -> Mac and Mac -> iOS)
        let uploadFile = root.appendingPathComponent("来自iPhone 🍎.bin")
        var payload = Data(count: 256 * 1024 + 137)
        for i in 0..<payload.count { payload[i] = UInt8((i * 31) & 0xFF) }
        try payload.write(to: uploadFile)

        client.sendFiles([uploadFile], cleanupOnDone: false)
        check(waitUntil(timeout: 8) { fm.fileExists(atPath: macFolder.appendingPathComponent("来自iPhone 🍎.bin").path) }, "iOS -> Mac file received")
        let receivedOnMac = try Data(contentsOf: macFolder.appendingPathComponent("来自iPhone 🍎.bin"))
        check(receivedOnMac == payload, "iOS -> Mac byte-for-byte match")

        let macOutbound = root.appendingPathComponent("来自Mac 💻.txt")
        let macBytes = Data("Hello TrollStore iOS 15.4!".utf8)
        try macBytes.write(to: macOutbound)
        try host.enqueue([macOutbound])
        check(waitUntil(timeout: 8) { fm.fileExists(atPath: iosInbox.appendingPathComponent("来自Mac 💻.txt").path) }, "Mac -> iOS file received")
        let receivedOnIOS = try Data(contentsOf: iosInbox.appendingPathComponent("来自Mac 💻.txt"))
        check(receivedOnIOS == macBytes, "Mac -> iOS byte-for-byte match")

        // 4. Bidirectional text transfer (UTF-8 + emoji)
        let iosText = "验证码 849201\nhttps://example.com/ios 🚀"
        client.sendText(iosText)
        check(waitUntil(timeout: 5) { hostEvents.receivedTexts.contains(iosText) }, "iOS -> Mac text delivered")

        let macText = "Mac 发来的剪贴板内容 🎉"
        try host.sendText(macText)
        check(waitUntil(timeout: 5) { client.history.contains(where: { $0.isText && !$0.sending && $0.textContent == macText }) }, "Mac -> iOS text delivered")

        // 5. History persistence across restart
        check(waitUntil(timeout: 3) { HistoryStore(directory: iosCfg).snapshot().count >= 4 }, "History persisted to JSON")
        let reloadedHistory = HistoryStore(directory: iosCfg).snapshot()
        check(reloadedHistory.contains(where: { $0.textContent == macText }), "Reloaded history preserves text record")
        check(reloadedHistory.contains(where: { $0.title == "来自Mac 💻.txt" }), "Reloaded history preserves file record")

        // 6. Per-Mac pending queue isolation, 500-item cap, and offline auto-resume
        client.stopService(persistDisabled: false)
        check(waitUntil(timeout: 3) { !client.online }, "Service paused")

        let secondPeer = client.store.addOrUpdate(
            pin: String(repeating: "B", count: 64),
            token: String(repeating: "C", count: 64),
            ip: "127.0.0.1", name: "家里 Mac", setActive: false
        )
        check(client.store.devices.count == 2, "Two Macs in whitelist")
        check(client.enqueuePending(pin: peer.pin, files: nil, text: "离线暂存发给公司Mac"), "Staged text for Mac 1")
        check(client.enqueuePending(pin: secondPeer.pin, files: nil, text: "离线暂存发给家里Mac"), "Staged text for Mac 2")
        // Verify 500-item cap rejects overflow cleanly
        let overflowURLs = (0..<500).map { root.appendingPathComponent("f\($0).txt") }
        check(!client.enqueuePending(pin: peer.pin, files: overflowURLs, text: nil), "Cap 500 rejects overflow")
        check(client.pendingCount(for: peer.pin) == 1, "Mac 1 pending count untouched on overflow")
        check(client.pendingCount(for: secondPeer.pin) == 1, "Mac 2 pending count isolated")

        // Switching to Mac 2 and back to Mac 1 must NOT wipe Mac 1's pending queue
        client.switchMac(to: secondPeer.pin)
        check(client.pendingCount(for: peer.pin) == 1, "Mac 1 pending preserved after switch")
        client.switchMac(to: peer.pin)
        check(waitUntil(timeout: 6) { hostEvents.receivedTexts.contains("离线暂存发给公司Mac") }, "Mac 1 offline text auto-resumed")
        check(client.pendingCount(for: peer.pin) == 0, "Mac 1 pending drained")
        check(client.pendingCount(for: secondPeer.pin) == 1, "Mac 2 pending still untouched")

        print("IOS CORE <-> MAC HOST INTEROP PASSED")
    }
}

private final class MiniHostEvents: HostEvents {
    let readySem = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    var shouldApprove = false
    var lastCode = ""
    var receivedTexts = [String]()

    func ready() { readySem.signal() }
    func event(_ message: String, file: URL?) {}
    func textEvent(_ message: String, text: String) {
        if message == "已接收文本" {
            lock.withLock { receivedTexts.append(text) }
        }
    }
    func approval(name: String, code: String, reply: @escaping (Bool) -> Void) {
        lock.withLock { lastCode = code }
        reply(shouldApprove)
    }
    func progress(_ value: TransferProgress) {}
}
