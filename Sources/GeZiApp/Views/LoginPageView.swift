import AppKit
import GeZiCore
import SwiftUI

public struct LoginPageView: View {
    @ObservedObject var appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerRow
                panCardsGrid
                currentStatusCard
                tipsFooterCard
            }
            .padding(22)
        }
        .background(GeZiTheme.appBg)
    }

    private var headerRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("登录")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Text("登录后可浏览「我的网盘」、转存分享文件；不登录也能用直链下载")
                    .font(.system(size: 12))
                    .foregroundStyle(GeZiTheme.textSecondary)
            }
            Spacer()
            Button {
                exportAllCookiesSummary()
            } label: {
                Label("导出凭据摘要", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(ToolbarSecondaryButtonStyle())

            Button {
                Task { await appState.verifyAllAccounts() }
            } label: {
                HStack(spacing: 5) {
                    if appState.isVerifyingAccounts {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text("刷新登录态")
                }
            }
            .buttonStyle(ToolbarSecondaryButtonStyle())
            .disabled(appState.isVerifyingAccounts)
        }
    }

    private var panCardsGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            ForEach(PanKind.allCases) { pan in
                panCard(pan)
            }
        }
    }

    private func panCard(_ pan: PanKind) -> some View {
        let activeAcc = appState.activeAccount(for: pan)
        let listCount = appState.accounts(for: pan).count

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle()
                    .fill(GeZiTheme.panAccentColor(pan))
                    .frame(width: 10, height: 10)
                Text(pan.displayName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                Spacer()
                statusBadge(for: activeAcc)
            }

            Text(activeAcc?.nickname.isEmpty == false ? "当前账号：\(activeAcc!.nickname)" : pan.loginHint)
                .font(.system(size: 12))
                .foregroundStyle(GeZiTheme.textSecondary)
                .lineLimit(1)

            HStack(spacing: 8) {
                Menu {
                    if pan == .quark {
                        Button("扫码登录（推荐）") {
                            appState.qrLoginSheetPan = .quark
                        }
                    }
                    Button("内嵌网页登录") {
                        WebLoginWindowController.shared.open(
                            panKind: pan,
                            clearSessionOnStart: true,
                            validator: { cred, meta in
                                await appState.verifyCandidateCredential(panKind: pan, credential: cred, extraMeta: meta)
                            },
                            onVerified: { verifiedAccount in
                                appState.completeVerifiedLogin(verifiedAccount)
                            }
                        )
                    }
                    Button("手动粘贴 Cookie / 令牌") {
                        appState.manualLoginSheetPan = pan
                    }
                } label: {
                    Text("登录账号")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(GeZiTheme.solidBtnFg)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(GeZiTheme.solidBtnBg))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Button("账号列表 (\(listCount))") {
                    appState.accountListSheetPan = pan
                }
                .buttonStyle(ToolbarSecondaryButtonStyle())

                Spacer()

                Button("注册账号") {
                    NSWorkspace.shared.open(pan.registerURL)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(GeZiTheme.textTertiary)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(GeZiTheme.surface)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(GeZiTheme.border, lineWidth: 1))
        )
    }

    private var currentStatusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("当前状态")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(GeZiTheme.textPrimary)
                if appState.isVerifyingAccounts {
                    Text("刷新中…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(GeZiTheme.textTertiary)
                }
                Spacer()
            }

            VStack(spacing: 0) {
                ForEach(Array(PanKind.allCases.enumerated()), id: \.element.id) { idx, pan in
                    if idx > 0 { Divider().overlay(GeZiTheme.border) }
                    statusRow(for: pan)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(GeZiTheme.surfaceAlt)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(GeZiTheme.border, lineWidth: 1))
            )
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(GeZiTheme.surface)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(GeZiTheme.border, lineWidth: 1))
        )
    }

    private func statusRow(for pan: PanKind) -> some View {
        let acc = appState.activeAccount(for: pan)
        return HStack(spacing: 12) {
            AccountAvatarView(account: acc, panKind: pan, size: 32)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(pan.displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(GeZiTheme.textPrimary)
                    Text(acc?.nickname.isEmpty == false ? acc!.nickname : "未登录")
                        .font(.system(size: 12.5))
                        .foregroundStyle(acc == nil ? GeZiTheme.textTertiary : GeZiTheme.textSecondary)
                }

                if let acc, acc.totalBytes > 0 {
                    let ratio = min(1.0, Double(acc.usedBytes) / Double(acc.totalBytes))
                    HStack(spacing: 8) {
                        ProgressView(value: ratio)
                            .progressViewStyle(.linear)
                            .tint(GeZiTheme.capacityColor(ratio: ratio))
                            .frame(width: 110)
                        Text("\(DownloadSizing.formatBytes(acc.usedBytes)) / \(DownloadSizing.formatBytes(acc.totalBytes))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(GeZiTheme.textTertiary)
                    }
                } else if let msg = acc?.statusMessage, !msg.isEmpty {
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundStyle(GeZiTheme.warning)
                        .lineLimit(1)
                }
            }

            Spacer()

            if let acc, acc.status == .needsRenew {
                Text("需续期")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(GeZiTheme.warning)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(GeZiTheme.warningLight))
                    .overlay(Capsule().stroke(GeZiTheme.warning.opacity(0.4), lineWidth: 1))

                Button("续期") {
                    Task { await appState.renewAccount(acc) }
                }
                .buttonStyle(ToolbarSecondaryButtonStyle())
            } else {
                statusBadge(for: acc)
            }

            Button("切换") {
                appState.accountListSheetPan = pan
            }
            .buttonStyle(ToolbarSecondaryButtonStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var tipsFooterCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("安全说明")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(GeZiTheme.textPrimary)
            Text("· 登录信息经 AES-256-GCM + macOS 钥匙串密钥加密保存在本机，不会上传到任何服务器。")
            Text("· 阿里云盘 / 迅雷云盘授权到期时，会显示琥珀色「需续期」胶囊，点右侧「续期」即可恢复。")
            Text("· 网页登录态与手机 App 互不影响，可以同时使用。")
        }
        .font(.system(size: 11.5))
        .foregroundStyle(GeZiTheme.textSecondary)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(GeZiTheme.surface)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(GeZiTheme.border, lineWidth: 1))
        )
    }

    @ViewBuilder
    private func statusBadge(for acc: PanAccount?) -> some View {
        if let acc {
            switch acc.status {
            case .loggedIn:
                Text("已登录")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(GeZiTheme.success)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(GeZiTheme.success.opacity(0.14)))
            case .needsRenew:
                Text("需续期")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(GeZiTheme.warning)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(GeZiTheme.warningLight))
            case .expired:
                Text("已失效")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(GeZiTheme.danger)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(GeZiTheme.dangerLight))
            case .unknown:
                Text("待校验")
                    .font(.system(size: 11))
                    .foregroundStyle(GeZiTheme.textTertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(GeZiTheme.surfaceSunken))
            }
        } else {
            Text("未登录")
                .font(.system(size: 11))
                .foregroundStyle(GeZiTheme.textTertiary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(GeZiTheme.surfaceSunken))
        }
    }

    private func exportAllCookiesSummary() {
        let lines = appState.accounts.map { acc in
            "[\(acc.panKind.displayName)] \(acc.nickname) (\(acc.accountId)) -> \(LogRedactor.redact(acc.credential))"
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.isEmpty ? "暂无已保存账号" : lines, forType: .string)
        appState.showToast("已复制脱敏后的账号凭据摘要到剪贴板", tone: .info)
    }
}

public struct AccountAvatarView: View {
    public let account: PanAccount?
    public let panKind: PanKind
    public let size: CGFloat

    public init(account: PanAccount?, panKind: PanKind, size: CGFloat) {
        self.account = account
        self.panKind = panKind
        self.size = size
    }

    public var body: some View {
        Group {
            if let urlStr = account?.avatarUrl, let url = URL(string: urlStr), !urlStr.isEmpty {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        fallbackBadge
                    }
                }
            } else {
                fallbackBadge
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    private var fallbackBadge: some View {
        let letter = account?.nickname.first.map(String.init) ?? String(panKind.shortName.prefix(1))
        let bg = account != nil ? GeZiTheme.avatarColor(for: account!.nickname + panKind.rawValue) : GeZiTheme.panAccentColor(panKind).opacity(0.2)
        let fg: Color = account != nil ? .white : GeZiTheme.panAccentColor(panKind)

        return ZStack {
            Circle().fill(bg)
            Text(letter)
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(fg)
        }
    }
}
