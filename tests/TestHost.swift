import Foundation
import Darwin

@main
final class TestHost: HostEvents {
    private let started = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var saved = [URL]()
    private var sent = [URL]()
    private var pairedCode = ""
    private var shouldAccept = false
    func ready() { started.signal() }
    func event(_ message: String, file: URL?) {
        if let file {
            lock.withLock {
                if message == "已接收" { saved.append(file) } else { sent.append(file) }
            }
        } else { FileHandle.standardError.write(Data((message + "\n").utf8)) }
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
            case "steps":
                answer = ui.lock.withLock {
                    defer { ui.steps.removeAll() }
                    return ui.steps.joined(separator: ",")
                }
            case "revoke": try host.revoke()
            case "connected": answer = String(host.status.online)
            case "stop": host.stop(); return
            default:
                guard input.hasPrefix("send ") else { throw ShareError("未知请求") }
                let files = input.dropFirst(5).split(separator: "\t").map { URL(fileURLWithPath: String($0)) }
                try host.enqueue(files)
            }
            print(answer)
            fflush(stdout)
        }
        host.stop()
    }
}
