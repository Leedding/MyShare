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
        guard FileManager.default.isReadableFile(atPath: url.path),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw ShareError("文件已移动、已删除或无法读取。")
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
    var text: String { file.map { "\(message)  ·  \($0.lastPathComponent)" } ?? message }
}

private final class LogCell: NSTableCellView {
    var normalColor: NSColor = .labelColor

    // Let AppKit resolve label contrast against the active selection highlight.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { textField?.textColor = backgroundStyle == .emphasized ? .labelColor : normalColor }
    }
}

final class LogTable: NSTableView, NSTableViewDataSource, NSTableViewDelegate {
    private var entries = [Entry]()
    private let clock: DateFormatter = {
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        return clock
    }()
    var preview: ((URL) -> Void)?

    init() {
        super.init(frame: .zero)
        headerView = nil
        style = .plain
        backgroundColor = .clear
        rowHeight = 32
        let time = NSTableColumn(identifier: .init("time"))
        time.width = 72
        time.resizingMask = []
        let content = NSTableColumn(identifier: .init("entry"))
        content.resizingMask = .autoresizingMask
        addTableColumn(time)
        addTableColumn(content)
        columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        delegate = self
        dataSource = self
        target = self
        doubleAction = #selector(doubleClick)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ newEntries: [Entry]) {
        guard entries.first?.id != newEntries.first?.id else { return }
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
        let time = column?.identifier.rawValue == "time"
        let entry = entries[row]
        let cell = LogCell()
        let label = NSTextField(labelWithString: time ? clock.string(from: entry.date) : entry.text)
        label.font = time ? .monospacedDigitSystemFont(ofSize: 12, weight: .regular) : .systemFont(ofSize: 13)
        cell.normalColor = time ? .secondaryLabelColor : (entry.file == nil ? .labelColor : .linkColor)
        label.textColor = cell.normalColor
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        cell.toolTip = entry.file?.path ?? entry.message
        return cell
    }
    func previewRow(_ index: Int) {
        if entries.indices.contains(index), let file = entries[index].file { preview?(file) }
    }
    @objc private func doubleClick() { previewRow(clickedRow) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 { previewRow(selectedRow) } else { super.keyDown(with: event) }
    }
}
