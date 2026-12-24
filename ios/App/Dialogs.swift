import SwiftUI
import UIKit

struct ModalCardContainer<Content: View>: View {
    let palette: Palette
    let onDismiss: () -> Void
    let content: Content

    init(palette: Palette, onDismiss: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.palette = palette
        self.onDismiss = onDismiss
        self.content = content()
    }

    var body: some View {
        ZStack {
            Color.black.opacity(palette.dark ? 0.62 : 0.42)
                .edgesIgnoringSafeArea(.all)
                .onTapGesture { onDismiss() }

            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .padding(20)
            .frame(maxWidth: 420)
            .background(
                RoundedRectangle(cornerRadius: 22)
                    .fill(palette.card)
                    .shadow(color: palette.dark ? .clear : Color.black.opacity(0.16), radius: 18, x: 0, y: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22)
                    .stroke(palette.border, lineWidth: 1)
            )
            .padding(.horizontal, 18)
        }
    }
}

struct ModalHeaderView: View {
    let systemIcon: String
    let accent: Color
    let title: String
    let badgeText: String?
    let palette: Palette

    var body: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(accent.opacity(palette.dark ? 0.22 : 0.12))
                Image(systemName: systemIcon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(accent)
            }
            .frame(width: 36, height: 36)

            Text(title)
                .font(.system(size: 17.5, weight: .bold))
                .foregroundColor(palette.ink)
                .lineLimit(1)

            Spacer()

            if let badgeText {
                Text(badgeText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(palette.muted)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(palette.dark ? Color.white.opacity(0.10) : palette.blue.opacity(0.08))
                    )
            }
        }
    }
}

struct TextComposerModal: View {
    let palette: Palette
    let titleText: String
    let online: Bool
    let onCancel: () -> Void
    let onSend: (String) -> Void
    let onToast: (String) -> Void

    @State private var text: String = ""

    private var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        ModalCardContainer(palette: palette, onDismiss: onCancel) {
            ModalHeaderView(
                systemIcon: "doc.text.fill",
                accent: palette.blue,
                title: titleText,
                badgeText: "\(text.count) 字",
                palette: palette
            )

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 14)
                    .fill(palette.inputBg)
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.border, lineWidth: 1))

                if text.isEmpty {
                    Text("输入或粘贴要发送的文字、网址或验证码…")
                        .font(.system(size: 15))
                        .foregroundColor(palette.muted.opacity(0.75))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 14)
                        .allowsHitTesting(false)
                }

                TextEditor(text: $text)
                    .font(.system(size: 15))
                    .foregroundColor(palette.ink)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            .frame(height: 136)
            .padding(.top, 14)

            HStack {
                Button(action: {
                    if let clip = UIPasteboard.general.string, !clip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        text = clip
                    } else {
                        onToast("剪贴板里暂无文本")
                    }
                }) {
                    Text("粘贴剪贴板")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(palette.blue)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 10).fill(palette.secondaryBg))
                }
                .buttonStyle(.plain)

                Spacer()

                if !text.isEmpty {
                    Button(action: { text = "" }) {
                        Text("清空内容")
                            .font(.system(size: 13))
                            .foregroundColor(palette.muted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 10)

            HStack(spacing: 12) {
                Button(action: onCancel) {
                    Text("取消")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(palette.muted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.cancelBg))
                }
                .buttonStyle(.plain)

                Button(action: {
                    guard canSend else { return }
                    onSend(text)
                }) {
                    Text(online ? "发送" : "暂存待发")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.blue))
                        .opacity(canSend ? 1 : 0.42)
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
            }
            .padding(.top, 16)
        }
    }
}

struct ConfirmModal: View {
    let palette: Palette
    let systemIcon: String
    let title: String
    let message: String
    let confirmText: String
    let destructive: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        let accent = destructive ? palette.danger : palette.blue
        ModalCardContainer(palette: palette, onDismiss: onCancel) {
            ModalHeaderView(systemIcon: systemIcon, accent: accent, title: title, badgeText: nil, palette: palette)

            Text(message)
                .font(.system(size: 14.5))
                .foregroundColor(palette.muted)
                .lineSpacing(4)
                .padding(.top, 12)

            HStack(spacing: 12) {
                Button(action: onCancel) {
                    Text("取消")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(palette.muted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.cancelBg))
                }
                .buttonStyle(.plain)

                Button(action: onConfirm) {
                    Text(confirmText)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(accent))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 18)
        }
    }
}

struct UpdateIPModal: View {
    let palette: Palette
    let initialIP: String
    let onCancel: () -> Void
    let onConfirm: (String) -> String?

    @State private var ipText: String
    @State private var errorMessage: String?

    init(palette: Palette, initialIP: String, onCancel: @escaping () -> Void, onConfirm: @escaping (String) -> String?) {
        self.palette = palette
        self.initialIP = initialIP
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        self._ipText = State(initialValue: initialIP)
    }

    var body: some View {
        ModalCardContainer(palette: palette, onDismiss: onCancel) {
            ModalHeaderView(systemIcon: "link", accent: palette.blue, title: "更新设备地址", badgeText: nil, palette: palette)

            Text("输入配对设备（Mac 或手机）上的局域网 IPv4 地址，连接时会核对原有身份。")
                .font(.system(size: 13.5))
                .foregroundColor(palette.muted)
                .lineSpacing(3)
                .padding(.top, 10)

            TextField("例如 192.168.1.22", text: $ipText)
                .font(.system(size: 16, design: .monospaced))
                .foregroundColor(palette.ink)
                .keyboardType(.decimalPad)
                .disableAutocorrection(true)
                .padding(.horizontal, 14)
                .frame(height: 50)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(palette.inputBg)
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.border, lineWidth: 1))
                )
                .padding(.top, 14)
                .onChange(of: ipText) { _ in errorMessage = nil }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 12.5))
                    .foregroundColor(palette.danger)
                    .padding(.top, 6)
            }

            HStack(spacing: 12) {
                Button(action: onCancel) {
                    Text("取消")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(palette.muted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.cancelBg))
                }
                .buttonStyle(.plain)

                Button(action: {
                    errorMessage = onConfirm(ipText)
                }) {
                    Text("重新连接")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.blue))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 18)
        }
    }
}

struct PairVerificationModal: View {
    let palette: Palette
    let request: PairVerificationRequest

    var body: some View {
        ModalCardContainer(palette: palette, onDismiss: { request.respond(false) }) {
            ModalHeaderView(systemIcon: "checkmark.shield.fill", accent: palette.blue, title: "核对两端配对码", badgeText: nil, palette: palette)

            Text(request.code)
                .font(.system(size: 18, weight: .bold, design: .monospaced))
                .foregroundColor(palette.blue)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .padding(.horizontal, 12)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(palette.inputBg)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(palette.blue.opacity(palette.dark ? 0.45 : 0.25), lineWidth: 1)
                        )
                )
                .padding(.top, 14)

            Text("请确认对方设备显示的全部字符完全一致，再在两端同意配对。")
                .font(.system(size: 13.5))
                .foregroundColor(palette.muted)
                .lineSpacing(4)
                .padding(.top, 12)

            HStack(spacing: 12) {
                Button(action: { request.respond(false) }) {
                    Text("取消")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(palette.muted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.cancelBg))
                }
                .buttonStyle(.plain)

                Button(action: { request.respond(true) }) {
                    Text("一致，配对")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.blue))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 18)
        }
    }
}

struct DevicesModal: View {
    let palette: Palette
    let devices: [MacPeer]
    let activePin: String
    let onClose: () -> Void
    let onSelect: (MacPeer) -> Void
    let onRename: (MacPeer) -> Void
    let onRemove: (MacPeer) -> Void
    let onAddNew: () -> Void

    var body: some View {
        ModalCardContainer(palette: palette, onDismiss: onClose) {
            ModalHeaderView(
                systemIcon: "desktopcomputer",
                accent: palette.blue,
                title: "已配对的设备",
                badgeText: "\(devices.count) 台",
                palette: palette
            )

            Text("点选设备即可切换当前连接目标，所有设备均保留独立的证书校验。")
                .font(.system(size: 13))
                .foregroundColor(palette.muted)
                .lineSpacing(3)
                .padding(.top, 8)

            ScrollView {
                VStack(spacing: 8) {
                    ForEach(devices) { device in
                        let isActive = (device.pin == activePin)
                        HStack(spacing: 10) {
                            Circle()
                                .fill(isActive ? palette.blue : palette.muted.opacity(0.6))
                                .frame(width: 9, height: 9)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name + (isActive ? "  ·  当前" : ""))
                                    .font(.system(size: 14.5, weight: .bold))
                                    .foregroundColor(isActive ? palette.blue : palette.ink)
                                    .lineLimit(1)
                                Text(device.ip.isEmpty ? "自动发现" : device.ip)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundColor(palette.muted)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            Button(action: { onRename(device) }) {
                                Text("改名")
                                    .font(.system(size: 12.5, weight: .bold))
                                    .foregroundColor(palette.blue)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)

                            Button(action: { onRemove(device) }) {
                                Text("移除")
                                    .font(.system(size: 12.5, weight: .bold))
                                    .foregroundColor(palette.danger)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 11)
                        .background(
                            RoundedRectangle(cornerRadius: 14)
                                .fill(isActive ? palette.blue.opacity(palette.dark ? 0.18 : 0.09) : palette.rowBg)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(isActive ? palette.blue.opacity(0.35) : Color.clear, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { onSelect(device) }
                    }
                }
            }
            .frame(maxHeight: 260)
            .padding(.top, 12)

            HStack(spacing: 12) {
                Button(action: onClose) {
                    Text("关闭")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(palette.muted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.cancelBg))
                }
                .buttonStyle(.plain)

                Button(action: onAddNew) {
                    Text("+ 配对新设备")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.blue))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 16)
        }
    }
}

struct RenameDeviceModal: View {
    let palette: Palette
    let device: MacPeer
    let onCancel: () -> Void
    let onSave: (String) -> Void

    @State private var name: String

    init(palette: Palette, device: MacPeer, onCancel: @escaping () -> Void, onSave: @escaping (String) -> Void) {
        self.palette = palette
        self.device = device
        self.onCancel = onCancel
        self.onSave = onSave
        self._name = State(initialValue: device.name)
    }

    var body: some View {
        let valid = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ModalCardContainer(palette: palette, onDismiss: onCancel) {
            ModalHeaderView(systemIcon: "pencil", accent: palette.blue, title: "修改设备名称", badgeText: nil, palette: palette)

            TextField("例如 公司 Mac、备用手机", text: $name)
                .font(.system(size: 15.5))
                .foregroundColor(palette.ink)
                .padding(.horizontal, 14)
                .frame(height: 50)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(palette.inputBg)
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.border, lineWidth: 1))
                )
                .padding(.top, 14)

            HStack(spacing: 12) {
                Button(action: onCancel) {
                    Text("取消")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(palette.muted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.cancelBg))
                }
                .buttonStyle(.plain)

                Button(action: {
                    if valid { onSave(name) }
                }) {
                    Text("保存")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.blue))
                        .opacity(valid ? 1 : 0.42)
                }
                .buttonStyle(.plain)
                .disabled(!valid)
            }
            .padding(.top, 18)
        }
    }
}

struct AddDeviceModal: View {
    let palette: Palette
    @ObservedObject var client: ShareClient
    let onClose: () -> Void

    @State private var nameInput = ""
    @State private var ipInput = ""
    @State private var statusText = ""
    @State private var busy = false

    var body: some View {
        ModalCardContainer(palette: palette, onDismiss: { if !busy { onClose() } }) {
            ModalHeaderView(systemIcon: "plus.circle.fill", accent: palette.blue, title: "配对新设备（Mac / 手机）", badgeText: nil, palette: palette)

            Text("在对方 Mac 或开启「本机接收端」的手机上点击「允许配对」，保持在同一局域网。")
                .font(.system(size: 13.5))
                .foregroundColor(palette.muted)
                .lineSpacing(3)
                .padding(.top, 8)

            TextField("设备备注（选填，如 公司 Mac、备用手机）", text: $nameInput)
                .font(.system(size: 15))
                .foregroundColor(palette.ink)
                .padding(.horizontal, 14)
                .frame(height: 48)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(palette.inputBg)
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.border, lineWidth: 1))
                )
                .padding(.top, 12)

            TextField("留空自动查找，或输入对方 IP", text: $ipInput)
                .font(.system(size: 15, design: .monospaced))
                .foregroundColor(palette.ink)
                .keyboardType(.decimalPad)
                .disableAutocorrection(true)
                .padding(.horizontal, 14)
                .frame(height: 48)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(palette.inputBg)
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.border, lineWidth: 1))
                )
                .padding(.top, 10)

            if !statusText.isEmpty {
                Text(statusText)
                    .font(.system(size: 13))
                    .foregroundColor(palette.muted)
                    .padding(.top, 10)
            }

            HStack(spacing: 12) {
                Button(action: onClose) {
                    Text("取消")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(palette.muted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.cancelBg))
                }
                .buttonStyle(.plain)
                .disabled(busy)

                Button(action: startPair) {
                    Text(busy ? "配对中…" : "查找并配对")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.blue))
                        .opacity(busy ? 0.55 : 1)
                }
                .buttonStyle(.plain)
                .disabled(busy)
            }
            .padding(.top, 16)
        }
    }

    private func startPair() {
        guard !busy else { return }
        busy = true
        client.pair(ipInput: ipInput, customName: nameInput, onStatus: { text in
            statusText = text
        }, completion: { result in
            busy = false
            switch result {
            case .success:
                onClose()
            case .failure(let error):
                statusText = error.localizedDescription
            }
        })
    }
}

struct HostApprovalModal: View {
    let palette: Palette
    let request: HostApprovalRequest

    var body: some View {
        ModalCardContainer(palette: palette, onDismiss: { request.respond(false) }) {
            ModalHeaderView(
                systemIcon: "iphone.radiowaves.left.and.right",
                accent: palette.blue,
                title: "新设备请求配对",
                badgeText: nil,
                palette: palette
            )

            Text("请求设备：\(request.deviceName)")
                .font(.system(size: 14.5, weight: .bold))
                .foregroundColor(palette.ink)
                .padding(.top, 12)

            Text(request.code)
                .font(.system(size: 18, weight: .bold, design: .monospaced))
                .foregroundColor(palette.blue)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .padding(.horizontal, 12)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(palette.inputBg)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(palette.blue.opacity(palette.dark ? 0.45 : 0.25), lineWidth: 1)
                        )
                )
                .padding(.top, 12)

            Text("请确认对方手机显示的配对码与上方完全一致，再同意加入本机白名单。")
                .font(.system(size: 13.5))
                .foregroundColor(palette.muted)
                .lineSpacing(4)
                .padding(.top, 12)

            HStack(spacing: 12) {
                Button(action: { request.respond(false) }) {
                    Text("拒绝")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(palette.muted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.cancelBg))
                }
                .buttonStyle(.plain)

                Button(action: { request.respond(true) }) {
                    Text("同意配对")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.blue))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 18)
        }
    }
}

struct HostDevicesModal: View {
    let palette: Palette
    let devices: [HostDeviceSnapshot]
    let onClose: () -> Void
    let onSelect: (HostDeviceSnapshot) -> Void
    let onRemove: (HostDeviceSnapshot) -> Void
    let onRevokeAll: () -> Void

    var body: some View {
        ModalCardContainer(palette: palette, onDismiss: onClose) {
            ModalHeaderView(
                systemIcon: "iphone",
                accent: palette.blue,
                title: "已配对的手机",
                badgeText: "\(devices.count) 台",
                palette: palette
            )

            Text("点选手机即可设为当前发送目标；移除后对方将立即断开连接。")
                .font(.system(size: 13))
                .foregroundColor(palette.muted)
                .lineSpacing(3)
                .padding(.top, 8)

            ScrollView {
                VStack(spacing: 8) {
                    ForEach(devices) { device in
                        HStack(spacing: 10) {
                            Circle()
                                .fill(device.online ? palette.green : palette.muted.opacity(0.6))
                                .frame(width: 9, height: 9)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name + (device.active ? "  ·  当前" : ""))
                                    .font(.system(size: 14.5, weight: .bold))
                                    .foregroundColor(device.active ? palette.blue : palette.ink)
                                    .lineLimit(1)
                                Text(device.online ? "在线" : "离线")
                                    .font(.system(size: 12))
                                    .foregroundColor(device.online ? palette.green : palette.muted)
                            }

                            Spacer(minLength: 4)

                            Button(action: { onRemove(device) }) {
                                Text("移除")
                                    .font(.system(size: 12.5, weight: .bold))
                                    .foregroundColor(palette.danger)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 11)
                        .background(
                            RoundedRectangle(cornerRadius: 14)
                                .fill(device.active ? palette.blue.opacity(palette.dark ? 0.18 : 0.09) : palette.rowBg)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(device.active ? palette.blue.opacity(0.35) : Color.clear, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { onSelect(device) }
                    }
                }
            }
            .frame(maxHeight: 260)
            .padding(.top, 12)

            HStack(spacing: 12) {
                Button(action: onRevokeAll) {
                    Text("清空全部")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(palette.danger)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.cancelBg))
                }
                .buttonStyle(.plain)

                Button(action: onClose) {
                    Text("完成")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 12).fill(palette.blue))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 16)
        }
    }
}

struct ShareTargetPickerModal: View {
    let palette: Palette
    let request: ExternalShareRequest
    let onSelect: (ShareTargetOption) -> Void
    let onCancel: () -> Void

    var body: some View {
        ModalCardContainer(palette: palette, onDismiss: onCancel) {
            ModalHeaderView(
                systemIcon: "paperplane.fill",
                accent: palette.blue,
                title: "选择发送目标",
                badgeText: request.summary,
                palette: palette
            )

            Text("当前有多个已配对设备，请选择本次要发送的目标：")
                .font(.system(size: 13.5))
                .foregroundColor(palette.muted)
                .lineSpacing(3)
                .padding(.top, 10)

            ScrollView {
                VStack(spacing: 8) {
                    ForEach(request.targets) { target in
                        HStack(spacing: 10) {
                            Circle()
                                .fill(target.online ? palette.green : palette.muted.opacity(0.6))
                                .frame(width: 9, height: 9)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(target.name)
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundColor(palette.ink)
                                    .lineLimit(1)
                                Text(target.subtitle)
                                    .font(.system(size: 12))
                                    .foregroundColor(target.online ? palette.green : palette.muted)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            Text("发送")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(palette.blue)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 10).fill(palette.secondaryBg))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 14)
                                .fill(target.online ? palette.blue.opacity(palette.dark ? 0.16 : 0.08) : palette.rowBg)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(target.online ? palette.blue.opacity(0.32) : Color.clear, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { onSelect(target) }
                    }
                }
            }
            .frame(maxHeight: 280)
            .padding(.top, 10)

            Button(action: onCancel) {
                Text("取消发送")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(palette.muted)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(RoundedRectangle(cornerRadius: 12).fill(palette.cancelBg))
            }
            .buttonStyle(.plain)
            .padding(.top, 16)
        }
    }
}
