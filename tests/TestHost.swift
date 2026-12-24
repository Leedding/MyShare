import Foundation
import Darwin

@main
final class TestHost: HostEvents {
    private let started = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var pausePreparation = false
    private let enteredPreparation = DispatchSemaphore(value: 0)
    private let resumePreparation = DispatchSemaphore(value: 0)
    private var saved = [URL]()
    private var sent = [URL]()
    private var savedTexts = [String]()
    private var sentTexts = [String]()
    private var failedBatches = [String]()
    private var pairedCode = ""
    private var shouldAccept = false
    func ready() { started.signal() }
    func event(_ message: String, file: URL?) {
        if message.hasPrefix("手机已上线，自动发送暂存的"), lock.withLock({ pausePreparation }) {
            enteredPreparation.signal()
            _ = resumePreparation.wait(timeout: .now() + 10)
        }
        if let file {
            lock.withLock {
                if message == "已接收" { saved.append(file) } else { sent.append(file) }
            }
        } else { FileHandle.standardError.write(Data((message + "\n").utf8)) }
    }
    func textEvent(_ message: String, text: String) {
        lock.withLock {
            if message == "已接收文本" { savedTexts.append(text) } else { sentTexts.append(text) }
        }
    }
    func failedBatch(_ urls: [URL], phoneId: String) {
        lock.withLock {
            failedBatches.append("\(phoneId)|\(urls.map(\.path).joined(separator: "\t"))")
        }
    }
    func approval(name: String, code: String, reply: @escaping (Bool) -> Void) {
        reply(lock.withLock { pairedCode = code; return shouldAccept })
    }
    private var steps = [String]()
    func progress(_ value: TransferProgress) {
        lock.withLock {
            let direction = value.sending ? "up" : "down"
            let key = "\(direction):\(value.batch.index)/\(value.batch.count):\(value.stage)"
            if steps.last != key { steps.append(key) }
            if let ratio = value.fraction { precondition((0...1).contains(ratio)) }
            if let ratio = value.overall { precondition((0...1).contains(ratio)) }
        }
    }
    static func main() throws {
        let args = CommandLine.arguments
        let ui = TestHost()
        let host = try Host(config: URL(fileURLWithPath: args[1]), folder: URL(fileURLWithPath: args[2]),
                            ui: ui, port: UInt16(args[3])!, loopback: true)
        guard ui.started.wait(timeout: .now() + 6) == .success else { throw ShareError("测试监听失败") }
        print("READY")
        fflush(stdout)
        while let input = readLine() {
            var answer = "OK"
            switch input {
            case "pausePreparation": ui.lock.withLock { ui.pausePreparation = true }
            case "awaitPreparation":
                if ui.enteredPreparation.wait(timeout: .now() + 3) != .success { answer = "timeout" }
            case "resumePreparation":
                ui.lock.withLock { ui.pausePreparation = false }
                ui.resumePreparation.signal()
            case "pair": host.setPairing(true)
            case "approve": ui.lock.withLock { ui.shouldAccept = true }
            case "code": answer = ui.lock.withLock { ui.pairedCode }
            case "name": answer = host.status.name ?? ""
            case "received", "sent":
                for _ in 0..<100 {
                    let result: URL? = ui.lock.withLock {
                        if input == "received" { return ui.saved.isEmpty ? nil : ui.saved.removeFirst() }
                        return ui.sent.isEmpty ? nil : ui.sent.removeFirst()
                    }
                    if let result { answer = result.path; break }
                    Thread.sleep(forTimeInterval: 0.02)
                }
            case "receivedText", "sentText":
                for _ in 0..<100 {
                    let result: String? = ui.lock.withLock {
                        if input == "receivedText" { return ui.savedTexts.isEmpty ? nil : ui.savedTexts.removeFirst() }
                        return ui.sentTexts.isEmpty ? nil : ui.sentTexts.removeFirst()
                    }
                    if let result { answer = Data(result.utf8).base64EncodedString(); break }
                    Thread.sleep(forTimeInterval: 0.02)
                }
            case "steps":
                answer = ui.lock.withLock {
                    defer { ui.steps.removeAll() }
                    return ui.steps.joined(separator: ",")
                }
            case "revoke": try host.revoke()
            case "connected": answer = String(host.status.online)
            case "pending": answer = String(host.status.pendingCount)
            case "devices": answer = host.status.devices.map { "\($0.id):\($0.name):\($0.online):\($0.active)" }.joined(separator: ",")
            case "clearPending": host.clearPendingQueue()
            case "failedBatch":
                for _ in 0..<100 {
                    let result: String? = ui.lock.withLock {
                        ui.failedBatches.isEmpty ? nil : ui.failedBatches.removeFirst()
                    }
                    if let result { answer = result; break }
                    Thread.sleep(forTimeInterval: 0.02)
                }
            case "stop": host.stop(); return
            default:
                if input.hasPrefix("sendTo ") {
                    let parts = input.dropFirst(7).split(separator: "\t")
                    let targetId = String(parts[0])
                    let files = parts.dropFirst().map { URL(fileURLWithPath: String($0)) }
                    try host.enqueue(files, targetPhoneId: targetId)
                } else if input.hasPrefix("send ") {
                    let files = input.dropFirst(5).split(separator: "\t").map { URL(fileURLWithPath: String($0)) }
                    try host.enqueue(files)
                } else if input.hasPrefix("text ") {
                    let encoded = String(input.dropFirst(5))
                    guard let data = Data(base64Encoded: encoded), let text = String(data: data, encoding: .utf8) else {
                        throw ShareError("测试文本解码失败")
                    }
                    try host.sendText(text)
                } else if input.hasPrefix("select ") {
                    try host.selectPhone(String(input.dropFirst(7)))
                } else if input.hasPrefix("remove ") {
                    try host.removePhone(String(input.dropFirst(7)))
                } else {
                    throw ShareError("未知请求")
                }
            }
            print(answer)
            fflush(stdout)
        }
        host.stop()
    }
}
