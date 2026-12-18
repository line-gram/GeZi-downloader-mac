import AppKit
import GeZiCore
import SwiftUI

public struct SettingsPageView: View {
    @ObservedObject var appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    private let hddCapOptions = [8, 16, 32, 64, 96, 128, 192, 256, 512, 1024]
    private let speedLimitOptions: [(label: String, bytes: Int64)] = [
        ("不限速（吃满宽带）", 0),
        ("1 MB/s — 只占一小部分", 1 * 1024 * 1024),
        ("2 MB/s — 轻度占用", 2 * 1024 * 1024),
        ("5 MB/s — 家用推荐", 5 * 1024 * 1024),
        ("10 MB/s — 较快", 10 * 1024 * 1024),
        ("20 MB/s — 高速", 20 * 1024 * 1024),
        ("50 MB/s — 极速", 50 * 1024 * 1024)
    ]

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("设置")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(GeZiTheme.textPrimary)
                    Text("所有改动即时生效，无需保存")
                        .font(.system(size: 12))
                        .foregroundStyle(GeZiTheme.textSecondary)
                }

                networkAndDownloadCard
                linkPoolCard
                playerCard
                storageCard
                appearanceCard
                windowAndBackgroundCard
            }
            .padding(22)
        }
        .background(GeZiTheme.appBg)
    }

    // MARK: - Cards

    private var networkAndDownloadCard: some View {
        settingsCard(title: "网络与下载") {
            VStack(alignment: .leading, spacing: 14) {
                // Speed tier 3-segment slider
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("速度档位")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(GeZiTheme.textPrimary)
                        Spacer()
                        HStack(spacing: 3) {
                            ForEach([SpeedTier.standard, SpeedTier.boost, SpeedTier.overload], id: \.self) { tier in
                                let active = appState.settings.speedTier == tier
                                Button {
                                    appState.settings.speedTier = tier
                                } label: {
                                    Text(SpeedTier.name(for: tier))
                                        .font(.system(size: 12, weight: active ? .semibold : .regular))
                                        .foregroundStyle(tierBadgeColor(tier: tier, active: active))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 5)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6)
                                                .fill(active ? tierThumbColor(tier) : Color.clear)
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
                    Text(SpeedTier.hint(for: appState.settings.speedTier))
                        .font(.system(size: 11.5))
                        .foregroundStyle(GeZiTheme.textTertiary)
                }

                Divider().overlay(GeZiTheme.border)

                // Per-pan connections
                VStack(alignment: .leading, spacing: 8) {
                    Text("单文件并发连接数（点击可调滚轮选择器）")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(GeZiTheme.textPrimary)

                    HStack(spacing: 8) {
                        ForEach(PanKind.allCases) { pan in
                            let current = appState.settings.connectionCount(for: pan)
                            Button {
                                appState.connectionWheelSheetPan = pan
                            } label: {
                                HStack {
                                    Text(pan.shortName)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(GeZiTheme.textSecondary)
                                    Spacer()
                                    Text("\(current)")
                                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                                        .foregroundStyle(GeZiTheme.primary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(
                                    RoundedRectangle(cornerRadius: 7)
                                        .fill(GeZiTheme.surfaceAlt)
                                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(GeZiTheme.border, lineWidth: 1))
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                HStack {
                    Text("同时下载任务数")
                        .font(.system(size: 13))
                        .foregroundStyle(GeZiTheme.textPrimary)
                    Spacer()
                    Picker("", selection: $appState.settings.concurrentTasks) {
                        Text("1 — 机械盘推荐，只跑一个最稳").tag(1)
                        Text("2 — 两个并行").tag(2)
                        Text("3 — 固态盘推荐，均衡").tag(3)
                    }
                    .labelsHidden()
                    .frame(width: 240)
                }

                Divider().overlay(GeZiTheme.border)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("机械盘连接上限")
                            .font(.system(size: 13))
                            .foregroundStyle(GeZiTheme.textPrimary)
                        Text("当前下载目录介质：\(appState.detectedMediaKind.displayName)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(appState.detectedMediaKind == .hdd ? GeZiTheme.warning : GeZiTheme.textTertiary)
                    }
                    Spacer()
                    Picker("", selection: $appState.settings.hddConnectionCap) {
                        ForEach(hddCapOptions, id: \.self) { cap in
                            Text(cap == 32 ? "32 — 机械盘推荐，寻道最少" : "\(cap)").tag(cap)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                }

                Divider().overlay(GeZiTheme.border)

                HStack {
                    Text("全局限速")
                        .font(.system(size: 13))
                        .foregroundStyle(GeZiTheme.textPrimary)
                    Spacer()
                    Picker("", selection: $appState.settings.globalSpeedLimitBytesPerSec) {
                        ForEach(speedLimitOptions, id: \.bytes) { opt in
                            Text(opt.label).tag(opt.bytes)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                }

                Toggle("跟随 macOS 系统代理", isOn: $appState.settings.followSystemProxy)
                    .font(.system(size: 13))
                    .foregroundStyle(GeZiTheme.textPrimary)
            }
        }
    }

    private var linkPoolCard: some View {
        settingsCard(title: "链接池换链加速下载") {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("开启多链分流提速", isOn: $appState.settings.enableLinkPool)
                    .font(.system(size: 13))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Text("多链分流提速，但会多打取链接口，可能触发风控。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(GeZiTheme.textTertiary)
            }
        }
    }

    private var playerCard: some View {
        settingsCard(title: "播放器 · 边下边播") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    HStack(spacing: 8) {
                        playerBadge(name: "VLC", detected: appState.playerInfo.hasVlc)
                        playerBadge(name: "IINA", detected: appState.playerInfo.hasIina)
                    }
                    Spacer()
                    Picker("", selection: $appState.settings.playerPreference) {
                        ForEach(PlayerPreference.allCases, id: \.self) { pref in
                            Text(pref.displayName).tag(pref)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 210)
                }

                HStack(spacing: 10) {
                    Button("重新检测") {
                        appState.recheckPlayers()
                    }
                    .buttonStyle(ToolbarSecondaryButtonStyle())

                    Button("打开 VLC 下载页") {
                        NSWorkspace.shared.open(URL(string: "https://www.videolan.org/vlc/")!)
                    }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
                }

                Text("VLC / IINA 免费开源、几乎什么格式都能播；用它边下边播，没下完也能看已缓存的部分。未安装时用系统默认播放器打开。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(GeZiTheme.textTertiary)

                if appState.detectedMediaKind == .hdd {
                    Text("机械硬盘无法支持边下边看（并发写入时同时读取视频会造成磁头频繁寻道掉速）。")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(GeZiTheme.warning)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(GeZiTheme.warningLight))
                }
            }
        }
    }

    private var storageCard: some View {
        settingsCard(title: "存储") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("下载目录")
                        .font(.system(size: 13))
                        .foregroundStyle(GeZiTheme.textPrimary)
                    Text(appState.settings.downloadDirectory)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(GeZiTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(GeZiTheme.surfaceSunken))

                    Button("浏览…") {
                        chooseDownloadFolder()
                    }
                    .buttonStyle(ToolbarSecondaryButtonStyle())

                    Button("打开") {
                        try? FileManager.default.createDirectory(atPath: appState.settings.downloadDirectory, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(URL(fileURLWithPath: appState.settings.downloadDirectory))
                    }
                    .buttonStyle(ToolbarSecondaryButtonStyle())
                }

                Text("改目录后新任务才会用新路径。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(GeZiTheme.textTertiary)

                Divider().overlay(GeZiTheme.border)

                VStack(alignment: .leading, spacing: 3) {
                    Toggle("下载完成后自动清理云盘转存文件", isOn: $appState.settings.autoCleanCloudSavedFiles)
                        .font(.system(size: 13))
                        .foregroundStyle(GeZiTheme.textPrimary)
                    Text("四家网盘都生效。关掉后转存副本会保留在你的网盘里。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(GeZiTheme.textTertiary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Toggle("下载完成后全量哈希校验（严格校验）", isOn: $appState.settings.strictHashVerify)
                        .font(.system(size: 13))
                        .foregroundStyle(GeZiTheme.textPrimary)
                    Text("开启后将对支持可信哈希的网盘（UC / 阿里 / 迅雷）在落盘后执行全量比对。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(GeZiTheme.textTertiary)
                }
            }
        }
    }

    private var appearanceCard: some View {
        settingsCard(title: "外观") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("主题")
                        .font(.system(size: 13))
                        .foregroundStyle(GeZiTheme.textPrimary)
                    Spacer()
                    Picker("", selection: $appState.settings.themeMode) {
                        ForEach(AppThemeMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                }

                HStack(spacing: 12) {
                    Text("配色预览")
                        .font(.system(size: 12.5))
                        .foregroundStyle(GeZiTheme.textSecondary)
                    Spacer()
                    swatch("页面底", color: GeZiTheme.appBg)
                    swatch("卡片", color: GeZiTheme.surface)
                    swatch("主色", color: GeZiTheme.primary)
                    swatch("正文", color: GeZiTheme.textPrimary)
                }
            }
        }
    }

    private var windowAndBackgroundCard: some View {
        settingsCard(title: "窗口与后台") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("关闭按钮行为")
                            .font(.system(size: 13))
                            .foregroundStyle(GeZiTheme.textPrimary)
                        Text("选「最小化到菜单栏」后下载不会中断。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(GeZiTheme.textTertiary)
                    }
                    Spacer()
                    Picker("", selection: $appState.settings.closeBehavior) {
                        ForEach(CloseBehavior.allCases, id: \.self) { b in
                            Text(b.displayName).tag(b)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                }

                Divider().overlay(GeZiTheme.border)

                VStack(alignment: .leading, spacing: 3) {
                    Toggle("复制分享链接时自动解析（剪贴板监听）", isOn: $appState.settings.clipboardAutoParse)
                        .font(.system(size: 13))
                        .foregroundStyle(GeZiTheme.textPrimary)
                    Text("检测到有效分享链接时静默填入并自动解析。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(GeZiTheme.textTertiary)
                }
            }
        }
    }

    // MARK: - Helpers

    private func settingsCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(GeZiTheme.textPrimary)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(GeZiTheme.surface)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(GeZiTheme.border, lineWidth: 1))
        )
    }

    private func playerBadge(name: String, detected: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(detected ? GeZiTheme.success : GeZiTheme.textTertiary.opacity(0.4))
                .frame(width: 7, height: 7)
            Text(detected ? "\(name) 已安装" : "\(name) 未检测到")
                .font(.system(size: 12))
                .foregroundStyle(detected ? GeZiTheme.textPrimary : GeZiTheme.textTertiary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(GeZiTheme.surfaceSunken))
    }

    private func swatch(_ label: String, color: Color) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 4)
                .fill(color)
                .frame(width: 16, height: 16)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(GeZiTheme.borderStrong, lineWidth: 1))
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(GeZiTheme.textSecondary)
        }
    }

    private func tierBadgeColor(tier: Int, active: Bool) -> Color {
        guard active else { return GeZiTheme.textSecondary }
        switch tier {
        case SpeedTier.boost: return .black
        case SpeedTier.overload: return .white
        default: return GeZiTheme.textPrimary
        }
    }

    private func tierThumbColor(_ tier: Int) -> Color {
        switch tier {
        case SpeedTier.boost: return GeZiTheme.warning
        case SpeedTier.overload: return GeZiTheme.danger
        default: return GeZiTheme.speedStandardThumb
        }
    }

    private func chooseDownloadFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            appState.settings.downloadDirectory = url.path
        }
    }
}
