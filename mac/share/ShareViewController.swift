import AppKit
import Foundation
import UniformTypeIdentifiers

private struct HandoffPayload: Codable {
    let files: [String]
    let texts: [String]
}

@objc(ShareViewController)
final class ShareViewController: NSViewController {
    private var started = false
    private let statusLabel = NSTextField(labelWithString: "正在交给 MyShare 发送…")

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 84))
        statusLabel.font = .systemFont(ofSize: 13, weight: .medium)
        statusLabel.alignment = .center
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16)
        ])
        self.view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !started else { return }
        started = true
        collectAndHandoff()
    }

    private func collectAndHandoff() {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            finish(error: "没有可共享的内容")
            return
        }
        let providers = items.flatMap { $0.attachments ?? [] }
        let fallbackTexts = items.compactMap { $0.attributedContentText?.string }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if providers.isEmpty {
            if !fallbackTexts.isEmpty {
                dispatchHandoff(files: [], texts: fallbackTexts)
            } else {
                finish(error: "没有可共享的内容")
            }
            return
        }

        let group = DispatchGroup()
        let lock = NSLock()
        var collectedFiles = [String]()
        var collectedTexts = [String]()

        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    if let url = Self.resolveFileURL(item) {
                        lock.withLock { collectedFiles.append(url.path) }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    if let url = Self.resolveURL(item) {
                        if url.isFileURL {
                            lock.withLock { collectedFiles.append(url.path) }
                        } else {
                            lock.withLock { collectedTexts.append(url.absoluteString) }
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    if let text = Self.resolveText(item), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        lock.withLock { collectedTexts.append(text) }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    if let url = Self.resolveFileURL(item) {
                        lock.withLock { collectedFiles.append(url.path) }
                    } else if let saved = Self.saveTempImage(item) {
                        lock.withLock { collectedFiles.append(saved.path) }
                    }
                }
            }
        }

        group.notify(queue: .main) {
            if collectedFiles.isEmpty && collectedTexts.isEmpty && !fallbackTexts.isEmpty {
                collectedTexts = fallbackTexts
            }
            guard !collectedFiles.isEmpty || !collectedTexts.isEmpty else {
                self.finish(error: "未能读取共享内容")
                return
            }
            self.dispatchHandoff(files: collectedFiles, texts: collectedTexts)
        }
    }

    private func dispatchHandoff(files: [String], texts: [String]) {
        let payload = HandoffPayload(files: files, texts: texts)
        let dir = FileManager.default.temporaryDirectory
        let file = dir.appendingPathComponent("myshare-handoff-\(UUID().uuidString).json")
        do {
            let data = try JSONEncoder().encode(payload)
            try data.write(to: file, options: .atomic)
            var components = URLComponents()
            components.scheme = "myshare"
            components.host = "handoff"
            components.queryItems = [URLQueryItem(name: "payload", value: file.path)]
            guard let url = components.url else {
                finish(error: "无法创建转发链接")
                return
            }
            if NSWorkspace.shared.open(url) {
                extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            } else {
                finish(error: "请先打开一次 MyShare 应用")
            }
        } catch {
            finish(error: "共享失败：\(error.localizedDescription)")
        }
    }

    private func finish(error message: String) {
        statusLabel.stringValue = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            let err = NSError(domain: "cn.myshare.mac.ShareExtension", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: message])
            self.extensionContext?.cancelRequest(withError: err)
        }
    }

    private static func resolveFileURL(_ item: NSSecureCoding?) -> URL? {
        if let url = item as? URL, url.isFileURL { return url }
        if let url = item as? NSURL, url.isFileURL { return url as URL }
        if let data = item as? Data, let str = String(data: data, encoding: .utf8),
           let url = URL(string: str), url.isFileURL { return url }
        return nil
    }

    private static func resolveURL(_ item: NSSecureCoding?) -> URL? {
        if let url = item as? URL { return url }
        if let url = item as? NSURL { return url as URL }
        if let data = item as? Data, let str = String(data: data, encoding: .utf8) { return URL(string: str) }
        if let str = item as? String { return URL(string: str) }
        return nil
    }

    private static func resolveText(_ item: NSSecureCoding?) -> String? {
        if let str = item as? String { return str }
        if let attr = item as? NSAttributedString { return attr.string }
        if let data = item as? Data { return String(data: data, encoding: .utf8) }
        return nil
    }

    private static func saveTempImage(_ item: NSSecureCoding?) -> URL? {
        let image: NSImage?
        if let img = item as? NSImage { image = img }
        else if let data = item as? Data { image = NSImage(data: data) }
        else { image = nil }
        guard let tiff = image?.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("MyShare-\(formatter.string(from: Date())).png")
        do {
            try png.write(to: out, options: .atomic)
            return out
        } catch {
            return nil
        }
    }
}
