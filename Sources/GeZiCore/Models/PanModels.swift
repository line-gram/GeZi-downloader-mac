import Foundation

// MARK: - PanKind

public enum PanKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case quark
    case uc
    case aliyun
    case xunlei

    public var id: String { rawValue }

    public var index: Int {
        switch self {
        case .quark: return 0
        case .uc: return 1
        case .aliyun: return 2
        case .xunlei: return 3
        }
    }

    public init(index: Int) {
        switch index {
        case 1: self = .uc
        case 2: self = .aliyun
        case 3: self = .xunlei
        default: self = .quark
        }
    }

    public var displayName: String {
        switch self {
        case .quark: return "夸克网盘"
        case .uc: return "UC网盘"
        case .aliyun: return "阿里云盘"
        case .xunlei: return "迅雷云盘"
        }
    }

    public var shortName: String {
        switch self {
        case .quark: return "夸克"
        case .uc: return "UC"
        case .aliyun: return "阿里"
        case .xunlei: return "迅雷"
        }
    }

    public var canonicalShareBase: String {
        switch self {
        case .quark: return "https://pan.quark.cn/s/"
        case .uc: return "https://drive.uc.cn/s/"
        case .aliyun: return "https://www.alipan.com/s/"
        case .xunlei: return "https://pan.xunlei.com/s/"
        }
    }

    public var loginHint: String {
        switch self {
        case .quark: return "扫码或内嵌登录"
        case .uc: return "内嵌登录或粘贴 Cookie"
        case .aliyun: return "内嵌登录或粘贴令牌"
        case .xunlei: return "内嵌登录或粘贴令牌"
        }
    }

    public var registerURL: URL {
        switch self {
        case .quark: return URL(string: "https://pan.quark.cn/")!
        case .uc: return URL(string: "https://drive.uc.cn/")!
        case .aliyun: return URL(string: "https://www.alipan.com/")!
        case .xunlei: return URL(string: "https://pan.xunlei.com/")!
        }
    }

    public var capabilities: PanCapabilities {
        switch self {
        case .quark:
            return PanCapabilities(
                supportsNoSave: true,
                supportsQrLogin: true,
                supportsWebLogin: true,
                supportsRenew: false,
                supportsShareDirectUrl: false
            )
        case .uc:
            return PanCapabilities(
                supportsNoSave: true,
                supportsQrLogin: false,
                supportsWebLogin: true,
                supportsRenew: false,
                supportsShareDirectUrl: false
            )
        case .aliyun:
            return PanCapabilities(
                supportsNoSave: false,
                supportsQrLogin: true,
                supportsWebLogin: true,
                supportsRenew: true,
                supportsShareDirectUrl: false
            )
        case .xunlei:
            return PanCapabilities(
                supportsNoSave: false,
                supportsQrLogin: false,
                supportsWebLogin: true,
                supportsRenew: true,
                supportsShareDirectUrl: true
            )
        }
    }
}

public struct PanCapabilities: Sendable, Equatable {
    public let supportsNoSave: Bool
    public let supportsQrLogin: Bool
    public let supportsWebLogin: Bool
    public let supportsRenew: Bool
    public let supportsShareDirectUrl: Bool

    public init(
        supportsNoSave: Bool,
        supportsQrLogin: Bool,
        supportsWebLogin: Bool,
        supportsRenew: Bool,
        supportsShareDirectUrl: Bool
    ) {
        self.supportsNoSave = supportsNoSave
        self.supportsQrLogin = supportsQrLogin
        self.supportsWebLogin = supportsWebLogin
        self.supportsRenew = supportsRenew
        self.supportsShareDirectUrl = supportsShareDirectUrl
    }
}

// MARK: - Share & File Models

public struct PanShareRef: Codable, Sendable, Equatable {
    public var kind: PanKind
    public var shareId: String
    public var passcode: String
    public var startFid: String
    public var rawUrl: String

    public var hasPasscode: Bool { !passcode.isEmpty }

    public var canonicalUrl: String {
        let base = kind.canonicalShareBase + shareId
        return passcode.isEmpty ? base : "\(base)?pwd=\(passcode)"
    }

    public init(
        kind: PanKind,
        shareId: String,
        passcode: String = "",
        startFid: String = "0",
        rawUrl: String = ""
    ) {
        self.kind = kind
        self.shareId = shareId
        self.passcode = passcode
        self.startFid = startFid.isEmpty ? "0" : startFid
        self.rawUrl = rawUrl
    }
}

public struct ShareSessionInfo: Codable, Sendable, Equatable {
    public var kind: PanKind
    public var shareId: String
    public var stoken: String
    public var title: String
    public var rootFid: String
    public var passcode: String
    public var extra: [String: String]

    public init(
        kind: PanKind,
        shareId: String,
        stoken: String,
        title: String = "",
        rootFid: String = "0",
        passcode: String = "",
        extra: [String: String] = [:]
    ) {
        self.kind = kind
        self.shareId = shareId
        self.stoken = stoken
        self.title = title
        self.rootFid = rootFid
        self.passcode = passcode
        self.extra = extra
    }
}

public struct PanFileEntry: Codable, Sendable, Identifiable, Hashable {
    public var id: String { "\(fid):\(name)" }
    public var fid: String
    public var name: String
    public var size: Int64
    public var isDir: Bool
    public var token: String
    public var directUrl: String?
    public var md5: String?
    public var sha1: String?
    public var sha256: String?
    public var relativePath: String
    public var extra: [String: String]

    public init(
        fid: String,
        name: String,
        size: Int64 = 0,
        isDir: Bool = false,
        token: String = "",
        directUrl: String? = nil,
        md5: String? = nil,
        sha1: String? = nil,
        sha256: String? = nil,
        relativePath: String = "",
        extra: [String: String] = [:]
    ) {
        self.fid = fid
        self.name = name
        self.size = size
        self.isDir = isDir
        self.token = token
        self.directUrl = directUrl
        self.md5 = md5
        self.sha1 = sha1
        self.sha256 = sha256
        self.relativePath = relativePath.isEmpty ? name : relativePath
        self.extra = extra
    }
}

public struct DownloadLink: Codable, Sendable, Identifiable, Equatable {
    public var id: String { "\(fid)::\(outputPath)::\(url.prefix(32))" }
    public var panKind: PanKind
    public var fid: String
    public var filename: String
    public var outputPath: String
    public var url: String
    public var headers: [String: String]
    public var size: Int64
    public var md5: String?
    public var sha1: String?
    public var sha256: String?
    public var expireAt: Date?

    public init(
        panKind: PanKind,
        fid: String = "",
        filename: String,
        outputPath: String = "",
        url: String,
        headers: [String: String] = [:],
        size: Int64 = 0,
        md5: String? = nil,
        sha1: String? = nil,
        sha256: String? = nil,
        expireAt: Date? = nil
    ) {
        self.panKind = panKind
        self.fid = fid
        self.filename = filename
        self.outputPath = outputPath.isEmpty ? filename : outputPath
        self.url = url
        self.headers = headers
        self.size = size
        self.md5 = md5
        self.sha1 = sha1
        self.sha256 = sha256
        self.expireAt = expireAt
    }
}

public struct LinkResolveResult: Sendable {
    public var links: [DownloadLink]
    public var savedCleanupFids: [String]
    public var saveRootFolderId: String?

    public init(links: [DownloadLink], savedCleanupFids: [String] = [], saveRootFolderId: String? = nil) {
        self.links = links
        self.savedCleanupFids = savedCleanupFids
        self.saveRootFolderId = saveRootFolderId
    }
}

// MARK: - Account Models

public enum AccountAuthStatus: String, Codable, Sendable {
    case unknown
    case loggedIn
    case needsRenew
    case expired
}

public struct PanAccount: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var panKind: PanKind
    /// Canonical provider-assigned account identifier (never matched by nickname alone).
    public var accountId: String
    public var nickname: String
    public var avatarUrl: String?
    /// Plaintext credential in memory; encrypted via SecretProtector on disk.
    public var credential: String
    public var usedBytes: Int64
    public var totalBytes: Int64
    public var status: AccountAuthStatus
    public var statusMessage: String?
    public var extraMeta: [String: String]
    public var lastVerifiedAt: Date?

    public var identityFingerprint: String {
        AccountIdentity.fingerprint(panKind: panKind, accountId: accountId, nickname: nickname)
    }

    public init(
        id: String = UUID().uuidString,
        panKind: PanKind,
        accountId: String = "",
        nickname: String = "",
        avatarUrl: String? = nil,
        credential: String,
        usedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        status: AccountAuthStatus = .unknown,
        statusMessage: String? = nil,
        extraMeta: [String: String] = [:],
        lastVerifiedAt: Date? = nil
    ) {
        self.id = id
        self.panKind = panKind
        self.accountId = accountId
        self.nickname = nickname
        self.avatarUrl = avatarUrl
        self.credential = credential
        self.usedBytes = usedBytes
        self.totalBytes = totalBytes
        self.status = status
        self.statusMessage = statusMessage
        self.extraMeta = extraMeta
        self.lastVerifiedAt = lastVerifiedAt
    }
}

public enum AccountIdentity {
    public static func fingerprint(panKind: PanKind, accountId: String, nickname: String) -> String {
        let canonical = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !canonical.isEmpty {
            return "\(panKind.rawValue):id:\(canonical)"
        }
        return "\(panKind.rawValue):nick:\(nickname.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    public static func matches(_ a: PanAccount, _ b: PanAccount) -> Bool {
        guard a.panKind == b.panKind else { return false }
        let aid = a.accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        let bid = b.accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !aid.isEmpty && !bid.isEmpty {
            return aid == bid
        }
        return a.id == b.id
    }
}

public struct AccountVerifyResult: Sendable {
    public var account: PanAccount
    public var isValid: Bool
    public var errorMessage: String?

    public init(account: PanAccount, isValid: Bool, errorMessage: String? = nil) {
        self.account = account
        self.isValid = isValid
        self.errorMessage = errorMessage
    }
}

// MARK: - Settings & Persistence Records

public enum AppThemeMode: String, Codable, CaseIterable, Sendable {
    case light
    case dark
    case system

    public var displayName: String {
        switch self {
        case .light: return "浅色"
        case .dark: return "深色"
        case .system: return "跟随系统"
        }
    }
}

public enum CloseBehavior: String, Codable, CaseIterable, Sendable {
    case ask
    case minimizeToMenuBar
    case quit

    public var displayName: String {
        switch self {
        case .ask: return "每次询问"
        case .minimizeToMenuBar: return "最小化到菜单栏（后台继续下载）"
        case .quit: return "直接退出程序"
        }
    }
}

public enum LogVerbosity: String, Codable, CaseIterable, Sendable {
    case brief
    case verbose

    public var displayName: String {
        switch self {
        case .brief: return "简要"
        case .verbose: return "详细"
        }
    }
}

public enum PlayerPreference: String, Codable, CaseIterable, Sendable {
    case auto
    case vlc
    case iina
    case system

    public var displayName: String {
        switch self {
        case .auto: return "自动（优先 VLC / IINA）"
        case .vlc: return "VLC"
        case .iina: return "IINA"
        case .system: return "系统默认播放器"
        }
    }
}

public struct AppSettings: Codable, Sendable, Equatable {
    public var speedTier: Int
    public var panConnections: [String: Int]
    public var concurrentTasks: Int
    public var hddConnectionCap: Int
    public var globalSpeedLimitBytesPerSec: Int64
    public var followSystemProxy: Bool
    public var enableLinkPool: Bool
    public var downloadDirectory: String
    public var autoCleanCloudSavedFiles: Bool
    public var strictHashVerify: Bool
    public var themeMode: AppThemeMode
    public var closeBehavior: CloseBehavior
    public var clipboardAutoParse: Bool
    public var logVerbosity: LogVerbosity
    public var playerPreference: PlayerPreference

    public static var defaultDownloadDirectory: String {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        return downloads.appendingPathComponent("GeZi", isDirectory: true).path
    }

    public static var `default`: AppSettings {
        AppSettings(
            speedTier: SpeedTier.standard,
            panConnections: [
                PanKind.quark.rawValue: PanConnBudget.recommendedDefault(for: .quark),
                PanKind.uc.rawValue: PanConnBudget.recommendedDefault(for: .uc),
                PanKind.aliyun.rawValue: PanConnBudget.recommendedDefault(for: .aliyun),
                PanKind.xunlei.rawValue: PanConnBudget.recommendedDefault(for: .xunlei)
            ],
            concurrentTasks: 3,
            hddConnectionCap: 32,
            globalSpeedLimitBytesPerSec: 0,
            followSystemProxy: true,
            enableLinkPool: false,
            downloadDirectory: defaultDownloadDirectory,
            autoCleanCloudSavedFiles: true,
            strictHashVerify: false,
            themeMode: .system,
            closeBehavior: .ask,
            clipboardAutoParse: false,
            logVerbosity: .brief,
            playerPreference: .auto
        )
    }

    public func connectionCount(for kind: PanKind) -> Int {
        let raw = panConnections[kind.rawValue] ?? PanConnBudget.recommendedDefault(for: kind)
        let clamped = SpeedTier.clamp(raw, tier: speedTier)
        return max(1, clamped)
    }
}

public enum TaskStatus: String, Codable, Sendable {
    case queued
    case downloading
    case paused
    case completed
    case failed
    case canceled
    case skipped

    public var isTerminalSuccess: Bool { self == .completed }
    public var isActiveOrPending: Bool { self == .queued || self == .downloading }
    public var isFailureOrSkipped: Bool { self == .failed || self == .skipped }
}

public struct HistoryEntry: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var filename: String
    public var destinationPath: String
    public var totalBytes: Int64
    public var panKind: PanKind
    public var completedAt: Date
    public var sourceUrl: String

    public init(
        id: String = UUID().uuidString,
        filename: String,
        destinationPath: String,
        totalBytes: Int64,
        panKind: PanKind,
        completedAt: Date = Date(),
        sourceUrl: String = ""
    ) {
        self.id = id
        self.filename = filename
        self.destinationPath = destinationPath
        self.totalBytes = totalBytes
        self.panKind = panKind
        self.completedAt = completedAt
        self.sourceUrl = sourceUrl
    }
}

public struct FavoriteEntry: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var title: String
    public var shareUrl: String
    public var passcode: String
    public var panKind: PanKind
    public var isPinned: Bool
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        title: String,
        shareUrl: String,
        passcode: String = "",
        panKind: PanKind,
        isPinned: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.shareUrl = shareUrl
        self.passcode = passcode
        self.panKind = panKind
        self.isPinned = isPinned
        self.createdAt = createdAt
    }
}

public struct ShareHistoryEntry: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var title: String
    public var shareId: String
    public var shareUrl: String
    public var passcode: String
    public var panKind: PanKind
    public var isPinned: Bool
    public var visitedAt: Date

    public init(
        id: String = UUID().uuidString,
        title: String,
        shareId: String,
        shareUrl: String,
        passcode: String = "",
        panKind: PanKind,
        isPinned: Bool = false,
        visitedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.shareId = shareId
        self.shareUrl = shareUrl
        self.passcode = passcode
        self.panKind = panKind
        self.isPinned = isPinned
        self.visitedAt = visitedAt
    }
}

public struct PendingResumeEntry: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var filename: String
    public var destinationPath: String
    public var partFilePath: String
    public var resumeFilePath: String
    public var totalBytes: Int64
    public var downloadedBytes: Int64
    public var panKind: PanKind
    public var accountFingerprint: String
    public var sourceShareUrl: String
    public var fid: String
    public var noSave: Bool
    public var updatedAt: Date

    public init(
        id: String,
        filename: String,
        destinationPath: String,
        partFilePath: String,
        resumeFilePath: String,
        totalBytes: Int64,
        downloadedBytes: Int64,
        panKind: PanKind,
        accountFingerprint: String,
        sourceShareUrl: String = "",
        fid: String = "",
        noSave: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.filename = filename
        self.destinationPath = destinationPath
        self.partFilePath = partFilePath
        self.resumeFilePath = resumeFilePath
        self.totalBytes = totalBytes
        self.downloadedBytes = downloadedBytes
        self.panKind = panKind
        self.accountFingerprint = accountFingerprint
        self.sourceShareUrl = sourceShareUrl
        self.fid = fid
        self.noSave = noSave
        self.updatedAt = updatedAt
    }
}
