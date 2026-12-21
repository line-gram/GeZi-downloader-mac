import Foundation
import IOKit

// MARK: - SpeedTier

public enum SpeedTier {
    public static let standard = 0
    public static let boost = 1
    public static let overload = 2
    public static let tierCount = 3

    public static let standardCeiling = 512
    public static let boostCeiling = 1024
    public static let overloadCeiling = 3000

    public static func normalize(_ tier: Int) -> Int {
        if tier < standard { return standard }
        if tier > overload { return overload }
        return tier
    }

    public static func ceiling(for tier: Int) -> Int {
        switch normalize(tier) {
        case boost: return boostCeiling
        case overload: return overloadCeiling
        default: return standardCeiling
        }
    }

    public static func name(for tier: Int) -> String {
        switch normalize(tier) {
        case boost: return "输出"
        case overload: return "超载"
        default: return "标准"
        }
    }

    public static func hint(for tier: Int) -> String {
        switch normalize(tier) {
        case boost:
            return "输出：单文件最多 1024 条连接。连接多、并发高，适合大文件赶时间。"
        case overload:
            return "超载：单文件最多 3000 条连接。极限压榨带宽，对路由器和网盘风控压力最大。"
        default:
            return "标准：单文件最多 512 条连接。最稳，也最不容易触发网盘限流。"
        }
    }

    public static func clamp(_ threads: Int, tier: Int) -> Int {
        if threads <= 0 { return threads }
        return min(threads, ceiling(for: tier))
    }

    public static let allConnectionPresets: [Int] = [
        1, 2, 4, 8, 16, 32, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048, 3000, 4096
    ]

    public static func visiblePresets(from allPresets: [Int] = allConnectionPresets, tier: Int) -> [Int] {
        let cap = ceiling(for: tier)
        let filtered = allPresets.filter { $0 <= cap }
        if !filtered.isEmpty { return filtered }
        if let minVal = allPresets.min() { return [minVal] }
        return [1]
    }
}

// MARK: - PanConnBudget

public enum PanConnBudget {
    public static let maxPhysicalConcurrency = 4096
    public static let minBlockingFloor = 16

    public static func recommendedDefault(for kind: PanKind) -> Int {
        switch kind {
        case .quark: return 512
        case .uc: return 256
        case .aliyun: return 64
        case .xunlei: return 16
        }
    }

    public static func softCap(panBudget: Int, panRunning: Int) -> Int {
        guard panBudget > 0 else { return 1 }
        let running = max(1, panRunning)
        let share = max(1, panBudget / running)
        return max(1, min(panBudget, share * 2))
    }

    public static func blockingMinimum(panBudget: Int, panRunning: Int) -> Int {
        guard panBudget > 0 else { return 1 }
        let running = max(1, panRunning)
        let share = max(1, panBudget / running)
        return min(share, minBlockingFloor)
    }

    public static func effectiveConnections(
        panKind: PanKind,
        configured: Int?,
        speedTier: Int,
        isHdd: Bool,
        hddCap: Int
    ) -> Int {
        let base = configured ?? recommendedDefault(for: panKind)
        var capped = SpeedTier.clamp(max(1, base), tier: speedTier)
        capped = min(capped, maxPhysicalConcurrency)
        if isHdd {
            capped = min(capped, max(1, hddCap))
        }
        return max(1, capped)
    }
}

// MARK: - DownloadSizing

public enum DownloadSizing {
    public static let targetSeconds: Double = 5.0
    public static let maxSliceBytes: Int64 = 4 * 1024 * 1024
    public static let minSliceBytes: Int64 = 256 * 1024
    public static let defaultInflightCap = 512

    public static func trustsExpectedHash(for kind: PanKind) -> Bool {
        // Quark's API-reported MD5 is known to differ from CDN payload bytes in upstream testing.
        kind != .quark
    }

    public static func recommendedConnections(for fileBytes: Int64, maxAllowed: Int) -> Int {
        let cap = max(1, maxAllowed)
        guard fileBytes > 0 else { return min(cap, 8) }
        if fileBytes < 512 * 1024 { return 1 }
        let maxBySlice = Int(max(1, fileBytes / minSliceBytes))
        return max(1, min(cap, maxBySlice))
    }

    public static func initialChunkBytes(fileBytes: Int64, connections: Int) -> Int64 {
        guard fileBytes > 0 else { return maxSliceBytes }
        let conns = max(1, connections)
        let raw = fileBytes / Int64(conns)
        return max(minSliceBytes, min(maxSliceBytes * 4, raw))
    }

    public static func availableDiskBytes(atDirectory path: String) -> Int64? {
        var checkURL = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: checkURL.path) {
            let parent = checkURL.deletingLastPathComponent()
            if parent.path == checkURL.path { break }
            checkURL = parent
        }
        guard let values = try? checkURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else {
            return nil
        }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let basic = values.volumeAvailableCapacity {
            return Int64(basic)
        }
        return nil
    }

    public static func hasEnoughDiskSpace(requiredBytes: Int64, atDirectory path: String) -> (ok: Bool, available: Int64?) {
        guard requiredBytes > 0 else { return (true, availableDiskBytes(atDirectory: path)) }
        guard let avail = availableDiskBytes(atDirectory: path) else {
            return (true, nil)
        }
        // Leave 64 MB breathing room
        return (avail >= requiredBytes + 64 * 1024 * 1024, avail)
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 0 { return "0 B" }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var idx = 0
        while value >= 1024.0 && idx < units.count - 1 {
            value /= 1024.0
            idx += 1
        }
        if idx == 0 { return "\(bytes) B" }
        return String(format: value >= 100 ? "%.0f %@" : "%.2f %@", value, units[idx])
    }

    public static func formatSpeed(_ bytesPerSec: Double) -> String {
        if bytesPerSec <= 0 { return "0 B/s" }
        return "\(formatBytes(Int64(bytesPerSec)))/s"
    }

    public static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "--" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

// MARK: - DiskMediaDetector

public enum DiskMediaKind: String, Sendable {
    case ssd
    case hdd
    case unknown

    public var displayName: String {
        switch self {
        case .ssd: return "固态硬盘 (SSD)"
        case .hdd: return "机械硬盘 (HDD)"
        case .unknown: return "未知介质（按 SSD 处理）"
        }
    }
}

public enum DiskMediaDetector {
    /// Detects whether the volume containing `path` is rotational HDD or SSD on macOS.
    public static func detect(path: String) -> DiskMediaKind {
        var checkPath = path
        while !FileManager.default.fileExists(atPath: checkPath) {
            let parent = (checkPath as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == checkPath { break }
            checkPath = parent
        }

        // Fast check: diskutil info -plist on the mount point or path
        let url = URL(fileURLWithPath: checkPath)
        let mountPath = (try? url.resourceValues(forKeys: [.volumeURLKey]).volume?.path) ?? checkPath

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["info", "-plist", mountPath]
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = Pipe()

        do {
            try process.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus == 0,
               let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
                if let solidState = plist["SolidState"] as? Bool {
                    return solidState ? .ssd : .hdd
                }
                if let bus = plist["BusProtocol"] as? String {
                    let upper = bus.uppercased()
                    if upper.contains("APPLE FABRIC") || upper.contains("NVME") {
                        return .ssd
                    }
                }
            }
        } catch {
            // Non-fatal: fall through to default SSD on Apple Silicon / unknown volumes.
        }
        return .ssd
    }
}

// MARK: - ShareProbeClassifier

public enum ShareProbeStatus: String, Sendable {
    case valid
    case invalid
    case unknown
}

public struct ShareProbeResult: Sendable {
    public let status: ShareProbeStatus
    public let reason: String

    public init(status: ShareProbeStatus, reason: String) {
        self.status = status
        self.reason = reason
    }
}

public enum ShareProbeClassifier {
    public static func looksLikeAccountIssue(_ message: String?) -> Bool {
        guard let message, !message.isEmpty else { return false }
        let lower = message.lowercased()
        let markers = ["登录", "账号", "账户", "未登录", "重新登录", "凭证", "授权", "session", "unauthorized", "token"]
        return markers.contains { lower.contains($0) }
    }

    public static func looksPasscodeError(_ message: String?) -> Bool {
        guard let message, !message.isEmpty else { return false }
        let lower = message.lowercased()
        let mentions = ["提取码", "passcode", "pass_code", "密码", "password"]
        guard mentions.contains(where: { lower.contains($0) }) else { return false }

        let missing = ["需要", "请输入", "未填", "为空", "缺少", "required", "missing", "empty", "need", "please input", "please enter"]
        if missing.contains(where: { lower.contains($0) }) { return false }

        let negative = ["错误", "不对", "无效", "不正确", "有误", "incorrect", "invalid", "wrong", "mismatch", "error"]
        return negative.contains(where: { lower.contains($0) })
    }

    public static func looksInvalidByWording(_ message: String?) -> Bool {
        guard let message, !message.isEmpty else { return false }
        if looksLikeAccountIssue(message) { return false }
        if looksPasscodeError(message) { return true }
        let lower = message.lowercased()
        let markers = ["已失效", "失效", "已取消", "取消分享", "不存在", "已删除", "invalid", "not found", "not exist", "deleted"]
        return markers.contains { lower.contains($0) }
    }

    public static func classify(httpStatus: Int?, message: String?, panName: String) -> ShareProbeResult {
        let who = panName.isEmpty ? "服务端" : panName
        let status = httpStatus ?? 0

        if status == 408 || status == 429 || (500..<600).contains(status) {
            let why = (status == 429 || status == 408) ? "被限流或超时" : "服务端临时故障"
            return ShareProbeResult(status: .unknown, reason: "\(who)暂时判断不了（\(why)），过会儿再试")
        }

        if (status == 401 || status == 403) && !looksInvalidByWording(message) {
            return ShareProbeResult(status: .unknown, reason: "\(who)暂时判断不了（登录态或账号权限问题），请重新登录后再试")
        }

        if looksLikeAccountIssue(message) {
            return ShareProbeResult(status: .unknown, reason: "\(who)暂时判断不了（登录态或账号权限问题），请重新登录后再试")
        }

        if let message, !message.isEmpty {
            let lower = message.lowercased()
            if ["超时", "timeout", "网络", "限流", "请求过于频繁", "稍后"].contains(where: { lower.contains($0) }) {
                return ShareProbeResult(status: .unknown, reason: "\(who)暂时判断不了（网络或限流），过会儿再试")
            }
        }

        if looksInvalidByWording(message) {
            return ShareProbeResult(status: .invalid, reason: "链接已失效，或提取码不对")
        }

        return ShareProbeResult(status: .unknown, reason: "\(who)返回了暂不可判定的错误，请稍后再试")
    }
}

// MARK: - AutoRetryPolicy

public enum AutoRetryPolicy {
    public static let delaySeconds: TimeInterval = 180
    public static let maxRounds = 2

    public static func isRetryableFailure(httpStatus: Int?, message: String) -> Bool {
        let lower = message.lowercased()
        let nonRetryable = ["磁盘空间不足", "hash", "校验失败", "不存在", "已删除", "canceled", "取消"]
        if nonRetryable.contains(where: { lower.contains($0) }) {
            return false
        }
        if let status = httpStatus {
            if status == 404 { return false }
            if [408, 429, 500, 502, 503, 504].contains(status) { return true }
        }
        return true
    }

    public static func shouldRetry(retryable: Bool, roundsDone: Int, sinceFailure: TimeInterval) -> Bool {
        guard retryable, roundsDone < maxRounds, sinceFailure >= 0 else { return false }
        return sinceFailure >= delaySeconds
    }

    public static func describeSkip(retryable: Bool, roundsDone: Int) -> String {
        if !retryable {
            return "这类失败重试也没用（文件已删/磁盘满/内容不符），保留断点等手动重试"
        }
        if roundsDone >= maxRounds {
            return "已自动重试 \(maxRounds) 轮，并非终局，可右键从断点继续下载"
        }
        return "还没到等待间隔"
    }
}

// MARK: - GlobalRateLimiter

public actor GlobalRateLimiter {
    private let fastLimitLock = NSLock()
    nonisolated(unsafe) private var fastLimit: Int64
    private var limitBytesPerSec: Int64
    private var availableTokens: Double = 0
    private var lastRefillTime: TimeInterval

    public init(limitBytesPerSec: Int64 = 0) {
        let normalized = max(0, limitBytesPerSec)
        self.fastLimit = normalized
        self.limitBytesPerSec = normalized
        self.lastRefillTime = ProcessInfo.processInfo.systemUptime
    }

    public nonisolated var isRateLimited: Bool {
        fastLimitLock.lock()
        defer { fastLimitLock.unlock() }
        return fastLimit > 0
    }

    public func updateLimit(_ bytesPerSec: Int64) {
        let normalized = max(0, bytesPerSec)
        fastLimitLock.lock()
        self.fastLimit = normalized
        fastLimitLock.unlock()
        self.limitBytesPerSec = normalized
        self.availableTokens = Double(self.limitBytesPerSec)
        self.lastRefillTime = ProcessInfo.processInfo.systemUptime
    }

    public func currentLimit() -> Int64 {
        limitBytesPerSec
    }

    public func consume(bytes: Int) async {
        guard limitBytesPerSec > 0, bytes > 0 else { return }
        let requested = Double(bytes)

        while true {
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = max(0, now - lastRefillTime)
            lastRefillTime = now
            let rate = Double(limitBytesPerSec)
            availableTokens = min(rate, availableTokens + elapsed * rate)

            if availableTokens >= requested {
                availableTokens -= requested
                return
            }

            let deficit = requested - availableTokens
            let waitSec = min(0.5, max(0.01, deficit / rate))
            try? await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
        }
    }
}
