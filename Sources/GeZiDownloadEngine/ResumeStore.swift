import Foundation
import GeZiCore

public struct ResumeChunkSnapshot: Codable, Sendable, Equatable {
    public var id: Int
    public var start: Int64
    public var end: Int64
    public var downloaded: Int64

    public var isCompleted: Bool {
        start + downloaded > end
    }

    public var currentOffset: Int64 {
        start + downloaded
    }

    public var remaining: Int64 {
        max(0, (end - start + 1) - downloaded)
    }

    public init(id: Int, start: Int64, end: Int64, downloaded: Int64 = 0) {
        self.id = id
        self.start = start
        self.end = end
        self.downloaded = downloaded
    }
}

public struct ResumeSnapshot: Codable, Sendable, Equatable {
    public var taskId: String
    public var panKind: PanKind
    public var fid: String
    public var filename: String
    public var destinationPath: String
    public var partFilePath: String
    public var url: String
    public var headers: [String: String]
    public var totalBytes: Int64
    public var etag: String?
    public var accountFingerprint: String
    public var sourceShareUrl: String
    public var noSave: Bool
    public var chunks: [ResumeChunkSnapshot]
    public var updatedAt: Date

    public var downloadedBytes: Int64 {
        chunks.reduce(0) { $0 + $1.downloaded }
    }
}

public enum ResumeStore {
    public static func save(_ snapshot: ResumeSnapshot, to url: URL, protector: SecretProtector = .shared) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let plainData = try encoder.encode(snapshot)
        let sealedData = try protector.protectData(plainData)
        try AtomicFile.write(sealedData, to: url)
    }

    public static func load(from url: URL, protector: SecretProtector = .shared) -> ResumeSnapshot? {
        guard let rawData = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let plain = try? protector.unprotectData(rawData),
           let snap = try? decoder.decode(ResumeSnapshot.self, from: plain) {
            return snap
        }
        return try? decoder.decode(ResumeSnapshot.self, from: rawData)
    }

    public static func remove(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
