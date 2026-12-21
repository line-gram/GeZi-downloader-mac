import AppKit
import Foundation
import GeZiCore
import GeZiDownloadEngine
import GeZiProviders
import IOKit.pwr_mgt
import SwiftUI
@preconcurrency import UserNotifications

// MARK: - Navigation & Filters

public enum MainNavTab: String, CaseIterable, Identifiable {
    case download = "下载"
    case tasks = "任务"
    case settings = "设置"
    case login = "登录"
    case about = "关于"

    public var id: String { rawValue }

    public var iconName: String {
        switch self {
        case .download: return "arrow.down.circle"
        case .tasks: return "list.bullet.rectangle"
        case .settings: return "gearshape"
        case .login: return "person.crop.circle"
        case .about: return "info.circle"
        }
    }
}

public enum BrowseSourceMode: String, CaseIterable {
    case share = "分享链接"
    case myDrive = "我的网盘"
}

public enum TaskFilterTab: String, CaseIterable {
    case all = "全部"
    case active = "进行中"
    case failed = "失败/跳过"
    case completed = "已完成"
}

// MARK: - Live Task ViewModel

@MainActor
public final class LiveDownloadTask: ObservableObject, Identifiable {
    public let id: String
    public let panKind: PanKind
    public let filename: String
    public let destinationDirectory: String
    public let accountFingerprint: String
    public let sourceShareUrl: String
    public let noSave: Bool
    public let sharePasscode: String
    public let shareFid: String
    public let shareFidToken: String

    @Published public var status: TaskStatus
    @Published public var downloadedBytes: Int64
    @Published public var totalBytes: Int64
    @Published public var speedBytesPerSec: Double = 0
    @Published public var etaSeconds: Double?
    @Published public var activeConnections: Int = 0
    @Published public var lanes: [LaneTelemetry] = []
    @Published public var errorMessage: String?
    @Published public var destinationPath: String
    @Published public var partFilePath: String
    @Published public var resumeFilePath: String

    public var link: DownloadLink
    public var linkFetchedAt: Date
    public var savedCleanupFids: [String]
    public var cleanupAccount: PanAccount?
    public var autoRetryRounds: Int = 0
    public var lastFailedAt: Date?
    public var lastHttpStatus: Int?
    public var existingResume: ResumeSnapshot?

    public var progressRatio: Double {
        guard totalBytes > 0 else { return status == .completed ? 1.0 : 0.0 }
        return min(1.0, Double(downloadedBytes) / Double(totalBytes))
    }

    public init(
        id: String = UUID().uuidString,
        link: DownloadLink,
        destinationDirectory: String,
        accountFingerprint: String,
        sourceShareUrl: String = "",
        noSave: Bool = false,
        sharePasscode: String = "",
        shareFid: String = "",
        shareFidToken: String = "",
        linkFetchedAt: Date = Date(),
        savedCleanupFids: [String] = [],
        cleanupAccount: PanAccount? = nil,
        status: TaskStatus = .queued,
        downloadedBytes: Int64 = 0,
        existingResume: ResumeSnapshot? = nil
    ) {
        self.id = id
        self.panKind = link.panKind
        self.filename = link.filename
        self.destinationDirectory = destinationDirectory
        self.accountFingerprint = accountFingerprint
        self.sourceShareUrl = sourceShareUrl
        self.noSave = noSave
        self.sharePasscode = sharePasscode
        self.shareFid = shareFid
        self.shareFidToken = shareFidToken
        self.link = link
        self.linkFetchedAt = linkFetchedAt
        self.savedCleanupFids = savedCleanupFids
        self.cleanupAccount = cleanupAccount
        self.status = status
        self.downloadedBytes = downloadedBytes
        self.totalBytes = link.size
        let dest = URL(fileURLWithPath: destinationDirectory, isDirectory: true)
            .appendingPathComponent(link.outputPath.isEmpty ? link.filename : link.outputPath).path
        self.destinationPath = dest
        self.partFilePath = dest + ".gezi.part"
        self.resumeFilePath = dest + ".gezi.resume"
        self.existingResume = existingResume
    }
}

// MARK: - PlayerService

public struct PlayerDetectionInfo: Sendable {
    public let vlcPath: String?
    public let iinaPath: String?
    public var hasVlc: Bool { vlcPath != nil }
    public var hasIina: Bool { iinaPath != nil }
}

public enum PlayerService {
    public static func detectPlayers() -> PlayerDetectionInfo {
        let fm = FileManager.default
        let vlcCandidates = ["/Applications/VLC.app", "\(NSHomeDirectory())/Applications/VLC.app"]
        let iinaCandidates = ["/Applications/IINA.app", "\(NSHomeDirectory())/Applications/IINA.app"]
        let vlc = vlcCandidates.first { fm.fileExists(atPath: $0) }
        let iina = iinaCandidates.first { fm.fileExists(atPath: $0) }
        return PlayerDetectionInfo(vlcPath: vlc, iinaPath: iina)
    }

    @MainActor
    public static func openMedia(path: String, preference: PlayerPreference, isPartial: Bool, isHdd: Bool) -> String? {
        if isPartial && isHdd {
            return "机械硬盘不支持边下边看（同时播放与高并发写入会导致磁头剧烈抖动掉速），请等下载完成后播放。"
        }
        guard FileManager.default.fileExists(atPath: path) else {
            return "文件尚未创建或已被移动：\(path)"
        }
        let detected = detectPlayers()
        let fileURL = URL(fileURLWithPath: path)

        let chosenApp: String?
        switch preference {
        case .vlc: chosenApp = detected.vlcPath
        case .iina: chosenApp = detected.iinaPath
        case .system: chosenApp = nil
        case .auto: chosenApp = detected.vlcPath ?? detected.iinaPath
        }

        if let appPath = chosenApp {
            let appURL = URL(fileURLWithPath: appPath)
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: config)
            return nil
        }

        if !NSWorkspace.shared.open(fileURL) {
            return "无法调用系统默认播放器打开该文件，请安装 VLC 或 IINA 后重试。"
        }
        return nil
    }
}

// MARK: - SleepGuard

@MainActor
public final class SleepGuard {
    private var assertionID: IOPMAssertionID = 0
    private var isActive = false

    public func update(activeDownloadCount: Int) {
        if activeDownloadCount > 0 && !isActive {
            var id: IOPMAssertionID = 0
            let reason = "鸽子下载正在传输文件" as CFString
            let res = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason,
                &id
            )
            if res == kIOReturnSuccess {
                assertionID = id
                isActive = true
            }
        } else if activeDownloadCount == 0 && isActive {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            isActive = false
        }
    }

    deinit {
        if isActive {
            IOPMAssertionRelease(assertionID)
        }
    }
}

// MARK: - AppState

@MainActor
public final class AppState: ObservableObject {
    public static let shared = AppState()

    // Navigation & Modals
    @Published public var selectedTab: MainNavTab = .download
    @Published public var toast: ToastMessage?
    @Published public var showMiniWindow = false

    // Settings
    @Published public var settings: AppSettings {
        didSet { persistSettings() }
    }
    @Published public var detectedMediaKind: DiskMediaKind = .ssd
    @Published public var playerInfo: PlayerDetectionInfo = PlayerService.detectPlayers()

    // Accounts
    @Published public var accounts: [PanAccount] = []
    @Published public var activeAccountIds: [PanKind: String] = [:]
    @Published public var isVerifyingAccounts = false

    // Browse & Parse
    @Published public var browseMode: BrowseSourceMode = .share
    @Published public var activePan: PanKind = .quark
    @Published public var shareUrlInput: String = ""
    @Published public var passcodeInput: String = ""
    @Published public var isBusyParsing = false
    @Published public var currentShareSession: ShareSessionInfo?
    @Published public var currentEntries: [PanFileEntry] = []
    @Published public var selectedEntryIds: Set<String> = []
    @Published public var lastSelectedIndex: Int?
    @Published public var breadcrumbs: [(fid: String, name: String)] = [("0", "根目录")]
    @Published public var favorites: [FavoriteEntry] = []
    @Published public var shareHistory: [ShareHistoryEntry] = []

    // Tasks & History
    @Published public var tasks: [LiveDownloadTask] = []
    @Published public var taskFilter: TaskFilterTab = .all
    @Published public var history: [HistoryEntry] = []
    @Published public var pendingResumes: [PendingResumeEntry] = []
    @Published public var showLogDrawer = false
    @Published public var logRefreshTick = 0

    // Sheet Triggers
    @Published public var accountListSheetPan: PanKind?
    @Published public var qrLoginSheetPan: PanKind?
    @Published public var manualLoginSheetPan: PanKind?
    @Published public var connectionWheelSheetPan: PanKind?
    @Published public var directLinksToShow: [DownloadLink]?
    @Published public var showScanQrSheet = false
    @Published public var showResumeBatchSheet = false
    @Published public var showDownloadHistorySheet = false
    @Published public var showFavoritesSheet = false
    @Published public var showShareHistorySheet = false
    @Published public var showClosePromptSheet = false
    @Published public var showLogWindow = false
    @Published public var updateNoticeText: String?

    public let engine: FusionDownloadEngine
    private let registry = PanProviderRegistry.shared
    private let sleepGuard = SleepGuard()
    private var activeWorkers: [String: Task<Void, Never>] = [:]
    private var toastDismissTask: Task<Void, Never>?
    private var clipboardTimer: Timer?
    private var lastClipboardChangeCount: Int = NSPasteboard.general.changeCount
    private var lastClipboardParsedUrl: String = ""
    private var autoRetryTimer: Timer?
    private var keepAliveTimer: Timer?

    private init() {
        let loadedSettings = AtomicFile.decodeJSON(AppSettings.self, from: AppPaths.settingsURL) ?? .default
        self.settings = loadedSettings
        self.engine = FusionDownloadEngine(rateLimiter: GlobalRateLimiter(limitBytesPerSec: loadedSettings.globalSpeedLimitBytesPerSec))

        loadPersistedState()
        refreshDiskMedia()
        GeZiTheme.applyAppearance(loadedSettings.themeMode)

        registry.setCredentialUpdateHandler { [weak self] kind, accountKey, freshCookie, refreshedAt in
            Task { @MainActor [weak self] in
                self?.applyLiveCredentialUpdate(panKind: kind, accountKey: accountKey, cookie: freshCookie, refreshedAt: refreshedAt)
            }
        }
        registry.setXunleiCaptchaRefresher { req in
            await XunleiCaptchaFetcher.shared.fetch(request: req)
        }

        startBackgroundTimers()

        Task {
            await verifyAllAccounts()
        }
    }

    // MARK: - Persistence

    private func loadPersistedState() {
        accounts = AccountStorePersistence.load()
        for kind in PanKind.allCases {
            if let first = accounts.first(where: { $0.panKind == kind }) {
                activeAccountIds[kind] = first.id
            }
        }
        history = AtomicFile.decodeJSON([HistoryEntry].self, from: AppPaths.historyURL) ?? []
        favorites = cleanFavorites(AtomicFile.decodeJSON([FavoriteEntry].self, from: AppPaths.favoritesURL) ?? [])
        shareHistory = cleanShareHistory(AtomicFile.decodeJSON([ShareHistoryEntry].self, from: AppPaths.shareHistoryURL) ?? [])
        pendingResumes = AtomicFile.decodeJSON([PendingResumeEntry].self, from: AppPaths.pendingResumeURL) ?? []

        // Filter out pending resumes whose files were already deleted or completed
        pendingResumes = pendingResumes.filter {
            FileManager.default.fileExists(atPath: $0.partFilePath) && FileManager.default.fileExists(atPath: $0.resumeFilePath)
        }
        persistPendingResumes()
    }

    private func cleanFavorites(_ items: [FavoriteEntry]) -> [FavoriteEntry] {
        var seen: Set<String> = []
        var out: [FavoriteEntry] = []
        for item in items {
            if let norm = PanUrlParser.normalizeHistoryEntry(shareUrl: item.shareUrl, kind: item.panKind) {
                let key = "\(norm.kind.rawValue):\(norm.shareId)"
                if seen.insert(key).inserted {
                    var copy = item
                    copy.panKind = norm.kind
                    copy.shareUrl = norm.canonicalUrl
                    out.append(copy)
                }
            }
        }
        return out
    }

    private func cleanShareHistory(_ items: [ShareHistoryEntry]) -> [ShareHistoryEntry] {
        var seen: Set<String> = []
        var out: [ShareHistoryEntry] = []
        for item in items {
            if let norm = PanUrlParser.normalizeHistoryEntry(shareUrl: item.shareUrl, kind: item.panKind) {
                let key = "\(norm.kind.rawValue):\(norm.shareId)"
                if seen.insert(key).inserted {
                    var copy = item
                    copy.panKind = norm.kind
                    copy.shareId = norm.shareId
                    copy.shareUrl = norm.canonicalUrl
                    out.append(copy)
                }
            }
        }
        return out
    }

    private func persistSettings() {
        try? AtomicFile.encodeJSON(settings, to: AppPaths.settingsURL)
        GeZiTheme.applyAppearance(settings.themeMode)
        Task {
            await engine.rateLimiter.updateLimit(settings.globalSpeedLimitBytesPerSec)
        }
        refreshDiskMedia()
    }

    private func persistAccounts() {
        try? AccountStorePersistence.save(accounts)
    }

    private func persistHistory() {
        try? AtomicFile.encodeJSON(history, to: AppPaths.historyURL)
    }

    private func persistFavorites() {
        try? AtomicFile.encodeJSON(favorites, to: AppPaths.favoritesURL)
    }

    private func persistShareHistory() {
        try? AtomicFile.encodeJSON(shareHistory, to: AppPaths.shareHistoryURL)
    }

    private func persistPendingResumes() {
        try? AtomicFile.encodeJSON(pendingResumes, to: AppPaths.pendingResumeURL)
    }

    public func refreshDiskMedia() {
        let path = settings.downloadDirectory
        Task.detached(priority: .utility) {
            let kind = DiskMediaDetector.detect(path: path)
            await MainActor.run {
                self.detectedMediaKind = kind
            }
        }
    }

    public func recheckPlayers() {
        playerInfo = PlayerService.detectPlayers()
        if playerInfo.hasVlc || playerInfo.hasIina {
            showToast("检测到播放器：\(playerInfo.hasVlc ? "VLC " : "")\(playerInfo.hasIina ? "IINA" : "")", tone: .success)
        } else {
            showToast("未检测到 VLC 或 IINA，将使用系统默认播放器", tone: .info)
        }
    }

    // MARK: - Toasts & Logging

    public func showToast(_ text: String, tone: ToastTone = .info, duration: TimeInterval = 3.2) {
        toast = ToastMessage(text: text, tone: tone)
        toastDismissTask?.cancel()
        toastDismissTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            if !Task.isCancelled {
                self.toast = nil
            }
        }
    }

    public func log(_ message: String, level: String = "INFO", category: String = "App", verboseOnly: Bool = false) {
        LogStore.shared.log(message, level: level, category: category, verboseOnly: verboseOnly)
        logRefreshTick &+= 1
    }

    public func sendNotification(title: String, body: String) {
        guard Bundle.main.bundleURL.pathExtension == "app",
              Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            center.add(req)
        }
    }

    // MARK: - Account Management

    public func activeAccount(for kind: PanKind) -> PanAccount? {
        if let id = activeAccountIds[kind], let found = accounts.first(where: { $0.id == id }) {
            return found
        }
        return accounts.first(where: { $0.panKind == kind })
    }

    public func accounts(for kind: PanKind) -> [PanAccount] {
        accounts.filter { $0.panKind == kind }
    }

    public func selectAccount(_ account: PanAccount) {
        activeAccountIds[account.panKind] = account.id
        activePan = account.panKind
        showToast("已切换\(account.panKind.displayName)账号：\(account.nickname.isEmpty ? "已登录用户" : account.nickname)", tone: .success)
        if browseMode == .myDrive {
            Task { await loadMyDriveRoot() }
        }
    }

    public func removeAccount(_ account: PanAccount) {
        accounts.removeAll { $0.id == account.id }
        if activeAccountIds[account.panKind] == account.id {
            activeAccountIds[account.panKind] = accounts.first(where: { $0.panKind == account.panKind })?.id
        }
        persistAccounts()
        showToast("已移除\(account.panKind.displayName)账号", tone: .info)
    }

    public func verifyCandidateCredential(panKind: PanKind, credential: String, extraMeta: [String: String] = [:]) async -> AccountVerifyResult {
        let candidate = PanAccount(panKind: panKind, credential: credential, extraMeta: extraMeta)
        let provider = registry.provider(for: panKind)
        return await provider.verifyAccount(candidate)
    }

    public func completeVerifiedLogin(_ account: PanAccount) {
        upsertAccount(account)
        log("\(account.panKind.displayName)登录成功：\(account.nickname)", category: "Auth")
        showToast("\(account.panKind.displayName)登录成功：\(account.nickname)", tone: .success)
    }

    public func saveOrUpdateCredential(panKind: PanKind, credential: String, extraMeta: [String: String] = [:]) async -> Bool {
        let result = await verifyCandidateCredential(panKind: panKind, credential: credential, extraMeta: extraMeta)

        if result.isValid {
            completeVerifiedLogin(result.account)
            return true
        } else {
            log("\(panKind.displayName)凭据校验失败：\(result.errorMessage ?? "未知错误")", level: "WARN", category: "Auth")
            showToast(result.errorMessage ?? "\(panKind.displayName)凭据校验失败", tone: .error)
            return false
        }
    }

    private func upsertAccount(_ updated: PanAccount) {
        if let idx = accounts.firstIndex(where: { AccountIdentity.matches($0, updated) }) {
            var merged = updated
            merged.id = accounts[idx].id
            accounts[idx] = merged
            activeAccountIds[updated.panKind] = merged.id
        } else {
            accounts.append(updated)
            activeAccountIds[updated.panKind] = updated.id
        }
        persistAccounts()
    }

    private func applyLiveCredentialUpdate(panKind: PanKind, accountKey: String, cookie: String, refreshedAt: String?) {
        let targetIdx: Int? = accounts.firstIndex(where: { $0.id == accountKey })
            ?? activeAccountIds[panKind].flatMap { activeId in accounts.firstIndex(where: { $0.id == activeId && $0.panKind == panKind }) }
        guard let idx = targetIdx else { return }

        var changed = false
        if accounts[idx].credential != cookie {
            accounts[idx].credential = cookie
            changed = true
        }
        if let refreshedAt, !refreshedAt.isEmpty, accounts[idx].extraMeta["puusRefreshedAt"] != refreshedAt {
            accounts[idx].extraMeta["puusRefreshedAt"] = refreshedAt
            changed = true
        }
        if panKind == .xunlei {
            let parsed = XunleiProvider.parseCredential(cookie)
            if !parsed.deviceId.isEmpty, accounts[idx].extraMeta["deviceId"] != parsed.deviceId {
                accounts[idx].extraMeta["deviceId"] = parsed.deviceId
                changed = true
            }
        }
        if changed {
            persistAccounts()
        }
    }

    public func verifyAllAccounts() async {
        guard !accounts.isEmpty else { return }
        isVerifyingAccounts = true
        defer { isVerifyingAccounts = false }

        let results = await registry.verifyAllConcurrently(accounts)
        for res in results {
            if let idx = accounts.firstIndex(where: { $0.id == res.account.id || AccountIdentity.matches($0, res.account) }) {
                var merged = res.account
                merged.id = accounts[idx].id
                accounts[idx] = merged
            }
        }
        persistAccounts()
    }

    public func renewAccount(_ account: PanAccount) async {
        let provider = registry.provider(for: account.panKind)
        do {
            let renewed = try await provider.renewAccount(account)
            upsertAccount(renewed)
            showToast("\(account.panKind.displayName)续期成功", tone: .success)
            log("\(account.panKind.displayName)账号续期成功：\(renewed.nickname)", category: "Auth")
        } catch {
            showToast("续期失败：\(error.localizedDescription)", tone: .error)
            log("\(account.panKind.displayName)续期失败：\(error.localizedDescription)", level: "ERROR", category: "Auth")
        }
    }

    // MARK: - Share Parsing & Browsing

    public func parseShareLink() async {
        let raw = shareUrlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            showToast("请先粘贴网盘分享链接", tone: .warning)
            return
        }

        let info = PanUrlParser.parseShareInfo(raw)
        if info.isKouling {
            showToast("检测到夸克口令（/~\(info.kouling)~/），请在夸克客户端转成 https://pan.quark.cn/s/... 链接后再解析", tone: .warning)
            return
        }

        guard let parsed = PanUrlParser.parse(raw) else {
            showToast("未能识别分享链接，支持夸克 / UC / 阿里云盘 / 迅雷云盘", tone: .error)
            return
        }

        let codeResolution = PanUrlParser.resolvePasscode(manualInput: passcodeInput, parsedFromUrl: parsed.passcode)
        if let autoFilled = codeResolution.autoFilled {
            passcodeInput = autoFilled
        }
        var ref = parsed
        ref.passcode = codeResolution.effective

        activePan = ref.kind
        browseMode = .share
        isBusyParsing = true
        defer { isBusyParsing = false }

        do {
            let provider = registry.provider(for: ref.kind)
            let acc = activeAccount(for: ref.kind)
            let session = try await provider.parseShare(ref, account: acc)
            let entries = try await provider.listShareFiles(session: session, parentFid: session.rootFid, account: acc)

            currentShareSession = session
            currentEntries = entries
            selectedEntryIds.removeAll()
            lastSelectedIndex = nil
            breadcrumbs = [(session.rootFid, session.title.isEmpty ? ref.kind.displayName + "分享" : session.title)]

            recordShareHistory(ref: ref, title: session.title)
            log("解析成功：[\(ref.kind.shortName)] \(ref.shareId)（\(entries.count) 项）", category: "Parse")
            showToast("解析成功，共 \(entries.count) 项", tone: .success)
        } catch {
            markAccountNeedsRenewIfAuthExpired(panKind: ref.kind, error: error)
            log("解析失败：\(error.localizedDescription)", level: "ERROR", category: "Parse")
            showToast(error.localizedDescription, tone: .error)
        }
    }

    public func loadMyDriveRoot() async {
        browseMode = .myDrive
        currentShareSession = nil
        let rootFid = (activePan == .aliyun) ? "root" : (activePan == .xunlei ? "" : "0")
        breadcrumbs = [(rootFid, "我的\(activePan.displayName)")]
        await openDirectory(fid: rootFid, name: nil, pushBreadcrumb: false)
    }

    public func openDirectory(fid: String, name: String?, pushBreadcrumb: Bool = true) async {
        isBusyParsing = true
        defer { isBusyParsing = false }

        let provider = registry.provider(for: activePan)
        let acc = activeAccount(for: activePan)

        do {
            let entries: [PanFileEntry]
            if browseMode == .share, let session = currentShareSession {
                entries = try await provider.listShareFiles(session: session, parentFid: fid, account: acc)
            } else {
                guard let acc else {
                    currentEntries = []
                    showToast("请先登录\(activePan.displayName)", tone: .warning)
                    return
                }
                entries = try await provider.listMyDrive(parentFid: fid, account: acc)
            }
            currentEntries = entries
            selectedEntryIds.removeAll()
            lastSelectedIndex = nil
            if pushBreadcrumb, let name {
                breadcrumbs.append((fid, name))
            }
        } catch {
            markAccountNeedsRenewIfAuthExpired(panKind: activePan, error: error)
            showToast("读取目录失败：\(error.localizedDescription)", tone: .error)
            log("读取目录失败：\(error.localizedDescription)", level: "ERROR", category: "Browse")
        }
    }

    public func navigateUp() async {
        guard breadcrumbs.count > 1 else { return }
        breadcrumbs.removeLast()
        if let target = breadcrumbs.last {
            await openDirectory(fid: target.fid, name: nil, pushBreadcrumb: false)
        }
    }

    public func navigateToBreadcrumb(index: Int) async {
        guard breadcrumbs.indices.contains(index) else { return }
        breadcrumbs = Array(breadcrumbs.prefix(index + 1))
        await openDirectory(fid: breadcrumbs[index].fid, name: nil, pushBreadcrumb: false)
    }

    public func refreshCurrentDirectory() async {
        if browseMode == .share, currentShareSession == nil, !shareUrlInput.isEmpty {
            await parseShareLink()
            return
        }
        if let cur = breadcrumbs.last {
            await openDirectory(fid: cur.fid, name: nil, pushBreadcrumb: false)
        }
    }

    public func deleteSelectedCloudFiles() async {
        guard browseMode == .myDrive, let acc = activeAccount(for: activePan) else { return }
        let selected = selectedEntries
        guard !selected.isEmpty else { return }
        do {
            try await registry.provider(for: activePan).deleteMyDriveFiles(fids: selected.map(\.fid), account: acc)
            showToast("已将 \(selected.count) 项移入网盘回收站", tone: .success)
            await refreshCurrentDirectory()
        } catch {
            showToast("删除失败：\(error.localizedDescription)", tone: .error)
        }
    }

    public func renameCloudFile(entry: PanFileEntry, newName: String) async {
        guard browseMode == .myDrive, let acc = activeAccount(for: activePan) else { return }
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != entry.name else { return }
        do {
            try await registry.provider(for: activePan).renameMyDriveFile(fid: entry.fid, newName: clean, account: acc)
            showToast("重命名成功", tone: .success)
            await refreshCurrentDirectory()
        } catch {
            showToast("重命名失败：\(error.localizedDescription)", tone: .error)
        }
    }

    public var selectedEntries: [PanFileEntry] {
        currentEntries.filter { selectedEntryIds.contains($0.id) }
    }

    public func handleRowClick(index: Int, extendShift: Bool, toggleCommand: Bool) {
        guard currentEntries.indices.contains(index) else { return }
        let id = currentEntries[index].id
        if extendShift, let anchor = lastSelectedIndex, currentEntries.indices.contains(anchor) {
            let low = min(anchor, index)
            let high = max(anchor, index)
            for i in low...high {
                selectedEntryIds.insert(currentEntries[i].id)
            }
        } else if toggleCommand {
            if selectedEntryIds.contains(id) {
                selectedEntryIds.remove(id)
            } else {
                selectedEntryIds.insert(id)
            }
            lastSelectedIndex = index
        } else {
            selectedEntryIds = [id]
            lastSelectedIndex = index
        }
    }

    // MARK: - Favorites & Share History

    public func addFavoriteCurrentShare() {
        guard let ref = PanUrlParser.parse(shareUrlInput) else {
            showToast("当前没有可收藏的有效分享链接", tone: .warning)
            return
        }
        let title = currentShareSession?.title.isEmpty == false ? currentShareSession!.title : "\(ref.kind.displayName) \(ref.shareId)"
        let entry = FavoriteEntry(title: title, shareUrl: ref.canonicalUrl, passcode: ref.passcode, panKind: ref.kind)
        if !favorites.contains(where: { $0.shareUrl == entry.shareUrl }) {
            favorites.insert(entry, at: 0)
            persistFavorites()
            showToast("已收藏当前链接", tone: .success)
        } else {
            showToast("该链接已在收藏夹中", tone: .info)
        }
    }

    public func toggleFavoritePin(_ entry: FavoriteEntry) {
        guard let idx = favorites.firstIndex(where: { $0.id == entry.id }) else { return }
        favorites[idx].isPinned.toggle()
        favorites.sort { ($0.isPinned ? 0 : 1, $0.createdAt) < ($1.isPinned ? 0 : 1, $1.createdAt) }
        persistFavorites()
    }

    public func deleteFavorite(_ entry: FavoriteEntry) {
        favorites.removeAll { $0.id == entry.id }
        persistFavorites()
    }

    private func recordShareHistory(ref: PanShareRef, title: String) {
        shareHistory.removeAll { $0.panKind == ref.kind && $0.shareId == ref.shareId }
        let entry = ShareHistoryEntry(
            title: title.isEmpty ? "\(ref.kind.displayName) \(ref.shareId)" : title,
            shareId: ref.shareId,
            shareUrl: ref.canonicalUrl,
            passcode: ref.passcode,
            panKind: ref.kind
        )
        shareHistory.insert(entry, at: 0)
        if shareHistory.count > 100 { shareHistory = Array(shareHistory.prefix(100)) }
        persistShareHistory()
    }

    public func toggleShareHistoryPin(_ entry: ShareHistoryEntry) {
        guard let idx = shareHistory.firstIndex(where: { $0.id == entry.id }) else { return }
        shareHistory[idx].isPinned.toggle()
        persistShareHistory()
    }

    public func deleteShareHistory(_ entry: ShareHistoryEntry) {
        shareHistory.removeAll { $0.id == entry.id }
        persistShareHistory()
    }

    public func clearShareHistory() {
        shareHistory.removeAll()
        persistShareHistory()
    }

    // MARK: - Direct Links & Enqueue Downloads

    public func enqueueDownload(entries: [PanFileEntry], noSave: Bool) async {
        guard !entries.isEmpty else {
            showToast("请先选择要下载的文件", tone: .warning)
            return
        }
        isBusyParsing = true
        defer { isBusyParsing = false }

        let kind = activePan
        let provider = registry.provider(for: kind)
        let acc = activeAccount(for: kind)
        let session = browseMode == .share ? currentShareSession : nil

        do {
            let resolved = try await provider.resolveDownloadLinks(
                files: entries,
                shareSession: session,
                account: acc,
                noSave: noSave,
                saveFolderName: "GeZi"
            )
            let fp = acc?.identityFingerprint ?? "\(kind.rawValue):guest"
            let savedCleanupSet = Set(resolved.savedCleanupFids)
            let anyFileMatched = resolved.links.contains { savedCleanupSet.contains($0.fid) }
            let fetchedAt = Date()

            for (idx, link) in resolved.links.enumerated() {
                let cleanupIds: [String]
                if anyFileMatched {
                    cleanupIds = savedCleanupSet.contains(link.fid) ? [link.fid] : []
                } else {
                    cleanupIds = (idx == resolved.links.count - 1) ? resolved.savedCleanupFids : []
                }
                let matchedShareEntry = (session != nil)
                    ? entries.first(where: { !$0.isDir && ($0.relativePath == link.outputPath || $0.name == link.filename) })
                    : nil
                let task = LiveDownloadTask(
                    link: link,
                    destinationDirectory: settings.downloadDirectory,
                    accountFingerprint: fp,
                    sourceShareUrl: session.map { "\(kind.canonicalShareBase)\($0.shareId)" } ?? "",
                    noSave: noSave,
                    sharePasscode: session?.passcode ?? "",
                    shareFid: matchedShareEntry?.fid ?? "",
                    shareFidToken: matchedShareEntry?.token ?? "",
                    linkFetchedAt: fetchedAt,
                    savedCleanupFids: cleanupIds,
                    cleanupAccount: acc
                )
                tasks.insert(task, at: 0)
            }
            selectedTab = .tasks
            showToast("已加入 \(resolved.links.count) 个下载任务", tone: .success)
            log("入队 \(resolved.links.count) 个任务（\(kind.displayName)，noSave=\(noSave)）", category: "Download")
            scheduleQueuePump()
        } catch {
            markAccountNeedsRenewIfAuthExpired(panKind: kind, error: error)
            showToast("取链失败：\(error.localizedDescription)", tone: .error)
            log("取链失败：\(error.localizedDescription)", level: "ERROR", category: "Download")
        }
    }

    public func fetchDirectLinksOnly(entries: [PanFileEntry]) async {
        guard !entries.isEmpty else {
            showToast("请先选择文件", tone: .warning)
            return
        }
        isBusyParsing = true
        defer { isBusyParsing = false }

        let kind = activePan
        let provider = registry.provider(for: kind)
        let acc = activeAccount(for: kind)
        let session = browseMode == .share ? currentShareSession : nil
        let preferNoSave = provider.capabilities.supportsNoSave

        do {
            let resolved = try await provider.resolveDownloadLinks(
                files: entries,
                shareSession: session,
                account: acc,
                noSave: preferNoSave,
                saveFolderName: "GeZi"
            )
            directLinksToShow = resolved.links
            if !resolved.savedCleanupFids.isEmpty, let acc {
                Task { await provider.cleanupSavedFiles(fids: resolved.savedCleanupFids, account: acc) }
            }
        } catch {
            markAccountNeedsRenewIfAuthExpired(panKind: kind, error: error)
            showToast("获取直链失败：\(error.localizedDescription)", tone: .error)
        }
    }

    // MARK: - Task Queue & Lifecycle

    private func markAccountNeedsRenewIfAuthExpired(panKind: PanKind, error: Error) {
        guard panKind == .xunlei,
              let apiErr = error as? PanApiError,
              apiErr.httpStatus == 401,
              let acc = activeAccount(for: panKind),
              let idx = accounts.firstIndex(where: { $0.id == acc.id }) else {
            return
        }
        accounts[idx].status = .needsRenew
        accounts[idx].statusMessage = apiErr.message
        persistAccounts()
    }

    public func scheduleQueuePump() {
        let runningCount = tasks.filter { $0.status == .downloading }.count
        sleepGuard.update(activeDownloadCount: runningCount)
        let maxConcurrent = max(1, min(3, settings.concurrentTasks))
        guard runningCount < maxConcurrent else { return }

        let slots = maxConcurrent - runningCount
        let queuedBatch = Array(tasks.filter { $0.status == .queued }.suffix(slots))
        let isTiny: (LiveDownloadTask) -> Bool = { $0.totalBytes > 0 && $0.totalBytes < 1 * 1024 * 1024 }
        var projectedByPan: [PanKind: Int] = [:]
        for t in tasks where t.status == .downloading && !isTiny(t) {
            projectedByPan[t.panKind, default: 0] += 1
        }
        for t in queuedBatch where !isTiny(t) {
            projectedByPan[t.panKind, default: 0] += 1
        }
        for task in queuedBatch {
            startTaskWorker(task, plannedSamePan: max(1, projectedByPan[task.panKind] ?? 1))
        }
        sleepGuard.update(activeDownloadCount: tasks.filter { $0.status == .downloading }.count)
    }

    private func startTaskWorker(_ task: LiveDownloadTask, plannedSamePan: Int = 1) {
        guard activeWorkers[task.id] == nil else { return }
        task.status = .downloading
        task.errorMessage = nil

        if task.existingResume == nil,
           let snap = ResumeStore.load(from: URL(fileURLWithPath: task.resumeFilePath)) {
            task.existingResume = snap
            if task.downloadedBytes < snap.downloadedBytes {
                task.downloadedBytes = snap.downloadedBytes
            }
        }

        let isHdd = detectedMediaKind == .hdd
        let panCap = PanConnBudget.effectiveConnections(
            panKind: task.panKind,
            configured: settings.panConnections[task.panKind.rawValue],
            speedTier: settings.speedTier,
            isHdd: isHdd,
            hddCap: settings.hddConnectionCap
        )
        let activeLargeSamePan = tasks.filter {
            $0.status == .downloading
                && $0.panKind == task.panKind
                && !($0.totalBytes > 0 && $0.totalBytes < 1 * 1024 * 1024)
        }.count
        let runningSamePan = max(1, max(plannedSamePan, activeLargeSamePan))
        let conns = PanConnBudget.softCap(panBudget: panCap, panRunning: runningSamePan)

        let worker = Task { [weak self] in
            guard let self else { return }

            // Refresh expired/rejected link or sync newest session Cookie before preflight
            let needsLinkRefresh = task.link.url.isEmpty
                || (task.lastHttpStatus.map { [401, 403, 410, 412, 500, 502, 503, 504].contains($0) } ?? false)
                || Date().timeIntervalSince(task.linkFetchedAt) > 240
            if needsLinkRefresh {
                if let refreshed = await self.refreshDirectLink(for: task, failedHttpStatus: task.lastHttpStatus) {
                    task.link = refreshed
                    task.linkFetchedAt = Date()
                    task.lastHttpStatus = nil
                }
            } else if (task.panKind == .quark || task.panKind == .uc),
                      let acc = self.activeAccount(for: task.panKind),
                      let liveCookie = await self.registry.provider(for: task.panKind).liveCredential(for: acc),
                      !liveCookie.isEmpty {
                task.link.headers["Cookie"] = liveCookie
            }

            let job = DownloadJobRequest(
                taskId: task.id,
                link: task.link,
                destinationDirectory: task.destinationDirectory,
                accountFingerprint: task.accountFingerprint,
                sourceShareUrl: task.sourceShareUrl,
                noSave: task.noSave,
                connections: conns,
                isHdd: isHdd,
                strictHashVerify: self.settings.strictHashVerify,
                followSystemProxy: self.settings.followSystemProxy,
                existingResume: task.existingResume,
                panConnectionLimit: panCap
            )

            do {
                let outcome = try await self.engine.download(
                    job: job,
                    onProgress: { progress in
                        Task { @MainActor in
                            task.downloadedBytes = progress.downloadedBytes
                            if progress.totalBytes > 0 { task.totalBytes = progress.totalBytes }
                            task.speedBytesPerSec = progress.speedBytesPerSec
                            task.etaSeconds = progress.etaSeconds
                            task.activeConnections = progress.activeConnections
                            task.lanes = progress.lanes
                            task.partFilePath = progress.partFilePath
                            task.resumeFilePath = progress.resumeFilePath
                            self.upsertPendingResume(from: task)
                        }
                    },
                    onRefreshLink: { failedStatus in
                        return await self.refreshDirectLink(for: task, failedHttpStatus: failedStatus)
                    }
                )

                await MainActor.run {
                    self.activeWorkers.removeValue(forKey: task.id)
                    switch outcome {
                    case .completed(let destPath, let totalBytes):
                        task.status = .completed
                        task.destinationPath = destPath
                        task.downloadedBytes = totalBytes
                        task.totalBytes = totalBytes
                        task.speedBytesPerSec = 0
                        task.activeConnections = 0
                        self.removePendingResume(taskId: task.id)
                        self.recordHistory(task: task, destPath: destPath, totalBytes: totalBytes)
                        self.log("下载完成：\(task.filename) (\(DownloadSizing.formatBytes(totalBytes)))", category: "Download")
                        self.showToast("下载完成：\(task.filename)", tone: .success)
                        self.sendNotification(title: "下载完成", body: task.filename)
                        self.triggerCloudCleanupIfNeeded(for: task)

                    case .paused(let dlBytes, let total):
                        task.status = .paused
                        task.downloadedBytes = dlBytes
                        if total > 0 { task.totalBytes = total }
                        task.speedBytesPerSec = 0
                        task.activeConnections = 0
                        self.upsertPendingResume(from: task)
                        self.log("已暂停：\(task.filename)", category: "Download")

                    case .canceled:
                        task.status = .canceled
                        task.speedBytesPerSec = 0
                        task.activeConnections = 0
                        self.removePendingResume(taskId: task.id)
                        self.tasks.removeAll { $0.id == task.id }
                        self.log("已取消并清理本地残留：\(task.filename)", category: "Download")
                        self.triggerCloudCleanupIfNeeded(for: task)
                    }
                    self.scheduleQueuePump()
                }
            } catch {
                await MainActor.run {
                    self.activeWorkers.removeValue(forKey: task.id)
                    task.status = .failed
                    task.speedBytesPerSec = 0
                    task.activeConnections = 0
                    task.errorMessage = error.localizedDescription
                    task.lastFailedAt = Date()
                    if let de = error as? DownloadEngineError {
                        task.lastHttpStatus = de.httpStatus
                    }
                    task.existingResume = ResumeStore.load(from: URL(fileURLWithPath: task.resumeFilePath)) ?? task.existingResume
                    self.upsertPendingResume(from: task)
                    self.log("下载失败：\(task.filename) — \(error.localizedDescription)", level: "ERROR", category: "Download")
                    self.scheduleQueuePump()
                }
            }
        }
        activeWorkers[task.id] = worker
    }

    private func refreshDirectLink(for task: LiveDownloadTask, failedHttpStatus: Int?) async -> DownloadLink? {
        let provider = registry.provider(for: task.panKind)
        var activeAcc = activeAccount(for: task.panKind)

        // Step 1: On auth/anti-hotlink status codes (or proactive refresh), rotate __puus first for Quark/UC
        if (task.panKind == .quark || task.panKind == .uc),
           let acc = activeAcc,
           failedHttpStatus == nil || [401, 403, 412].contains(failedHttpStatus!) {
            if let refreshedAcc = await provider.forceRefreshSession(for: acc) {
                applyLiveCredentialUpdate(
                    panKind: refreshedAcc.panKind,
                    accountKey: refreshedAcc.id,
                    cookie: refreshedAcc.credential,
                    refreshedAt: refreshedAcc.extraMeta["puusRefreshedAt"]
                )
                activeAcc = refreshedAcc
            }
        }

        let preservedOutputPath = task.link.outputPath.isEmpty ? task.filename : task.link.outputPath

        do {
            // Step 2: Saved files (!noSave) live in the user's own drive — refresh via own fid directly!
            if !task.noSave, let acc = activeAcc, !task.link.fid.isEmpty {
                let ownEntry = PanFileEntry(
                    fid: task.link.fid,
                    name: task.filename,
                    size: task.totalBytes,
                    relativePath: preservedOutputPath
                )
                do {
                    let res = try await provider.resolveDownloadLinks(
                        files: [ownEntry],
                        shareSession: nil,
                        account: acc,
                        noSave: true,
                        saveFolderName: "GeZi"
                    )
                    if var fresh = res.links.first {
                        fresh.outputPath = preservedOutputPath
                        task.link = fresh
                        task.linkFetchedAt = Date()
                        log("已自动刷新直链：\(task.filename)", category: "Download")
                        return fresh
                    }
                } catch {
                    let msg = error.localizedDescription
                    let isMissing = msg.contains("不存在") || msg.contains("已删除") || (error as? PanApiError)?.httpStatus == 404
                    if !isMissing || task.sourceShareUrl.isEmpty || task.shareFid.isEmpty {
                        throw error
                    }
                    // Saved temp file disappeared; fall through to re-save from share below
                }
            }

            // Step 3: No-save share link (or missing saved file fallback with known shareFid)
            if !task.sourceShareUrl.isEmpty, var ref = PanUrlParser.parse(task.sourceShareUrl) {
                if !task.sharePasscode.isEmpty { ref.passcode = task.sharePasscode }
                let session = try await provider.parseShare(ref, account: activeAcc)
                let targetFid = !task.shareFid.isEmpty ? task.shareFid : task.link.fid
                let shareEntry = PanFileEntry(
                    fid: targetFid,
                    name: task.filename,
                    size: task.totalBytes,
                    token: task.shareFidToken,
                    relativePath: preservedOutputPath
                )
                let res = try await provider.resolveDownloadLinks(
                    files: [shareEntry],
                    shareSession: session,
                    account: activeAcc,
                    noSave: task.noSave,
                    saveFolderName: "GeZi"
                )
                if var fresh = res.links.first {
                    fresh.outputPath = preservedOutputPath
                    task.link = fresh
                    task.linkFetchedAt = Date()
                    if !res.savedCleanupFids.isEmpty {
                        task.savedCleanupFids.append(contentsOf: res.savedCleanupFids)
                    }
                    log("已自动刷新直链：\(task.filename)", category: "Download")
                    return fresh
                }
            }
        } catch {
            log("刷新直链失败：\(task.filename) — \(error.localizedDescription)", level: "WARN", category: "Download")
        }
        return nil
    }

    private func triggerCloudCleanupIfNeeded(for task: LiveDownloadTask) {
        guard settings.autoCleanCloudSavedFiles, !task.savedCleanupFids.isEmpty, let acc = task.cleanupAccount else { return }
        let fids = task.savedCleanupFids
        let provider = registry.provider(for: task.panKind)
        task.savedCleanupFids = []
        Task {
            await provider.cleanupSavedFiles(fids: fids, account: acc)
        }
    }

    public func pauseTask(_ task: LiveDownloadTask) {
        Task { await engine.requestPause(taskId: task.id) }
    }

    public func resumeTask(_ task: LiveDownloadTask) {
        if let snap = ResumeStore.load(from: URL(fileURLWithPath: task.resumeFilePath)) {
            if let acc = activeAccount(for: task.panKind),
               !snap.accountFingerprint.isEmpty,
               snap.accountFingerprint != acc.identityFingerprint {
                showToast("提示：该断点由另一个账号创建（\(snap.accountFingerprint)），若鉴权失败请切回原账号", tone: .warning)
            }
            task.existingResume = snap
        }
        task.status = .queued
        task.errorMessage = nil
        scheduleQueuePump()
    }

    public func cancelTask(_ task: LiveDownloadTask) {
        if task.status == .downloading {
            Task { await engine.requestCancel(taskId: task.id) }
        } else {
            try? FileManager.default.removeItem(atPath: task.partFilePath)
            ResumeStore.remove(at: URL(fileURLWithPath: task.resumeFilePath))
            removePendingResume(taskId: task.id)
            tasks.removeAll { $0.id == task.id }
            triggerCloudCleanupIfNeeded(for: task)
        }
    }

    public func deleteLocalAndRemove(_ task: LiveDownloadTask) {
        if task.status == .downloading {
            Task { await engine.requestCancel(taskId: task.id) }
        }
        try? FileManager.default.removeItem(atPath: task.partFilePath)
        try? FileManager.default.removeItem(atPath: task.destinationPath)
        ResumeStore.remove(at: URL(fileURLWithPath: task.resumeFilePath))
        removePendingResume(taskId: task.id)
        tasks.removeAll { $0.id == task.id }
    }

    public func pauseAllTasks() {
        for t in tasks where t.status == .downloading || t.status == .queued {
            if t.status == .downloading {
                pauseTask(t)
            } else {
                t.status = .paused
            }
        }
    }

    public func clearCompletedTasks() {
        tasks.removeAll { $0.status == .completed }
    }

    public func resumePendingBatch(_ entries: [PendingResumeEntry]) {
        for entry in entries {
            guard let snap = ResumeStore.load(from: URL(fileURLWithPath: entry.resumeFilePath)) else { continue }
            if tasks.contains(where: { $0.resumeFilePath == entry.resumeFilePath && ($0.status == .downloading || $0.status == .queued) }) {
                continue
            }
            let link = DownloadLink(
                panKind: snap.panKind,
                fid: snap.fid,
                filename: snap.filename,
                outputPath: snap.filename,
                url: snap.url,
                headers: snap.headers,
                size: snap.totalBytes
            )
            let task = LiveDownloadTask(
                id: snap.taskId,
                link: link,
                destinationDirectory: (snap.destinationPath as NSString).deletingLastPathComponent,
                accountFingerprint: snap.accountFingerprint,
                sourceShareUrl: snap.sourceShareUrl,
                noSave: snap.noSave,
                linkFetchedAt: snap.updatedAt,
                status: .queued,
                downloadedBytes: snap.downloadedBytes,
                existingResume: snap
            )
            tasks.insert(task, at: 0)
        }
        selectedTab = .tasks
        scheduleQueuePump()
    }

    private func upsertPendingResume(from task: LiveDownloadTask) {
        let entry = PendingResumeEntry(
            id: task.id,
            filename: task.filename,
            destinationPath: task.destinationPath,
            partFilePath: task.partFilePath,
            resumeFilePath: task.resumeFilePath,
            totalBytes: task.totalBytes,
            downloadedBytes: task.downloadedBytes,
            panKind: task.panKind,
            accountFingerprint: task.accountFingerprint,
            sourceShareUrl: task.sourceShareUrl,
            fid: task.link.fid,
            noSave: task.noSave,
            updatedAt: Date()
        )
        if let idx = pendingResumes.firstIndex(where: { $0.id == entry.id }) {
            pendingResumes[idx] = entry
        } else {
            pendingResumes.insert(entry, at: 0)
        }
        persistPendingResumes()
    }

    private func removePendingResume(taskId: String) {
        pendingResumes.removeAll { $0.id == taskId }
        persistPendingResumes()
    }

    private func recordHistory(task: LiveDownloadTask, destPath: String, totalBytes: Int64) {
        let entry = HistoryEntry(
            filename: (destPath as NSString).lastPathComponent,
            destinationPath: destPath,
            totalBytes: totalBytes,
            panKind: task.panKind,
            completedAt: Date(),
            sourceUrl: task.sourceShareUrl
        )
        history.insert(entry, at: 0)
        if history.count > 200 { history = Array(history.prefix(200)) }
        persistHistory()
    }

    public func deleteHistoryEntry(_ entry: HistoryEntry) {
        history.removeAll { $0.id == entry.id }
        persistHistory()
    }

    // MARK: - Timers (Clipboard & Auto-Retry)

    private func startBackgroundTimers() {
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkClipboardIfNeeded()
            }
        }
        autoRetryTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkAutoRetryTasks()
            }
        }
        keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 900.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.keepAliveSessionsIfNeeded()
            }
        }
    }

    private func keepAliveSessionsIfNeeded() async {
        let now = Date()
        let iso = ISO8601DateFormatter()
        for acc in accounts where (acc.panKind == .quark || acc.panKind == .uc) && acc.status == .loggedIn {
            let stale: Bool
            if let raw = acc.extraMeta["puusRefreshedAt"], let dt = iso.date(from: raw) {
                stale = now.timeIntervalSince(dt) >= 90 * 60
            } else {
                stale = true
            }
            guard stale else { continue }
            if let refreshed = await registry.provider(for: acc.panKind).forceRefreshSession(for: acc) {
                applyLiveCredentialUpdate(
                    panKind: refreshed.panKind,
                    accountKey: refreshed.id,
                    cookie: refreshed.credential,
                    refreshedAt: refreshed.extraMeta["puusRefreshedAt"]
                )
            }
        }
    }

    private func checkClipboardIfNeeded() {
        guard settings.clipboardAutoParse else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastClipboardChangeCount else { return }
        lastClipboardChangeCount = pb.changeCount

        guard let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty,
              text != lastClipboardParsedUrl,
              let ref = PanUrlParser.parse(text) else {
            return
        }
        lastClipboardParsedUrl = text
        shareUrlInput = text
        if !ref.passcode.isEmpty { passcodeInput = ref.passcode }
        showToast("已从剪贴板识别\(ref.kind.displayName)链接，正在解析…", tone: .info)
        Task { await parseShareLink() }
    }

    private func checkAutoRetryTasks() {
        let now = Date()
        for task in tasks where task.status == .failed {
            guard let failedAt = task.lastFailedAt else { continue }
            let retryable = AutoRetryPolicy.isRetryableFailure(
                httpStatus: task.lastHttpStatus,
                message: task.errorMessage ?? ""
            )
            let elapsed = now.timeIntervalSince(failedAt)
            if AutoRetryPolicy.shouldRetry(retryable: retryable, roundsDone: task.autoRetryRounds, sinceFailure: elapsed) {
                task.autoRetryRounds += 1
                log("自动重试第 \(task.autoRetryRounds) 轮：\(task.filename)", category: "Retry")
                resumeTask(task)
            }
        }
    }

    // MARK: - Update Checker

    public func checkForUpdates() async {
        guard let url = URL(string: "https://api.github.com/repos/huaotem-bot/GeZi-downloader/releases/latest") else { return }
        do {
            let (data, _) = try await PanHttp.send(method: "GET", url: url, headers: ["Accept": "application/vnd.github+json"], timeout: 15)
            if let json = PanHttp.parseJSON(data), let tag = PanJSON.str(json, "tag_name") {
                updateNoticeText = "上游最新版：\(tag)（当前 macOS 原生版对标 v2.4.5）"
                showToast(updateNoticeText!, tone: .info)
            }
        } catch {
            showToast("检查更新失败：\(error.localizedDescription)", tone: .warning)
        }
    }

    public var totalSpeedBytesPerSec: Double {
        tasks.filter { $0.status == .downloading }.reduce(0) { $0 + $1.speedBytesPerSec }
    }

    public var activeDownloadCount: Int {
        tasks.filter { $0.status == .downloading }.count
    }
}
