import Foundation
import Security
import CryptoKit
import Network

struct ShareError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
    bytes.map { String(format: "%02X", $0) }.joined()
}

func randomHex(_ count: Int) throws -> String {
    var bytes = [UInt8](repeating: 0, count: count)
    guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
        throw ShareError("无法生成随机数")
    }
    return hex(bytes)
}

struct Phone: Codable, Identifiable, Equatable {
    let id: String
    let token: String
    var name: String

    init(id: String? = nil, token: String, name: String) {
        self.id = id ?? String(token.prefix(16))
        self.token = token
        self.name = name
    }

    func accepts(_ candidate: String) -> Bool {
        let bytes = Array(candidate.utf8)
        guard bytes.count == 64 else { return false }
        return zip(bytes, token.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

private struct PhoneListPayload: Codable {
    let activeId: String?
    let phones: [Phone]
}

// The Android app pins the exact leaf certificate and retains the original token.
struct Credentials {
    let identity: sec_identity_t
    let pin: String
    let phoneFile: URL
    let phonesFile: URL
    let savedPhones: [Phone]
    let savedActivePhoneId: String?
    var savedPhone: Phone? {
        if let active = savedActivePhoneId, let found = savedPhones.first(where: { $0.id == active }) {
            return found
        }
        return savedPhones.first
    }
    private static let password = "MyShareLocal"

    init(directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        phoneFile = directory.appendingPathComponent("phone")
        phonesFile = directory.appendingPathComponent("phones.json")
        let store = directory.appendingPathComponent("identity.p12")

        if fm.fileExists(atPath: phonesFile.path) {
            let data = try Data(contentsOf: phonesFile)
            let payload = try JSONDecoder().decode(PhoneListPayload.self, from: data)
            for item in payload.phones {
                guard item.token.utf8.count == 64, item.token.allSatisfy(\.isHexDigit), !item.name.isEmpty else {
                    throw ShareError("无法读取配对设备列表，已保留原文件")
                }
            }
            savedPhones = payload.phones
            savedActivePhoneId = payload.activeId ?? payload.phones.first?.id
        } else if fm.fileExists(atPath: phoneFile.path) {
            let lines = try String(contentsOf: phoneFile, encoding: .utf8).components(separatedBy: "\n")
            guard lines.count >= 2, lines[0].utf8.count == 64, lines[0].allSatisfy(\.isHexDigit),
                  !lines[1].isEmpty else { throw ShareError("无法读取原配对信息，已保留原文件") }
            let legacy = Phone(token: lines[0], name: lines[1])
            savedPhones = [legacy]
            savedActivePhoneId = legacy.id
        } else {
            savedPhones = []
            savedActivePhoneId = nil
        }

        if !fm.fileExists(atPath: store.path) {
            guard savedPhones.isEmpty else { throw ShareError("原设备证书丢失，请恢复 identity.p12") }
            try Self.createStore(at: store)
        }
        let original = try Self.load(store)
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(original, &certificate) == errSecSuccess,
              let certificate, let local = sec_identity_create(original) else {
            throw ShareError("原设备证书不可用，已保留原文件")
        }
        identity = local
        pin = hex(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
    }

    private static func load(_ store: URL) throws -> SecIdentity {
        var rows: CFArray?
        let options = [kSecImportToMemoryOnly as String: true,
                       kSecImportExportPassphrase as String: password] as CFDictionary
        let status = SecPKCS12Import(try Data(contentsOf: store) as CFData, options, &rows)
        guard status == errSecSuccess,
              let row = (rows as? [[String: Any]])?.first,
              let value = row[kSecImportItemIdentity as String] else {
            throw ShareError("设备证书读取失败（\(status)），已保留原文件")
        }
        return value as! SecIdentity
    }

    // Only a first installation uses the system tool. Never replace existing credentials.
    private static func createStore(at url: URL) throws {
        let fm = FileManager.default
        let temp = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        func run(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = args
            process.currentDirectoryURL = temp
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw ShareError("创建设备证书失败") }
        }
        try run(["req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes", "-days", "3650",
                 "-subj", "/CN=MyShare", "-keyout", "key.pem", "-out", "cert.pem"])
        try run(["pkcs12", "-export", "-descert", "-name", "myshare", "-inkey", "key.pem",
                 "-in", "cert.pem", "-out", "new.p12", "-passout", "pass:" + password])
        let result = temp.appendingPathComponent("new.p12")
        _ = try load(result)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: result.path)
        try fm.moveItem(at: result, to: url)
    }

    func savePhones(_ phones: [Phone], activeId: String?) throws {
        let fm = FileManager.default
        if phones.isEmpty {
            if fm.fileExists(atPath: phonesFile.path) { try fm.removeItem(at: phonesFile) }
            if fm.fileExists(atPath: phoneFile.path) { try fm.removeItem(at: phoneFile) }
            return
        }
        let payload = PhoneListPayload(activeId: activeId, phones: phones)
        let data = try JSONEncoder().encode(payload)
        try data.write(to: phonesFile, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: phonesFile.path)
        if fm.fileExists(atPath: phoneFile.path) {
            try? fm.removeItem(at: phoneFile)
        }
    }
}
