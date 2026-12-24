import Foundation

struct MacPeer: Codable, Identifiable, Equatable {
    var id: String { pin }
    let pin: String
    let token: String
    var ip: String
    var name: String

    init(pin: String, token: String, ip: String, name: String) {
        self.pin = pin
        self.token = token
        self.ip = ip
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed.isEmpty ? Self.defaultName(ip: ip) : trimmed
    }

    static func defaultName(ip: String) -> String {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "我的设备" : "设备 (\(trimmed))"
    }
}

private struct PeerStorePayload: Codable {
    var activePin: String?
    var enabled: Bool
    var hostEnabled: Bool
    var devices: [MacPeer]

    enum CodingKeys: String, CodingKey {
        case activePin, enabled, hostEnabled, devices
    }

    init(activePin: String?, enabled: Bool, hostEnabled: Bool = false, devices: [MacPeer]) {
        self.activePin = activePin
        self.enabled = enabled
        self.hostEnabled = hostEnabled
        self.devices = devices
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.activePin = try c.decodeIfPresent(String.self, forKey: .activePin)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.hostEnabled = try c.decodeIfPresent(Bool.self, forKey: .hostEnabled) ?? false
        self.devices = try c.decodeIfPresent([MacPeer].self, forKey: .devices) ?? []
    }
}

final class PeerStore {
    private let fileURL: URL
    private let lock = NSLock()
    private var payload: PeerStorePayload

    init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("peers.json")
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(PeerStorePayload.self, from: data) {
            self.payload = decoded
        } else {
            self.payload = PeerStorePayload(activePin: nil, enabled: true, devices: [])
        }
    }

    var devices: [MacPeer] {
        lock.synced { payload.devices }
    }

    var active: MacPeer? {
        lock.synced {
            if let pin = payload.activePin, let found = payload.devices.first(where: { $0.pin == pin }) {
                return found
            }
            return payload.devices.first
        }
    }

    var activePin: String {
        active?.pin ?? ""
    }

    var activeName: String {
        active?.name ?? "设备"
    }

    var activeIP: String {
        active?.ip ?? ""
    }

    var paired: Bool {
        active != nil
    }

    var enabled: Bool {
        get { lock.synced { payload.enabled } }
        set {
            lock.synced {
                payload.enabled = newValue
                saveLocked()
            }
        }
    }

    var hostEnabled: Bool {
        get { lock.synced { payload.hostEnabled } }
        set {
            lock.synced {
                payload.hostEnabled = newValue
                saveLocked()
            }
        }
    }

    func byPin(_ pin: String) -> MacPeer? {
        guard !pin.isEmpty else { return nil }
        return lock.synced { payload.devices.first(where: { $0.pin == pin }) }
    }

    @discardableResult
    func addOrUpdate(pin: String, token: String, ip: String, name: String, setActive: Bool) -> MacPeer {
        lock.synced {
            let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let result: MacPeer
            if let idx = payload.devices.firstIndex(where: { $0.pin == pin }) {
                let finalName = cleaned.isEmpty ? payload.devices[idx].name : cleaned
                result = MacPeer(pin: pin, token: token, ip: ip, name: finalName)
                payload.devices[idx] = result
            } else {
                let fallback = cleaned.isEmpty ? (payload.devices.isEmpty ? "我的 Mac" : MacPeer.defaultName(ip: ip)) : cleaned
                result = MacPeer(pin: pin, token: token, ip: ip, name: fallback)
                payload.devices.append(result)
            }
            if setActive || payload.activePin == nil {
                payload.activePin = pin
            }
            payload.enabled = true
            saveLocked()
            return result
        }
    }

    @discardableResult
    func setActive(_ pin: String) -> Bool {
        lock.synced {
            guard payload.devices.contains(where: { $0.pin == pin }) else { return false }
            payload.activePin = pin
            saveLocked()
            return true
        }
    }

    @discardableResult
    func rename(pin: String, to newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return lock.synced {
            guard let idx = payload.devices.firstIndex(where: { $0.pin == pin }) else { return false }
            payload.devices[idx].name = trimmed
            saveLocked()
            return true
        }
    }

    func updateIP(pin: String, ip: String) {
        lock.synced {
            guard let idx = payload.devices.firstIndex(where: { $0.pin == pin }) else { return }
            payload.devices[idx].ip = ip
            saveLocked()
        }
    }

    @discardableResult
    func remove(pin: String) -> Bool {
        lock.synced {
            guard let idx = payload.devices.firstIndex(where: { $0.pin == pin }) else { return false }
            payload.devices.remove(at: idx)
            if payload.activePin == pin {
                payload.activePin = payload.devices.first?.pin
            }
            if payload.devices.isEmpty {
                payload.enabled = false
            }
            saveLocked()
            return true
        }
    }

    func clearAll() {
        lock.synced {
            payload = PeerStorePayload(activePin: nil, enabled: false, devices: [])
            saveLocked()
        }
    }

    private func saveLocked() {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: fileURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }
}
