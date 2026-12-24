import Foundation

@main
struct TestPhoneToPhone {
    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("ASSERTION FAILED: \(message)\n", stderr)
            exit(1)
        }
    }

    static func waitUntil(timeout: TimeInterval = 6.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        }
        return predicate()
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("myshare-p2p-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // ============================================================
        // 1. iOS PhoneHost <-> iOS ShareClient (iOS <-> iOS)
        // ============================================================
        do {
            let port: UInt16 = 45879
            let hostCfg = root.appendingPathComponent("ios-host-cfg", isDirectory: true)
            let hostInbox = root.appendingPathComponent("ios-host-inbox", isDirectory: true)
            let clientCfg = root.appendingPathComponent("ios-client-cfg", isDirectory: true)
            let clientInbox = root.appendingPathComponent("ios-client-inbox", isDirectory: true)

            let hostClient = ShareClient(
                configDir: hostCfg, receiveFolder: hostInbox,
                port: port, includeLoopback: true,
                deviceModelName: "iPhone Host", enableWiFiMonitor: false
            )
            try hostClient.host.start()
            defer { hostClient.host.stop() }
            check(!hostClient.host.pin.isEmpty && hostClient.host.pin.count == 64, "iOS Host 64-hex pin")

            // Self-discovery suppression: excluding own pin must not return self
            hostClient.host.setPairing(true)
            var selfDiscovered = true
            do {
                _ = try MacDiscovery.discoverCandidates(
                    port: port, expectedPin: "", excludePin: hostClient.host.pin,
                    includeLoopback: true, timeoutSeconds: 0.4
                )
            } catch {
                selfDiscovered = false
            }
            check(!selfDiscovered, "excludePin suppresses self-discovery")

            let peerClient = ShareClient(
                configDir: clientCfg, receiveFolder: clientInbox,
                port: port, includeLoopback: true,
                deviceModelName: "iPhone 15", enableWiFiMonitor: false
            )
            defer { peerClient.stopService(persistDisabled: false) }

            let pairDone = DispatchSemaphore(value: 0)
            var pairRes: Result<MacPeer, Error>?
            peerClient.pair(ipInput: "", customName: "另一部 iPhone", onStatus: { _ in }, completion: { res in
                pairRes = res
                pairDone.signal()
            })

            check(waitUntil(timeout: 5) {
                peerClient.verificationRequest != nil && hostClient.host.approvalRequest != nil
            }, "Both iOS devices show verification modals")
            let cReq = peerClient.verificationRequest!
            let hReq = hostClient.host.approvalRequest!
            check(cReq.code == hReq.code, "iOS <-> iOS pair codes match: \(cReq.code)")
            check(hReq.deviceName == "iPhone 15", "Host sees incoming phone model")
            hReq.respond(true)
            cReq.respond(true)

            check(waitUntil(timeout: 5) { pairDone.wait(timeout: .now()) == .success }, "iOS <-> iOS pair done")
            _ = try pairRes!.get()
            check(waitUntil(timeout: 5) { peerClient.online && hostClient.host.online }, "iOS <-> iOS online")

            // Client -> Host file & text
            let fileA = root.appendingPathComponent("照片A 📷.bin")
            var dataA = Data(count: 180 * 1024 + 53)
            for i in 0..<dataA.count { dataA[i] = UInt8((i * 17) & 0xFF) }
            try dataA.write(to: fileA)
            peerClient.sendFiles([fileA], cleanupOnDone: false)
            check(waitUntil(timeout: 8) { fm.fileExists(atPath: hostInbox.appendingPathComponent("照片A 📷.bin").path) },
                  "iOS Client -> iOS Host file received")
            check(try Data(contentsOf: hostInbox.appendingPathComponent("照片A 📷.bin")) == dataA,
                  "iOS Client -> iOS Host bytes match")

            peerClient.sendText("iPhone A 发给 iPhone B 🍎")
            check(waitUntil(timeout: 5) {
                hostClient.history.contains(where: { $0.isText && !$0.sending && $0.textContent == "iPhone A 发给 iPhone B 🍎" })
            }, "iOS Client -> iOS Host text received")

            // Host -> Client file & text
            let fileB = root.appendingPathComponent("文档B 📄.txt")
            let dataB = Data("Hello from iOS PhoneHost!".utf8)
            try dataB.write(to: fileB)
            hostClient.host.sendFiles([fileB], cleanupOnDone: false)
            check(waitUntil(timeout: 8) { fm.fileExists(atPath: clientInbox.appendingPathComponent("文档B 📄.txt").path) },
                  "iOS Host -> iOS Client file received")
            check(try Data(contentsOf: clientInbox.appendingPathComponent("文档B 📄.txt")) == dataB,
                  "iOS Host -> iOS Client bytes match")

            hostClient.host.sendText("iPhone B 回复 iPhone A 🎉")
            check(waitUntil(timeout: 5) {
                peerClient.history.contains(where: { $0.isText && !$0.sending && $0.textContent == "iPhone B 回复 iPhone A 🎉" })
            }, "iOS Host -> iOS Client text received")

            // Offline pending queue on iOS PhoneHost + auto-resume
            peerClient.stopService(persistDisabled: false)
            check(waitUntil(timeout: 4) { !hostClient.host.online }, "iOS Host detects client offline")
            let queued = hostClient.host.sendText("iOS主机离线暂存消息")
            check(queued && waitUntil(timeout: 2) { hostClient.host.pendingCount == 1 }, "iOS Host staged pending text")
            peerClient.startService()
            check(waitUntil(timeout: 6) {
                peerClient.history.contains(where: { $0.isText && !$0.sending && $0.textContent == "iOS主机离线暂存消息" })
            }, "iOS Host offline text auto-resumed")

            // Regression for Bug #2 on iOS PhoneHost: fast reconnect preserves in-flight & queued tasks
            let peerSaved = peerClient.store.active!
            peerClient.stopService(persistDisabled: false)
            check(waitUntil(timeout: 3) { !hostClient.host.online }, "Wait offline before stalled watch")
            let stalledWire = try WireClient.connect(
                host: "127.0.0.1", port: port,
                expectedPin: peerSaved.pin, mode: WireProtocol.watchV2, token: peerSaved.token
            )
            defer { stalledWire.close() }
            check(waitUntil(timeout: 3) { hostClient.host.online }, "Stalled watch online")
            hostClient.host.sendText("iOS重连消息1")
            hostClient.host.sendText("iOS重连消息2")
            Thread.sleep(forTimeInterval: 0.15)
            // Fast reconnect from peerClient replaces stalledWire while msg1 is unacked in-flight
            peerClient.startService()
            check(waitUntil(timeout: 6) {
                peerClient.history.contains(where: { $0.textContent == "iOS重连消息1" })
                    && peerClient.history.contains(where: { $0.textContent == "iOS重连消息2" })
            }, "iOS PhoneHost fast reconnect preserved in-flight & queued messages")

            // Regression for Bug #3 on iOS PhoneHost: repeated start() is idempotent
            try hostClient.host.start()

            // Regression for system share target picker:
            // (a) Single target (only host phone online, no client Mac): auto-sends directly without picker
            hostClient.handleExternalShare(files: [], text: "单目标系统分享直发", cleanupOnDone: false)
            check(hostClient.externalShareRequest == nil, "Single target skips picker modal")
            check(waitUntil(timeout: 5) {
                peerClient.history.contains(where: { $0.textContent == "单目标系统分享直发" })
            }, "Single host target received external share directly")

            // (b) Multiple targets (add an offline client Mac alongside online host phone):
            // must open externalShareRequest with online host phone sorted first, and send ONLY after confirmation
            _ = hostClient.store.addOrUpdate(
                pin: String(repeating: "D", count: 64),
                token: String(repeating: "E", count: 64),
                ip: "127.0.0.1", name: "公司 Mac", setActive: true
            )
            hostClient.handleExternalShare(files: [], text: "多目标系统分享定向", cleanupOnDone: false)
            check(waitUntil(timeout: 3) { hostClient.externalShareRequest != nil },
                  "Multiple targets opens externalShareRequest picker")
            let pickerReq = hostClient.externalShareRequest!
            check(pickerReq.targets.count == 2, "Picker lists both client Mac and host phone")
            check(pickerReq.targets[0].isHost && pickerReq.targets[0].online,
                  "Online host phone is prioritized first")
            hostClient.confirmExternalShare(target: pickerReq.targets[0])
            check(hostClient.externalShareRequest == nil, "Picker dismissed on confirm")
            check(waitUntil(timeout: 5) {
                peerClient.history.contains(where: { $0.textContent == "多目标系统分享定向" })
            }, "Chosen host target received external share")
            check(hostClient.pendingCount(for: String(repeating: "D", count: 64)) == 0,
                  "Unselected client Mac received nothing")

            // Regression for Scheme B 1 GiB space check & explicit ERROR rejection not looping / not blocking
            let oneGiB: Int64 = 1_073_741_824
            check(!WireProtocol.hasEnoughSpace(availableBytes: oneGiB - 1, requiredBytes: 0), "iOS < 1 GiB rejected")
            check(WireProtocol.hasEnoughSpace(availableBytes: oneGiB, requiredBytes: 0), "iOS exact 1 GiB accepted")
            check(!WireProtocol.hasEnoughSpace(availableBytes: oneGiB + 500_000_000 - 1, requiredBytes: 500_000_000),
                  "iOS batch + 1 GiB boundary rejected")
            check(WireProtocol.hasEnoughSpace(availableBytes: oneGiB + 500_000_000, requiredBytes: 500_000_000),
                  "iOS batch + 1 GiB boundary accepted")

            peerClient.stopService(persistDisabled: false)
            check(waitUntil(timeout: 3) { !hostClient.host.online }, "Wait offline before rejection test")
            let rejFile1 = root.appendingPathComponent("iOS大视频1.mp4")
            let rejFile2 = root.appendingPathComponent("iOS大视频2.mp4")
            try Data("ios-vid-1".utf8).write(to: rejFile1)
            try Data("ios-vid-2".utf8).write(to: rejFile2)

            let rejWire = try WireClient.connect(
                host: "127.0.0.1", port: port,
                expectedPin: peerSaved.pin, mode: WireProtocol.watchV2, token: peerSaved.token
            )
            check(waitUntil(timeout: 3) { hostClient.host.online }, "Reject wire online on iOS PhoneHost")

            let rejectedOnce = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                if let code: UInt8 = try? rejWire.readNumber(), code == WireProtocol.file {
                    _ = try? rejWire.readBatch()
                    _ = try? rejWire.readUTF()
                    let _: Int64? = try? rejWire.readNumber()
                    try? rejWire.reply(WireProtocol.error)
                    rejectedOnce.signal()
                }
            }
            hostClient.host.sendFiles([rejFile1, rejFile2], cleanupOnDone: false)
            hostClient.host.sendText("iOS拒收后的后续文本")
            check(rejectedOnce.wait(timeout: .now() + 4) == .success, "iOS reject wire replied ERROR")
            check(waitUntil(timeout: 4) { !hostClient.host.online }, "iOS PhoneHost stopped watch on ERROR")
            rejWire.close()

            // Reconnect peerClient cleanly: rejected batch must NOT resend, follow-up text MUST arrive!
            peerClient.startService()
            check(waitUntil(timeout: 6) {
                peerClient.history.contains(where: { $0.textContent == "iOS拒收后的后续文本" })
            }, "iOS follow-up text delivered after batch rejection")
            Thread.sleep(forTimeInterval: 0.3)
            check(!fm.fileExists(atPath: clientInbox.appendingPathComponent("iOS大视频1.mp4").path),
                  "iOS rejected file 1 must NOT resend on reconnect")
            check(!fm.fileExists(atPath: clientInbox.appendingPathComponent("iOS大视频2.mp4").path),
                  "iOS rejected file 2 must NOT resend on reconnect")

            // Regression for cold-start external share (zero RunLoop ticks after ShareClient init!):
            // Persist hostEnabled = true, tear down live host so we can construct fresh cold-start ShareClients
            hostClient.store.hostEnabled = true
            peerClient.stopService(persistDisabled: false)
            hostClient.host.stop()

            // Scenario 1: Both Mac (client) and Phone (host) paired -> cold start must show picker, NOT auto-queue to Mac
            do {
                let cold1 = ShareClient(
                    configDir: hostCfg, receiveFolder: hostInbox,
                    port: 45881, includeLoopback: true,
                    deviceModelName: "iPhone Cold1", enableWiFiMonitor: false
                )
                let coldFile1 = root.appendingPathComponent("cold-both.txt")
                try Data("cold-both".utf8).write(to: coldFile1)
                // Call IMMEDIATELY on next line before any main RunLoop drain!
                cold1.handleExternalShare(files: [coldFile1], text: nil, cleanupOnDone: true)
                check(cold1.pendingCount(for: String(repeating: "D", count: 64)) == 0,
                      "Cold start Scenario 1 must NOT silently enqueue to Mac")
                check(waitUntil(timeout: 2) { cold1.externalShareRequest != nil },
                      "Cold start Scenario 1 opens target picker")
                check(cold1.externalShareRequest!.targets.count == 2,
                      "Cold start Scenario 1 lists both Mac and Host phone immediately")
                cold1.cancelExternalShare()
                cold1.host.stop()
                cold1.stopService(persistDisabled: false)
            }

            // Scenario 2: ONLY Phone (host) paired (remove Mac) -> cold start must NOT misjudge unpaired or delete temp file
            do {
                let onlyHostCfg = root.appendingPathComponent("cold-only-host-cfg", isDirectory: true)
                try fm.createDirectory(at: onlyHostCfg, withIntermediateDirectories: true)
                // Copy persisted host_phones.json + host_identity.p12 from hostCfg, and set hostEnabled = true with 0 client Macs
                try fm.copyItem(at: hostCfg.appendingPathComponent("host_phones.json"),
                                to: onlyHostCfg.appendingPathComponent("host_phones.json"))
                let storeOnly = PeerStore(directory: onlyHostCfg)
                storeOnly.hostEnabled = true

                let cold2 = ShareClient(
                    configDir: onlyHostCfg, receiveFolder: hostInbox,
                    port: 45882, includeLoopback: true,
                    deviceModelName: "iPhone Cold2", enableWiFiMonitor: false
                )
                let coldFile2 = root.appendingPathComponent("cold-only-phone.txt")
                try Data("cold-only-phone".utf8).write(to: coldFile2)
                // Call IMMEDIATELY before any main RunLoop drain!
                cold2.handleExternalShare(files: [coldFile2], text: nil, cleanupOnDone: true)
                check(fm.fileExists(atPath: coldFile2.path),
                      "Cold start Scenario 2 must NOT delete staged temp file")
                check(waitUntil(timeout: 2) { cold2.host.pendingCount == 1 },
                      "Cold start Scenario 2 queued file onto Host phone directly")
                cold2.host.clearPendingQueue()
                cold2.host.stop()
            }

            print("IOS PHONEHOST <-> IOS CLIENT INTEROP PASSED")
        }

        // Optional cross-platform JVM interop when Java classpath is provided as argv[1]
        if CommandLine.arguments.count >= 2 {
            let cp = CommandLine.arguments[1]

            // ============================================================
            // 2. Android MobileHost (Java) <-> iOS ShareClient (Swift)
            // ============================================================
            do {
                let port: UInt16 = 45889
                let androidCfg = root.appendingPathComponent("and-host-cfg", isDirectory: true)
                let androidInbox = root.appendingPathComponent("and-host-inbox", isDirectory: true)
                let iosCfg = root.appendingPathComponent("ios-vs-and-cfg", isDirectory: true)
                let iosInbox = root.appendingPathComponent("ios-vs-and-inbox", isDirectory: true)
                let androidOutbound = root.appendingPathComponent("安卓主机文件 🤖.txt")
                let androidOutboundBytes = Data("From Android MobileHost to iOS ShareClient!".utf8)
                try androidOutboundBytes.write(to: androidOutbound)

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/java")
                proc.arguments = ["-cp", cp, "TestMobileHost", "--serve", "\(port)",
                                  androidCfg.path, androidInbox.path, androidOutbound.path]
                let stdoutPipe = Pipe()
                let stdinPipe = Pipe()
                proc.standardOutput = stdoutPipe
                proc.standardInput = stdinPipe
                try proc.run()
                defer {
                    try? stdinPipe.fileHandleForWriting.close()
                    proc.terminate()
                    proc.waitUntilExit()
                }

                // Wait for "READY <pin>"
                let readyData = stdoutPipe.fileHandleForReading.availableData
                let readyLine = String(data: readyData, encoding: .utf8) ?? ""
                check(readyLine.contains("READY "), "Android MobileHost ready: \(readyLine)")

                let iosClient = ShareClient(
                    configDir: iosCfg, receiveFolder: iosInbox,
                    port: port, includeLoopback: true,
                    deviceModelName: "iPhone 13 Pro", enableWiFiMonitor: false
                )
                defer { iosClient.stopService(persistDisabled: false) }

                let pairDone = DispatchSemaphore(value: 0)
                var pairRes: Result<MacPeer, Error>?
                iosClient.pair(ipInput: "", customName: "小米手机", onStatus: { _ in }, completion: { res in
                    pairRes = res
                    pairDone.signal()
                })
                check(waitUntil(timeout: 5) { iosClient.verificationRequest != nil }, "iOS verification shown vs Android Host")
                iosClient.verificationRequest!.respond(true)
                check(waitUntil(timeout: 5) { pairDone.wait(timeout: .now()) == .success }, "iOS <-> Android Host paired")
                _ = try pairRes!.get()
                check(waitUntil(timeout: 5) { iosClient.online }, "iOS online with Android Host")

                // iOS -> Android Host file & text
                let iosOut = root.appendingPathComponent("苹果发安卓 🍎.bin")
                let iosOutBytes = Data((0..<98304).map { UInt8(($0 * 13) & 0xFF) })
                try iosOutBytes.write(to: iosOut)
                iosClient.sendFiles([iosOut], cleanupOnDone: false)
                check(waitUntil(timeout: 8) { fm.fileExists(atPath: androidInbox.appendingPathComponent("苹果发安卓 🍎.bin").path) },
                      "iOS -> Android Host file received")
                check(try Data(contentsOf: androidInbox.appendingPathComponent("苹果发安卓 🍎.bin")) == iosOutBytes,
                      "iOS -> Android Host bytes match")

                // Android Host -> iOS file & text (pushed automatically on connect)
                check(waitUntil(timeout: 8) { fm.fileExists(atPath: iosInbox.appendingPathComponent("安卓主机文件 🤖.txt").path) },
                      "Android Host -> iOS file received")
                check(try Data(contentsOf: iosInbox.appendingPathComponent("安卓主机文件 🤖.txt")) == androidOutboundBytes,
                      "Android Host -> iOS bytes match")
                check(waitUntil(timeout: 6) {
                    iosClient.history.contains(where: { $0.isText && !$0.sending && $0.textContent == "Android主机发给iOS的文本 🤖->🍎" })
                }, "Android Host -> iOS text received")

                print("ANDROID MOBILEHOST <-> IOS CLIENT INTEROP PASSED")
            }

            // ============================================================
            // 3. iOS PhoneHost (Swift) <-> Android Wire Client (Java)
            // ============================================================
            do {
                let port: UInt16 = 45899
                let iosCfg = root.appendingPathComponent("ios-host-vs-and-cfg", isDirectory: true)
                let iosInbox = root.appendingPathComponent("ios-host-vs-and-inbox", isDirectory: true)
                let andInbox = root.appendingPathComponent("and-client-inbox", isDirectory: true)

                let iosHostApp = ShareClient(
                    configDir: iosCfg, receiveFolder: iosInbox,
                    port: port, includeLoopback: true,
                    deviceModelName: "iPhone Host", enableWiFiMonitor: false
                )
                try iosHostApp.host.start()
                defer { iosHostApp.host.stop() }
                iosHostApp.host.setPairing(true)

                let andUpload = root.appendingPathComponent("安卓发苹果 🤖.bin")
                let andUploadBytes = Data((0..<77777).map { UInt8(($0 * 23) & 0xFF) })
                try andUploadBytes.write(to: andUpload)

                let iosOutbound = root.appendingPathComponent("苹果主机回传 🍎.txt")
                let iosOutboundBytes = Data("From iOS PhoneHost to Android Client!".utf8)
                try iosOutboundBytes.write(to: iosOutbound)

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/java")
                proc.arguments = ["-cp", cp, "TestMobileHost", "--client", "\(port)",
                                  andInbox.path, andUpload.path]
                let stdoutPipe = Pipe()
                proc.standardOutput = stdoutPipe
                try proc.run()
                defer {
                    if proc.isRunning { proc.terminate() }
                    proc.waitUntilExit()
                }

                // Auto-approve Android client on iOS PhoneHost
                check(waitUntil(timeout: 6) { iosHostApp.host.approvalRequest != nil }, "iOS Host shows Android approval")
                check(iosHostApp.host.approvalRequest!.deviceName == "Pixel 9 Pro", "iOS Host sees Pixel 9 Pro")
                iosHostApp.host.approvalRequest!.respond(true)

                check(waitUntil(timeout: 6) { iosHostApp.host.online }, "Android client online on iOS PhoneHost")
                iosHostApp.host.sendFiles([iosOutbound], cleanupOnDone: false)
                iosHostApp.host.sendText("iOS主机发给Android的文本 🍎->🤖")

                proc.waitUntilExit()
                check(proc.terminationStatus == 0, "Android client exited 0, got \(proc.terminationStatus)")
                let outStr = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                check(outStr.contains("CLIENT_OK 苹果主机回传 🍎.txt|iOS主机发给Android的文本 🍎->🤖"),
                      "Android client output verified: \(outStr)")
                check(try Data(contentsOf: andInbox.appendingPathComponent("苹果主机回传 🍎.txt")) == iosOutboundBytes,
                      "iOS Host -> Android Client bytes match")
                check(try Data(contentsOf: iosInbox.appendingPathComponent("安卓发苹果 🤖.bin")) == andUploadBytes,
                      "Android Client -> iOS Host bytes match")
                check(waitUntil(timeout: 3) {
                    iosHostApp.history.contains(where: { $0.isText && !$0.sending && $0.textContent == "Android客户端发给iOS主机的文本 🤖->🍎" })
                }, "Android Client -> iOS Host text received")

                print("IOS PHONEHOST <-> ANDROID CLIENT INTEROP PASSED")
            }
        }
    }
}
