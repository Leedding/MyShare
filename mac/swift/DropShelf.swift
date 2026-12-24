import AppKit
import SwiftUI

private final class DropShelfState: ObservableObject {
    enum Feedback {
        case idle
        case sent(String)
        case queued(String)
        case offline(String)
    }
    @Published var hovered = false
    @Published var itemCount = 0
    @Published var deviceName: String?
    @Published var online = false
    @Published var feedback: Feedback = .idle
}

private final class DropCatchView: NSView {
    var onHoverChange: ((Bool, Int) -> Void)?
    var onDrop: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = extractURLs(sender)
        guard !urls.isEmpty else { return [] }
        onHoverChange?(true, urls.count)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = extractURLs(sender)
        guard !urls.isEmpty else { return [] }
        onHoverChange?(true, urls.count)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onHoverChange?(false, 0)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        onHoverChange?(false, 0)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = extractURLs(sender)
        onHoverChange?(false, 0)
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

private struct DropShelfView: View {
    @ObservedObject var state: DropShelfState
    @Environment(\.colorScheme) private var scheme

    private var brand: Color {
        scheme == .dark ? Color(red: 0.48, green: 0.69, blue: 1) : Color(red: 0.10, green: 0.30, blue: 0.79)
    }
    private var accent: Color {
        switch state.feedback {
        case .sent: return Color(nsColor: .systemGreen)
        case .queued: return brand
        case .offline: return .orange
        case .idle: return state.deviceName != nil ? brand : .orange
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(state.online ? Color(nsColor: .systemGreen) : Color.orange)
                    .frame(width: 7, height: 7)
                Text(state.deviceName.map { state.online ? "发送至 \($0)" : "\($0) 暂未在线 · 支持暂存" } ?? "MyShare 尚未配对")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
            }

            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(accent.opacity(state.hovered ? (scheme == .dark ? 0.22 : 0.12) : (scheme == .dark ? 0.08 : 0.05)))
                RoundedRectangle(cornerRadius: 12)
                    .stroke(
                        accent.opacity(state.hovered ? 0.95 : 0.45),
                        style: StrokeStyle(lineWidth: state.hovered ? 2 : 1.4, dash: state.hovered ? [] : [6, 4])
                    )

                VStack(spacing: 7) {
                    switch state.feedback {
                    case .sent(let summary):
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(Color(nsColor: .systemGreen))
                        Text("已开始发送")
                            .font(.system(size: 14, weight: .semibold))
                        Text(summary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    case .queued(let summary):
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 30))
                            .foregroundStyle(brand)
                        Text("已暂存，上线后自动发送")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text(summary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    case .offline(let reason):
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(.orange)
                        Text(reason)
                            .font(.system(size: 13, weight: .semibold))
                            .multilineTextAlignment(.center)
                    case .idle:
                        Image(systemName: state.hovered ? "arrow.up.circle.fill" : "tray.and.arrow.up")
                            .font(.system(size: 30))
                            .foregroundStyle(accent)
                            .scaleEffect(state.hovered ? 1.08 : 1.0)
                            .animation(.easeOut(duration: 0.14), value: state.hovered)
                        if state.hovered {
                            if state.online {
                                Text(state.itemCount > 1 ? "松开以发送 \(state.itemCount) 个项目" : "松开立即发送")
                                    .font(.system(size: 14, weight: .semibold))
                            } else if state.deviceName != nil {
                                Text(state.itemCount > 1 ? "松开暂存 \(state.itemCount) 个项目" : "松开暂存待发")
                                    .font(.system(size: 14, weight: .semibold))
                            } else {
                                Text("尚未配对手机")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                        } else {
                            Text("将文件或文件夹拖到这里")
                                .font(.system(size: 13.5, weight: .semibold))
                            Text(state.online ? "松开即发送到手机" : (state.deviceName != nil ? "离线先暂存，上线自动发出" : "请先配对手机"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(14)
        .frame(width: 276, height: 172)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(scheme == .dark ? 0.16 : 0.10), lineWidth: 1)
        )
    }
}

final class DropShelfController {
    private let state = DropShelfState()
    private let panel: NSPanel
    private var iconHovered = false
    private var panelHovered = false
    private var proximityActive = false
    private var feedbackUntil: TimeInterval?
    private var hideWorkItem: DispatchWorkItem?
    private var feedbackWorkItem: DispatchWorkItem?
    private var guardTimer: Timer?
    private var releasedAt: TimeInterval?
    private var leftZoneAt: TimeInterval?
    private var animationToken = 0
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var lastDragChangeCount: Int
    private var activeFileDrag = false
    private weak var anchorButton: NSStatusBarButton?
    private var statusProvider: (() -> HostStatus)?
    var onDrop: (([URL]) -> Void)?

    private var isShowingFeedback: Bool {
        guard let until = feedbackUntil else { return false }
        return ProcessInfo.processInfo.systemUptime < until
    }

    private static var isLeftMouseDown: Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
    }

    init() {
        lastDragChangeCount = NSPasteboard(name: .drag).changeCount
        let size = NSSize(width: 276, height: 172)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isMovable = false
        panel.hidesOnDeactivate = false

        let container = DropCatchView(frame: NSRect(origin: .zero, size: size))
        let hosting = NSHostingView(rootView: DropShelfView(state: state))
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        panel.contentView = container
        self.panel = panel

        container.onHoverChange = { [weak self] hovered, count in
            DispatchQueue.main.async {
                guard let self else { return }
                self.panelHovered = hovered
                self.state.hovered = hovered
                if count > 0 { self.state.itemCount = count }
                if hovered {
                    self.hideWorkItem?.cancel()
                } else {
                    self.scheduleHide(delay: 0.45)
                }
            }
        }

        container.onDrop = { [weak self] urls in
            DispatchQueue.main.async {
                guard let self else { return }
                self.panelHovered = false
                self.iconHovered = false
                self.proximityActive = false
                self.activeFileDrag = false
                self.state.hovered = false
                self.onDrop?(urls)
            }
        }
    }

    deinit {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
    }

    func startProximityMonitoring(anchor button: NSStatusBarButton, status: @escaping () -> HostStatus) {
        anchorButton = button
        statusProvider = status
        lastDragChangeCount = NSPasteboard(name: .drag).changeCount
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .leftMouseDown]) { [weak self] event in
            DispatchQueue.main.async { self?.handleDragEvent(event) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .leftMouseDown]) { [weak self] event in
            self?.handleDragEvent(event)
            return event
        }
    }

    private func isMouseInZone() -> Bool {
        let mouse = NSEvent.mouseLocation
        if panel.isVisible && panel.frame.insetBy(dx: -24, dy: -24).contains(mouse) {
            return true
        }
        guard let button = anchorButton, let buttonWindow = button.window else { return false }
        let iconRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screenTop = (buttonWindow.screen ?? NSScreen.main)?.frame.maxY ?? (iconRect.maxY + 40)
        return abs(mouse.x - iconRect.midX) <= 160 &&
            mouse.y >= iconRect.minY - 120 &&
            mouse.y <= screenTop
    }

    private func handleDragEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            if panel.isVisible && !panel.frame.contains(NSEvent.mouseLocation) {
                hideNow()
            }
            return
        }
        if event.type == .leftMouseUp {
            activeFileDrag = false
            proximityActive = false
            iconHovered = false
            panelHovered = false
            if panel.isVisible && !isShowingFeedback {
                scheduleHide(delay: 0.16)
            }
            return
        }
        guard Self.isLeftMouseDown else {
            activeFileDrag = false
            return
        }
        let dragPB = NSPasteboard(name: .drag)
        if dragPB.changeCount != lastDragChangeCount {
            lastDragChangeCount = dragPB.changeCount
            activeFileDrag = dragPB.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        }
        guard activeFileDrag, !isShowingFeedback, let button = anchorButton else {
            return
        }

        if isMouseInZone() {
            leftZoneAt = nil
            if !proximityActive || !panel.isVisible {
                proximityActive = true
                if let current = statusProvider?() {
                    state.deviceName = current.name
                    state.online = current.online
                }
                state.feedback = .idle
                hideWorkItem?.cancel()
                show(below: button)
            }
        } else if proximityActive {
            proximityActive = false
            scheduleHide(delay: 0.25)
        }
    }

    func setIconHovered(_ hovered: Bool, anchor button: NSStatusBarButton?, status: HostStatus) {
        iconHovered = hovered
        state.deviceName = status.name
        state.online = status.online
        if hovered {
            feedbackUntil = nil
            feedbackWorkItem?.cancel()
            state.feedback = .idle
            hideWorkItem?.cancel()
            show(below: button)
        } else if !isShowingFeedback {
            scheduleHide(delay: 0.40)
        }
    }

    func showResult(urls: [URL], status: HostStatus) {
        state.deviceName = status.name
        state.online = status.online
        hideWorkItem?.cancel()
        feedbackWorkItem?.cancel()
        let duration: TimeInterval = status.online ? 1.0 : (status.name != nil ? 1.3 : 1.6)
        feedbackUntil = ProcessInfo.processInfo.systemUptime + duration
        let summary = urls.count == 1 ? urls[0].lastPathComponent : "共 \(urls.count) 个项目"
        if status.online {
            state.feedback = .sent(summary)
        } else if status.name != nil {
            state.feedback = .queued(summary)
        } else {
            state.feedback = .offline("请先打开 MyShare 完成手机配对")
        }
        animationToken += 1
        panel.alphaValue = 1
        if !panel.isVisible {
            if let button = anchorButton { position(below: button) }
            panel.orderFrontRegardless()
        }
        startGuardTimer()
        let work = DispatchWorkItem { [weak self] in
            self?.feedbackUntil = nil
            self?.hideNow()
        }
        feedbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func position(below button: NSStatusBarButton) {
        guard let buttonWindow = button.window else { return }
        let screenRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let panelSize = panel.frame.size
        let screen = buttonWindow.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var x = screenRect.midX - panelSize.width / 2
        x = max(visible.minX + 8, min(x, visible.maxX - panelSize.width - 8))
        let y = screenRect.minY - panelSize.height - 6
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func show(below button: NSStatusBarButton?) {
        releasedAt = nil
        leftZoneAt = nil
        animationToken += 1
        if let button { position(below: button) }
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 1
        }
        startGuardTimer()
    }

    private func scheduleHide(delay: TimeInterval) {
        guard !isShowingFeedback else { return }
        hideWorkItem?.cancel()
        guard !iconHovered && !panelHovered && !proximityActive else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isShowingFeedback, !self.iconHovered, !self.panelHovered, !self.proximityActive else { return }
            self.hideNow()
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func startGuardTimer() {
        guardTimer?.invalidate()
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            guard let self else { return }
            if !self.panel.isVisible {
                self.stopGuardTimer()
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            if let until = self.feedbackUntil {
                if now < until {
                    self.releasedAt = nil
                    self.leftZoneAt = nil
                    return
                }
                self.feedbackUntil = nil
                self.hideNow()
                return
            }
            if !Self.isLeftMouseDown {
                // Allow a brief grace period for performDragOperation to trigger when dropping inside the shelf.
                if let firstRelease = self.releasedAt {
                    if now - firstRelease >= 0.16 {
                        self.activeFileDrag = false
                        self.hideNow()
                    }
                } else {
                    self.releasedAt = now
                }
                return
            }
            self.releasedAt = nil
            if self.isMouseInZone() {
                self.leftZoneAt = nil
            } else if let leftAt = self.leftZoneAt {
                if now - leftAt >= 0.28 {
                    self.hideNow()
                }
            } else {
                self.leftZoneAt = now
            }
        }
        guardTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopGuardTimer() {
        guardTimer?.invalidate()
        guardTimer = nil
    }

    func hideNow() {
        hideWorkItem?.cancel()
        feedbackWorkItem?.cancel()
        feedbackUntil = nil
        stopGuardTimer()
        releasedAt = nil
        leftZoneAt = nil
        iconHovered = false
        panelHovered = false
        proximityActive = false
        state.hovered = false
        guard panel.isVisible else { return }
        animationToken += 1
        let token = animationToken
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.animationToken == token else { return }
            self.panel.orderOut(nil)
            self.panel.alphaValue = 1
            self.state.feedback = .idle
        })
    }
}
