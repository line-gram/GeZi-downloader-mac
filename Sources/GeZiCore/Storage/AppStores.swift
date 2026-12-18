import Foundation

// MARK: - AtomicFile

public enum AtomicFile {
    public static func write(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        try data.write(to: tmp, options: .atomic)
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: url)
        }
    }

    public static func encodeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        try write(data, to: url)
    }

    public static func decodeJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }
}

// MARK: - AppPaths

public enum AppPaths {
    public static var appSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("GeZi", isDirectory: true)
    }

    public static var logsDirectory: URL {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        return base.appendingPathComponent("Logs/GeZi", isDirectory: true)
    }

    public static var settingsURL: URL { appSupportDirectory.appendingPathComponent("settings.json") }
    public static var accountsURL: URL { appSupportDirectory.appendingPathComponent("accounts.json") }
    public static var historyURL: URL { appSupportDirectory.appendingPathComponent("history.json") }
    public static var favoritesURL: URL { appSupportDirectory.appendingPathComponent("favorites.json") }
    public static var shareHistoryURL: URL { appSupportDirectory.appendingPathComponent("share_history.json") }
    public static var pendingResumeURL: URL { appSupportDirectory.appendingPathComponent("pending_resume.json") }
    public static var logFileURL: URL { logsDirectory.appendingPathComponent("gezi.log") }
}

// MARK: - AccountStorePersistence

public enum AccountStorePersistence {
    public static func load(from url: URL = AppPaths.accountsURL, protector: SecretProtector = .shared) -> [PanAccount] {
        guard var accounts = AtomicFile.decodeJSON([PanAccount].self, from: url) else {
            return []
        }
        for i in accounts.indices {
            if let plain = try? protector.unprotect(accounts[i].credential) {
                accounts[i].credential = plain
            }
        }
        return accounts
    }

    public static func save(_ accounts: [PanAccount], to url: URL = AppPaths.accountsURL, protector: SecretProtector = .shared) throws {
        var sealed = accounts
        for i in sealed.indices {
            sealed[i].credential = try protector.protect(sealed[i].credential)
        }
        try AtomicFile.encodeJSON(sealed, to: url)
    }
}

// MARK: - LogStore

public struct LogEntry: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let level: String
    public let category: String
    public let message: String
    public let isVerboseOnly: Bool
}

public final class LogStore: @unchecked Sendable {
    public static let shared = LogStore()

    private let lock = NSLock()
    private var entries: [LogEntry] = []
    private var slowEvents: [String] = []
    private let maxEntries = 1500
    private var fileHandle: FileHandle?
    private var idleCloseWorkItem: DispatchWorkItem?
    private let ioQueue = DispatchQueue(label: "com.gezi.mac.logstore")
    private let logURL: URL
    private let dateFormatter: DateFormatter

    public init(logURL: URL = AppPaths.logFileURL) {
        self.logURL = logURL
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        self.dateFormatter = df
    }

    public func log(_ message: String, level: String = "INFO", category: String = "App", verboseOnly: Bool = false) {
        let redacted = LogRedactor.redact(message)
        let entry = LogEntry(
            timestamp: Date(),
            level: level,
            category: category,
            message: redacted,
            isVerboseOnly: verboseOnly
        )

        lock.lock()
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        let line = "[\(dateFormatter.string(from: entry.timestamp))] [\(level)] [\(category)] \(redacted)\n"
        lock.unlock()

        ioQueue.async { [weak self] in
            self?.appendLine(line)
        }
    }

    public func recordSlowOperation(_ description: String, durationMs: Int) {
        let redacted = LogRedactor.redact("\(description) (\(durationMs) ms)")
        lock.lock()
        slowEvents.append("[\(dateFormatter.string(from: Date()))] \(redacted)")
        if slowEvents.count > 100 {
            slowEvents.removeFirst(slowEvents.count - 100)
        }
        lock.unlock()
    }

    public func snapshot(includeVerbose: Bool) -> [LogEntry] {
        lock.lock()
        defer { lock.unlock() }
        if includeVerbose { return entries }
        return entries.filter { !$0.isVerboseOnly }
    }

    public func clearMemory() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    public func exportDiagnosticsPack(settings: AppSettings, accounts: [PanAccount], destinationURL: URL) throws {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("gezi-diag-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        // 1. Redacted log dump
        let currentEntries = snapshot(includeVerbose: true)
        let logText = currentEntries.map { entry in
            "[\(dateFormatter.string(from: entry.timestamp))] [\(entry.level)] [\(entry.category)] \(entry.message)"
        }.joined(separator: "\n")
        try logText.data(using: .utf8)?.write(to: stagingDir.appendingPathComponent("gezi-memory.log"))

        if fm.fileExists(atPath: logURL.path),
           let diskText = try? String(contentsOf: logURL, encoding: .utf8) {
            let redactedDisk = LogRedactor.redact(diskText)
            try redactedDisk.data(using: .utf8)?.write(to: stagingDir.appendingPathComponent("gezi-disk.log"))
        }

        // 2. Redacted settings + system snapshot
        let diskKind = DiskMediaDetector.detect(path: settings.downloadDirectory)
        let availSpace = DownloadSizing.availableDiskBytes(atDirectory: settings.downloadDirectory) ?? -1
        let sysInfo: [String: Any] = [
            "appVersion": "2.4.5-macOS",
            "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "downloadDirMedia": diskKind.rawValue,
            "availableDiskBytes": availSpace,
            "globalSpeedLimitBytesPerSec": settings.globalSpeedLimitBytesPerSec,
            "speedTier": SpeedTier.name(for: settings.speedTier),
            "concurrentTasks": settings.concurrentTasks,
            "hddConnectionCap": settings.hddConnectionCap,
            "panConnections": settings.panConnections,
            "accountsSummary": accounts.map { acc in
                [
                    "pan": acc.panKind.rawValue,
                    "accountId": acc.accountId.isEmpty ? "(none)" : String(acc.accountId.prefix(4)) + "***",
                    "nickname": acc.nickname,
                    "status": acc.status.rawValue
                ]
            }
        ]
        if let jsonData = try? JSONSerialization.data(withJSONObject: sysInfo, options: [.prettyPrinted, .sortedKeys]) {
            try jsonData.write(to: stagingDir.appendingPathComponent("snapshot.json"))
        }

        // 3. Slow operations
        lock.lock()
        let slowText = slowEvents.joined(separator: "\n")
        lock.unlock()
        try slowText.data(using: .utf8)?.write(to: stagingDir.appendingPathComponent("slow-operations.txt"))

        // 4. Zip using /usr/bin/zip
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = stagingDir
        process.arguments = ["-r", "-q", destinationURL.path, "."]
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw NSError(domain: "GeZi.Diagnostics", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "打包诊断包失败 (zip exit \(process.terminationStatus))"
            ])
        }
    }

    private func appendLine(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        do {
            if fileHandle == nil {
                let dir = logURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: logURL.path) {
                    FileManager.default.createFile(atPath: logURL.path, contents: nil)
                }
                fileHandle = try FileHandle(forWritingTo: logURL)
                try fileHandle?.seekToEnd()
            }
            try fileHandle?.write(contentsOf: data)
            try fileHandle?.synchronize()
            scheduleIdleRelease()
        } catch {
            try? fileHandle?.close()
            fileHandle = nil
        }
    }

    private func scheduleIdleRelease() {
        idleCloseWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            try? self?.fileHandle?.close()
            self?.fileHandle = nil
        }
        idleCloseWorkItem = item
        ioQueue.asyncAfter(deadline: .now() + 2.0, execute: item)
    }
}
