import AppKit
import GeZiCore
import SwiftUI
import UniformTypeIdentifiers

public struct MainWindowView: View {
    @ObservedObject var appState: AppState
    @State private var isDropTargeted = false

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        ZStack(alignment: .top) {
            HStack(spacing: 0) {
                sidebar
                Divider().overlay(GeZiTheme.border)
                contentArea
            }
            .background(GeZiTheme.appBg)

            DynamicIslandToast(message: appState.toast) {
                appState.toast = nil
            }
            .padding(.top, 12)
            .zIndex(50)

            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(GeZiTheme.primary, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .background(GeZiTheme.primary.opacity(0.08).clipShape(RoundedRectangle(cornerRadius: 12)))
                    .overlay(
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.down.doc.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(GeZiTheme.primary)
                            Text("松手解析分享链接或识别二维码图片")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(GeZiTheme.textPrimary)
                        }
                    )
                    .padding(12)
                    .zIndex(60)
            }
        }
        .frame(minWidth: 880, minHeight: 600)
        .onDrop(of: [.fileURL, .url, .text, .image], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .sheet(item: $appState.accountListSheetPan) { pan in
            AccountListSheet(appState: appState, panKind: pan)
        }
        .sheet(item: $appState.qrLoginSheetPan) { _ in
            QrLoginSheet(appState: appState)
        }
        .sheet(item: $appState.manualLoginSheetPan) { pan in
            ManualLoginSheet(appState: appState, panKind: pan)
        }
        .sheet(item: $appState.connectionWheelSheetPan) { pan in
            ConnectionWheelSheet(appState: appState, panKind: pan)
        }
        .sheet(isPresented: $appState.showScanQrSheet) {
            ScanQrSheet(appState: appState)
        }
        .sheet(isPresented: $appState.showResumeBatchSheet) {
            ResumeBatchSheet(appState: appState)
        }
        .sheet(isPresented: $appState.showDownloadHistorySheet) {
            DownloadHistorySheet(appState: appState)
        }
        .sheet(isPresented: $appState.showFavoritesSheet) {
            FavoritesSheet(appState: appState)
        }
        .sheet(isPresented: $appState.showShareHistorySheet) {
            ShareHistorySheet(appState: appState)
        }
        .sheet(isPresented: $appState.showClosePromptSheet) {
            ClosePromptSheet(appState: appState)
        }
        .sheet(isPresented: Binding(
            get: { appState.directLinksToShow != nil },
            set: { if !$0 { appState.directLinksToShow = nil } }
        )) {
            if let links = appState.directLinksToShow {
                DirectLinkSheet(links: links, onCopy: { msg in
                    appState.showToast(msg, tone: .success)
                })
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                appLogoImage
                    .resizable()
                    .scaledToFit()
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 2) {
                    Text("鸽子下载")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(GeZiTheme.textPrimary)
                    Text("多网盘下载器")
                        .font(.system(size: 11))
                        .foregroundStyle(GeZiTheme.textTertiary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 16)

            VStack(spacing: 4) {
                ForEach(MainNavTab.allCases) { tab in
                    navRow(tab)
                }
            }
            .padding(.horizontal, 10)

            Spacer()

            TipsCardView()
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
        }
        .frame(width: 210)
        .background(GeZiTheme.surface)
    }

    private func navRow(_ tab: MainNavTab) -> some View {
        let isSelected = appState.selectedTab == tab
        let activeCount = tab == .tasks ? appState.activeDownloadCount : 0

        return Button {
            appState.selectedTab = tab
        } label: {
            HStack(spacing: 10) {
                Image(systemName: tab.iconName)
                    .font(.system(size: 14, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? GeZiTheme.primary : GeZiTheme.textSecondary)
                    .frame(width: 20)
                Text(tab.rawValue)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? GeZiTheme.textPrimary : GeZiTheme.textSecondary)
                Spacer()
                if activeCount > 0 {
                    Text("\(activeCount)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(GeZiTheme.primary))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? GeZiTheme.primaryLight : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var contentArea: some View {
        switch appState.selectedTab {
        case .download:
            DownloadPageView(appState: appState)
        case .tasks:
            TasksPageView(appState: appState)
        case .settings:
            SettingsPageView(appState: appState)
        case .login:
            LoginPageView(appState: appState)
        case .about:
            AboutPageView(appState: appState)
        }
    }

    private var appLogoImage: Image {
        AppAssets.logoImage
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    Task { @MainActor in
                        if let payloads = try? QrCodec.decodeQR(fromImageURL: url),
                           let first = payloads.first {
                            appState.shareUrlInput = first
                            appState.selectedTab = .download
                            await appState.parseShareLink()
                        } else {
                            appState.showToast("拖入的图片未识别到二维码", tone: .warning)
                        }
                    }
                }
                return true
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.text.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.text.identifier, options: nil) { item, _ in
                    let str: String?
                    if let s = item as? String { str = s }
                    else if let d = item as? Data { str = String(data: d, encoding: .utf8) }
                    else { str = nil }
                    guard let str, !str.isEmpty else { return }
                    Task { @MainActor in
                        appState.shareUrlInput = str
                        appState.selectedTab = .download
                        await appState.parseShareLink()
                    }
                }
                return true
            }
        }
        return false
    }
}
