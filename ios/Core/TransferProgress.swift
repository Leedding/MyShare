import Foundation

enum TransferStage: Equatable {
    case moving
    case saving
    case complete
}

struct TransferSnapshot: Equatable, Identifiable {
    let id: UUID
    let outgoing: Bool
    let batch: WireBatch
    let name: String
    let bytes: Int64
    let size: Int64
    let stage: TransferStage
    let speedBytesPerSec: Int64

    var percent: Int {
        guard size >= 0 else { return stage == .complete ? 100 : -1 }
        if size == 0 { return 100 }
        return Int(min(100, (bytes * 100) / size))
    }

    var overallPercent: Int {
        guard batch.count > 1, batch.total > 0 else { return -1 }
        let done = min(batch.total, batch.offset + bytes)
        return Int(min(100, (done * 100) / batch.total))
    }

    var title: String {
        let verb: String
        switch stage {
        case .moving: verb = outgoing ? "发送中" : "接收中"
        case .saving: verb = outgoing ? "等待 Mac 保存" : "正在保存"
        case .complete: verb = outgoing ? "已发送" : "已接收"
        }
        let seq = batch.count > 1 ? "  \(batch.index)/\(batch.count)" : ""
        return "\(verb)\(seq)  ·  \(name)"
    }

    var detail: String {
        var parts = [String]()
        if size >= 0 {
            let p = max(0, percent)
            parts.append("\(Self.formatBytes(bytes)) / \(Self.formatBytes(size))  (\(p)%)")
        } else {
            parts.append("已传 \(Self.formatBytes(bytes))")
        }
        if stage == .moving && speedBytesPerSec > 0 {
            parts.append(Self.formatSpeed(speedBytesPerSec))
            if size > bytes {
                let remaining = (size - bytes) / max(1, speedBytesPerSec)
                if remaining > 0 {
                    parts.append("剩余 \(Self.formatDuration(remaining))")
                }
            }
        }
        if overallPercent >= 0 {
            parts.append("整批 \(overallPercent)%")
        }
        return parts.joined(separator: "  ·  ")
    }

    static func formatBytes(_ value: Int64) -> String {
        if value < 1024 { return "\(max(0, value)) B" }
        let kb = Double(value) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }

    static func formatSpeed(_ bps: Int64) -> String {
        formatBytes(bps) + "/s"
    }

    static func formatDuration(_ seconds: Int64) -> String {
        if seconds < 60 { return "\(seconds) 秒" }
        let mins = seconds / 60
        let secs = seconds % 60
        if mins < 60 { return secs == 0 ? "\(mins) 分" : "\(mins) 分 \(secs) 秒" }
        return "\(mins / 60) 小时 \(mins % 60) 分"
    }
}

final class ClientTransferMeter: WireProgressDelegate {
    private let id = UUID()
    private let outgoing: Bool
    private let batch: WireBatch
    private var name: String
    private let onUpdate: (TransferSnapshot) -> Void
    private var startedAt: TimeInterval = 0
    private var lastPublishAt: TimeInterval = 0
    private var lastSampleAt: TimeInterval = 0
    private var lastSampleBytes: Int64 = 0
    private var smoothedSpeed: Double = 0
    private(set) var latest: TransferSnapshot?

    init(outgoing: Bool, batch: WireBatch, name: String, onUpdate: @escaping (TransferSnapshot) -> Void) {
        self.outgoing = outgoing
        self.batch = batch
        self.name = name
        self.onUpdate = onUpdate
    }

    func started(name: String, size: Int64) {
        self.name = name
        update(bytes: 0, size: size)
    }

    func update(bytes: Int64, size: Int64) {
        let now = ProcessInfo.processInfo.systemUptime
        if startedAt == 0 {
            startedAt = now
            lastSampleAt = now
            lastSampleBytes = bytes
        }
        if lastPublishAt > 0 && (now - lastPublishAt) < 0.1 { return }
        let dt = now - lastSampleAt
        if dt >= 0.2 {
            let delta = max(0, bytes - lastSampleBytes)
            let instant = Double(delta) / dt
            smoothedSpeed = smoothedSpeed == 0 ? instant : (smoothedSpeed * 0.65 + instant * 0.35)
            lastSampleAt = now
            lastSampleBytes = bytes
        } else if smoothedSpeed == 0 && bytes > 0 && (now - startedAt) >= 0.08 {
            smoothedSpeed = Double(bytes) / max(0.08, now - startedAt)
        }
        lastPublishAt = now
        publish(bytes: bytes, size: size, stage: .moving, speed: Int64(smoothedSpeed))
    }

    func finishing(bytes: Int64, size: Int64) {
        publish(bytes: bytes, size: size, stage: .saving, speed: 0)
    }

    func complete() {
        if let latest {
            publish(bytes: latest.bytes, size: latest.size, stage: .complete, speed: 0)
        }
    }

    private func publish(bytes: Int64, size: Int64, stage: TransferStage, speed: Int64) {
        let snap = TransferSnapshot(
            id: id, outgoing: outgoing, batch: batch, name: name,
            bytes: bytes, size: size, stage: stage, speedBytesPerSec: speed
        )
        latest = snap
        onUpdate(snap)
    }
}
