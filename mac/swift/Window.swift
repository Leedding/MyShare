import AppKit
import CoreImage
import ServiceManagement
import SwiftUI
import UserNotifications

final class Model: ObservableObject, HostEvents {
    @Published var status = HostStatus(name: nil, online: false, remaining: 0)
    @Published var entries: [Entry] = []
    @Published var transfers = [TransferProgress]()
    @Published var failedFiles = [URL]()
    @Published var addresses = ""
    @Published var primaryAddress = ""
    @Published var listening = false
    @Published var failure: String?
    @Published var toastMessage: String?
    @Published var showTextComposer = false
    @Published var composerText = ""
    @Published var folder: URL
    @Published var notifyOnReceive: Bool {
        didSet {
            UserDefaults.standard.set(notifyOnReceive, forKey: Self.notifyKey)
            if notifyOnReceive { requestNotificationPermissionIfNeeded() }
        }
    }
    @Published var launchAtLogin: Bool = false
    @Published var hideDockIcon: Bool = false

    static let hideDockKey = "MyShare.hideDockIcon"
    private static let folderKey = "MyShare.receiveFolder"
    private static let notifyKey = "MyShare.notifyOnReceive"
    private static let defaultFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Downloads/MyShare", isDirectory: true)
    private let config = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MyShare", isDirectory: true)
    private let quickLook = QuickLook()
    private var timer: Timer?
    private var toastWorkItem: DispatchWorkItem?
    private var updateCount = 0
    private(set) var host: Host?
    weak var window: NSWindow?

    private static var isAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    init() {
        if let saved = UserDefaults.standard.string(forKey: Self.folderKey), !saved.isEmpty {
            folder = URL(fileURLWithPath: saved, isDirectory: true)
        } else {
            folder = Self.defaultFolder
        }
        if UserDefaults.standard.object(forKey: Self.notifyKey) == nil {
            notifyOnReceive = true
        } else {
            notifyOnReceive = UserDefaults.standard.bool(forKey: Self.notifyKey)
        }
        hideDockIcon = UserDefaults.standard.bool(forKey: Self.hideDockKey)
        if Self.isAppBundle {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    var displayFolderPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if folder.path.hasPrefix(home) {
            return "~" + folder.path.dropFirst(home.count)
        }
        return folder.path
    }

    func launch() {
        do {
            host = try Host(config: config, folder: folder, ui: self)
            refresh()
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refresh() }
            if notifyOnReceive { requestNotificationPermissionIfNeeded() }
        } catch {
            failure = error.localizedDescription
            event(error.localizedDescription, file: nil)
        }
    }

    func refresh() {
        guard let host else { return }
        let value = host.status
        if value.online != status.online || value.name != status.name ||
            value.remaining != status.remaining || value.supportsText != status.supportsText {
            status = value
        }
        if updateCount % 20 == 0 {
            let list = LAN.addresses()
            primaryAddress = list.first ?? ""
            let text = list.joined(separator: "   /   ")
            addresses = text.isEmpty ? "未连接局域网" : text
        }
        updateCount += 1
    }

    func showToast(_ message: String) {
        DispatchQueue.main.async {
            self.toastWorkItem?.cancel()
            withAnimation(.easeOut(duration: 0.18)) {
                self.toastMessage = message
            }
            let item = DispatchWorkItem { [weak self] in
                withAnimation(.easeIn(duration: 0.25)) {
                    self?.toastMessage = nil
                }
            }
            self.toastWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: item)
        }
    }

    func ready() {
        DispatchQueue.main.async {
            self.listening = true
            self.event("准备就绪，关闭窗口后仍可接收文件", file: nil)
        }
    }

    func event(_ message: String, file: URL?) {
        DispatchQueue.main.async {
            if message.hasPrefix("监听失败") { self.failure = message; self.listening = false }
            let sending: Bool? = file == nil ? nil : (message == "已发送" ? true : (message == "已接收" ? false : nil))
            self.entries.insert(Entry(message: message, file: file, sending: sending), at: 0)
            if self.entries.count > 150 { self.entries.removeLast() }
            if message == "已接收", let file {
                self.postBackgroundNotification(title: "已收到文件", body: file.lastPathComponent)
            }
        }
    }

    func textEvent(_ message: String, text: String) {
        DispatchQueue.main.async {
            let sending = message == "已发送文本"
            self.entries.insert(Entry(message: message, file: nil, textContent: text, sending: sending), at: 0)
            if self.entries.count > 150 { self.entries.removeLast() }
            if !sending {
                let preview = text.replacingOccurrences(of: "\n", with: " ").prefix(60)
                self.postBackgroundNotification(title: "已收到文本（双击可复制）", body: String(preview))
            } else {
                self.showToast("文本已发送到手机")
            }
        }
    }

    func failedBatch(_ urls: [URL]) {
        DispatchQueue.main.async {
            self.failedFiles = urls
        }
    }

    func progress(_ value: TransferProgress) {
        DispatchQueue.main.async {
            // Separate directions so receiving a file never hides an outgoing transfer.
            if let row = self.transfers.firstIndex(where: { $0.sending == value.sending }) {
                if self.transfers[row].id != value.id && value.stage != .moving { return }
                self.transfers[row] = value
            } else {
                self.transfers.append(value)
            }
            if value.stage == .complete || value.stage == .failed {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    self.transfers.removeAll { $0.id == value.id }
                }
            }
        }
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func approval(name: String, code: String, reply: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            guard let window = self.window, window.attachedSheet == nil else { reply(false); return }
            self.show()
            let alert = NSAlert()
            alert.messageText = "添加到白名单"
            alert.informativeText = "设备  \(name)\n\n\(code)\n\n请核对手机上的全部字符。配对后将自动接收文件。"
            alert.addButton(withTitle: "一致，配对").keyEquivalent = ""
            alert.addButton(withTitle: "拒绝").keyEquivalent = "\r"
            alert.beginSheetModal(for: window) { result in reply(result == .alertFirstButtonReturn) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 88) {
                if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .cancel) }
            }
        }
    }

    func action() {
        guard let host else { return }
        if status.name == nil {
            host.setPairing(status.remaining == 0)
            refresh()
            return
        }
        choose()
    }

    func choose() {
        show()
        guard let window, window.attachedSheet == nil else { return }
        guard status.online else { event("请先在手机上开启接收", file: nil); return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.message = "按住 ⌘ 点选多个文件或文件夹（文件夹将自动打包为 ZIP）"
        panel.prompt = "发送到手机"
        panel.beginSheetModal(for: window) { result in
            if result == .OK { self.send(panel.urls) }
        }
    }

    func send(_ files: [URL]) {
        guard let host else { event("服务尚未启动，请稍后重试", file: nil); return }
        guard !files.isEmpty else { return }
        let hasDir = files.contains { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        if hasDir { showToast("正在打包文件夹…") }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try host.enqueue(files)
                DispatchQueue.main.async { self.failedFiles.removeAll() }
            } catch {
                self.event(error.localizedDescription, file: nil)
            }
        }
    }

    func retryFailed() {
        let urls = failedFiles
        guard !urls.isEmpty else { return }
        failedFiles.removeAll()
        send(urls)
    }

    func cancelTransfer(_ sending: Bool) {
        if sending {
            host?.cancelSending()
            transfers.removeAll { $0.sending }
        } else {
            host?.cancelReceiving()
            transfers.removeAll { !$0.sending }
        }
    }

    func sendClipboard() {
        guard let host else { event("服务尚未启动，请稍后重试", file: nil); return }
        guard status.online else {
            showToast("请先在手机上开启接收")
            return
        }
        let pb = NSPasteboard.general
        if let text = pb.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do { try host.sendText(text) }
            catch { event(error.localizedDescription, file: nil) }
        } else {
            showToast("剪贴板里暂无文本内容")
        }
    }

    func sendComposedText() {
        let text = composerText
        guard let host else { event("服务尚未启动，请稍后重试", file: nil); return }
        do {
            try host.sendText(text)
            composerText = ""
            showTextComposer = false
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func sendSharedText(_ text: String) {
        guard let host else { event("服务尚未启动，请稍后重试", file: nil); return }
        do {
            try host.sendText(text)
        } catch {
            event(error.localizedDescription, file: nil)
        }
    }

    func handleHandoff(_ url: URL) {
        guard url.scheme == "myshare", url.host == "handoff",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let path = components.queryItems?.first(where: { $0.name == "payload" })?.value else {
            return
        }
        let payloadURL = URL(fileURLWithPath: path).standardizedFileURL
        let allowedPrefix = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/cn.myshare.mac.ShareExtension/Data/tmp").path
        let tempPrefix = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let validDir = payloadURL.path.hasPrefix(allowedPrefix + "/") || payloadURL.path.hasPrefix(tempPrefix + "/")
        guard validDir,
              payloadURL.lastPathComponent.hasPrefix("myshare-handoff-"),
              payloadURL.pathExtension == "json" else {
            event("已忽略无效的共享请求", file: nil)
            return
        }
        struct HandoffPayload: Decodable {
            let files: [String]
            let texts: [String]
        }
        let payload: HandoffPayload
        do {
            let data = try Data(contentsOf: payloadURL)
            payload = try JSONDecoder().decode(HandoffPayload.self, from: data)
            try? FileManager.default.removeItem(at: payloadURL)
        } catch {
            event("无法读取共享内容", file: nil)
            return
        }
        let fileURLs = payload.files.map { URL(fileURLWithPath: $0) }
        let combinedText = payload.texts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

        func deliver(attempt: Int) {
            refresh()
            if host != nil && status.online {
                if !fileURLs.isEmpty { send(fileURLs) }
                if !combinedText.isEmpty { sendSharedText(combinedText) }
                return
            }
            if attempt < 10 {
                if attempt == 0 { showToast("正在等待手机连接…") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    deliver(attempt: attempt + 1)
                }
            } else {
                if !fileURLs.isEmpty { failedFiles = fileURLs }
                event("手机未在线，请在手机上开启接收后再重试", file: nil)
            }
        }
        deliver(attempt: 0)
    }

    func copyToPasteboard(_ text: String, feedback: String = "已复制到剪贴板") {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        showToast(feedback)
    }

    func copyFileToPasteboard(_ file: URL) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([file as NSURL])
        showToast("已复制文件：\(file.lastPathComponent)")
    }

    func revealInFinder(_ file: URL) {
        if FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            showToast("文件已移动或删除")
        }
    }

    func copyAddresses() {
        let target = primaryAddress.isEmpty
            ? addresses.components(separatedBy: "/").first?.trimmingCharacters(in: .whitespaces) ?? ""
            : primaryAddress
        guard !target.isEmpty, target != "未连接局域网" else { return }
        copyToPasteboard(target, feedback: "已复制 IP：\(target)")
    }

    func chooseFolder() {
        guard let window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        panel.prompt = "选择接收目录"
        panel.beginSheetModal(for: window) { result in
            guard result == .OK, let picked = panel.url else { return }
            self.folder = picked
            UserDefaults.standard.set(picked.path, forKey: Self.folderKey)
            self.host?.setFolder(picked)
            self.showToast("接收目录已更新")
        }
    }

    func resetFolder() {
        folder = Self.defaultFolder
        UserDefaults.standard.removeObject(forKey: Self.folderKey)
        host?.setFolder(folder)
        showToast("已恢复默认接收目录")
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard Self.isAppBundle else {
            launchAtLogin = enabled
            return
        }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            showToast("开机自启动设置失败")
        }
    }

    func setHideDockIcon(_ hidden: Bool) {
        hideDockIcon = hidden
        UserDefaults.standard.set(hidden, forKey: Self.hideDockKey)
        if Self.isAppBundle {
            let wasVisible = window?.isVisible == true
            NSApp.setActivationPolicy(hidden ? .accessory : .regular)
            if wasVisible {
                DispatchQueue.main.async { self.show() }
            }
        }
        showToast(hidden ? "已隐藏程序坞图标，可从菜单栏打开" : "已显示程序坞图标")
    }

    func clearHistory() {
        entries.removeAll()
    }

    func openFolder() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !NSWorkspace.shared.open(folder) { throw ShareError("无法打开接收目录") }
        } catch { event(error.localizedDescription, file: nil) }
    }

    func preview(_ file: URL) {
        do { try quickLook.show(file) }
        catch {
            guard let window else { return }
            let alert = NSAlert()
            alert.messageText = "无法预览"
            alert.informativeText = error.localizedDescription
            alert.beginSheetModal(for: window)
        }
    }

    func revoke() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "解除配对？"
        alert.informativeText = "将中断当前传输。重新配对前，请在手机端也解除配对。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "解除配对").hasDestructiveAction = true
        alert.beginSheetModal(for: window) { result in
            guard result == .alertSecondButtonReturn else { return }
            do {
                try self.host?.revoke()
                self.failedFiles.removeAll()
                self.refresh()
            } catch { self.event(error.localizedDescription, file: nil) }
        }
    }

    private func requestNotificationPermissionIfNeeded() {
        guard Self.isAppBundle else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func postBackgroundNotification(title: String, body: String) {
        guard Self.isAppBundle, notifyOnReceive else { return }
        let visible = NSApp.isActive && (window?.isVisible == true) && (window?.isMiniaturized == false)
        guard !visible else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

private enum QRCode {
    static func image(for text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}

struct TransferHistory: NSViewRepresentable {
    let entries: [Entry]
    let preview: (URL) -> Void
    let copyText: (String) -> Void
    let revealFile: (URL) -> Void
    let copyFile: (URL) -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let table = LogTable()
        table.preview = preview
        table.copyText = copyText
        table.revealFile = revealFile
        table.copyFile = copyFile
        table.autoresizingMask = [.width]
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? LogTable else { return }
        table.preview = preview
        table.copyText = copyText
        table.revealFile = revealFile
        table.copyFile = copyFile
        table.update(entries)
    }
}

private struct ProgressRow: View {
    let item: TransferProgress
    let brand: Color
    let onCancel: () -> Void

    var body: some View {
        let color = item.stage == .failed ? Color.red : (item.sending ? brand : Color.teal)
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: item.sending ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(color)
                Text(item.label).fontWeight(.semibold).fixedSize()
                if item.batch.count > 1 {
                    Text("\(item.batch.index)/\(item.batch.count)").foregroundStyle(.secondary).fixedSize()
                }
                Text(item.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                if let ratio = item.fraction {
                    Text("\(Int(ratio * 100))%").fontWeight(.semibold).foregroundStyle(color).fixedSize()
                }
                if item.stage == .moving || item.stage == .saving {
                    Button(action: onCancel) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(item.sending ? "取消发送" : "取消接收")
                }
            }
            if let ratio = item.fraction { ProgressView(value: ratio).tint(color) }
            else { ProgressView().progressViewStyle(.linear).tint(color) }
            HStack(spacing: 8) {
                Text(item.amounts)
                if let speed = item.speedText {
                    Text("·").foregroundStyle(.tertiary)
                    Text(speed).foregroundStyle(color)
                }
                if let eta = item.etaText {
                    Text("·").foregroundStyle(.tertiary)
                    Text(eta)
                }
                Spacer()
                if let overall = item.overall {
                    Text("整批 \(Int(overall * 100))%")
                } else if item.batch.count > 1 {
                    Text("共 \(item.batch.count) 个文件")
                }
            }.font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 6).padding(.horizontal, 10)
        .background(color.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .font(.system(size: 13)).monospacedDigit()
    }
}

private struct SettingsPopover: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("偏好设置").font(.system(size: 14, weight: .semibold))
            Toggle("后台收到文件或文本时通知", isOn: $model.notifyOnReceive)
            Toggle("开机自动启动 MyShare", isOn: Binding(
                get: { model.launchAtLogin },
                set: { model.setLaunchAtLogin($0) }
            ))
            Toggle("隐藏程序坞图标", isOn: Binding(
                get: { model.hideDockIcon },
                set: { model.setHideDockIcon($0) }
            ))
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("接收目录").font(.caption).foregroundStyle(.secondary)
                Text(model.displayFolderPath)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 8) {
                    Button("更改目录…", action: model.chooseFolder).controlSize(.small)
                    Button("恢复默认", action: model.resetFolder).controlSize(.small)
                }
            }
            if model.status.name != nil {
                Divider()
                Button(role: .destructive, action: model.revoke) {
                    Label("解除手机配对", systemImage: "link.badge.plus")
                }
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 270)
    }
}

private struct TextComposerSheet: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("发送文本到手机", systemImage: "text.bubble")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("\(model.composerText.count) 字")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            TextEditor(text: $model.composerText)
                .font(.system(size: 13))
                .frame(minHeight: 130)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25), lineWidth: 1))
            HStack {
                Button("粘贴剪贴板") {
                    if let s = NSPasteboard.general.string(forType: .string) {
                        model.composerText = s
                    }
                }
                Spacer()
                Button("取消") { model.showTextComposer = false }
                    .keyboardShortcut(.cancelAction)
                Button("发送") { model.sendComposedText() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.status.online)
            }
        }
        .padding(18)
        .frame(width: 420)
    }
}

struct TransferWindow: View {
    @ObservedObject var model: Model
    @State private var targeted = false
    @State private var showSettings = false
    @State private var showClearConfirm = false
    @Environment(\.colorScheme) private var scheme

    private var state: HostStatus { model.status }
    private var brand: Color { scheme == .dark ? Color(red: 0.48, green: 0.69, blue: 1) : Color(red: 0.09, green: 0.28, blue: 0.77) }
    private var brandFill: Color { scheme == .dark ? Color(red: 0.16, green: 0.42, blue: 0.90) : Color(red: 0.10, green: 0.30, blue: 0.79) }
    private var background: Color { scheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(red: 0.945, green: 0.961, blue: 0.988) }
    private var surface: Color { scheme == .dark ? .white.opacity(0.065) : .white }
    private var borderStroke: Color { scheme == .dark ? .white.opacity(0.09) : Color(red: 0.09, green: 0.28, blue: 0.77).opacity(0.08) }
    private var canSend: Bool { model.listening && state.name != nil && state.online }

    private var statusColor: Color {
        if model.failure != nil { return .red }
        if !model.listening { return .secondary }
        if state.online { return Color(nsColor: .systemGreen) }
        if state.name != nil { return .orange }
        return state.remaining > 0 ? brand : .secondary
    }

    private var statusText: String {
        if model.failure != nil { return "启动失败" }
        if !model.listening { return "启动中" }
        if state.online { return "手机在线" }
        if state.name != nil { return "等待连接" }
        return state.remaining > 0 ? "配对中 \(state.remaining)s" : "尚未配对"
    }

    private var instruction: String {
        if let failure = model.failure { return failure }
        if let name = state.name {
            return state.online ? "拖入文件或文件夹，直接发送到 \(name)" : "请在 \(name) 上打开 MyShare 并开启接收"
        }
        return state.remaining > 0 ? "在手机打开 MyShare，点击「查找并配对」" : "将手机和 Mac 接入同一局域网后开始配对"
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 38, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 1) {
                Text("MyShare").font(.system(size: 20, weight: .bold))
                if let name = state.name {
                    Text(name).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            HStack(spacing: 6) {
                Circle().fill(statusColor).frame(width: 7, height: 7)
                Text(statusText).font(.system(size: 12.5, weight: .semibold)).monospacedDigit()
            }
            .foregroundStyle(statusColor)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(statusColor.opacity(scheme == .dark ? 0.16 : 0.10), in: Capsule())

            Button { showSettings.toggle() } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(surface, in: Circle())
                    .overlay(Circle().stroke(borderStroke, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("偏好设置")
            .popover(isPresented: $showSettings, arrowEdge: .bottom) {
                SettingsPopover(model: model)
            }
        }
    }

    private var hasCopyableAddress: Bool {
        !model.primaryAddress.isEmpty || (!model.addresses.isEmpty && model.addresses != "未连接局域网")
    }

    private var ipPill: some View {
        Button(action: model.copyAddresses) {
            HStack(spacing: 6) {
                Image(systemName: "network").font(.system(size: 11))
                Text("本机 IP  " + model.addresses)
                    .font(.system(size: 11.5).monospacedDigit())
                    .lineLimit(1)
                if hasCopyableAddress {
                    Image(systemName: "doc.on.doc").font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Color.secondary.opacity(scheme == .dark ? 0.14 : 0.08), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!hasCopyableAddress)
        .help("点击复制本机局域网 IP")
    }

    private var sendCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if state.name == nil {
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(state.remaining > 0 ? "正在等待手机配对…" : "连接你的手机")
                            .font(.system(size: 19, weight: .bold))
                        Text(instruction).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(2)
                        ipPill.padding(.top, 2)
                    }
                    Spacer()
                    if state.remaining > 0, !model.primaryAddress.isEmpty,
                       let qr = QRCode.image(for: "myshare://pair?ip=\(model.primaryAddress)") {
                        VStack(spacing: 4) {
                            Image(nsImage: qr)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 74, height: 74)
                                .padding(4)
                                .background(.white, in: RoundedRectangle(cornerRadius: 8))
                            Text("局域网地址码").font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    } else {
                        Image(systemName: "iphone.radiowaves.left.and.right")
                            .font(.system(size: 28)).foregroundStyle(brand.opacity(0.85))
                            .padding(.top, 4)
                    }
                }
                Button(action: model.action) {
                    Text(state.remaining > 0 ? "取消配对（\(state.remaining)s）" : "开始配对")
                        .fontWeight(.semibold).monospacedDigit()
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .foregroundStyle(.white)
                        .background(state.remaining > 0 ? Color.secondary : brandFill,
                                    in: RoundedRectangle(cornerRadius: 10))
                        .opacity(model.listening ? 1 : 0.45)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!model.listening)
            } else {
                // Dedicated drop zone
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: state.online ? "arrow.up.doc.on.clipboard" : "iphone.slash")
                            .font(.system(size: 22))
                            .foregroundStyle(state.online ? brand : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(state.online ? "拖放文件或文件夹到这里" : "等待手机上线")
                                .font(.system(size: 16, weight: .semibold))
                            Text(instruction)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(brand.opacity(scheme == .dark ? 0.08 : 0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(brand.opacity(state.online ? 0.30 : 0.14),
                                    style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                    )

                    HStack(spacing: 8) {
                        Button(action: model.choose) {
                            Label("选择文件 / 文件夹", systemImage: "paperplane.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .foregroundStyle(.white)
                                .background(brandFill, in: RoundedRectangle(cornerRadius: 9))
                                .opacity(canSend ? 1 : 0.42)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSend)

                        Button(action: model.sendClipboard) {
                            Label("剪贴板", systemImage: "doc.on.clipboard")
                                .font(.system(size: 13, weight: .medium))
                                .frame(minHeight: 36)
                                .padding(.horizontal, 12)
                                .foregroundStyle(canSend ? brand : .secondary)
                                .background(brand.opacity(scheme == .dark ? 0.16 : 0.10), in: RoundedRectangle(cornerRadius: 9))
                                .opacity(canSend ? 1 : 0.45)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSend)
                        .help("发送当前系统剪贴板中的文本（⌘⇧V）")

                        Button { model.showTextComposer = true } label: {
                            Label("发文本", systemImage: "text.bubble")
                                .font(.system(size: 13, weight: .medium))
                                .frame(minHeight: 36)
                                .padding(.horizontal, 12)
                                .foregroundStyle(canSend ? brand : .secondary)
                                .background(brand.opacity(scheme == .dark ? 0.16 : 0.10), in: RoundedRectangle(cornerRadius: 9))
                                .opacity(canSend ? 1 : 0.45)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSend)
                        .help("输入并发送多行文本或链接")
                    }

                    if !model.failedFiles.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            Text("有 \(model.failedFiles.count) 个文件未完成发送")
                                .font(.system(size: 12))
                            Spacer()
                            Button("一键重试", action: model.retryFailed)
                                .controlSize(.small)
                                .disabled(!canSend)
                            Button { model.failedFiles.removeAll() } label: {
                                Image(systemName: "xmark").font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }

                    HStack {
                        ipPill
                        Spacer()
                    }
                }
            }
        }
        .padding(14)
        .background(surface, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(borderStroke, lineWidth: 1))
    }

    private var history: some View {
        VStack(spacing: 9) {
            HStack {
                Text("传输动态").font(.system(size: 14.5, weight: .semibold))
                Text("双击预览/复制 · 可直接拖出").font(.system(size: 11.5)).foregroundStyle(.secondary)
                Spacer()
                if !model.entries.isEmpty {
                    Button("清空") { showClearConfirm = true }
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .buttonStyle(.plain)
                        .popover(isPresented: $showClearConfirm, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("清空传输动态？")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text("仅清除列表记录，不会删除已保存的文件。")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                HStack(spacing: 8) {
                                    Spacer()
                                    Button("取消") { showClearConfirm = false }
                                        .controlSize(.small)
                                    Button("确认清空", role: .destructive) {
                                        showClearConfirm = false
                                        model.clearHistory()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.red)
                                    .controlSize(.small)
                                }
                            }
                            .padding(14)
                            .frame(width: 230)
                        }
                }
            }
            ForEach(model.transfers) { item in
                ProgressRow(item: item, brand: brand) {
                    model.cancelTransfer(item.sending)
                }
            }
            TransferHistory(
                entries: model.entries,
                preview: model.preview,
                copyText: { model.copyToPasteboard($0, feedback: "已复制文本到剪贴板") },
                revealFile: model.revealInFinder,
                copyFile: model.copyFileToPasteboard
            )
            .frame(minHeight: model.transfers.isEmpty ? 120 : 84)
        }
        .padding(14)
        .background(surface, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(borderStroke, lineWidth: 1))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 12) {
                header
                sendCard
                history
                HStack(spacing: 8) {
                    Button(action: model.openFolder) {
                        Label(model.displayFolderPath, systemImage: "folder")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Button("打开接收目录", action: model.openFolder).controlSize(.regular)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 28)
            .padding(.bottom, 16)

            if let toast = model.toastMessage {
                Text(toast)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.black.opacity(0.78), in: Capsule())
                    .padding(.bottom, 22)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .frame(minWidth: 520, minHeight: 540)
        .background(background)
        .sheet(isPresented: $model.showTextComposer) {
            TextComposerSheet(model: model)
        }
        .overlay {
            if targeted {
                ZStack {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(.ultraThinMaterial)
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(brand, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                    VStack(spacing: 10) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(brand)
                        Text(state.name.map { "松开以发送到 \($0)" } ?? "松开以发送文件")
                            .font(.system(size: 16, weight: .semibold))
                        Text("支持多文件及文件夹自动打包")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            model.send(urls)
            return true
        } isTargeted: { targeted = $0 }
    }
}
