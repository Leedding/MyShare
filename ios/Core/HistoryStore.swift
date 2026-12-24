import Foundation

struct HistoryRecord: Codable, Identifiable, Equatable {
    let id: UUID
    let timestamp: TimeInterval
    let sending: Bool
    let isText: Bool
    let title: String
    let meta: String
    let filePath: String?
    let textContent: String?

    init(id: UUID = UUID(), timestamp: TimeInterval = Date().timeIntervalSince1970,
         sending: Bool, isText: Bool, title: String, meta: String,
         filePath: String? = nil, textContent: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.sending = sending
        self.isText = isText
        self.title = title
        self.meta = meta
        self.filePath = filePath
        self.textContent = textContent
    }

    var fileURL: URL? {
        guard let filePath, !filePath.isEmpty else { return nil }
        return URL(fileURLWithPath: filePath)
    }

    var displayTime: String {
        let date = Date(timeIntervalSince1970: timestamp)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm:ss" : "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

final class HistoryStore {
    static let maxItems = 100
    private let fileURL: URL
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "cn.myshare.ios.history", qos: .utility)
    private var records: [HistoryRecord]

    init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("history.json")
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([HistoryRecord].self, from: data) {
            self.records = Array(decoded.prefix(Self.maxItems))
        } else {
            self.records = []
        }
    }

    func snapshot() -> [HistoryRecord] {
        lock.synced { records }
    }

    func add(_ record: HistoryRecord) -> [HistoryRecord] {
        let copy = lock.synced { () -> [HistoryRecord] in
            records.insert(record, at: 0)
            if records.count > Self.maxItems {
                records.removeLast(records.count - Self.maxItems)
            }
            return records
        }
        persistAsync(copy)
        return copy
    }

    func clear() -> [HistoryRecord] {
        lock.synced { records.removeAll() }
        persistAsync([])
        return []
    }

    private func persistAsync(_ items: [HistoryRecord]) {
        let url = fileURL
        ioQueue.async {
            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(items) {
                try? data.write(to: url, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
    }
}
