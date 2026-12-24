import AppKit
import SwiftUI

private final class StatusDropView: NSView {
    var onDrop: (([URL]) -> Void)?
    var onHoverChange: ((Bool) -> Void)?
    var onClick: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onClick?()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let valid = !extractURLs(sender).isEmpty
        if valid { onHoverChange?(true) }
        return valid ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        extractURLs(sender).isEmpty ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onHoverChange?(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        onHoverChange?(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onHoverChange?(false)
        let urls = extractURLs(sender)
        guard !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }

    private func extractURLs(_ sender: NSDraggingInfo) -> [URL] {
        let objects = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL]
        return objects ?? []
    }
}

@main
final class Application: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let model = Model()
    private let dropShelf = DropShelfController()
    private var window: NSWindow!
    private var item: NSStatusItem!
    private var trayMenu: NSMenu!
    private var statusMenuItem: NSMenuItem!
    private var devicesMenuItem: NSMenuItem!
    private var sendClipboardItem: NSMenuItem!
    private var hideDockMenuItem: NSMenuItem!
    private var iconResetWorkItem: DispatchWorkItem?

    static func main() {
        let app = NSApplication.shared
        let delegate = Application()
        app.delegate = delegate
        let hideDock = UserDefaults.standard.bool(forKey: Model.hideDockKey)
        app.setActivationPolicy(hideDock ? .accessory : .regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenus()
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 630),
                             styleMask: [.closable, .titled, .resizable, .miniaturizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
        window = panel
        model.window = panel
        panel.title = "MyShare"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.contentView = NSHostingView(rootView: TransferWindow(model: model))
        panel.contentMinSize = NSSize(width: 520, height: 570)
        panel.isReleasedWhenClosed = false
        panel.center()
        panel.setFrameAutosaveName("MyShareMain")
        model.show()
        model.launch()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        model.show()
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { model.host?.stop() }
    func application(_ application: NSApplication, open urls: [URL]) {
        DispatchQueue.main.async {
            self.model.show()
            let handoffs = urls.filter { $0.scheme == "myshare" }
            let files = urls.filter(\.isFileURL)
            for item in handoffs { self.model.handleHandoff(item) }
            if !files.isEmpty { self.model.send(files) }
        }
    }

    @objc private func show() { model.show() }
    @objc private func choose() { model.choose() }
    @objc private func sendClipboard() { model.sendClipboard() }
    @objc private func composeText() {
        model.show()
        model.showTextComposer = true
    }
    @objc private func reveal() { model.openFolder() }
    @objc private func toggleHideDock() { model.setHideDockIcon(!model.hideDockIcon) }
    @objc private func switchDevice(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String {
            model.selectDevice(id)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let st = model.status
        if let name = st.name {
            let extra = st.devices.count > 1 ? "（共 \(st.devices.count) 台）" : ""
            statusMenuItem.title = (st.online ? "● 手机在线 · \(name)" : "○ 等待连接 · \(name)") + extra
        } else {
            statusMenuItem.title = "○ 尚未配对手机"
        }
        if st.devices.count > 1 {
            devicesMenuItem.isHidden = false
            let sub = NSMenu(title: "切换目标设备")
            for device in st.devices {
                let prefix = device.online ? "● " : "○ "
                let item = NSMenuItem(title: prefix + device.name, action: #selector(switchDevice(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = device.id
                item.state = device.active ? .on : .off
                sub.addItem(item)
            }
            devicesMenuItem.submenu = sub
        } else {
            devicesMenuItem.isHidden = true
            devicesMenuItem.submenu = nil
        }
        sendClipboardItem.title = st.online ? "发送剪贴板文本" : "发送剪贴板文本（离线暂存）"
        sendClipboardItem.isEnabled = model.listening && st.name != nil
        hideDockMenuItem.state = model.hideDockIcon ? .on : .off
    }

    private func buildMenus() {
        let bar = NSMenu()
        func submenu(_ name: String) -> NSMenu {
            let root = bar.addItem(withTitle: name, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: name)
            root.submenu = menu
            return menu
        }
        let app = submenu("MyShare")
        app.addItem(withTitle: "关于 MyShare", action: #selector(NSApp.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 MyShare", action: #selector(NSApp.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "退出 MyShare", action: #selector(NSApp.terminate(_:)), keyEquivalent: "q")
        let file = submenu("文件")
        file.addItem(withTitle: "发送文件或文件夹…", action: #selector(choose), keyEquivalent: "o").target = self
        let clipItem = file.addItem(withTitle: "发送剪贴板文本", action: #selector(sendClipboard), keyEquivalent: "V")
        clipItem.keyEquivalentModifierMask = [.command, .shift]
        clipItem.target = self
        file.addItem(withTitle: "发送文本…", action: #selector(composeText), keyEquivalent: "t").target = self
        file.addItem(withTitle: "打开接收目录", action: #selector(reveal), keyEquivalent: "d").target = self
        file.addItem(.separator())
        file.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = submenu("编辑")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let windows = submenu("窗口")
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "打开 MyShare", action: #selector(show), keyEquivalent: "1").target = self
        NSApp.windowsMenu = windows
        NSApp.mainMenu = bar

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        setStatusIcon("arrow.left.arrow.right")
        item.button?.toolTip = "MyShare（可拖放文件或文件夹到此发送）"
        let tray = NSMenu()
        tray.delegate = self
        statusMenuItem = NSMenuItem(title: "○ 正在启动…", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        tray.addItem(statusMenuItem)
        devicesMenuItem = NSMenuItem(title: "切换目标设备", action: nil, keyEquivalent: "")
        devicesMenuItem.isHidden = true
        tray.addItem(devicesMenuItem)
        tray.addItem(.separator())
        tray.addItem(withTitle: "打开 MyShare", action: #selector(show), keyEquivalent: "").target = self
        tray.addItem(withTitle: "发送文件或文件夹…", action: #selector(choose), keyEquivalent: "").target = self
        sendClipboardItem = tray.addItem(withTitle: "发送剪贴板文本", action: #selector(sendClipboard), keyEquivalent: "")
        sendClipboardItem.target = self
        tray.addItem(withTitle: "发送文本…", action: #selector(composeText), keyEquivalent: "").target = self
        tray.addItem(withTitle: "打开接收目录", action: #selector(reveal), keyEquivalent: "").target = self
        tray.addItem(.separator())
        hideDockMenuItem = tray.addItem(withTitle: "隐藏程序坞图标", action: #selector(toggleHideDock), keyEquivalent: "")
        hideDockMenuItem.target = self
        tray.addItem(.separator())
        tray.addItem(withTitle: "退出 MyShare", action: #selector(NSApp.terminate(_:)), keyEquivalent: "")
        trayMenu = tray

        dropShelf.onDrop = { [weak self] urls in
            self?.handleMenuDrop(urls)
        }

        if let button = item.button {
            let dropView = StatusDropView(frame: button.bounds)
            dropView.autoresizingMask = [.width, .height]
            dropView.onClick = { [weak self] in
                guard let self, let btn = self.item.button else { return }
                self.dropShelf.hideNow()
                self.item.menu = self.trayMenu
                btn.performClick(nil)
                self.item.menu = nil
            }
            dropView.onHoverChange = { [weak self] hovered in
                DispatchQueue.main.async {
                    guard let self, let btn = self.item.button else { return }
                    self.iconResetWorkItem?.cancel()
                    btn.isHighlighted = hovered
                    self.setStatusIcon(hovered ? "arrow.up.circle.fill" : "arrow.left.arrow.right")
                    self.dropShelf.setIconHovered(hovered, anchor: btn, status: self.model.status)
                }
            }
            dropView.onDrop = { [weak self] urls in
                DispatchQueue.main.async {
                    self?.handleMenuDrop(urls)
                }
            }
            button.addSubview(dropView)
            dropShelf.startProximityMonitoring(anchor: button) { [weak self] in
                self?.model.status ?? HostStatus(name: nil, online: false, remaining: 0)
            }
        }
    }

    private func handleMenuDrop(_ urls: [URL]) {
        let status = model.status
        if status.online {
            flashStatusIcon("checkmark.circle.fill")
            dropShelf.showResult(urls: urls, status: status)
            model.send(urls)
        } else if status.name != nil {
            flashStatusIcon("clock.arrow.circlepath")
            dropShelf.showResult(urls: urls, status: status)
            model.send(urls)
        } else {
            flashStatusIcon("exclamationmark.triangle.fill")
            dropShelf.showResult(urls: urls, status: status)
            model.show()
            model.showToast("请先完成手机配对")
        }
    }

    private func setStatusIcon(_ symbol: String) {
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "MyShare")
        img?.isTemplate = true
        item.button?.image = img
    }

    private func flashStatusIcon(_ symbol: String) {
        iconResetWorkItem?.cancel()
        setStatusIcon(symbol)
        let reset = DispatchWorkItem { [weak self] in
            self?.setStatusIcon("arrow.left.arrow.right")
        }
        iconResetWorkItem = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: reset)
    }
}
