import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject var client: ShareClient
    @ObservedObject var host: PhoneHost
    @Environment(\.colorScheme) private var colorScheme

    @State private var hostModeTab = false
    @State private var pairIPInput = ""
    @State private var pairStatus = "首次配对后，文件与文本将自动接收。"
    @State private var pairBusy = false
    @State private var historyExpanded = false

    @State private var showDocPicker = false
    @State private var showMediaPicker = false
    @State private var pickerTargetsHost = false
    @State private var pickerTargetHostId: String?
    @State private var previewTarget: IdentifiableURL?
    @State private var shareTarget: IdentifiableURL?

    @State private var showTextComposer = false
    @State private var textComposerTargetsHost = false
    @State private var textComposerTargetHostId: String?
    @State private var showClearConfirm = false
    @State private var showUpdateIP = false
    @State private var showDevices = false
    @State private var showAddDevice = false
    @State private var showHostDevices = false
    @State private var showHostRevokeConfirm = false
    @State private var renameTarget: MacPeer?
    @State private var removeTarget: MacPeer?
    @State private var removeHostTarget: HostDeviceSnapshot?

    private var palette: Palette { Palette(colorScheme: colorScheme) }
    private var paired: Bool { client.activeDevice != nil }

    private var badgeInfo: (String, Color) {
        if hostModeTab {
            if !host.running { return ("接收端未开", palette.muted) }
            if host.online { return ("对方已连", palette.green) }
            if host.pairingRemaining > 0 { return ("配对中 \(host.pairingRemaining)s", palette.orange) }
            return ("等待连接", palette.blue)
        }
        if !paired { return ("未配对", palette.muted) }
        if client.online { return ("已连接", palette.green) }
        if client.waitingForWiFi { return ("待连Wi-Fi", palette.orange) }
        if client.serviceActive { return ("连接中", palette.orange) }
        return ("已暂停", palette.muted)
    }

    var body: some View {
        let showLogCard = hostModeTab || paired || !client.history.isEmpty

        return ZStack {
            palette.bg.edgesIgnoringSafeArea(.all)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerView
                    modeSwitcher

                    if hostModeTab {
                        hostMainCard
                    } else if !paired {
                        unpairedCard
                    } else {
                        pairedMainCard
                    }

                    if showLogCard {
                        historyCard
                    } else {
                        secondaryActionButton(title: "打开接收目录", action: openReceiveFolder)
                    }

                    if !hostModeTab && paired {
                        removeActiveLink
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 32)
            }

            // Toast notification pill
            if let toast = client.toastMessage {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(Color.black.opacity(0.82)))
                        .padding(.bottom, 26)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // Modal overlays (100% consistent rounded MyShare card dialogs)
            if showTextComposer {
                TextComposerModal(
                    palette: palette,
                    titleText: textComposerTargetsHost ? "发送文本给对方手机" : "发送文本给对方",
                    online: textComposerTargetsHost ? host.online : client.online,
                    onCancel: { showTextComposer = false },
                    onSend: { text in
                        showTextComposer = false
                        if textComposerTargetsHost {
                            host.sendText(text, targetPhoneId: textComposerTargetHostId)
                        } else {
                            client.sendText(text)
                        }
                    },
                    onToast: { client.showToast($0) }
                )
            }

            if showClearConfirm {
                ConfirmModal(
                    palette: palette,
                    systemIcon: "trash.fill",
                    title: "清空传输动态？",
                    message: "仅清除当前列表记录，不会删除手机上已保存的文件。",
                    confirmText: "确认清空",
                    destructive: true,
                    onCancel: { showClearConfirm = false },
                    onConfirm: {
                        showClearConfirm = false
                        historyExpanded = false
                        client.clearHistory()
                    }
                )
            }

            if showUpdateIP {
                UpdateIPModal(
                    palette: palette,
                    initialIP: client.activeDevice?.ip ?? "",
                    onCancel: { showUpdateIP = false },
                    onConfirm: { raw in
                        do {
                            try client.updateActiveIP(raw)
                            showUpdateIP = false
                            return nil
                        } catch {
                            return error.localizedDescription
                        }
                    }
                )
            }

            if showDevices {
                DevicesModal(
                    palette: palette,
                    devices: client.devices,
                    activePin: client.activeDevice?.pin ?? "",
                    onClose: { showDevices = false },
                    onSelect: { device in
                        showDevices = false
                        if device.pin != client.activeDevice?.pin {
                            client.switchMac(to: device.pin)
                        }
                    },
                    onRename: { device in
                        showDevices = false
                        renameTarget = device
                    },
                    onRemove: { device in
                        showDevices = false
                        removeTarget = device
                    },
                    onAddNew: {
                        showDevices = false
                        showAddDevice = true
                    }
                )
            }

            if showHostDevices {
                HostDevicesModal(
                    palette: palette,
                    devices: host.devices,
                    onClose: { showHostDevices = false },
                    onSelect: { device in
                        showHostDevices = false
                        if !device.active { host.selectPhone(device.id) }
                    },
                    onRemove: { device in
                        showHostDevices = false
                        removeHostTarget = device
                    },
                    onRevokeAll: {
                        showHostDevices = false
                        showHostRevokeConfirm = true
                    }
                )
            }

            if showHostRevokeConfirm {
                ConfirmModal(
                    palette: palette,
                    systemIcon: "trash.fill",
                    title: "清空已配对手机？",
                    message: "将移除本机接收端白名单中的所有手机并断开连接，后续需重新配对。",
                    confirmText: "确认清空",
                    destructive: true,
                    onCancel: { showHostRevokeConfirm = false },
                    onConfirm: {
                        showHostRevokeConfirm = false
                        host.revokeAll()
                    }
                )
            }

            if let target = removeHostTarget {
                ConfirmModal(
                    palette: palette,
                    systemIcon: "trash.fill",
                    title: "移除「\(target.name)」？",
                    message: "将从本机接收端白名单移除该手机并立即断开传输。",
                    confirmText: "确认移除",
                    destructive: true,
                    onCancel: { removeHostTarget = nil },
                    onConfirm: {
                        removeHostTarget = nil
                        host.removePhone(target.id)
                    }
                )
            }

            if let target = renameTarget {
                RenameDeviceModal(
                    palette: palette,
                    device: target,
                    onCancel: { renameTarget = nil },
                    onSave: { newName in
                        renameTarget = nil
                        client.renameMac(pin: target.pin, to: newName)
                    }
                )
            }

            if let target = removeTarget {
                let multiple = client.devices.count > 1
                ConfirmModal(
                    palette: palette,
                    systemIcon: "link",
                    title: multiple ? "移除「\(target.name)」？" : "解除配对？",
                    message: "当前传输将中断。重新配对前，请在对方设备也移除对应记录。",
                    confirmText: "确认解除",
                    destructive: true,
                    onCancel: { removeTarget = nil },
                    onConfirm: {
                        removeTarget = nil
                        client.removeMac(pin: target.pin)
                    }
                )
            }

            if showAddDevice {
                AddDeviceModal(palette: palette, client: client, onClose: { showAddDevice = false })
            }

            if let verifyReq = client.verificationRequest {
                PairVerificationModal(palette: palette, request: verifyReq)
            }

            if let hostReq = host.approvalRequest {
                HostApprovalModal(palette: palette, request: hostReq)
            }

            if let shareReq = client.externalShareRequest {
                ShareTargetPickerModal(
                    palette: palette,
                    request: shareReq,
                    onSelect: { client.confirmExternalShare(target: $0) },
                    onCancel: { client.cancelExternalShare() }
                )
            }
        }
        .sheet(isPresented: $showDocPicker) {
            DocumentPickerView { urls in
                if pickerTargetsHost {
                    host.sendFiles(urls, cleanupOnDone: true, targetPhoneId: pickerTargetHostId)
                } else {
                    client.sendFiles(urls, cleanupOnDone: true)
                }
            }
        }
        .sheet(isPresented: $showMediaPicker) {
            MediaPickerView { urls in
                if pickerTargetsHost {
                    host.sendFiles(urls, cleanupOnDone: true, targetPhoneId: pickerTargetHostId)
                } else {
                    client.sendFiles(urls, cleanupOnDone: true)
                }
            }
        }
        .sheet(item: $previewTarget) { target in
            QuickLookPreviewSheet(url: target.url)
        }
        .sheet(item: $shareTarget) { target in
            ActivityShareView(items: [target.url])
        }
    }

    // MARK: - Header & Mode Switcher

    private var headerView: some View {
        let info = badgeInfo
        return HStack(spacing: 10) {
            appLogoView
            Text("MyShare")
                .font(.system(size: 24, weight: .bold))
                .foregroundColor(palette.ink)
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(info.1)
                    .frame(width: 8, height: 8)
                Text(info.0)
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(info.1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(info.1.opacity(palette.dark ? 0.18 : 0.11))
            )
        }
    }

    private var modeSwitcher: some View {
        HStack(spacing: 4) {
            switcherTab(title: "连接设备", selected: !hostModeTab) {
                hostModeTab = false
                client.preferHostTab = false
            }
            switcherTab(title: "本机接收端", selected: hostModeTab) {
                hostModeTab = true
                client.preferHostTab = true
            }
        }
        .padding(4)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(palette.card)
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.border, lineWidth: 1))
        )
    }

    private func switcherTab(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(selected ? .white : palette.muted)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(selected ? palette.blue : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private var appLogoView: some View {
        Group {
            if let path = Bundle.main.path(forResource: "AppIcon60x60@3x", ofType: "png"),
               let uiImage = UIImage(contentsOfFile: path) {
                Image(uiImage: uiImage)
                    .resizable()
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(palette.blue)
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.white)
                }
                .frame(width: 34, height: 34)
            }
        }
    }

    // MARK: - Phone Host Card (Phone-to-Phone Direct Transfer)

    private var hostMainCard: some View {
        let hasPaired = !host.devices.isEmpty
        let titleText: String = {
            if !host.running { return "本机接收端（手机互传）" }
            if host.online, let name = host.activeName { return "\(name) 已连接" }
            if let name = host.activeName { return "等待 \(name) 连接" }
            return "本机接收端已开启"
        }()
        let hintText: String = {
            if !host.running {
                return "开启后，其他 Android 或 iOS 手机可局域网直连本机，双向互传文件与文本。"
            }
            if host.online {
                return "对方手机已直连本机，可直接互发文件与文本。"
            }
            if hasPaired {
                return "对方接入同一局域网后会自动重连，当前发送将自动暂存。"
            }
            return "点击下方「允许新设备配对」，在另一部手机点击「查找并配对」即可。"
        }()

        return cardContainer {
            HStack(alignment: .center, spacing: 8) {
                Text(titleText)
                    .font(.system(size: 20.5, weight: .bold))
                    .foregroundColor(palette.ink)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if host.running && hasPaired {
                    Button(action: { showHostDevices = true }) {
                        Text("已配对 (\(host.devices.count))")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(palette.blue)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 10).fill(palette.secondaryBg))
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(hintText)
                .font(.system(size: 13.5))
                .foregroundColor(palette.muted)
                .lineSpacing(3)
                .padding(.top, 6)

            if host.running {
                // Local LAN IP display + copy button
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("本机局域网 IP")
                            .font(.system(size: 11.5))
                            .foregroundColor(palette.muted)
                        Text(host.addresses.isEmpty ? "未检测到 Wi-Fi 局域网地址" : host.addresses.joined(separator: "  /  "))
                            .font(.system(size: 14.5, weight: .bold, design: .monospaced))
                            .foregroundColor(palette.ink)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button(action: {
                        if let ip = host.addresses.first {
                            UIPasteboard.general.string = ip
                            client.showToast("已复制本机 IP：\(ip)")
                        } else {
                            client.showToast("当前未获取到局域网 IP")
                        }
                    }) {
                        Text("复制 IP")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(palette.blue)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 10).fill(palette.secondaryBg))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(palette.inputBg)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.border, lineWidth: 1))
                )
                .padding(.top, 12)

                if hasPaired {
                    HStack(spacing: 10) {
                        Button(action: {
                            pickerTargetsHost = true
                            pickerTargetHostId = host.activeId
                            showDocPicker = true
                        }) {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.fill")
                                    .font(.system(size: 14, weight: .semibold))
                                Text("选文件发给对方")
                                    .font(.system(size: 15, weight: .bold))
                            }
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(RoundedRectangle(cornerRadius: 14).fill(palette.blue))
                        }
                        .buttonStyle(.plain)

                        Button(action: {
                            pickerTargetsHost = true
                            pickerTargetHostId = host.activeId
                            showMediaPicker = true
                        }) {
                            HStack(spacing: 5) {
                                Image(systemName: "photo.on.rectangle")
                                    .font(.system(size: 14, weight: .semibold))
                                Text("相册")
                                    .font(.system(size: 15, weight: .bold))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .frame(height: 50)
                            .background(RoundedRectangle(cornerRadius: 14).fill(palette.blue.opacity(0.88)))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 12)

                    HStack(spacing: 12) {
                        compactSecondaryButton(title: "发剪贴板", action: { sendClipboard(toHost: true) })
                        compactSecondaryButton(title: "发文本…", action: {
                            textComposerTargetsHost = true
                            textComposerTargetHostId = host.activeId
                            showTextComposer = true
                        })
                    }
                    .padding(.top, 10)

                    if host.pendingCount > 0 {
                        HStack(spacing: 8) {
                            Text("待发队列：\(host.pendingCount) 个项目（对方上线后自动发送）")
                                .font(.system(size: 12.5))
                                .foregroundColor(palette.ink)
                            Spacer()
                            Button(action: { host.clearPendingQueue() }) {
                                Text("清空")
                                    .font(.system(size: 12.5, weight: .bold))
                                    .foregroundColor(palette.blue)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(palette.blue.opacity(palette.dark ? 0.16 : 0.08))
                        )
                        .padding(.top, 10)
                    }
                }

                // Pairing window button
                let pairingOpen = host.pairingRemaining > 0
                let pairPrimary = !hasPaired
                Button(action: { host.setPairing(!pairingOpen) }) {
                    Text(pairingOpen
                         ? "允许配对中（\(host.pairingRemaining)s）· 点击关闭"
                         : (hasPaired ? "允许新设备配对" : "允许新设备配对（120 秒）"))
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundColor((pairingOpen || pairPrimary) ? .white : palette.blue)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(
                            RoundedRectangle(cornerRadius: 14)
                                .fill(pairingOpen ? palette.orange : (pairPrimary ? palette.blue : palette.secondaryBg))
                        )
                }
                .buttonStyle(.plain)
                .padding(.top, 12)

                // Stop host button
                Button(action: { client.toggleHost() }) {
                    Text("关闭本机接收端")
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundColor(palette.danger)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(RoundedRectangle(cornerRadius: 14).fill(palette.cancelBg))
                }
                .buttonStyle(.plain)
                .padding(.top, 12)
            } else {
                Button(action: { client.toggleHost() }) {
                    Text("开启本机接收端")
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(RoundedRectangle(cornerRadius: 14).fill(palette.blue))
                }
                .buttonStyle(.plain)
                .padding(.top, 14)
            }
        }
    }

    // MARK: - Unpaired Card

    private var unpairedCard: some View {
        cardContainer {
            Text("连接电脑或手机")
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(palette.ink)

            Text("两台设备接入同一局域网，在对方 Mac 或开启「本机接收端」的手机上点击允许配对。")
                .font(.system(size: 14.5))
                .foregroundColor(palette.muted)
                .lineSpacing(3)
                .padding(.top, 8)

            TextField("留空自动查找，或输入对方 IP", text: $pairIPInput)
                .font(.system(size: 15.5, design: .monospaced))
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

            Button(action: startInitialPair) {
                Text(pairBusy ? "配对中…" : "查找并配对")
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(RoundedRectangle(cornerRadius: 14).fill(palette.blue))
                    .opacity(pairBusy ? 0.55 : 1)
            }
            .buttonStyle(.plain)
            .disabled(pairBusy)
            .padding(.top, 12)

            Text(pairStatus)
                .font(.system(size: 13.5))
                .foregroundColor(palette.muted)
                .padding(.top, 12)
        }
    }

    private func startInitialPair() {
        guard !pairBusy else { return }
        pairBusy = true
        client.pair(ipInput: pairIPInput, customName: "", onStatus: { text in
            pairStatus = text
        }, completion: { result in
            pairBusy = false
            switch result {
            case .success(let peer):
                pairIPInput = peer.ip
                pairStatus = "首次配对后，文件与文本将自动接收。"
            case .failure(let error):
                pairStatus = error.localizedDescription
            }
        })
    }

    // MARK: - Paired Main Card

    private var pairedMainCard: some View {
        let activeName = client.activeDevice?.name ?? "设备"
        let activeIP = client.activeDevice?.ip ?? ""
        let headlineText: String = {
            if client.online { return "\(activeName) 已连接" }
            if client.waitingForWiFi { return "等待 Wi-Fi · \(activeName)" }
            if client.serviceActive { return "正在连接 \(activeName)" }
            return "接收已暂停 · \(activeName)"
        }()
        let hintText: String = {
            if client.online { return "已配对  ·  \(activeIP)" }
            if client.waitingForWiFi { return "当前未连接 Wi-Fi，连上局域网后将自动重连" }
            if client.serviceActive { return "请保持对方设备运行，并接入同一局域网" }
            return "开启接收后，对方设备可直接发送文件与文本"
        }()

        return cardContainer {
            HStack(alignment: .center, spacing: 8) {
                Text(headlineText)
                    .font(.system(size: 20.5, weight: .bold))
                    .foregroundColor(palette.ink)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button(action: { showDevices = true }) {
                    Text(client.devices.count > 1 ? "切换设备 (\(client.devices.count))" : "多设备管理")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundColor(palette.blue)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 10).fill(palette.secondaryBg))
                }
                .buttonStyle(.plain)
            }

            Text(hintText)
                .font(.system(size: 13.5))
                .foregroundColor(palette.muted)
                .padding(.top, 6)

            // Primary send buttons (Files + Photos/Videos)
            HStack(spacing: 10) {
                Button(action: {
                    pickerTargetsHost = false
                    showDocPicker = true
                }) {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.fill")
                            .font(.system(size: 14, weight: .semibold))
                        Text("选文件发给对方")
                            .font(.system(size: 15, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(RoundedRectangle(cornerRadius: 14).fill(palette.blue))
                }
                .buttonStyle(.plain)

                Button(action: {
                    pickerTargetsHost = false
                    showMediaPicker = true
                }) {
                    HStack(spacing: 5) {
                        Image(systemName: "photo.on.rectangle")
                            .font(.system(size: 14, weight: .semibold))
                        Text("相册")
                            .font(.system(size: 15, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .frame(height: 50)
                    .background(RoundedRectangle(cornerRadius: 14).fill(palette.blue.opacity(0.88)))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 12)

            // Clipboard & text composer row
            HStack(spacing: 12) {
                compactSecondaryButton(title: "发剪贴板", action: { sendClipboard(toHost: false) })
                compactSecondaryButton(title: "发文本…", action: {
                    textComposerTargetsHost = false
                    showTextComposer = true
                })
            }
            .padding(.top, 10)

            // Pending queue banner
            if client.pendingCount > 0 {
                HStack(spacing: 8) {
                    Text("待发队列：\(client.pendingCount) 个项目（对方上线后自动发送）")
                        .font(.system(size: 12.5))
                        .foregroundColor(palette.ink)
                    Spacer()
                    Button(action: { client.clearPendingUploads() }) {
                        Text("清空")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(palette.blue)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(palette.blue.opacity(palette.dark ? 0.16 : 0.08))
                )
                .padding(.top, 10)
            }

            secondaryActionButton(
                title: client.serviceActive ? "暂停接收" : "开启接收",
                action: { client.toggleService() }
            )
            .padding(.top, 12)

            if !client.online {
                Button(action: { showUpdateIP = true }) {
                    Text("更新设备地址")
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundColor(palette.blue)
                        .padding(.top, 12)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - History Card

    private var historyCard: some View {
        let items = client.history
        let visibleLimit = historyExpanded ? items.count : min(items.count, 15)
        let visibleItems = Array(items.prefix(visibleLimit))

        return cardContainer {
            HStack {
                Text("传输动态")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(palette.ink)
                Spacer()
                if !items.isEmpty {
                    Button(action: { showClearConfirm = true }) {
                        Text("清空")
                            .font(.system(size: 13))
                            .foregroundColor(palette.muted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }

            if let up = client.sending {
                progressRow(up, accent: palette.blue, onCancel: { client.cancelSending() })
                    .padding(.top, 12)
            }
            if let down = client.receiving {
                progressRow(down, accent: palette.teal, onCancel: { client.cancelReceiving() })
                    .padding(.top, 12)
            }

            if items.isEmpty {
                if client.sending == nil && client.receiving == nil {
                    Text(client.lastStatus.isEmpty ? "暂无传输记录" : client.lastStatus)
                        .font(.system(size: 14.5))
                        .foregroundColor(palette.muted)
                        .padding(.top, 10)
                }
            } else {
                VStack(spacing: 8) {
                    ForEach(visibleItems) { item in
                        historyRow(item)
                    }
                }
                .padding(.top, 12)

                if items.count > 15 {
                    Button(action: { historyExpanded.toggle() }) {
                        Text(historyExpanded ? "收起列表" : "展开全部（还有 \(items.count - 15) 条）")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(palette.blue)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(palette.dark ? palette.rowBg : Color(hex: 0xF1F5FF))
                            )
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 10)
                }
            }

            secondaryActionButton(title: "打开接收目录", action: openReceiveFolder)
                .padding(.top, 12)
        }
    }

    private func progressRow(_ state: TransferSnapshot, accent: Color, onCancel: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text(state.title)
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundColor(accent)
                    .lineLimit(2)
                Spacer()
                if state.stage != .complete {
                    Button(action: onCancel) {
                        Text("取消")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(palette.danger)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                }
            }

            if state.percent >= 0 {
                ProgressView(value: Double(state.percent), total: 100)
                    .tint(accent)
            } else {
                ProgressView()
                    .progressViewStyle(LinearProgressViewStyle(tint: accent))
            }

            Text(state.detail)
                .font(.system(size: 12.5))
                .foregroundColor(palette.muted)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(accent.opacity(palette.dark ? 0.14 : 0.07))
        )
    }

    private func historyRow(_ item: HistoryRecord) -> some View {
        let dir = item.sending ? "↑" : "↓"
        let hasFile = item.fileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let actionHint = item.isText ? "点击复制" : (hasFile ? "点击打开 · 长按分享" : "已发送")

        return HStack(spacing: 11) {
            FileBadgeView(item: item, palette: palette)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.system(size: 14))
                    .foregroundColor(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text("\(item.displayTime)  ·  \(dir) \(item.meta)  ·  \(actionHint)")
                    .font(.system(size: 12))
                    .foregroundColor(palette.muted)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(palette.rowBg))
        .contentShape(Rectangle())
        .onTapGesture {
            if item.isText, let content = item.textContent {
                UIPasteboard.general.string = content
                client.showToast("已复制文本到剪贴板")
            } else if let url = item.fileURL, FileManager.default.fileExists(atPath: url.path) {
                previewTarget = IdentifiableURL(url: url)
            } else {
                client.showToast("已发送：\(item.title)")
            }
        }
        .onLongPressGesture {
            if let url = item.fileURL, FileManager.default.fileExists(atPath: url.path) {
                shareTarget = IdentifiableURL(url: url)
            } else if item.isText, let content = item.textContent {
                UIPasteboard.general.string = content
                client.showToast("已复制文本到剪贴板")
            }
        }
    }

    private var removeActiveLink: some View {
        HStack {
            Spacer()
            Button(action: {
                if let active = client.activeDevice { removeTarget = active }
            }) {
                Text(client.devices.count > 1 ? "移除当前设备" : "解除配对")
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundColor(palette.danger)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(.top, 4)
    }

    // MARK: - Helpers

    private func cardContainer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20)
                .fill(palette.card)
                .shadow(color: palette.dark ? .clear : Color.black.opacity(0.04), radius: 6, x: 0, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private func secondaryActionButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15.5, weight: .bold))
                .foregroundColor(palette.blue)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(RoundedRectangle(cornerRadius: 14).fill(palette.secondaryBg))
        }
        .buttonStyle(.plain)
    }

    private func compactSecondaryButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(palette.blue)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(RoundedRectangle(cornerRadius: 12).fill(palette.secondaryBg))
        }
        .buttonStyle(.plain)
    }

    private func sendClipboard(toHost: Bool) {
        let pinnedHostId = toHost ? host.activeId : nil
        guard let text = UIPasteboard.general.string,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            client.showToast("剪贴板里暂无文本")
            return
        }
        if toHost {
            host.sendText(text, targetPhoneId: pinnedHostId)
        } else {
            client.sendText(text)
        }
    }

    private func openReceiveFolder() {
        try? FileManager.default.createDirectory(at: client.receiveFolder, withIntermediateDirectories: true)
        let path = client.receiveFolder.path
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        if let filesURL = URL(string: "shareddocuments://\(encoded)"),
           UIApplication.shared.canOpenURL(filesURL) {
            UIApplication.shared.open(filesURL)
        } else {
            client.showToast("请在「文件」App 打开「我的 iPhone → MyShare」")
        }
    }
}
