import AppKit
import SwiftUI

@main
final class Application: NSObject, NSApplicationDelegate {
    private let model = Model()
    private var window: NSWindow!
    private var item: NSStatusItem!

    static func main() {
        let app = NSApplication.shared
        let delegate = Application()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenus()
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 550, height: 556),
                             styleMask: [.closable, .titled, .resizable, .miniaturizable],
                             backing: .buffered, defer: false)
        window = panel
        model.window = panel
        panel.title = "MyShare"
        panel.contentView = NSHostingView(rootView: TransferWindow(model: model))
        panel.contentMinSize = NSSize(width: 500, height: 510)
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
            self.model.send(urls)
        }
    }

    @objc private func show() { model.show() }
    @objc private func choose() { model.choose() }
    @objc private func reveal() { model.openFolder() }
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
        file.addItem(withTitle: "发送文件…", action: #selector(choose), keyEquivalent: "o").target = self
        file.addItem(withTitle: "打开接收目录", action: #selector(reveal), keyEquivalent: "d").target = self
        file.addItem(.separator())
        file.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = submenu("编辑")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let windows = submenu("窗口")
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "打开 MyShare", action: #selector(show), keyEquivalent: "1").target = self
        NSApp.windowsMenu = windows
        NSApp.mainMenu = bar

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: "MyShare")
        item.button?.toolTip = "MyShare"
        let tray = NSMenu()
        tray.addItem(withTitle: "打开 MyShare", action: #selector(show), keyEquivalent: "").target = self
        tray.addItem(withTitle: "发送文件…", action: #selector(choose), keyEquivalent: "").target = self
        tray.addItem(withTitle: "打开接收目录", action: #selector(reveal), keyEquivalent: "").target = self
        tray.addItem(.separator())
        tray.addItem(withTitle: "退出 MyShare", action: #selector(NSApp.terminate(_:)), keyEquivalent: "")
        item.menu = tray
    }
}
