import Foundation

struct Batch {
    let index: Int32
    let count: Int32
    let offset: Int64
    let total: Int64
    static let single = Batch(index: 1, count: 1, offset: 0, total: -1)

    static func read(from channel: Channel) throws -> Batch {
        let value = try Batch(index: channel.readNumber(), count: channel.readNumber(),
                              offset: channel.readNumber(), total: channel.readNumber())
        guard value.index > 0, value.index <= value.count, value.offset >= 0,
              value.total == -1 || value.total >= value.offset else {
            throw ShareError("批次信息异常")
        }
        return value
    }

    func write(to frame: inout Data) {
        frame.put(index)
        frame.put(count)
        frame.put(offset)
        frame.put(total)
    }
}

struct TransferProgress: Identifiable {
    enum Stage { case moving, saving, complete, failed }
    let id: UUID
    let sending: Bool
    let batch: Batch
    let name: String
    let bytes: Int64
    let size: Int64
    let stage: Stage
    let speed: Double

    init(id: UUID, sending: Bool, batch: Batch, name: String, bytes: Int64, size: Int64, stage: Stage, speed: Double = 0) {
        self.id = id
        self.sending = sending
        self.batch = batch
        self.name = name
        self.bytes = bytes
        self.size = size
        self.stage = stage
        self.speed = speed
    }

    var fraction: Double? {
        if stage == .complete { return 1 }
        if size == 0 { return stage == .saving ? 1 : 0 }
        return size > 0 ? min(1, Double(bytes) / Double(size)) : nil
    }
    var overall: Double? {
        guard batch.count > 1, batch.total > 0 else { return nil }
        return min(1, (Double(batch.offset) + Double(bytes)) / Double(batch.total))
    }
    var label: String {
        switch stage {
        case .moving: return sending ? "发送中" : "接收中"
        case .saving: return sending ? "等待对方保存" : "保存中"
        case .complete: return sending ? "已发送" : "已接收"
        case .failed: return sending ? "发送中断" : "接收中断"
        }
    }
    var amounts: String {
        func amount(_ n: Int64) -> String {
            n == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
        }
        return size < 0 ? amount(bytes) : amount(bytes) + " / " + amount(size)
    }
    var speedText: String? {
        guard stage == .moving, speed >= 1024 else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s"
    }
    var etaText: String? {
        guard stage == .moving, size > bytes, speed >= 1024 else { return nil }
        let seconds = Int(ceil(Double(size - bytes) / speed))
        if seconds < 1 { return nil }
        if seconds < 60 { return "剩余 \(seconds) 秒" }
        let minutes = seconds / 60
        let rem = seconds % 60
        if minutes < 60 { return rem == 0 ? "剩余 \(minutes) 分" : "剩余 \(minutes) 分 \(rem) 秒" }
        return "剩余 \(minutes / 60) 小时 \(minutes % 60) 分"
    }
}

// Throttle data events only. Report every stage, including empty files and fast transfers.
final class TransferMeter {
    private let id = UUID()
    private let sending: Bool
    private let batch: Batch
    private weak var ui: HostEvents?
    private var startedAt: TimeInterval = 0
    private var lastReport: TimeInterval = 0
    private var lastSampleTime: TimeInterval = 0
    private var lastSampleBytes: Int64 = 0
    private var smoothedSpeed: Double = 0
    private var current: TransferProgress?

    init(sending: Bool, batch: Batch, ui: HostEvents?) {
        self.sending = sending
        self.batch = batch
        self.ui = ui
    }

    func update(_ name: String, _ bytes: Int64, _ size: Int64, _ stage: TransferProgress.Stage) {
        let now = ProcessInfo.processInfo.systemUptime
        if startedAt == 0 {
            startedAt = now
            lastSampleTime = now
            lastSampleBytes = bytes
        }
        if stage == .moving && current != nil && now - lastReport < 0.1 { return }
        if stage == .moving {
            let dt = now - lastSampleTime
            if dt >= 0.2 {
                let delta = max(0, bytes - lastSampleBytes)
                let instant = Double(delta) / dt
                smoothedSpeed = smoothedSpeed == 0 ? instant : smoothedSpeed * 0.65 + instant * 0.35
                lastSampleTime = now
                lastSampleBytes = bytes
            } else if smoothedSpeed == 0 && bytes > 0 && now - startedAt >= 0.08 {
                smoothedSpeed = Double(bytes) / max(0.08, now - startedAt)
            }
        }
        lastReport = now
        let value = TransferProgress(id: id, sending: sending, batch: batch, name: name,
                                     bytes: bytes, size: size, stage: stage,
                                     speed: stage == .moving ? smoothedSpeed : 0)
        current = value
        ui?.progress(value)
    }

    func finish(_ success: Bool) {
        if let value = current {
            update(value.name, value.bytes, value.size, success ? .complete : .failed)
        }
    }
}
