import SwiftUI
import UIKit

@main
struct MyShareApp: App {
    @StateObject private var client: ShareClient
    @Environment(\.scenePhase) private var scenePhase
    private let powerKeepAlive = TransferPowerKeepAlive()

    static let appGroupID = "group.cn.myshare.ios"

    init() {
        UITextView.appearance().backgroundColor = .clear

        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MyShare", isDirectory: true)
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let modelName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let shareClient = ShareClient(
            configDir: appSupport,
            receiveFolder: docs,
            deviceModelName: modelName.isEmpty ? "iPhone" : modelName
        )
        let keepAlive = powerKeepAlive
        shareClient.onTransferActivityChanged = { active in
            keepAlive.setActive(active)
        }
        _client = StateObject(wrappedValue: shareClient)
    }

    var body: some Scene {
        WindowGroup {
            ContentView(client: client, host: client.host)
                .onOpenURL { url in
                    handleIncomingURL(url)
                }
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        client.onAppForeground()
                        consumeQueuedHandoffs()
                    }
                }
                .onAppear {
                    consumeQueuedHandoffs()
                }
        }
    }

    private func handleIncomingURL(_ url: URL) {
        if url.scheme == "myshare", url.host == "handoff" {
            consumeQueuedHandoffs()
            return
        }
        if url.isFileURL {
            let stagingSub = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Outbound", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: stagingSub, withIntermediateDirectories: true)
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let dest = stagingSub.appendingPathComponent(WireProtocol.safeName(url.lastPathComponent))
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                client.handleExternalShare(files: [dest], text: nil, cleanupOnDone: true)
            } catch {
                client.showToast("无法读取传入的文件")
            }
        }
    }

    private func consumeQueuedHandoffs() {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) else {
            return
        }
        let handoffDir = container.appendingPathComponent("Handoff", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(at: handoffDir, includingPropertiesForKeys: nil) else {
            return
        }
        struct HandoffPayload: Decodable {
            let files: [String]
            let texts: [String]
        }
        let manifests = files.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var allFiles = [URL]()
        var allTexts = [String]()
        for manifest in manifests {
            defer { try? FileManager.default.removeItem(at: manifest) }
            guard let data = try? Data(contentsOf: manifest),
                  let payload = try? JSONDecoder().decode(HandoffPayload.self, from: data) else {
                continue
            }
            let fileURLs = payload.files.map { URL(fileURLWithPath: $0) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
            allFiles.append(contentsOf: fileURLs)
            let combined = payload.texts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !combined.isEmpty {
                allTexts.append(combined)
            }
        }
        let mergedText = allTexts.isEmpty ? nil : allTexts.joined(separator: "\n")
        if !allFiles.isEmpty || mergedText != nil {
            client.handleExternalShare(files: allFiles, text: mergedText, cleanupOnDone: true)
        }
    }
}

private final class TransferPowerKeepAlive {
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    func setActive(_ active: Bool) {
        UIApplication.shared.isIdleTimerDisabled = active
        if active {
            if bgTask == .invalid {
                bgTask = UIApplication.shared.beginBackgroundTask(withName: "MyShareTransfer") { [weak self] in
                    self?.endTask()
                }
            }
        } else {
            endTask()
        }
    }

    private func endTask() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }
}
