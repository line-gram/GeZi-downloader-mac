import Foundation
import GeZiCore

public struct LaneTelemetry: Sendable, Equatable, Identifiable {
    public let id: Int
    public let progress: Double // 0.0...1.0
    public let speedBps: Double
    public let isActive: Bool
}

public enum ChunkWorkOrder: Sendable {
    case work(ResumeChunkSnapshot)
    case wait(TimeInterval)
    case done
}

public final class ChunkPlanner: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [ResumeChunkSnapshot]
    private var activeIds: Set<Int> = []
    private var laneSpeeds: [Int: Double] = [:]
    private var cooldownUntil: [Int: Date] = [:]
    private var consecutiveNoProgressFails: [Int: Int] = [:]
    private var nextChunkId: Int
    private let totalBytes: Int64
    private let minStealSplitBytes: Int64 = 512 * 1024
    private let maxNoProgressRoundsPerChunk: Int

    public init(
        totalBytes: Int64,
        connections: Int,
        isMediaForStreaming: Bool,
        isHdd: Bool,
        existingChunks: [ResumeChunkSnapshot]? = nil,
        maxNoProgressRoundsPerChunk: Int = 5
    ) {
        self.totalBytes = totalBytes
        self.maxNoProgressRoundsPerChunk = max(1, maxNoProgressRoundsPerChunk)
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

    public func nextWorkOrder(now: Date = Date()) -> ChunkWorkOrder {
        lock.lock()
        defer { lock.unlock() }

        // 1. Pick first unstarted or incomplete non-active chunk that is not cooling down
        if let idx = chunks.firstIndex(where: {
            !$0.isCompleted
                && !activeIds.contains($0.id)
                && (cooldownUntil[$0.id] ?? .distantPast) <= now
        }) {
            let cid = chunks[idx].id
            cooldownUntil.removeValue(forKey: cid)
            activeIds.insert(cid)
            return .work(chunks[idx])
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
        if let targetIdx = bestIdx {
            let target = chunks[targetIdx]
            let splitPoint = target.currentOffset + (target.remaining / 2)
            if splitPoint > target.currentOffset && splitPoint <= target.end {
                let oldEnd = target.end
                chunks[targetIdx].end = splitPoint - 1
                let stolen = ResumeChunkSnapshot(id: nextChunkId, start: splitPoint, end: oldEnd, downloaded: 0)
                nextChunkId += 1
                chunks.append(stolen)
                activeIds.insert(stolen.id)
                return .work(stolen)
            }
        }

        // 3. If incomplete non-active chunks are cooling down, wait for the earliest one
        var earliestRemaining: TimeInterval?
        for c in chunks where !c.isCompleted && !activeIds.contains(c.id) {
            if let until = cooldownUntil[c.id], until > now {
                let rem = until.timeIntervalSince(now)
                if let current = earliestRemaining {
                    earliestRemaining = min(current, rem)
                } else {
                    earliestRemaining = rem
                }
            }
        }
        if let minRemaining = earliestRemaining {
            return .wait(max(0.1, min(minRemaining, 10.0)))
        }

        return .done
    }

    public func nextWorkChunk() -> ResumeChunkSnapshot? {
        if case .work(let chunk) = nextWorkOrder() {
            return chunk
        }
        return nil
    }

    public func deferChunk(chunkId: Int, cooldownSeconds: TimeInterval, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        activeIds.remove(chunkId)
        laneSpeeds[chunkId] = 0
        let nextFails = (consecutiveNoProgressFails[chunkId] ?? 0) + 1
        consecutiveNoProgressFails[chunkId] = nextFails
        if nextFails > maxNoProgressRoundsPerChunk {
            cooldownUntil.removeValue(forKey: chunkId)
            return false
        }
        cooldownUntil[chunkId] = now.addingTimeInterval(max(0.2, cooldownSeconds))
        return true
    }

    public func reportProgress(chunkId: Int, additionalBytes: Int64, speedBps: Double) -> (acceptedBytes: Int64, chunkEndReached: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = chunks.firstIndex(where: { $0.id == chunkId }) else {
            return (0, true)
        }
        let maxAllow = chunks[idx].end >= 0 ? chunks[idx].remaining : additionalBytes
        let accepted = min(additionalBytes, maxAllow)
        chunks[idx].downloaded += accepted
        if accepted > 0 {
            consecutiveNoProgressFails[chunkId] = 0
        }
        laneSpeeds[chunkId] = speedBps
        let done = chunks[idx].end >= 0 && chunks[idx].remaining == 0
        return (accepted, done)
    }

    public func markChunkStopped(chunkId: Int) {
        lock.lock()
        defer { lock.unlock() }
        activeIds.remove(chunkId)
        laneSpeeds[chunkId] = 0
        if let c = chunks.first(where: { $0.id == chunkId }), c.isCompleted {
            cooldownUntil.removeValue(forKey: chunkId)
            consecutiveNoProgressFails.removeValue(forKey: chunkId)
        }
    }

    public func currentEnd(for chunkId: Int) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return chunks.first(where: { $0.id == chunkId })?.end
    }

    public func isAllCompleted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if totalBytes <= 0 {
            return chunks.allSatisfy { $0.downloaded > 0 && !activeIds.contains($0.id) }
        }
        return chunks.allSatisfy { $0.isCompleted }
    }

    public func snapshotChunks() -> [ResumeChunkSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return chunks
    }

    public func totalDownloadedBytes() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return chunks.reduce(0) { $0 + $1.downloaded }
    }

    public func laneTelemetries(limit: Int = 32) -> [LaneTelemetry] {
        lock.lock()
        defer { lock.unlock() }
        return chunks.prefix(limit).map { c in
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
