import Foundation
import GeZiCore

public struct LaneTelemetry: Sendable, Equatable, Identifiable {
    public let id: Int
    public let progress: Double // 0.0...1.0
    public let speedBps: Double
    public let isActive: Bool
}

public actor ChunkPlanner {
    private var chunks: [ResumeChunkSnapshot]
    private var activeIds: Set<Int> = []
    private var laneSpeeds: [Int: Double] = [:]
    private var nextChunkId: Int
    private let totalBytes: Int64
    private let minStealSplitBytes: Int64 = 2 * 1024 * 1024

    public init(totalBytes: Int64, connections: Int, isMediaForStreaming: Bool, isHdd: Bool, existingChunks: [ResumeChunkSnapshot]? = nil) {
        self.totalBytes = totalBytes
        if let existingChunks, !existingChunks.isEmpty {
            self.chunks = existingChunks
            self.nextChunkId = (existingChunks.map(\.id).max() ?? 0) + 1
        } else if totalBytes <= 0 {
            self.chunks = [ResumeChunkSnapshot(id: 0, start: 0, end: -1, downloaded: 0)]
            self.nextChunkId = 1
        } else {
            let count = max(1, min(connections, Int(max(1, totalBytes / DownloadSizing.minSliceBytes))))
            var built: [ResumeChunkSnapshot] = []
            let shouldPrioritizeMoov = isMediaForStreaming && !isHdd && totalBytes > 16 * 1024 * 1024 && count >= 3

            if shouldPrioritizeMoov {
                // Chunk 0: first 8MB for header/moov atom; Last chunk: final 2MB for tail moov atom
                let headSize: Int64 = 8 * 1024 * 1024
                let tailSize: Int64 = 2 * 1024 * 1024
                let midStart = headSize
                let midEnd = totalBytes - tailSize - 1
                built.append(ResumeChunkSnapshot(id: 0, start: 0, end: headSize - 1, downloaded: 0))
                let midCount = max(1, count - 2)
                let midLen = midEnd - midStart + 1
                let slice = midLen / Int64(midCount)
                var cur = midStart
                for i in 0..<midCount {
                    let end = (i == midCount - 1) ? midEnd : (cur + slice - 1)
                    built.append(ResumeChunkSnapshot(id: i + 1, start: cur, end: end, downloaded: 0))
                    cur = end + 1
                }
                built.append(ResumeChunkSnapshot(id: midCount + 1, start: midEnd + 1, end: totalBytes - 1, downloaded: 0))
            } else {
                let slice = totalBytes / Int64(count)
                var cur: Int64 = 0
                for i in 0..<count {
                    let end = (i == count - 1) ? (totalBytes - 1) : (cur + slice - 1)
                    built.append(ResumeChunkSnapshot(id: i, start: cur, end: end, downloaded: 0))
                    cur = end + 1
                }
            }
            self.chunks = built
            self.nextChunkId = built.count
        }
    }

    public func nextWorkChunk() -> ResumeChunkSnapshot? {
        // 1. Pick first unstarted or incomplete non-active chunk (preferring chunk 0 & tail for streaming)
        if let idx = chunks.firstIndex(where: { !$0.isCompleted && !activeIds.contains($0.id) }) {
            activeIds.insert(chunks[idx].id)
            return chunks[idx]
        }

        // 2. Work stealing: find active chunk with largest remaining bytes >= minStealSplitBytes
        var bestIdx: Int?
        var bestRemaining: Int64 = 0
        for idx in chunks.indices {
            let c = chunks[idx]
            if activeIds.contains(c.id) && c.remaining >= minStealSplitBytes && c.remaining > bestRemaining {
                bestRemaining = c.remaining
                bestIdx = idx
            }
        }
        guard let targetIdx = bestIdx else { return nil }

        let target = chunks[targetIdx]
        let splitPoint = target.currentOffset + (target.remaining / 2)
        guard splitPoint > target.currentOffset && splitPoint <= target.end else {
            return nil
        }

        let oldEnd = target.end
        chunks[targetIdx].end = splitPoint - 1
        let stolen = ResumeChunkSnapshot(id: nextChunkId, start: splitPoint, end: oldEnd, downloaded: 0)
        nextChunkId += 1
        chunks.append(stolen)
        activeIds.insert(stolen.id)
        return stolen
    }

    public func reportProgress(chunkId: Int, additionalBytes: Int64, speedBps: Double) -> (acceptedBytes: Int64, chunkEndReached: Bool) {
        guard let idx = chunks.firstIndex(where: { $0.id == chunkId }) else {
            return (0, true)
        }
        let maxAllow = chunks[idx].end >= 0 ? chunks[idx].remaining : additionalBytes
        let accepted = min(additionalBytes, maxAllow)
        chunks[idx].downloaded += accepted
        laneSpeeds[chunkId] = speedBps
        let done = chunks[idx].end >= 0 && chunks[idx].remaining == 0
        return (accepted, done)
    }

    public func markChunkStopped(chunkId: Int) {
        activeIds.remove(chunkId)
        laneSpeeds[chunkId] = 0
    }

    public func currentEnd(for chunkId: Int) -> Int64? {
        chunks.first(where: { $0.id == chunkId })?.end
    }

    public func isAllCompleted() -> Bool {
        if totalBytes <= 0 {
            return chunks.allSatisfy { $0.downloaded > 0 && !activeIds.contains($0.id) }
        }
        return chunks.allSatisfy { $0.isCompleted }
    }

    public func snapshotChunks() -> [ResumeChunkSnapshot] {
        chunks
    }

    public func totalDownloadedBytes() -> Int64 {
        chunks.reduce(0) { $0 + $1.downloaded }
    }

    public func laneTelemetries(limit: Int = 32) -> [LaneTelemetry] {
        chunks.prefix(limit).map { c in
            let len = max(1, c.end - c.start + 1)
            let prog = c.end < 0 ? 0.5 : min(1.0, Double(c.downloaded) / Double(len))
            return LaneTelemetry(
                id: c.id,
                progress: prog,
                speedBps: laneSpeeds[c.id] ?? 0,
                isActive: activeIds.contains(c.id)
            )
        }
    }
}
