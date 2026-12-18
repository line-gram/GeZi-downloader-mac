import AppKit
import GeZiCore
import GeZiProviders
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 1. AccountListSheet (unified single-tone, hairline dividers, active left primary bar)

public struct AccountListSheet: View {
    @ObservedObject var appState: AppState
    let panKind: PanKind
    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        let list = appState.accounts(for: panKind)
        let activeId = appState.activeAccount(for: panKind)?.id

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("\(panKind.displayName) · 账号列表")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
            }
            .padding(18)

            Divider().overlay(GeZiTheme.border)

            if list.isEmpty {
                VStack(spacing: 8) {
                    Text("尚未登录\(panKind.displayName)账号")
                        .font(.system(size: 13.5))
                        .foregroundStyle(GeZiTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(list) { acc in
                            AccountListRow(
                                account: acc,
                                isActive: acc.id == activeId,
                                onSelect: {
                                    appState.selectAccount(acc)
                                    dismiss()
                                },
                                onRenew: {
                                    Task { await appState.renewAccount(acc) }
                                },
                                onDelete: {
                                    appState.removeAccount(acc)
                                }
                            )
                            Divider().overlay(GeZiTheme.border)
                        }
                    }
                }
                .frame(maxHeight: 360)
            }
        }
        .frame(width: 480)
        .background(GeZiTheme.dialogBg)
    }
}

private struct AccountListRow: View {
    let account: PanAccount
    let isActive: Bool
    let onSelect: () -> Void
    let onRenew: () -> Void
    let onDelete: () -> Void
    @State private var isHover = false

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 2)
                .fill(isActive ? GeZiTheme.primary : Color.clear)
                .frame(width: 3, height: 34)

            AccountAvatarView(account: account, panKind: account.panKind, size: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(account.nickname.isEmpty ? "已登录用户" : account.nickname)
                    .font(.system(size: 13, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Text("\(account.panKind.displayName)\(account.accountId.isEmpty ? "" : " · ID \(account.accountId.prefix(10))")")
                    .font(.system(size: 11.5))
                    .foregroundStyle(GeZiTheme.textTertiary)
            }

            Spacer()

            HStack(spacing: 8) {
                if account.status == .needsRenew {
                    Button("续期", action: onRenew)
                        .buttonStyle(.plain)
                        .foregroundStyle(GeZiTheme.warning)
                }
                if !isActive {
                    Button("切换", action: onSelect)
                        .buttonStyle(.plain)
                        .foregroundStyle(isHover ? GeZiTheme.textPrimary : GeZiTheme.textSecondary)
                } else {
                    Text("使用中")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(GeZiTheme.primary)
                }
                Button("移除", action: onDelete)
                    .buttonStyle(.plain)
                    .foregroundStyle(isHover ? GeZiTheme.danger : GeZiTheme.textTertiary)
            }
            .font(.system(size: 12))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .onHover { isHover = $0 }
    }
}

// MARK: - 2. QrLoginSheet (Quark native QR Login)

public struct QrLoginSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var qrImage: NSImage?
    @State private var statusText = "正在获取二维码…"
    @State private var isExpired = false
    @State private var pollTask: Task<Void, Never>?

    public var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text("夸克网盘 · 扫码登录")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
            }

            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.white)
                    .frame(width: 210, height: 210)
                if let qrImage {
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 186, height: 186)
                        .opacity(isExpired ? 0.25 : 1.0)
                } else {
                    ProgressView()
                }
                if isExpired {
                    Button("刷新二维码") {
                        startQrSession()
                    }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
                }
            }

            Text(statusText)
                .font(.system(size: 12.5))
                .foregroundStyle(isExpired ? GeZiTheme.warning : GeZiTheme.textSecondary)
                .multilineTextAlignment(.center)

            Text("打开手机「夸克」App 扫一扫确认登录")
                .font(.system(size: 11.5))
                .foregroundStyle(GeZiTheme.textTertiary)
        }
        .padding(22)
        .frame(width: 360)
        .background(GeZiTheme.dialogBg)
        .onAppear { startQrSession() }
        .onDisappear { pollTask?.cancel() }
    }

    private func startQrSession() {
        pollTask?.cancel()
        isExpired = false
        qrImage = nil
        statusText = "正在生成登录二维码…"

        pollTask = Task {
            do {
                let info = try await QuarkQrLoginService.fetchQrCode()
                if let cg = QrCodec.generateQRImage(from: info.qrUrl, scale: 8) {
                    qrImage = NSImage(cgImage: cg, size: NSSize(width: 186, height: 186))
                }
                statusText = "等待手机夸克扫码…"

                let deadline = Date().addingTimeInterval(180)
                while Date() < deadline {
                    try Task.checkCancellation()
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    let poll = try await QuarkQrLoginService.pollOnce(token: info.token)
                    switch poll.stage {
                    case .waitingScan:
                        statusText = "等待手机夸克扫码…"
                    case .scannedWaitConfirm:
                        statusText = "已扫码，请在手机上点「确认登录」"
                    case .expired:
                        isExpired = true
                        statusText = "二维码已过期，请点击刷新"
                        return
                    case .gotTicket:
                        if let ticket = poll.ticket {
                            statusText = "已确认，正在换取登录凭证…"
                            let cookie = try await QuarkQrLoginService.exchangeTicket(ticket: ticket)
                            let ok = await appState.saveOrUpdateCredential(panKind: .quark, credential: cookie)
                            if ok {
                                dismiss()
                            } else {
                                statusText = "换取登录态后校验失败，请重试"
                            }
                            return
                        }
                    }
                }
                isExpired = true
                statusText = "扫码超时，请刷新重试"
            } catch is CancellationError {
                return
            } catch {
                statusText = error.localizedDescription
                isExpired = true
            }
        }
    }
}

// MARK: - 3. ScanQrSheet (420x440, dashed drop zone, Cmd+V paste, choose image, Vision decode)

public struct ScanQrSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var loadedImage: NSImage?
    @State private var isDropHover = false
    @State private var errorHint: String?

    public var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text("识别二维码")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
            }

            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(isDropHover ? GeZiTheme.primaryLight : GeZiTheme.surfaceSunken)
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        isDropHover ? GeZiTheme.primary : GeZiTheme.borderStrong,
                        style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])
                    )

                if let loadedImage {
                    Image(nsImage: loadedImage)
                        .resizable()
                        .scaledToFit()
                        .padding(14)
                } else {
                    Text("拖拽二维码图片到这里，或按 ⌘V 粘贴截图")
                        .font(.system(size: 12.5))
                        .foregroundStyle(GeZiTheme.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onDrop(of: [.fileURL, .image], isTargeted: $isDropHover) { providers in
                handleImageDrop(providers)
            }

            if let errorHint {
                Text(errorHint)
                    .font(.system(size: 11.5))
                    .foregroundStyle(GeZiTheme.danger)
            }

            HStack {
                Button("粘贴剪贴板图片") {
                    pasteFromClipboard()
                }
                .buttonStyle(ToolbarSecondaryButtonStyle())

                Spacer()

                Button("选择图片…") {
                    chooseImageFile()
                }
                .buttonStyle(ToolbarSecondaryButtonStyle())

                Button("识别") {
                    recognizeImage()
                }
                .buttonStyle(.borderedProminent)
                .tint(GeZiTheme.primary)
                .disabled(loadedImage == nil)
            }
        }
        .padding(20)
        .frame(width: 420, height: 440)
        .background(GeZiTheme.dialogBg)
        .onPasteCommand(of: [.image, .fileURL]) { providers in
            _ = handleImageDrop(providers)
        }
    }

    private func pasteFromClipboard() {
        let pb = NSPasteboard.general
        if let img = NSImage(pasteboard: pb) {
            loadedImage = img
            errorHint = nil
        } else {
            errorHint = "剪贴板里没有图片"
        }
    }

    private func chooseImageFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url, let img = NSImage(contentsOf: url) {
            loadedImage = img
            errorHint = nil
        }
    }

    private func handleImageDrop(_ providers: [NSItemProvider]) -> Bool {
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    if let d = item as? Data, let url = URL(dataRepresentation: d, relativeTo: nil), let img = NSImage(contentsOf: url) {
                        Task { @MainActor in loadedImage = img; errorHint = nil }
                    }
                }
                return true
            }
            if p.canLoadObject(ofClass: NSImage.self) {
                p.loadObject(ofClass: NSImage.self) { obj, _ in
                    if let img = obj as? NSImage {
                        Task { @MainActor in loadedImage = img; errorHint = nil }
                    }
                }
                return true
            }
        }
        return false
    }

    private func recognizeImage() {
        guard let loadedImage,
              let cgImage = loadedImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            errorHint = "无法读取图片像素"
            return
        }
        do {
            let results = try QrCodec.decodeQR(from: cgImage)
            if let first = results.first {
                appState.shareUrlInput = first
                dismiss()
                Task { await appState.parseShareLink() }
            }
        } catch {
            errorHint = error.localizedDescription
        }
    }
}

// MARK: - 4. DirectLinkSheet (read-only numbered list, bare URL copy)

public struct DirectLinkSheet: View {
    public let links: [DownloadLink]
    public let onCopy: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var format: LinkExportFormat = .plain

    public var body: some View {
        let exported = LinkExporter.export(links, format: format)

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("获取直链 (\(links.count) 个文件)")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
            }

            // Read-only numbered list (non-selectable text)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(links.enumerated()), id: \.offset) { idx, link in
                        HStack {
                            Text("\(idx + 1).")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(GeZiTheme.textTertiary)
                                .frame(width: 26, alignment: .trailing)
                            Text(link.outputPath)
                                .font(.system(size: 12.5))
                                .foregroundStyle(GeZiTheme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(DownloadSizing.formatBytes(link.size))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(GeZiTheme.textTertiary)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
            .padding(10)
            .frame(height: 110)
            .background(RoundedRectangle(cornerRadius: 8).fill(GeZiTheme.surfaceSunken))

            Picker("", selection: $format) {
                ForEach(LinkExportFormat.allCases, id: \.self) { fmt in
                    Text(fmt.displayName).tag(fmt)
                }
            }
            .pickerStyle(.segmented)

            ScrollView {
                Text(exported)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(GeZiTheme.textSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(height: 120)
            .background(RoundedRectangle(cornerRadius: 8).fill(GeZiTheme.surface))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(GeZiTheme.border, lineWidth: 1))

            HStack {
                Text("直链含签名与有效期，请尽快下载；aria2c / curl 已自动附带 Cookie 与 Referer。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(GeZiTheme.textTertiary)
                Spacer()
                Button("复制") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(exported, forType: .string)
                    onCopy("已复制\(format.displayName)")
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(GeZiTheme.primary)
            }
        }
        .padding(20)
        .frame(width: 600)
        .background(GeZiTheme.dialogBg)
    }
}

// MARK: - 5. ResumeBatchSheet (520 width, content-sized, single-line rows)

public struct ResumeBatchSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("未完成的下载 (\(appState.pendingResumes.count))")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(GeZiTheme.textPrimary)

            VStack(spacing: 0) {
                ForEach(Array(appState.pendingResumes.prefix(12).enumerated()), id: \.element.id) { idx, item in
                    if idx > 0 { Divider().overlay(GeZiTheme.border) }
                    HStack {
                        Text(item.filename)
                            .font(.system(size: 12.5))
                            .foregroundStyle(GeZiTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text("\(DownloadSizing.formatBytes(item.downloadedBytes)) / \(DownloadSizing.formatBytes(item.totalBytes))")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(GeZiTheme.textTertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(GeZiTheme.surface)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(GeZiTheme.border, lineWidth: 1))
            )

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
                Button("全部续传") {
                    appState.resumePendingBatch(appState.pendingResumes)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(GeZiTheme.primary)
            }
        }
        .padding(20)
        .frame(width: 520)
        .background(GeZiTheme.dialogBg)
    }
}

// MARK: - 6. DownloadHistorySheet (46px rows, hover inline locate, right-aligned delete)

public struct DownloadHistorySheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("下载历史 (\(appState.history.count))")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
            }
            .padding(18)

            Divider().overlay(GeZiTheme.border)

            if appState.history.isEmpty {
                Text("暂无已完成下载记录")
                    .font(.system(size: 13))
                    .foregroundStyle(GeZiTheme.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(appState.history) { item in
                            DownloadHistoryRow(item: item) {
                                appState.deleteHistoryEntry(item)
                            }
                            Divider().overlay(GeZiTheme.border)
                        }
                    }
                }
                .frame(height: 360)
            }
        }
        .frame(width: 560)
        .background(GeZiTheme.dialogBg)
    }
}

private struct DownloadHistoryRow: View {
    let item: HistoryEntry
    let onDelete: () -> Void
    @State private var isHover = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.filename)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(GeZiTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(item.panKind.displayName) · \(DownloadSizing.formatBytes(item.totalBytes))")
                    .font(.system(size: 11.5))
                    .foregroundStyle(GeZiTheme.textTertiary)
            }
            Spacer()
            if isHover {
                Button("定位") {
                    let url = URL(fileURLWithPath: item.destinationPath)
                    if FileManager.default.fileExists(atPath: url.path) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } else {
                        NSWorkspace.shared.open(url.deletingLastPathComponent())
                    }
                }
                .buttonStyle(ToolbarSecondaryButtonStyle())
            }
            Button("删除记录", action: onDelete)
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(isHover ? GeZiTheme.danger : GeZiTheme.textTertiary)
        }
        .padding(.horizontal, 18)
        .frame(height: 46)
        .background(isHover ? GeZiTheme.surfaceAlt : Color.clear)
        .onHover { isHover = $0 }
    }
}

// MARK: - 7. FavoritesSheet & ShareHistorySheet

public struct FavoritesSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("收藏夹")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
            }
            .padding(18)
            Divider().overlay(GeZiTheme.border)

            if appState.favorites.isEmpty {
                Text("暂无收藏链接")
                    .font(.system(size: 13))
                    .foregroundStyle(GeZiTheme.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(appState.favorites) { fav in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(fav.title)
                                        .font(.system(size: 13, weight: fav.isPinned ? .semibold : .regular))
                                        .foregroundStyle(GeZiTheme.textPrimary)
                                        .lineLimit(1)
                                    Text(fav.shareUrl)
                                        .font(.system(size: 11))
                                        .foregroundStyle(GeZiTheme.textTertiary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button(fav.isPinned ? "取消置顶" : "置顶") {
                                    appState.toggleFavoritePin(fav)
                                }
                                .buttonStyle(ToolbarSecondaryButtonStyle())

                                Button("删除") {
                                    appState.deleteFavorite(fav)
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 12))
                                .foregroundStyle(GeZiTheme.danger)
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                appState.shareUrlInput = fav.shareUrl
                                appState.passcodeInput = fav.passcode
                                dismiss()
                                Task { await appState.parseShareLink() }
                            }
                            Divider().overlay(GeZiTheme.border)
                        }
                    }
                }
                .frame(height: 320)
            }
        }
        .frame(width: 540)
        .background(GeZiTheme.dialogBg)
    }
}

public struct ShareHistorySheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("解析历史")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Spacer()
                Button("清空") { appState.clearShareHistory() }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
                Button("关闭") { dismiss() }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
            }
            .padding(18)
            Divider().overlay(GeZiTheme.border)

            if appState.shareHistory.isEmpty {
                Text("暂无解析历史")
                    .font(.system(size: 13))
                    .foregroundStyle(GeZiTheme.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(appState.shareHistory) { item in
                            HStack(spacing: 10) {
                                Text(item.panKind.shortName)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(GeZiTheme.panAccentColor(item.panKind))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(GeZiTheme.panAccentColor(item.panKind).opacity(0.12)))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.system(size: 13))
                                        .foregroundStyle(GeZiTheme.textPrimary)
                                        .lineLimit(1)
                                    Text(item.shareUrl)
                                        .font(.system(size: 11))
                                        .foregroundStyle(GeZiTheme.textTertiary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button("删除") {
                                    appState.deleteShareHistory(item)
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 12))
                                .foregroundStyle(GeZiTheme.textTertiary)
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                appState.shareUrlInput = item.shareUrl
                                appState.passcodeInput = item.passcode
                                dismiss()
                                Task { await appState.parseShareLink() }
                            }
                            Divider().overlay(GeZiTheme.border)
                        }
                    }
                }
                .frame(height: 340)
            }
        }
        .frame(width: 560)
        .background(GeZiTheme.dialogBg)
    }
}

// MARK: - 8. ConnectionWheelSheet

public struct ConnectionWheelSheet: View {
    @ObservedObject var appState: AppState
    let panKind: PanKind
    @Environment(\.dismiss) private var dismiss

    @State private var selectedValue: Int = 64

    public var body: some View {
        let presets = SpeedTier.visiblePresets(tier: appState.settings.speedTier)

        VStack(spacing: 16) {
            HStack {
                Text("\(panKind.displayName) · 单文件并发连接数")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
            }

            HorizontalWheelPicker(items: presets, selection: $selectedValue)
                .padding(.vertical, 6)

            Text("左右拖动、点击或使用 ← / → 方向键调整（当前档位上限 \(SpeedTier.ceiling(for: appState.settings.speedTier))）")
                .font(.system(size: 11.5))
                .foregroundStyle(GeZiTheme.textTertiary)

            HStack {
                Button("恢复推荐 (\(PanConnBudget.recommendedDefault(for: panKind)))") {
                    selectedValue = SpeedTier.clamp(PanConnBudget.recommendedDefault(for: panKind), tier: appState.settings.speedTier)
                }
                .buttonStyle(ToolbarSecondaryButtonStyle())
                Spacer()
                Button("确定") {
                    appState.settings.panConnections[panKind.rawValue] = selectedValue
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(GeZiTheme.primary)
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(GeZiTheme.dialogBg)
        .onAppear {
            selectedValue = appState.settings.connectionCount(for: panKind)
        }
    }
}

// MARK: - 9. ManualLoginSheet

public struct ManualLoginSheet: View {
    @ObservedObject var appState: AppState
    let panKind: PanKind
    @Environment(\.dismiss) private var dismiss

    @State private var inputText = ""
    @State private var isVerifying = false

    private var promptHint: String {
        switch panKind {
        case .quark: return "粘贴 pan.quark.cn 完整 Cookie 串（需包含 __pus 与 __puus）"
        case .uc: return "粘贴 drive.uc.cn 完整 Cookie 串（需包含 __pus 与 __puus）"
        case .aliyun: return "粘贴阿里云盘 refresh_token（或包含 refresh_token 的 JSON）"
        case .xunlei: return "粘贴迅雷 pan_token（access_token）或完整凭据 JSON"
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("\(panKind.displayName) · 手动导入凭据")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
            }

            Text(promptHint)
                .font(.system(size: 12))
                .foregroundStyle(GeZiTheme.textSecondary)

            TextEditor(text: $inputText)
                .font(.system(size: 12, design: .monospaced))
                .frame(height: 120)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(GeZiTheme.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(GeZiTheme.border, lineWidth: 1))

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
                Button {
                    isVerifying = true
                    Task {
                        let ok = await appState.saveOrUpdateCredential(panKind: panKind, credential: inputText)
                        isVerifying = false
                        if ok { dismiss() }
                    }
                } label: {
                    HStack(spacing: 5) {
                        if isVerifying { ProgressView().controlSize(.small) }
                        Text("验证并登录")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(GeZiTheme.primary)
                .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isVerifying)
            }
        }
        .padding(20)
        .frame(width: 500)
        .background(GeZiTheme.dialogBg)
    }
}

// MARK: - 10. ClosePromptSheet

public struct ClosePromptSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var rememberChoice = false

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("关闭主窗口")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(GeZiTheme.textPrimary)

            Text("当前有下载任务正在运行或排队，要最小化到顶部菜单栏继续下载，还是直接退出程序？")
                .font(.system(size: 12.5))
                .foregroundStyle(GeZiTheme.textSecondary)

            Toggle("记住我的选择（可在「设置 → 窗口与后台」修改）", isOn: $rememberChoice)
                .font(.system(size: 12))
                .foregroundStyle(GeZiTheme.textSecondary)

            HStack {
                Spacer()
                Button("直接退出") {
                    if rememberChoice { appState.settings.closeBehavior = .quit }
                    dismiss()
                    NSApp.terminate(nil)
                }
                .buttonStyle(ToolbarSecondaryButtonStyle())

                Button("最小化到菜单栏") {
                    if rememberChoice { appState.settings.closeBehavior = .minimizeToMenuBar }
                    dismiss()
                    NSApp.windows.first(where: { $0.title == "鸽子下载" || $0.isVisible })?.orderOut(nil)
                }
                .buttonStyle(.borderedProminent)
                .tint(GeZiTheme.primary)
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(GeZiTheme.dialogBg)
    }
}
