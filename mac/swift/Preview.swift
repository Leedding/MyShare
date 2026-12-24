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
    let id: UUID
    let date: Date
    let message: String
    let file: URL?
    let textContent: String?
    let sending: Bool?
    let fileSize: Int64?

    init(id: UUID = UUID(), date: Date = Date(), message: String, file: URL?, textContent: String? = nil, sending: Bool? = nil, fileSize: Int64? = nil) {
        self.id = id
        self.date = date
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

private enum FileBadgeStyle {
    case symbol(name: String, color: NSColor)
    case tag(text: String, color: NSColor)

    static let slate = NSColor(srgbRed: 0.39, green: 0.45, blue: 0.55, alpha: 1)

    static func resolve(for entry: Entry) -> FileBadgeStyle {
        if let text = entry.textContent {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let color: NSColor = entry.sending == false
                ? NSColor(srgbRed: 0.00, green: 0.50, blue: 0.46, alpha: 1)
                : NSColor(srgbRed: 0.15, green: 0.39, blue: 0.92, alpha: 1)
            if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
                return .symbol(name: "link", color: color)
            }
            return .symbol(name: "doc.on.clipboard.fill", color: color)
        }
        guard let file = entry.file else {
            return .symbol(name: "info.circle", color: slate)
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir), isDir.boolValue {
            return .symbol(name: "folder.fill", color: NSColor(srgbRed: 0.15, green: 0.39, blue: 0.92, alpha: 1))
        }

        let ext = file.pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "svg", "avif", "tif", "tiff", "ico", "raw", "dng":
            return .symbol(name: "photo.fill", color: NSColor(srgbRed: 0.55, green: 0.36, blue: 0.96, alpha: 1))
        case "mp4", "mov", "mkv", "avi", "webm", "m4v", "flv", "wmv", "3gp":
            return .symbol(name: "film.fill", color: NSColor(srgbRed: 0.88, green: 0.11, blue: 0.28, alpha: 1))
        case "mp3", "wav", "m4a", "aac", "flac", "ogg", "opus", "wma", "aiff":
            return .symbol(name: "waveform", color: NSColor(srgbRed: 0.92, green: 0.35, blue: 0.05, alpha: 1))
        case "pdf":
            return .symbol(name: "doc.richtext.fill", color: NSColor(srgbRed: 0.86, green: 0.15, blue: 0.15, alpha: 1))
        case "doc", "docx", "pages", "rtf", "txt", "md", "markdown", "odt":
            return .symbol(name: "doc.text.fill", color: NSColor(srgbRed: 0.15, green: 0.39, blue: 0.92, alpha: 1))
        case "xls", "xlsx", "csv", "numbers", "ods", "tsv":
            return .symbol(name: "tablecells.fill", color: NSColor(srgbRed: 0.09, green: 0.64, blue: 0.29, alpha: 1))
        case "ppt", "pptx", "key", "odp":
            return .symbol(name: "play.rectangle.on.rectangle.fill", color: NSColor(srgbRed: 0.85, green: 0.47, blue: 0.02, alpha: 1))
        case "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst":
            return .symbol(name: "doc.zipper", color: NSColor(srgbRed: 0.71, green: 0.33, blue: 0.04, alpha: 1))
        case "apk", "aab", "dmg", "pkg", "ipa", "exe", "msi", "app", "deb", "rpm":
            return .symbol(name: "shippingbox.fill", color: NSColor(srgbRed: 0.05, green: 0.58, blue: 0.53, alpha: 1))
        case "json", "xml", "yaml", "yml", "toml", "ini", "html", "htm", "css", "js", "jsx", "ts", "tsx",
             "py", "java", "kt", "swift", "c", "cpp", "h", "go", "rs", "rb", "php", "sql", "sh", "zsh", "bash", "log", "plist":
            return .symbol(name: "chevron.left.forwardslash.chevron.right", color: NSColor(srgbRed: 0.31, green: 0.27, blue: 0.90, alpha: 1))
        default:
            let upper = ext.uppercased()
            let asciiAlnum = !upper.isEmpty && upper.count <= 4 && upper.unicodeScalars.allSatisfy {
                ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 90)
            }
            if asciiAlnum {
                return .tag(text: upper, color: slate)
            }
            return .symbol(name: "doc.fill", color: slate)
        }
    }
}

private final class FileBadgeView: NSView {
    private let style: FileBadgeStyle
    private let iconView = NSImageView()
    private let tagLabel = NSTextField(labelWithString: "")

    init(style: FileBadgeStyle) {
        self.style = style
        super.init(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false

        switch style {
        case .symbol(let name, _):
            iconView.translatesAutoresizingMaskIntoConstraints = false
            let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
            iconView.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(cfg)
            iconView.imageScaling = .scaleProportionallyDown
            addSubview(iconView)
            NSLayoutConstraint.activate([
                iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
                iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
                iconView.widthAnchor.constraint(equalToConstant: 15),
                iconView.heightAnchor.constraint(equalToConstant: 15)
            ])
        case .tag(let text, _):
            tagLabel.stringValue = text
            tagLabel.alignment = .center
            tagLabel.font = .systemFont(ofSize: text.count >= 4 ? 6.5 : 7.5, weight: .bold)
            tagLabel.lineBreakMode = .byClipping
            tagLabel.translatesAutoresizingMaskIntoConstraints = false
            addSubview(tagLabel)
            NSLayoutConstraint.activate([
                tagLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
                tagLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                tagLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 1),
                tagLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -1)
            ])
        }
        applySelection(false)
    }
    required init?(coder: NSCoder) { fatalError() }

    func applySelection(_ selected: Bool) {
        switch style {
        case .symbol(_, let color):
            if selected {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
                iconView.contentTintColor = .white
            } else {
                layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor
                iconView.contentTintColor = color
            }
        case .tag(_, let color):
            if selected {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.24).cgColor
                tagLabel.textColor = .white
            } else {
                layer?.backgroundColor = color.withAlphaComponent(0.16).cgColor
                tagLabel.textColor = color
            }
        }
    }
}

private final class EntryCellView: NSTableCellView {
    var badgeView: FileBadgeView?
    var metaField: NSTextField?
}

final class LogTable: NSTableView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private var entries = [Entry]()
    private let clock: DateFormatter = {
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        return clock
    }()
    private let dayClock: DateFormatter = {
        let clock = DateFormatter()
        clock.dateFormat = "MM-dd HH:mm"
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
        time.width = 76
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
            let formatted = Calendar.current.isDateInToday(entry.date)
                ? clock.string(from: entry.date)
                : dayClock.string(from: entry.date)
            let label = NSTextField(labelWithString: formatted)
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

        let cell = EntryCellView()
        let badge = FileBadgeView(style: FileBadgeStyle.resolve(for: entry))
        badge.applySelection(isSelected)
        cell.badgeView = badge

        let label = NSTextField(labelWithString: entry.text)
        label.font = .systemFont(ofSize: 13)
        label.textColor = colorForEntry(entry, selected: isSelected)
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        cell.addSubview(badge)
        cell.addSubview(label)
        cell.textField = label
        cell.toolTip = entry.file?.path ?? entry.textContent ?? entry.message

        var constraints = [
            badge.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            badge.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 24),
            badge.heightAnchor.constraint(equalToConstant: 24),
            label.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ]

        if let meta = entry.metaText {
            let metaLabel = NSTextField(labelWithString: meta)
            metaLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            metaLabel.textColor = isSelected ? .labelColor : .secondaryLabelColor
            metaLabel.alignment = .right
            metaLabel.translatesAutoresizingMaskIntoConstraints = false
            metaLabel.setContentHuggingPriority(.required, for: .horizontal)
            metaLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            cell.addSubview(metaLabel)
            cell.metaField = metaLabel
            constraints.append(contentsOf: [
                metaLabel.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
                metaLabel.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                metaLabel.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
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
            if let entryCell = view(atColumn: 1, row: row, makeIfNecessary: false) as? EntryCellView {
                entryCell.textField?.textColor = colorForEntry(entries[row], selected: isSelected)
                entryCell.badgeView?.applySelection(isSelected)
                entryCell.metaField?.textColor = isSelected ? .labelColor : .secondaryLabelColor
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
