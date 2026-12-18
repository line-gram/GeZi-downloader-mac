import AppKit
import SwiftUI

public struct AboutPageView: View {
    @ObservedObject var appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("关于")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(GeZiTheme.textPrimary)
                    Text("鸽子下载 —— macOS 原生多网盘下载器")
                        .font(.system(size: 12))
                        .foregroundStyle(GeZiTheme.textSecondary)
                }

                heroCard
                metaGridCard
                guideCard
                caveatsCard
            }
            .padding(22)
        }
        .background(GeZiTheme.appBg)
    }

    private var heroCard: some View {
        HStack(spacing: 16) {
            AppAssets.logoImage
                .resizable()
                .scaledToFit()
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 14))

            VStack(alignment: .leading, spacing: 4) {
                Text("鸽子下载")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Text("夸克 · UC · 阿里云盘 · 迅雷云盘 —— Apple 原生 SwiftUI / AppKit 实现")
                    .font(.system(size: 12.5))
                    .foregroundStyle(GeZiTheme.textSecondary)
                if let update = appState.updateNoticeText {
                    Text(update)
                        .font(.system(size: 11.5))
                        .foregroundStyle(GeZiTheme.primary)
                }
            }

            Spacer()

            VStack(spacing: 8) {
                Button("检查更新") {
                    Task { await appState.checkForUpdates() }
                }
                .buttonStyle(ToolbarSecondaryButtonStyle())

                Button("开源地址") {
                    NSWorkspace.shared.open(URL(string: "https://github.com/huaotem-bot/GeZi-downloader")!)
                }
                .buttonStyle(ToolbarSecondaryButtonStyle())
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(GeZiTheme.surface)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(GeZiTheme.border, lineWidth: 1))
        )
    }

    private var metaGridCard: some View {
        HStack(spacing: 12) {
            metaTile(title: "版本", value: "v2.4.5 (macOS 原生)")
            metaTile(title: "原作者 / 上游", value: "Yi Yuan (huaotem-bot)")
            metaTile(title: "开源协议", value: "AGPL-3.0")
            metaTile(title: "隐私", value: "无广告 · 无遥测")
        }
    }

    private func metaTile(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(GeZiTheme.textTertiary)
            Text(value)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(GeZiTheme.textPrimary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(GeZiTheme.surface)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(GeZiTheme.border, lineWidth: 1))
        )
    }

    private var guideCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("使用教程")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(GeZiTheme.textPrimary)
            Text("1. 下载分享文件：把网盘分享链接粘到「下载」页的输入框，点「解析」，选中文件后点「下载」。")
            Text("2. 多选文件：在文件列表里按住 Shift 连续多选，或按住 Command 点选多个不连续文件。")
            Text("3. 免转存下载：在文件上点右键，选「免转存下载」—— 不写入你的网盘，直接从分享取链（夸克 / UC 完整支持）。")
            Text("4. 浏览自己的网盘：登录后切到「我的网盘」，四家网盘可随时切换，无需重新登录。")
            Text("5. 断点续传：任务暂停或重启后，在「任务」页右上角的「未完成」入口可以接着下，已下载的部分不会重下。")
        }
        .font(.system(size: 12.5))
        .foregroundStyle(GeZiTheme.textSecondary)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(GeZiTheme.surface)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(GeZiTheme.border, lineWidth: 1))
        )
    }

    private var caveatsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("注意事项")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(GeZiTheme.textPrimary)
            Text("· 登录凭据采用 AES-256-GCM 与 macOS 钥匙串本机密钥加密保存，绝不会上传到任何第三方服务器。")
            Text("· 阿里云盘 / 迅雷云盘下载分享文件时通常需临时转存到自己网盘取直链，任务完成后软件会自动清理。")
            Text("· 机械盘上会自动限制并发数并禁止边下边看，避免磁头抖动掉速；固态盘可直接高并发下载并使用 VLC/IINA 边下边看。")
            Text("· 本软件仅供个人学习与技术研究使用，请遵守各网盘服务条款与当地法律法规。")
        }
        .font(.system(size: 12.5))
        .foregroundStyle(GeZiTheme.textSecondary)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(GeZiTheme.surface)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(GeZiTheme.border, lineWidth: 1))
        )
    }
}
