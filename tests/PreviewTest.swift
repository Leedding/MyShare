import AppKit
import SwiftUI
import Quartz

@main
struct PreviewTest {
    static func findTable(_ view: NSView) -> LogTable? {
        if let table = view as? LogTable { return table }
        for child in view.subviews {
            if let table = findTable(child) { return table }
        }
        return nil
    }
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.applicationIconImage = NSImage(contentsOfFile: "mac/Resources/MyShare.icns")
        let model = Model()
        let root = NSHostingView(rootView: TransferWindow(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 560,height: 630),
                              styleMask: [.titled,.closable,.resizable,.fullSizeContentView], backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = root
        window.title = "MyShare · 窗口测试"
        window.center()
        model.window = window
        model.show()
        let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let note = dir.appendingPathComponent("文件 📁 (1).txt")
        let image = dir.appendingPathComponent("图片.png")
        try "MyShare · Quick Look".write(to: note, atomically: true, encoding: .utf8)
        let bitmap = NSBitmapImageRep(data: app.applicationIconImage.tiffRepresentation!)!
        try bitmap.representation(using: .png, properties: [:])!.write(to: image)
        model.listening = true
        model.addresses = "192.168.1.22"
        model.primaryAddress = "192.168.1.22"
        model.status = HostStatus(name: "测试手机", online: true, remaining: 0)
        model.transfers = [
            TransferProgress(id: UUID(), sending: true, batch: Batch(index: 2, count: 5, offset: 20000000, total: 140000000),
                name: "旅行记录.mov", bytes: 42700000, size: 70000000, stage: .moving, speed: 45_200_000),
            TransferProgress(id: UUID(), sending: false, batch: .single, name: "照片.png", bytes: 1670000, size: 2000000, stage: .moving, speed: 12_800_000)
        ]
        model.entries = [
            Entry(message: "已接收", file: note, sending: false),
            Entry(message: "已接收文本", file: nil, textContent: "https://example.com/meeting-room", sending: false),
            Entry(message: "已发送", file: image, sending: true),
            Entry(message: "准备就绪，关闭窗口后仍可接收文件", file: nil)
        ]
        func panels() -> [PreviewPanel] {
            NSApp.windows.compactMap { $0 as? PreviewPanel }.filter(\.isVisible)
        }
        func verify(_ file: URL) {
            let current = panels()
            precondition(current.count == 1 && current[0].level == .floating)
            let preview = current[0].contentView as! QLPreviewView
            precondition(preview.previewItem.previewItemURL?.path == file.path)
        }
        func key(_ code: UInt16) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                             windowNumber: window.windowNumber, context: nil, characters: code == 49 ? " " : "\u{1B}",
                             charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let table = findTable(root)!
            precondition(table.numberOfRows == 4 && table.doubleAction != nil)
            window.makeFirstResponder(table)
            func color(_ row: Int, _ column: Int = 1) -> NSColor? {
                let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView
                return cell?.textField?.textColor
            }
            precondition(color(0) == .linkColor)
            table.selectRowIndexes([0], byExtendingSelection: false)
            table.displayIfNeeded()
            precondition(color(0) == .labelColor && color(0, 0) == .labelColor)
            precondition(color(2) == .linkColor)
            let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds)!
            root.cacheDisplay(in: root.bounds, to: rep)
            try! rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("window.png"))
            table.selectRowIndexes([2], byExtendingSelection: false)
            precondition(color(0) == .linkColor && color(2) == .labelColor)
            table.deselectAll(nil)
            precondition(color(2) == .linkColor && color(2, 0) == .secondaryLabelColor)
            table.previewRow(-1)
            table.previewRow(3)
            precondition(panels().isEmpty)
            // Text entry double click copies to pasteboard without opening Quick Look
            table.previewRow(1)
            precondition(panels().isEmpty)
            precondition(NSPasteboard.general.string(forType: .string) == "https://example.com/meeting-room")
            table.previewRow(0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                verify(note)
                table.selectRowIndexes([2], byExtendingSelection: false)
                table.keyDown(with: key(49))
                verify(image)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    panels()[0].sendEvent(key(53))
                    precondition(panels().isEmpty)
                    table.previewRow(0)
                    verify(note)
                    panels()[0].close()
                    do {
                        try QuickLook().show(dir.appendingPathComponent("missing.png"))
                        fatalError("missing path accepted")
                    } catch {}
                    print("SWIFT WINDOW AND QUICK LOOK PASSED")
                    app.terminate(nil)
                }
            }
        }
        app.run()
    }
}
