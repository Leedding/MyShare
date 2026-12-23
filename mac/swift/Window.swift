import AppKit
import SwiftUI

final class Model: ObservableObject, HostEvents {
    @Published var status = HostStatus(name: nil, online: false, remaining: 0)
    @Published var entries: [Entry] = []
    @Published var transfers = [TransferProgress]()
    @Published var addresses = ""
    @Published var listening = false
    @Published var failure: String?
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/MyShare", isDirectory: true)
    private let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MyShare", isDirectory: true)
    private let quickLook = QuickLook()
    private var timer: Timer?
    private var updateCount = 0
    private(set) var host: Host?
    weak var window: NSWindow?

    func launch() {
        do {
            host = try Host(config: config, folder: folder, ui: self)
            refresh()
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refresh() }
        } catch {
            failure = error.localizedDescription
            event(error.localizedDescription, file: nil)
        }
    }
    func refresh() {
        guard let host else { return }
        let value = host.status
        if value.online != status.online || value.name != status.name || value.remaining != status.remaining {
            status = value
        }
        if updateCount % 20 == 0 {
            let text = LAN.addresses().joined(separator: "   /   ")
            addresses = text.isEmpty ? "未连接局域网" : text
        }
        updateCount += 1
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
            self.entries.insert(Entry(message: message, file: file), at: 0)
            if self.entries.count > 150 { self.entries.removeLast() }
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
        panel.canChooseDirectories = false
        panel.message = "按住 ⌘ 点选多个文件，或按住 Shift 选择连续文件"
        panel.prompt = "发送到手机"
        panel.beginSheetModal(for: window) { result in
            if result == .OK { self.send(panel.urls) }
        }
    }
    func send(_ files: [URL]) {
        guard let host else { event("服务尚未启动，请稍后重试", file: nil); return }
        do { try host.enqueue(files) }
        catch { event(error.localizedDescription, file: nil) }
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
            do { try self.host?.revoke(); self.refresh() }
            catch { self.event(error.localizedDescription, file: nil) }
        }
    }
}

struct TransferHistory: NSViewRepresentable {
    let entries: [Entry]
    let preview: (URL) -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let table = LogTable()
        table.preview = preview
        table.autoresizingMask = [.width]
        scroll.documentView = table
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? LogTable)?.update(entries)
    }
}

private struct ProgressRow: View {
    let item: TransferProgress
    let brand: Color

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
            }
            if let ratio = item.fraction { ProgressView(value: ratio).tint(color) }
            else { ProgressView().progressViewStyle(.linear).tint(color) }
            HStack {
                Text(item.amounts)
                Spacer()
                if let overall = item.overall {
                    Text("整批  \(Int(overall * 100))%")
                } else if item.batch.count > 1 {
                    Text("共 \(item.batch.count) 个文件")
                }
            }.font(.caption).foregroundStyle(.secondary)
        }.font(.system(size: 13)).monospacedDigit()
    }
}

struct TransferWindow: View {
    @ObservedObject var model: Model
    @State private var targeted = false
    @Environment(\.colorScheme) private var scheme
    private var state: HostStatus { model.status }
    private var brand: Color { scheme == .dark ? Color(red: 0.52, green: 0.71, blue: 1) : Color(red: 0.09, green: 0.28, blue: 0.77) }
    private var background: Color { scheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(red: 0.945, green: 0.961, blue: 0.988) }
    private var surface: Color { scheme == .dark ? .white.opacity(0.06) : .white }
    private var statusText: String {
        if model.failure != nil { return "启动失败" }
        if !model.listening { return "启动中" }
        if state.online { return "手机在线" }
        if state.name != nil { return "等待手机连接" }
        return state.remaining > 0 ? "配对中  \(state.remaining) s" : "尚未配对"
    }
    private var instruction: String {
        if let failure = model.failure { return failure }
        if let name = state.name { return state.online ? "发送至  ·  \(name)" : "请在 \(name) 上开启接收" }
        return state.remaining > 0 ? "在手机打开 MyShare，点击「查找并配对」" : "首次使用，请将手机和 Mac 接入同一局域网"
    }
    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 46, height: 46)
            Text("MyShare").font(.system(size: 25, weight: .bold))
            Spacer()
            HStack(spacing: 7) {
                Circle().fill(state.online ? Color.green : Color.secondary).frame(width: 8, height: 8)
                Text(statusText).font(.system(size: 14, weight: .semibold))
            }.foregroundStyle(state.online ? Color(nsColor: .systemGreen) : .secondary)
        }
    }
    private var sendCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(state.online ? "拖放文件到这里" : state.name == nil ? "连接你的手机" : "等待手机上线")
                    .font(.system(size: 21, weight: .bold))
                Spacer()
                Image(systemName: state.online ? "arrow.up.doc" : "iphone").font(.system(size: 20)).foregroundStyle(brand)
            }
            if model.transfers.isEmpty {
                Text(instruction).foregroundStyle(.secondary).lineLimit(2)
                Text("本机 IP    " + model.addresses).font(.system(size: 12).monospacedDigit())
                    .textSelection(.enabled).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(spacing: 10) {
                Button(action: model.action) {
                    Text(state.name == nil ? (state.remaining > 0 ? "取消配对" : "开始配对") : "选择文件发到手机")
                        .fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 38)
                        .foregroundStyle(.white).background(Color(red: 0.10, green: 0.30, blue: 0.79), in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!model.listening || (state.name != nil && !state.online))
                if state.name != nil {
                    Button("解除配对", action: model.revoke).controlSize(.large)
                }
            }.padding(.top, 6)
        }.padding(20).background(surface, in: RoundedRectangle(cornerRadius: 16))
    }
    private var history: some View {
        VStack(spacing: 10) {
            HStack {
                Text("传输动态").font(.system(size: 15, weight: .semibold))
                Text("双击文件预览").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
            }
            ForEach(model.transfers) { item in
                ProgressRow(item: item, brand: brand)
            }
            TransferHistory(entries: model.entries, preview: model.preview).frame(minHeight: model.transfers.isEmpty ? 94 : 35)
        }.padding(18).background(surface, in: RoundedRectangle(cornerRadius: 16))
    }
    var body: some View {
        VStack(spacing: 16) {
            header
            sendCard
            history
            HStack {
                Label("~/Downloads/MyShare", systemImage: "folder").foregroundStyle(.secondary)
                Spacer()
                Button("打开接收目录", action: model.openFolder).controlSize(.large)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 20)
        .frame(minWidth: 500, minHeight: 510)
        .background(background)
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 16).stroke(brand, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .padding(6).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            model.send(urls)
            return true
        } isTargeted: { targeted = $0 }
    }
}
