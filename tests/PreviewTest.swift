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
        let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 560,height: 670),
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
        let report = dir.appendingPathComponent("项目报告.pdf")
        let design = dir.appendingPathComponent("海报源文件.psd")
        let archive = dir.appendingPathComponent("备份.zip")
        try "MyShare · Quick Look".write(to: note, atomically: true, encoding: .utf8)
        let bitmap = NSBitmapImageRep(data: app.applicationIconImage.tiffRepresentation!)!
        try bitmap.representation(using: .png, properties: [:])!.write(to: image)
        try Data("PDF".utf8).write(to: report)
        try Data("PSD".utf8).write(to: design)
        try Data("ZIP".utf8).write(to: archive)
        model.listening = true
        model.addresses = "192.168.1.22"
        model.primaryAddress = "192.168.1.22"
        model.status = HostStatus(
            name: "测试手机",
            online: true,
            remaining: 0,
            devices: [
                PairedDevice(id: "dev1", name: "测试手机", online: true, active: true),
                PairedDevice(id: "dev2", name: "备用机", online: false, active: false)
            ],
            activeId: "dev1"
        )
        model.transfers = [
            TransferProgress(id: UUID(), sending: true, batch: Batch(index: 2, count: 5, offset: 20000000, total: 140000000),
                name: "旅行记录.mov", bytes: 42700000, size: 70000000, stage: .moving, speed: 45_200_000)
        ]
        model.entries = [
            Entry(message: "已接收", file: image, sending: false),
            Entry(message: "已接收", file: report, sending: false, fileSize: 2_450_000),
            Entry(message: "已发送", file: design, sending: true, fileSize: 18_600_000),
            Entry(message: "已接收", file: archive, sending: false, fileSize: 9_120_000),
            Entry(message: "已接收文本", file: nil, textContent: "https://example.com/meeting-room", sending: false),
            Entry(message: "已发送", file: note, sending: true),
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
            precondition(table.numberOfRows == 7 && table.doubleAction != nil)
            window.makeFirstResponder(table)
            func color(_ row: Int, _ column: Int = 1) -> NSColor? {
                let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView
                return cell?.textField?.textColor
            }
            precondition(color(0) == .linkColor)
            table.selectRowIndexes([0], byExtendingSelection: false)
            table.displayIfNeeded()
            precondition(color(0) == .labelColor && color(0, 0) == .labelColor)
            precondition(color(1) == .linkColor)
            let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds)!
            root.cacheDisplay(in: root.bounds, to: rep)
            try! rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("window.png"))
            table.selectRowIndexes([5], byExtendingSelection: false)
            precondition(color(0) == .linkColor && color(5) == .labelColor)
            table.deselectAll(nil)
            precondition(color(5) == .linkColor && color(5, 0) == .secondaryLabelColor)
            table.previewRow(-1)
            table.previewRow(6)
            precondition(panels().isEmpty)
            // Text entry double click copies to pasteboard without opening Quick Look
            table.previewRow(4)
            precondition(panels().isEmpty)
            precondition(NSPasteboard.general.string(forType: .string) == "https://example.com/meeting-room")
            table.previewRow(0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                verify(image)
                table.selectRowIndexes([5], byExtendingSelection: false)
                table.keyDown(with: key(49))
                verify(note)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    panels()[0].sendEvent(key(53))
                    precondition(panels().isEmpty)
                    table.previewRow(0)
                    verify(image)
                    panels()[0].close()
                    do {
                        try QuickLook().show(dir.appendingPathComponent("missing.png"))
                        fatalError("missing path accepted")
                    } catch {}
                    // Verify per-device failed batch isolation on Model
                    model.failedBatches["dev1"] = [note]
                    precondition(model.currentFailedFiles == [note])
                    model.status = HostStatus(
                        name: "备用机", online: false, remaining: 0,
                        devices: model.status.devices, activeId: "dev2"
                    )
                    precondition(model.currentFailedFiles.isEmpty)
                    print("SWIFT WINDOW AND QUICK LOOK PASSED")
                    app.terminate(nil)
                }
            }
        }
        app.run()
    }
}
