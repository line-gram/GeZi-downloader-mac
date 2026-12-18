import AppKit
import GeZiCore
import SwiftUI

public struct DownloadPageView: View {
    @ObservedObject var appState: AppState
    @State private var renamingEntry: PanFileEntry?
    @State private var renameText = ""

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            inputOrDriveBar
            toolbarRow
            breadcrumbRow
            Divider().overlay(GeZiTheme.border)
            fileListSection
            Divider().overlay(GeZiTheme.border)
            bottomActionBar
        }
        .background(GeZiTheme.appBg)
        .alert("重命名", isPresented: Binding(
            get: { renamingEntry != nil },
            set: { if !$0 { renamingEntry = nil } }
        )) {
            TextField("新文件名", text: $renameText)
            Button("取消", role: .cancel) { renamingEntry = nil }
            Button("确定") {
                if let entry = renamingEntry {
                    let targetName = renameText
                    renamingEntry = nil
                    Task { await appState.renameCloudFile(entry: entry, newName: targetName) }
                }
            }
        }
    }

    private var headerSection: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text("下载")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Text("粘贴分享链接解析，或先登录后在「我的网盘」里选择文件")
                    .font(.system(size: 12))
                    .foregroundStyle(GeZiTheme.textSecondary)
            }
            Spacer()
            HStack(spacing: 2) {
                ForEach(BrowseSourceMode.allCases, id: \.self) { mode in
                    let active = appState.browseMode == mode
                    Button {
                        appState.browseMode = mode
                        if mode == .myDrive {
                            Task { await appState.loadMyDriveRoot() }
                        }
                    } label: {
                        Text(mode.rawValue)
                            .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? GeZiTheme.textPrimary : GeZiTheme.textSecondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(active ? GeZiTheme.surface : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(GeZiTheme.surfaceSunken)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(GeZiTheme.border, lineWidth: 1))
            )
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var inputOrDriveBar: some View {
        if appState.browseMode == .share {
            HStack(spacing: 8) {
                TextField("粘贴分享链接（支持夸克 / UC / 阿里云盘 / 迅雷云盘）…", text: $appState.shareUrlInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(GeZiTheme.surface)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(GeZiTheme.border, lineWidth: 1))
                    )
                    .onSubmit {
                        Task { await appState.parseShareLink() }
                    }

                Button {
                    appState.showScanQrSheet = true
                } label: {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.system(size: 14))
                        .foregroundStyle(GeZiTheme.textSecondary)
                        .frame(width: 34, height: 34)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(GeZiTheme.surface)
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(GeZiTheme.border, lineWidth: 1))
                        )
                }
                .buttonStyle(.plain)
                .help("识别二维码图片转成分享链接")

                TextField("提取码", text: $appState.passcodeInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .frame(width: 84)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(GeZiTheme.surface)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(GeZiTheme.border, lineWidth: 1))
                    )
                    .onSubmit {
                        Task { await appState.parseShareLink() }
                    }

                Button {
                    Task { await appState.parseShareLink() }
                } label: {
                    HStack(spacing: 5) {
                        if appState.isBusyParsing {
                            ProgressView().controlSize(.small)
                        }
                        Text("解析")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(GeZiTheme.solidBtnFg)
                    .padding(.horizontal, 16)
                    .frame(height: 34)
                    .background(RoundedRectangle(cornerRadius: 8).fill(GeZiTheme.solidBtnBg))
                }
                .buttonStyle(.plain)
                .disabled(appState.isBusyParsing)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 10)
        } else {
            HStack(spacing: 8) {
                ForEach(PanKind.allCases) { pan in
                    let selected = appState.activePan == pan
                    let acc = appState.activeAccount(for: pan)
                    Button {
                        appState.activePan = pan
                        Task { await appState.loadMyDriveRoot() }
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(acc?.status == .loggedIn ? GeZiTheme.success : GeZiTheme.textTertiary.opacity(0.4))
                                .frame(width: 7, height: 7)
                            Text(pan.displayName)
                                .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? GeZiTheme.primary : GeZiTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(selected ? GeZiTheme.primaryLight : GeZiTheme.surface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(selected ? GeZiTheme.primary.opacity(0.5) : GeZiTheme.border, lineWidth: 1)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 10)
        }
    }

    private var toolbarRow: some View {
        HStack(spacing: 8) {
            if appState.browseMode == .share {
                smallToolbarButton(icon: "star", title: "收藏") {
                    appState.addFavoriteCurrentShare()
                }
                smallToolbarButton(icon: "star.fill", title: "收藏夹") {
                    appState.showFavoritesSheet = true
                }
            }
            smallToolbarButton(icon: "arrow.up", title: "上级", disabled: appState.breadcrumbs.count <= 1) {
                Task { await appState.navigateUp() }
            }
            smallToolbarButton(icon: "arrow.clockwise", title: "刷新") {
                Task { await appState.refreshCurrentDirectory() }
            }

            Spacer()

            if appState.browseMode == .share {
                smallToolbarButton(icon: "clock.arrow.circlepath", title: "解析历史") {
                    appState.showShareHistorySheet = true
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 8)
    }

    private var breadcrumbRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(appState.breadcrumbs.enumerated()), id: \.offset) { idx, crumb in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10))
                            .foregroundStyle(GeZiTheme.textTertiary)
                    }
                    Button {
                        Task { await appState.navigateToBreadcrumb(index: idx) }
                    } label: {
                        Text(crumb.name)
                            .font(.system(size: 12, weight: idx == appState.breadcrumbs.count - 1 ? .semibold : .regular))
                            .foregroundStyle(idx == appState.breadcrumbs.count - 1 ? GeZiTheme.textPrimary : GeZiTheme.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 4).fill(GeZiTheme.surfaceSunken))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 22)
        }
        .padding(.bottom, 8)
    }

    private var fileListSection: some View {
        Group {
            if appState.isBusyParsing && appState.currentEntries.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在加载…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(GeZiTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(GeZiTheme.surface)
            } else if appState.currentEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 30))
                        .foregroundStyle(GeZiTheme.textTertiary)
                    Text("还没有内容")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(GeZiTheme.textSecondary)
                    Text("粘贴分享链接解析，或切到「我的网盘」选择文件")
                        .font(.system(size: 12))
                        .foregroundStyle(GeZiTheme.textTertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(GeZiTheme.surface)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(appState.currentEntries.enumerated()), id: \.element.id) { idx, entry in
                            fileRow(index: idx, entry: entry)
                            Divider().overlay(GeZiTheme.border.opacity(0.6))
                        }
                    }
                }
                .background(GeZiTheme.surface)
            }
        }
    }

    private func fileRow(index: Int, entry: PanFileEntry) -> some View {
        let isSelected = appState.selectedEntryIds.contains(entry.id)
        let supportsNoSave = appState.activePan.capabilities.supportsNoSave

        return HStack(spacing: 10) {
            Image(systemName: entry.isDir ? "folder.fill" : fileIconName(for: entry.name))
                .font(.system(size: 16))
                .foregroundStyle(entry.isDir ? GeZiTheme.warning : GeZiTheme.primary)
                .frame(width: 22)

            Text(entry.name)
                .font(.system(size: 13))
                .foregroundStyle(GeZiTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            if entry.directUrl != nil {
                Text("直链")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(GeZiTheme.success)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(GeZiTheme.success.opacity(0.12)))
            }

            Text(entry.isDir ? "文件夹" : DownloadSizing.formatBytes(entry.size))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(GeZiTheme.textTertiary)
                .frame(width: 86, alignment: .trailing)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 9)
        .background(isSelected ? GeZiTheme.primaryLight : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if entry.isDir {
                Task { await appState.openDirectory(fid: entry.fid, name: entry.name) }
            } else {
                Task { await appState.enqueueDownload(entries: [entry], noSave: supportsNoSave && appState.browseMode == .share) }
            }
        }
        .onTapGesture {
            let flags = NSEvent.modifierFlags
            appState.handleRowClick(
                index: index,
                extendShift: flags.contains(.shift),
                toggleCommand: flags.contains(.command)
            )
        }
        .contextMenu {
            let targets = isSelected ? appState.selectedEntries : [entry]
            if entry.isDir {
                Button("打开文件夹") {
                    Task { await appState.openDirectory(fid: entry.fid, name: entry.name) }
                }
            }
            Button("下载文件") {
                Task { await appState.enqueueDownload(entries: targets, noSave: false) }
            }
            if appState.browseMode == .share && (supportsNoSave || entry.directUrl != nil) {
                Button("免转存下载") {
                    Task { await appState.enqueueDownload(entries: targets, noSave: true) }
                }
            }
            Button("获取直链") {
                Task { await appState.fetchDirectLinksOnly(entries: targets) }
            }
            if appState.browseMode == .share {
                Button("收藏当前链接") {
                    appState.addFavoriteCurrentShare()
                }
            }
            if appState.browseMode == .myDrive {
                Divider()
                if targets.count == 1 {
                    Button("重命名") {
                        renameText = entry.name
                        renamingEntry = entry
                    }
                }
                Button("删除文件", role: .destructive) {
                    if !isSelected { appState.selectedEntryIds = [entry.id] }
                    Task { await appState.deleteSelectedCloudFiles() }
                }
            }
        }
    }

    private var bottomActionBar: some View {
        HStack(spacing: 10) {
            let selected = appState.selectedEntries
            Text(selected.isEmpty ? "共 \(appState.currentEntries.count) 项" : "已选 \(selected.count) / \(appState.currentEntries.count) 项")
                .font(.system(size: 12))
                .foregroundStyle(GeZiTheme.textSecondary)

            Spacer()

            Button {
                let targets = selected.isEmpty ? appState.currentEntries : selected
                Task { await appState.fetchDirectLinksOnly(entries: targets) }
            } label: {
                Label("获取直链", systemImage: "link")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(GeZiTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(GeZiTheme.surface)
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(GeZiTheme.border, lineWidth: 1))
                    )
            }
            .buttonStyle(.plain)
            .disabled(appState.currentEntries.isEmpty || appState.isBusyParsing)

            Button {
                let preferNoSave = appState.browseMode == .share && appState.activePan.capabilities.supportsNoSave && appState.activeAccount(for: appState.activePan) == nil
                Task { await appState.enqueueDownload(entries: appState.currentEntries, noSave: preferNoSave) }
            } label: {
                Label("下载全部", systemImage: "arrow.down.to.line")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(GeZiTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(GeZiTheme.surface)
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(GeZiTheme.border, lineWidth: 1))
                    )
            }
            .buttonStyle(.plain)
            .disabled(appState.currentEntries.isEmpty || appState.isBusyParsing)

            Button {
                let preferNoSave = appState.browseMode == .share && appState.activePan.capabilities.supportsNoSave && appState.activeAccount(for: appState.activePan) == nil
                Task { await appState.enqueueDownload(entries: selected, noSave: preferNoSave) }
            } label: {
                Label("下载选中", systemImage: "arrow.down.circle.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(GeZiTheme.solidBtnFg)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 7).fill(GeZiTheme.solidBtnBg))
            }
            .buttonStyle(.plain)
            .disabled(selected.isEmpty || appState.isBusyParsing)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
        .background(GeZiTheme.surface)
    }

    private func smallToolbarButton(icon: String, title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11.5))
                Text(title)
                    .font(.system(size: 12))
            }
            .foregroundStyle(disabled ? GeZiTheme.textTertiary : GeZiTheme.textSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(GeZiTheme.surface)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(GeZiTheme.border, lineWidth: 1))
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func fileIconName(for name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4", "mkv", "mov", "avi", "flv", "ts": return "film"
        case "mp3", "flac", "wav", "aac", "m4a": return "music.note"
        case "zip", "rar", "7z", "tar", "gz", "dmg", "pkg": return "archivebox"
        case "jpg", "jpeg", "png", "gif", "webp", "heic": return "photo"
        case "pdf", "doc", "docx", "txt", "md": return "doc.text"
        default: return "doc"
        }
    }
}
