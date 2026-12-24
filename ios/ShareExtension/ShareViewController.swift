import UIKit
import UniformTypeIdentifiers

private extension NSLock {
    func synced<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private static let appGroupID = "group.cn.myshare.ios"
    private var processed = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !processed else { return }
        processed = true
        handleIncomingItems()
    }

    private func handleIncomingItems() {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) else {
            finish()
            return
        }
        let handoffDir = container.appendingPathComponent("Handoff", isDirectory: true)
        try? FileManager.default.createDirectory(at: handoffDir, withIntermediateDirectories: true)

        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty else {
            finish()
            return
        }

        let group = DispatchGroup()
        let lock = NSLock()
        var filePaths = [String]()
        var texts = [String]()

        for (idx, provider) in providers.enumerated() {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    if let url = item as? URL {
                        if let copied = Self.stageFile(url, in: handoffDir, fallbackName: "file-\(idx + 1)") {
                            lock.synced { filePaths.append(copied.path) }
                        }
                    } else if let data = item as? Data,
                              let url = URL(dataRepresentation: data, relativeTo: nil) {
                        if let copied = Self.stageFile(url, in: handoffDir, fallbackName: "file-\(idx + 1)") {
                            lock.synced { filePaths.append(copied.path) }
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                group.enter()
                provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                    defer { group.leave() }
                    if let url, let copied = Self.stageFile(url, in: handoffDir, fallbackName: "video-\(idx + 1).mp4") {
                        lock.synced { filePaths.append(copied.path) }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                group.enter()
                provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, _ in
                    defer { group.leave() }
                    if let url, let copied = Self.stageFile(url, in: handoffDir, fallbackName: "image-\(idx + 1).jpg") {
                        lock.synced { filePaths.append(copied.path) }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    if let url = item as? URL {
                        if url.isFileURL {
                            if let copied = Self.stageFile(url, in: handoffDir, fallbackName: "file-\(idx + 1)") {
                                lock.synced { filePaths.append(copied.path) }
                            }
                        } else {
                            lock.synced { texts.append(url.absoluteString) }
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    if let str = item as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        lock.synced { texts.append(str) }
                    }
                }
            }
        }

        group.notify(queue: .main) {
            struct Payload: Encodable {
                let files: [String]
                let texts: [String]
            }
            if !filePaths.isEmpty || !texts.isEmpty {
                let manifest = handoffDir.appendingPathComponent("myshare-handoff-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8)).json")
                if let data = try? JSONEncoder().encode(Payload(files: filePaths, texts: texts)) {
                    try? data.write(to: manifest, options: .atomic)
                }
                if let handoffURL = URL(string: "myshare://handoff") {
                    self.openContainerApp(handoffURL)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                self.finish()
            }
        }
    }

    private static func stageFile(_ src: URL, in handoffDir: URL, fallbackName: String) -> URL? {
        let accessed = src.startAccessingSecurityScopedResource()
        defer { if accessed { src.stopAccessingSecurityScopedResource() } }
        let sub = handoffDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let rawName = src.lastPathComponent.isEmpty ? fallbackName : src.lastPathComponent
        let dest = sub.appendingPathComponent(rawName)
        do {
            try FileManager.default.copyItem(at: src, to: dest)
            return dest
        } catch {
            try? FileManager.default.removeItem(at: sub)
            return nil
        }
    }

    private func openContainerApp(_ url: URL) {
        var responder: UIResponder? = self
        let selector = sel_registerName("openURL:")
        while let current = responder {
            if current.responds(to: selector) {
                current.perform(selector, with: url)
                return
            }
            responder = current.next
        }
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
