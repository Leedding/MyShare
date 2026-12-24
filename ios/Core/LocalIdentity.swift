import Foundation
import Security
import CryptoKit
import CommonCrypto
import Network

/// Pure-Swift EC P-256 self-signed X.509 v3 + PKCS#12 TLS identity for hosting MyShare/1 on iOS 15.0+
/// without Keychain entitlements or external tools.
final class LocalIdentity {
    let identity: sec_identity_t
    let pin: String

    private static let password = "MyShareLocal"
    private static let fileName = "host_identity.p12"
    private static let pinFileName = "host_pin.txt"

    private init(identity: sec_identity_t, pin: String) {
        self.identity = identity
        self.pin = pin
    }

    static func peekPin(directory: URL) -> String {
        let pinFile = directory.appendingPathComponent(pinFileName)
        if let raw = try? String(contentsOf: pinFile, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if WireProtocol.isHex(trimmed, length: 64) { return trimmed }
        }
        return ""
    }

    static func loadOrCreate(directory: URL) throws -> LocalIdentity {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let p12URL = directory.appendingPathComponent(fileName)
        let pinURL = directory.appendingPathComponent(pinFileName)

        let pfxData: Data
        if fm.fileExists(atPath: p12URL.path) {
            pfxData = try Data(contentsOf: p12URL)
        } else {
            pfxData = try createSelfSignedP12()
            try pfxData.write(to: p12URL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12URL.path)
        }

        let secId = try importP12(pfxData)
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(secId, &cert) == errSecSuccess,
              let cert,
              let nwIdentity = sec_identity_create(secId) else {
            throw ClientError("无法加载本机接收端证书")
        }
        let certDer = SecCertificateCopyData(cert) as Data
        let pin = WireProtocol.hex(SHA256.hash(data: certDer))
        try? pin.write(to: pinURL, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pinURL.path)
        return LocalIdentity(identity: nwIdentity, pin: pin)
    }

    private static func importP12(_ data: Data) throws -> SecIdentity {
        var rows: CFArray?
        var opts: [String: Any] = [kSecImportExportPassphrase as String: password]
        #if os(macOS)
        if #available(macOS 15.0, *) {
            opts[kSecImportToMemoryOnly as String] = true
        }
        #endif
        let status = SecPKCS12Import(data as CFData, opts as CFDictionary, &rows)
        guard status == errSecSuccess,
              let list = rows as? [[String: Any]],
              let first = list.first,
              let raw = first[kSecImportItemIdentity as String] else {
            throw ClientError("本机接收端证书读取失败（\(status)）")
        }
        return raw as! SecIdentity
    }

    private static func createSelfSignedP12() throws -> Data {
        let key = P256.Signing.PrivateKey()
        let pubX963 = key.publicKey.x963Representation

        let spki = derSeq([
            derSeq([derOID([1, 2, 840, 10045, 2, 1]), derOID([1, 2, 840, 10045, 3, 1, 7])]),
            derBitString(pubX963)
        ])
        let cn = derSeq([derSet([derSeq([derOID([2, 5, 4, 3]), derUTF8("MyShare")])])])

        var serial = randomBytes(16)
        serial[0] = (serial[0] & 0x7F) | 0x01

        let now = Date()
        let sigAlg = derSeq([derOID([1, 2, 840, 10045, 4, 3, 2])]) // ecdsa-with-SHA256
        let extBasic = derSeq([derOID([2, 5, 29, 19]), derBool(true), derOctet(derSeq([]))])
        let extKeyUsage = derSeq([derOID([2, 5, 29, 15]), derBool(true), derOctet(derTLV(0x03, Data([0x07, 0x80])))])
        let extEku = derSeq([derOID([2, 5, 29, 37]), derOctet(derSeq([derOID([1, 3, 6, 1, 5, 5, 7, 3, 1])]))])
        let extensions = derExplicit(3, derSeq([extBasic, extKeyUsage, extEku]))

        let tbs = derSeq([
            derExplicit(0, derSmallInt(2)),
            derInt(serial),
            sigAlg,
            cn,
            derSeq([derUTCTime(now.addingTimeInterval(-86400)), derUTCTime(now.addingTimeInterval(86400 * 3650))]),
            cn,
            spki,
            extensions
        ])
        let sig = try key.signature(for: tbs).derRepresentation
        let certDer = derSeq([tbs, sigAlg, derBitString(sig)])

        // PKCS#8 PrivateKeyInfo for EC P-256
        let ecPriv = derSeq([
            derSmallInt(1),
            derOctet(key.rawRepresentation),
            derExplicit(1, derBitString(pubX963))
        ])
        let pkcs8 = derSeq([
            derSmallInt(0),
            derSeq([derOID([1, 2, 840, 10045, 2, 1]), derOID([1, 2, 840, 10045, 3, 1, 7])]),
            derOctet(ecPriv)
        ])

        // Encrypt PKCS#8 using pbeWithSHAAnd3-KeyTripleDES-CBC (natively accepted by Apple SecPKCS12Import on iOS 15+)
        let encSalt = randomBytes(8)
        let iter = 2048
        let desKey = pkcs12KDFSHA1(password: password, salt: encSalt, iterations: iter, id: 1, keyLen: 24)
        let desIV = pkcs12KDFSHA1(password: password, salt: encSalt, iterations: iter, id: 2, keyLen: 8)
        var cipherBuf = [UInt8](repeating: 0, count: pkcs8.count + kCCBlockSize3DES)
        var outLen = 0
        let ccStatus = pkcs8.withUnsafeBytes { ptPtr in
            desKey.withUnsafeBytes { keyPtr in
                desIV.withUnsafeBytes { ivPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithm3DES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyPtr.baseAddress, 24,
                        ivPtr.baseAddress,
                        ptPtr.baseAddress, pkcs8.count,
                        &cipherBuf, cipherBuf.count,
                        &outLen
                    )
                }
            }
        }
        guard ccStatus == kCCSuccess else {
            throw ClientError("生成本机接收端证书失败")
        }
        let encryptedKeyData = Data(cipherBuf.prefix(outLen))
        let pbeAlg = derSeq([
            derOID([1, 2, 840, 113549, 1, 12, 1, 3]),
            derSeq([derOctet(encSalt), derInt(Data([UInt8(iter >> 8), UInt8(iter & 0xFF)]))])
        ])
        let encryptedPrivateKeyInfo = derSeq([pbeAlg, derOctet(encryptedKeyData)])

        let localKeyId = Data(Insecure.SHA1.hash(data: pubX963))
        let keyIdAttr = derSet([derSeq([derOID([1, 2, 840, 113549, 1, 9, 21]), derSet([derOctet(localKeyId)])])])

        let shroudedKeyBag = derSeq([
            derOID([1, 2, 840, 113549, 1, 12, 10, 1, 2]),
            derExplicit(0, encryptedPrivateKeyInfo),
            keyIdAttr
        ])
        let certBag = derSeq([
            derOID([1, 2, 840, 113549, 1, 12, 10, 1, 3]),
            derExplicit(0, derSeq([
                derOID([1, 2, 840, 113549, 1, 9, 22, 1]),
                derExplicit(0, derOctet(certDer))
            ])),
            keyIdAttr
        ])
        let safeContents = derSeq([shroudedKeyBag, certBag])
        let authSafeData = derSeq([
            derSeq([derOID([1, 2, 840, 113549, 1, 7, 1]), derExplicit(0, derOctet(safeContents))])
        ])
        let contentInfo = derSeq([
            derOID([1, 2, 840, 113549, 1, 7, 1]),
            derExplicit(0, derOctet(authSafeData))
        ])

        let macSalt = randomBytes(8)
        let macKey = pkcs12KDFSHA1(password: password, salt: macSalt, iterations: iter, id: 3, keyLen: 20)
        let macDigest = Data(HMAC<Insecure.SHA1>.authenticationCode(for: authSafeData, using: SymmetricKey(data: macKey)))
        let macData = derSeq([
            derSeq([
                derSeq([derOID([1, 3, 14, 3, 2, 26]), derTLV(0x05, Data())]),
                derOctet(macDigest)
            ]),
            derOctet(macSalt),
            derInt(Data([UInt8(iter >> 8), UInt8(iter & 0xFF)]))
        ])
        return derSeq([derSmallInt(3), contentInfo, macData])
    }

    private static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        return data
    }

    private static func pkcs12KDFSHA1(password: String, salt: Data, iterations: Int, id: UInt8, keyLen: Int) -> Data {
        let u = 20, v = 64
        let D = Data(repeating: id, count: v)
        var passBytes = Data()
        for ch in password.utf16 {
            passBytes.append(UInt8(ch >> 8))
            passBytes.append(UInt8(ch & 0xFF))
        }
        passBytes.append(contentsOf: [0, 0])
        func repeatPad(_ input: Data) -> Data {
            if input.isEmpty { return Data() }
            let len = v * ((input.count + v - 1) / v)
            var out = Data(capacity: len)
            while out.count < len { out.append(input) }
            return Data(out.prefix(len))
        }
        var I = repeatPad(salt) + repeatPad(passBytes)
        let c = (keyLen + u - 1) / u
        var A = Data()
        for _ in 0..<c {
            var Ai = Data(Insecure.SHA1.hash(data: D + I))
            for _ in 1..<iterations { Ai = Data(Insecure.SHA1.hash(data: Ai)) }
            A.append(Ai)
            let B = repeatPad(Ai)
            var newI = Data()
            for j in stride(from: 0, to: I.count, by: v) {
                var carry = 1
                var block = [UInt8](repeating: 0, count: v)
                for k in (0..<v).reversed() {
                    let sum = Int(I[j + k]) + Int(B[k]) + carry
                    block[k] = UInt8(sum & 0xFF)
                    carry = sum >> 8
                }
                newI.append(contentsOf: block)
            }
            I = newI
        }
        return Data(A.prefix(keyLen))
    }

    // Minimal DER helpers
    private static func derLen(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var bytes = [UInt8]()
        var v = n
        while v > 0 { bytes.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
        return Data([UInt8(0x80 | bytes.count)]) + Data(bytes)
    }
    private static func derTLV(_ tag: UInt8, _ body: Data) -> Data { Data([tag]) + derLen(body.count) + body }
    private static func derSeq(_ parts: [Data]) -> Data { derTLV(0x30, parts.reduce(Data(), +)) }
    private static func derSet(_ parts: [Data]) -> Data { derTLV(0x31, parts.reduce(Data(), +)) }
    private static func derBool(_ v: Bool) -> Data { derTLV(0x01, Data([v ? 0xFF : 0x00])) }
    private static func derInt(_ bytes: Data) -> Data {
        var b = bytes
        while b.count > 1 && b[0] == 0 && (b[1] & 0x80) == 0 { b.removeFirst() }
        if let first = b.first, (first & 0x80) != 0 { b.insert(0x00, at: 0) }
        return derTLV(0x02, b)
    }
    private static func derSmallInt(_ v: Int) -> Data { derInt(Data([UInt8(v)])) }
    private static func derOID(_ arcs: [UInt32]) -> Data {
        var out = Data([UInt8(arcs[0] * 40 + arcs[1])])
        for a in arcs.dropFirst(2) {
            var enc = [UInt8(a & 0x7F)]
            var v = a >> 7
            while v > 0 { enc.insert(UInt8((v & 0x7F) | 0x80), at: 0); v >>= 7 }
            out.append(contentsOf: enc)
        }
        return derTLV(0x06, out)
    }
    private static func derOctet(_ d: Data) -> Data { derTLV(0x04, d) }
    private static func derBitString(_ d: Data) -> Data { derTLV(0x03, Data([0x00]) + d) }
    private static func derUTF8(_ s: String) -> Data { derTLV(0x0C, Data(s.utf8)) }
    private static func derUTCTime(_ date: Date) -> Data {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyMMddHHmmss'Z'"
        return derTLV(0x17, Data(f.string(from: date).utf8))
    }
    private static func derExplicit(_ tag: UInt8, _ inner: Data) -> Data { derTLV(0xA0 | tag, inner) }
}
