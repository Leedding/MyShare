import AppKit
import SwiftUI

private final class StatusDropView: NSView {
    var onDrop: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        extractURLs(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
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
    private var window: NSWindow!
    private var item: NSStatusItem!
    private var statusMenuItem: NSMenuItem!
    private var sendClipboardItem: NSMenuItem!

    static func main() {
        let app = NSApplication.shared
        let delegate = Application()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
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

    func menuNeedsUpdate(_ menu: NSMenu) {
        let st = model.status
        if let name = st.name {
            statusMenuItem.title = st.online ? "● 手机在线 · \(name)" : "○ 等待连接 · \(name)"
        } else {
            statusMenuItem.title = "○ 尚未配对手机"
        }
        sendClipboardItem.isEnabled = model.listening && st.online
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
        item.button?.image = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: "MyShare")
        item.button?.toolTip = "MyShare（可拖放文件到此发送）"
        if let button = item.button {
            let dropView = StatusDropView(frame: button.bounds)
            dropView.autoresizingMask = [.width, .height]
            dropView.onDrop = { [weak self] urls in
                DispatchQueue.main.async { self?.model.send(urls) }
            }
            button.addSubview(dropView)
        }
        let tray = NSMenu()
        tray.delegate = self
        statusMenuItem = NSMenuItem(title: "○ 正在启动…", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        tray.addItem(statusMenuItem)
        tray.addItem(.separator())
        tray.addItem(withTitle: "打开 MyShare", action: #selector(show), keyEquivalent: "").target = self
        tray.addItem(withTitle: "发送文件或文件夹…", action: #selector(choose), keyEquivalent: "").target = self
        sendClipboardItem = tray.addItem(withTitle: "发送剪贴板文本", action: #selector(sendClipboard), keyEquivalent: "")
        sendClipboardItem.target = self
        tray.addItem(withTitle: "发送文本…", action: #selector(composeText), keyEquivalent: "").target = self
        tray.addItem(withTitle: "打开接收目录", action: #selector(reveal), keyEquivalent: "").target = self
        tray.addItem(.separator())
        tray.addItem(withTitle: "退出 MyShare", action: #selector(NSApp.terminate(_:)), keyEquivalent: "")
        item.menu = tray
    }
}
