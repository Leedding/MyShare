import AppKit
import Quartz

final class PreviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && event.keyCode == 53 { performClose(nil); return }
        super.sendEvent(event)
    }
}

final class QuickLook {
    private(set) var panel: PreviewPanel?

    func show(_ url: URL) throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              FileManager.default.isReadableFile(atPath: url.path) else {
            throw ShareError("文件已移动、已删除或无法读取。")
        }
        if isDir.boolValue {
            NSWorkspace.shared.open(url)
            return
        }
        if panel?.isVisible != true {
            let screen = NSApp.mainWindow?.screen ?? NSScreen.main
            let area = screen?.visibleFrame.size ?? NSSize(width: 1000, height: 800)
            let rect = NSRect(x: 0, y: 0, width: min(850, area.width * 0.78), height: min(640, area.height * 0.78))
            let window = PreviewPanel(contentRect: rect, styleMask: [.titled, .closable, .resizable],
                                      backing: .buffered, defer: false, screen: screen)
            window.isReleasedWhenClosed = false
            window.isFloatingPanel = true
            window.level = .floating
            window.contentMinSize = NSSize(width: 300, height: 200)
            guard let view = QLPreviewView(frame: rect, style: .normal) else {
                throw ShareError("无法加载系统快速查看组件")
            }
            view.shouldCloseWithWindow = true
            view.autostarts = false
            window.contentView = view
            window.center()
            panel = window
        }
        panel?.title = url.lastPathComponent
        (panel?.contentView as? QLPreviewView)?.previewItem = url as NSURL
        panel?.makeKeyAndOrderFront(nil)
    }
}

struct Entry: Identifiable {
    let id = UUID()
    let date = Date()
    let message: String
    let file: URL?
    let textContent: String?
    let sending: Bool?
    let fileSize: Int64?

    init(message: String, file: URL?, textContent: String? = nil, sending: Bool? = nil, fileSize: Int64? = nil) {
        self.message = message
        self.file = file
        self.textContent = textContent
        self.sending = sending
        if let fileSize {
            self.fileSize = fileSize
        } else if let file, let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true, let size = values.fileSize {
            self.fileSize = Int64(size)
        } else {
            self.fileSize = nil
        }
    }

    var text: String {
        if let file { return "\(message)  ·  \(file.lastPathComponent)" }
        if let textContent {
            let preview = textContent
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let clipped = preview.count > 48 ? String(preview.prefix(48)) + "…" : preview
            return "\(message)  ·  \(clipped)"
        }
        return message
    }

    var metaText: String? {
        if let fileSize {
            let formatted = fileSize == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
            if let sending { return (sending ? "↑ " : "↓ ") + formatted }
            return formatted
        }
        if let textContent {
            let prefix = sending == true ? "↑ " : (sending == false ? "↓ " : "")
            return "\(prefix)\(textContent.count) 字"
        }
        return nil
    }

    var isActionable: Bool { file != nil || textContent != nil }
}

final class LogTable: NSTableView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private var entries = [Entry]()
    private let clock: DateFormatter = {
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        return clock
    }()
    var preview: ((URL) -> Void)?
    var copyText: ((String) -> Void)?
    var revealFile: ((URL) -> Void)?
    var copyFile: ((URL) -> Void)?

    init() {
        super.init(frame: .zero)
        headerView = nil
        style = .plain
        backgroundColor = .clear
        rowHeight = 36
        intercellSpacing = NSSize(width: 6, height: 2)
        let time = NSTableColumn(identifier: .init("time"))
        time.width = 64
        time.resizingMask = []
        let content = NSTableColumn(identifier: .init("entry"))
        content.resizingMask = .autoresizingMask
        addTableColumn(time)
        addTableColumn(content)
        columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        setDraggingSourceOperationMask(.copy, forLocal: false)
        delegate = self
        dataSource = self
        target = self
        doubleAction = #selector(doubleClick)
        let contextMenu = NSMenu()
        contextMenu.delegate = self
        menu = contextMenu
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ newEntries: [Entry]) {
        guard entries.first?.id != newEntries.first?.id || entries.count != newEntries.count else { return }
        let selected = entries.indices.contains(selectedRow) ? entries[selectedRow].id : nil
        entries = newEntries
        reloadData()
        if let selected, let row = entries.firstIndex(where: { $0.id == selected }) {
            selectRowIndexes([row], byExtendingSelection: false)
        } else { deselectAll(nil) }
        if !entries.isEmpty { scrollRowToVisible(0) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let isTime = column?.identifier.rawValue == "time"
        let entry = entries[row]
        let isSelected = selectedRowIndexes.contains(row)

        if isTime {
            let cell = NSTableCellView()
            let label = NSTextField(labelWithString: clock.string(from: entry.date))
            label.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            label.textColor = isSelected ? .labelColor : .secondaryLabelColor
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }

        let cell = NSTableCellView()
        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        if let file = entry.file {
            if FileManager.default.fileExists(atPath: file.path) {
                iconView.image = NSWorkspace.shared.icon(forFile: file.path)
            } else {
                iconView.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
                iconView.contentTintColor = .secondaryLabelColor
            }
        } else if entry.textContent != nil {
            iconView.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
            iconView.contentTintColor = entry.sending == false ? .systemTeal : .controlAccentColor
        } else {
            iconView.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
            iconView.contentTintColor = .tertiaryLabelColor
        }

        let label = NSTextField(labelWithString: entry.text)
        label.font = .systemFont(ofSize: 13)
        label.textColor = colorForEntry(entry, selected: isSelected)
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        cell.addSubview(iconView)
        cell.addSubview(label)
        cell.imageView = iconView
        cell.textField = label
        cell.toolTip = entry.file?.path ?? entry.textContent ?? entry.message

        var constraints = [
            iconView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            iconView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ]

        if let meta = entry.metaText {
            let badge = NSTextField(labelWithString: meta)
            badge.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            badge.textColor = isSelected ? .labelColor : .secondaryLabelColor
            badge.alignment = .right
            badge.translatesAutoresizingMaskIntoConstraints = false
            badge.setContentHuggingPriority(.required, for: .horizontal)
            badge.setContentCompressionResistancePriority(.required, for: .horizontal)
            cell.addSubview(badge)
            constraints.append(contentsOf: [
                badge.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
                badge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                badge.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        } else {
            constraints.append(label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6))
        }

        NSLayoutConstraint.activate(constraints)
        return cell
    }

    private func colorForEntry(_ entry: Entry, selected: Bool) -> NSColor {
        if selected { return .labelColor }
        if entry.file != nil || entry.textContent != nil { return .linkColor }
        return .secondaryLabelColor
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateRowColors()
    }

    private func updateRowColors() {
        for row in 0..<entries.count {
            let isSelected = selectedRowIndexes.contains(row)
            if let timeCell = view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView {
                timeCell.textField?.textColor = isSelected ? .labelColor : .secondaryLabelColor
            }
            if let entryCell = view(atColumn: 1, row: row, makeIfNecessary: false) as? NSTableCellView {
                entryCell.textField?.textColor = colorForEntry(entries[row], selected: isSelected)
            }
        }
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard entries.indices.contains(row) else { return nil }
        if let file = entries[row].file, FileManager.default.fileExists(atPath: file.path) {
            return file as NSURL
        }
        if let content = entries[row].textContent {
            return content as NSString
        }
        return nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = clickedRow >= 0 ? clickedRow : selectedRow
        guard entries.indices.contains(row) else { return }
        let entry = entries[row]
        if let file = entry.file {
            let previewItem = NSMenuItem(title: "快速查看", action: #selector(menuPreview(_:)), keyEquivalent: "")
            previewItem.representedObject = file
            previewItem.target = self
            menu.addItem(previewItem)

            let revealItem = NSMenuItem(title: "在访达中显示", action: #selector(menuReveal(_:)), keyEquivalent: "")
            revealItem.representedObject = file
            revealItem.target = self
            menu.addItem(revealItem)

            let openItem = NSMenuItem(title: "用默认应用打开", action: #selector(menuOpen(_:)), keyEquivalent: "")
            openItem.representedObject = file
            openItem.target = self
            menu.addItem(openItem)

            menu.addItem(.separator())

            let copyFileItem = NSMenuItem(title: "复制文件", action: #selector(menuCopyFile(_:)), keyEquivalent: "")
            copyFileItem.representedObject = file
            copyFileItem.target = self
            menu.addItem(copyFileItem)

            let copyPathItem = NSMenuItem(title: "复制文件路径", action: #selector(menuCopyText(_:)), keyEquivalent: "")
            copyPathItem.representedObject = file.path
            copyPathItem.target = self
            menu.addItem(copyPathItem)
        } else if let text = entry.textContent {
            let copyItem = NSMenuItem(title: "复制文本内容", action: #selector(menuCopyText(_:)), keyEquivalent: "")
            copyItem.representedObject = text
            copyItem.target = self
            menu.addItem(copyItem)
        } else {
            let copyItem = NSMenuItem(title: "复制日志", action: #selector(menuCopyText(_:)), keyEquivalent: "")
            copyItem.representedObject = entry.message
            copyItem.target = self
            menu.addItem(copyItem)
        }
    }

    @objc private func menuPreview(_ sender: NSMenuItem) {
        if let file = sender.representedObject as? URL { preview?(file) }
    }
    @objc private func menuReveal(_ sender: NSMenuItem) {
        if let file = sender.representedObject as? URL {
            if let revealFile { revealFile(file) } else { NSWorkspace.shared.activateFileViewerSelecting([file]) }
        }
    }
    @objc private func menuOpen(_ sender: NSMenuItem) {
        if let file = sender.representedObject as? URL { NSWorkspace.shared.open(file) }
    }
    @objc private func menuCopyFile(_ sender: NSMenuItem) {
        if let file = sender.representedObject as? URL {
            if let copyFile {
                copyFile(file)
            } else {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([file as NSURL])
            }
        }
    }
    @objc private func menuCopyText(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String {
            if let copyText {
                copyText(text)
            } else {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
        }
    }

    func previewRow(_ index: Int) {
        guard entries.indices.contains(index) else { return }
        if let file = entries[index].file {
            preview?(file)
        } else if let text = entries[index].textContent {
            copyText?(text)
        }
    }
    @objc private func doubleClick() { previewRow(clickedRow) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 { previewRow(selectedRow) } else { super.keyDown(with: event) }
    }
}
