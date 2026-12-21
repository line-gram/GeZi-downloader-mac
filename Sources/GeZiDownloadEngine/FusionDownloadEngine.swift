import CryptoKit
import Foundation
import GeZiCore

public struct DownloadEngineError: Error, LocalizedError, Sendable {
    public let message: String
    public let httpStatus: Int?

    public init(_ message: String, httpStatus: Int? = nil) {
        self.message = message
        self.httpStatus = httpStatus
    }

    public var errorDescription: String? { message }
}

public struct DownloadTaskProgress: Sendable {
    public let taskId: String
    public let downloadedBytes: Int64
    public let totalBytes: Int64
    public let speedBytesPerSec: Double
    public let etaSeconds: Double?
    public let activeConnections: Int
    public let lanes: [LaneTelemetry]
    public let partFilePath: String
    public let resumeFilePath: String
}

public enum DownloadExecutionOutcome: Sendable {
    case completed(destinationPath: String, totalBytes: Int64)
    case paused(downloadedBytes: Int64, totalBytes: Int64)
    case canceled
}

public struct DownloadJobRequest: Sendable {
    public let taskId: String
    public let link: DownloadLink
    public let destinationDirectory: String
    public let accountFingerprint: String
    public let sourceShareUrl: String
    public let noSave: Bool
    public let connections: Int
    public let isHdd: Bool
    public let strictHashVerify: Bool
    public let followSystemProxy: Bool
    public let existingResume: ResumeSnapshot?
    public let panConnectionLimit: Int

    public init(
        taskId: String,
        link: DownloadLink,
        destinationDirectory: String,
        accountFingerprint: String,
        sourceShareUrl: String = "",
        noSave: Bool = false,
        connections: Int = 64,
        isHdd: Bool = false,
        strictHashVerify: Bool = false,
        followSystemProxy: Bool = true,
        existingResume: ResumeSnapshot? = nil,
        panConnectionLimit: Int = 0
    ) {
        self.taskId = taskId
        self.link = link
        self.destinationDirectory = destinationDirectory
        self.accountFingerprint = accountFingerprint
        self.sourceShareUrl = sourceShareUrl
        self.noSave = noSave
        self.connections = max(1, connections)
        self.isHdd = isHdd
        self.strictHashVerify = strictHashVerify
        self.followSystemProxy = followSystemProxy
        self.existingResume = existingResume
        self.panConnectionLimit = panConnectionLimit
    }
}

public final class FusionDownloadEngine: @unchecked Sendable {
    private static let sessionPoolSize = 16
    private static let chunkFlushThreshold = 512 * 1024

    private let rateLimiterRef: GlobalRateLimiter
    private let proxyPool: [ChunkStreamClient]
    private let noProxyPool: [ChunkStreamClient]
    private let control = TaskControlRegistry()
    private let connectionPool = PanConnectionPool()

    public var rateLimiter: GlobalRateLimiter { rateLimiterRef }

    public init(rateLimiter: GlobalRateLimiter = GlobalRateLimiter(limitBytesPerSec: 0)) {
        self.rateLimiterRef = rateLimiter
        self.proxyPool = (0..<Self.sessionPoolSize).map { ChunkStreamClient(followSystemProxy: true, index: $0) }
        self.noProxyPool = (0..<Self.sessionPoolSize).map { ChunkStreamClient(followSystemProxy: false, index: $0) }
    }

    private func withConnectionPermit<T: Sendable>(
        panKind: PanKind,
        limit: Int,
        operation: () async throws -> T
    ) async throws -> T {
        try await connectionPool.acquire(panKind: panKind, limit: limit)
        do {
            let value = try await operation()
            await connectionPool.release(panKind: panKind)
            return value
        } catch {
            await connectionPool.release(panKind: panKind)
            throw error
        }
    }

    public func requestPause(taskId: String) async {
        control.markPaused(taskId)
    }

    public func requestCancel(taskId: String) async {
        control.markCanceled(taskId)
    }

    public func download(
        job: DownloadJobRequest,
        onProgress: @escaping @Sendable (DownloadTaskProgress) -> Void,
        onRefreshLink: (@Sendable (Int?) async throws -> DownloadLink?)? = nil
    ) async throws -> DownloadExecutionOutcome {
        control.clear(job.taskId)
        let activePool = job.followSystemProxy ? proxyPool : noProxyPool

        // Resolve paths
        let relPath = sanitizeRelativePath(job.link.outputPath.isEmpty ? job.link.filename : job.link.outputPath)
        let destBaseURL = URL(fileURLWithPath: job.destinationDirectory, isDirectory: true)
        let destURL = destBaseURL.appendingPathComponent(relPath)
        let partURL = URL(fileURLWithPath: destURL.path + ".gezi.part")
        let resumeURL = URL(fileURLWithPath: destURL.path + ".gezi.resume")

        let panLimit = max(1, job.panConnectionLimit > 0 ? job.panConnectionLimit : PanConnBudget.recommendedDefault(for: job.link.panKind))
        let effectiveResume = job.existingResume ?? ResumeStore.load(from: resumeURL)

        var initialLink = job.link
        // Only fall back to resume snapshot URL/headers if caller did not provide a fresh URL.
        if initialLink.url.isEmpty, let existing = effectiveResume, !existing.url.isEmpty {
            initialLink.url = existing.url
            if !existing.headers.isEmpty {
                initialLink.headers = existing.headers
            }
        }
        let linkState = LinkBox(link: initialLink)

        // Preflight probe
        let probe = try await preflightProbe(
            taskId: job.taskId,
            link: initialLink,
            pool: activePool,
            panLimit: panLimit,
            linkState: linkState,
            onRefreshLink: onRefreshLink
        )

        let currentLink = await linkState.current()
        let totalBytes = max(probe.totalBytes, max(currentLink.size, effectiveResume?.totalBytes ?? 0))
        let supportsRanges = probe.supportsRanges && totalBytes > 0

        // Disk space check
        if totalBytes > 0 {
            let space = DownloadSizing.hasEnoughDiskSpace(requiredBytes: totalBytes, atDirectory: job.destinationDirectory)
            if !space.ok {
                let availStr = space.available.map { DownloadSizing.formatBytes($0) } ?? "未知"
                throw DownloadEngineError("磁盘空间不足：需要 \(DownloadSizing.formatBytes(totalBytes))，目标盘剩余 \(availStr)")
            }
        }

        let targetConnections = supportsRanges
            ? DownloadSizing.recommendedConnections(for: totalBytes, maxAllowed: min(job.connections, panLimit))
            : 1

        let ext = (destURL.pathExtension).lowercased()
        let isMedia = ["mp4", "mkv", "mov", "m4v", "ts"].contains(ext)

        // Check existing resume validity
        var resumeChunks: [ResumeChunkSnapshot]? = nil
        if let existing = effectiveResume,
           !existing.chunks.isEmpty,
           FileManager.default.fileExists(atPath: partURL.path),
           existing.totalBytes == totalBytes || totalBytes == 0 {
            resumeChunks = existing.chunks
        }

        let planner = ChunkPlanner(
            totalBytes: totalBytes,
            connections: targetConnections,
            isMediaForStreaming: isMedia,
            isHdd: job.isHdd,
            existingChunks: resumeChunks
        )

        let writer = try CoalescedFileWriter(filePath: partURL.path, expectedSize: totalBytes)

        let initialDownloaded = planner.totalDownloadedBytes()
        if initialDownloaded > 0 {
            onProgress(DownloadTaskProgress(
                taskId: job.taskId,
                downloadedBytes: initialDownloaded,
                totalBytes: totalBytes,
                speedBytesPerSec: 0,
                etaSeconds: nil,
                activeConnections: 0,
                lanes: planner.laneTelemetries(limit: 24),
                partFilePath: partURL.path,
                resumeFilePath: resumeURL.path
            ))
        }

        // Telemetry & Snapshot loop (300ms UI progress, 2.5s non-fsync resume snapshot)
        let stopTelemetry = ManagedBool(false)
        let telemetryTask = Task {
            var lastBytes = planner.totalDownloadedBytes()
            var lastTime = ProcessInfo.processInfo.systemUptime
            var lastSnapshotBytes = lastBytes
            var lastSnapshotTime = lastTime
            var emaSpeed: Double = 0

            while !stopTelemetry.get() {
                try? await Task.sleep(nanoseconds: 300_000_000)
                if stopTelemetry.get() { break }

                let now = ProcessInfo.processInfo.systemUptime
                let dt = max(0.05, now - lastTime)
                let curBytes = planner.totalDownloadedBytes()
                let delta = max(0, curBytes - lastBytes)
                let instSpeed = Double(delta) / dt
                emaSpeed = emaSpeed == 0 ? instSpeed : (emaSpeed * 0.6 + instSpeed * 0.4)
                lastBytes = curBytes
                lastTime = now

                let lanes = planner.laneTelemetries(limit: 24)
                let activeConns = lanes.filter(\.isActive).count
                let eta: Double? = (totalBytes > 0 && emaSpeed > 1)
                    ? Double(max(0, totalBytes - curBytes)) / emaSpeed
                    : nil

                onProgress(DownloadTaskProgress(
                    taskId: job.taskId,
                    downloadedBytes: curBytes,
                    totalBytes: totalBytes,
                    speedBytesPerSec: emaSpeed,
                    etaSeconds: eta,
                    activeConnections: activeConns,
                    lanes: lanes,
                    partFilePath: partURL.path,
                    resumeFilePath: resumeURL.path
                ))

                // 2.5s throttled resume snapshot without blocking download on fsync
                if curBytes > lastSnapshotBytes,
                   (now - lastSnapshotTime) >= 2.5,
                   !control.isPaused(job.taskId) {
                    let chunks = planner.snapshotChunks()
                    let activeLink = await linkState.current()
                    let snap = ResumeSnapshot(
                        taskId: job.taskId,
                        panKind: activeLink.panKind,
                        fid: activeLink.fid,
                        filename: destURL.lastPathComponent,
                        destinationPath: destURL.path,
                        partFilePath: partURL.path,
                        url: activeLink.url,
                        headers: activeLink.headers,
                        totalBytes: totalBytes,
                        etag: probe.etag,
                        accountFingerprint: job.accountFingerprint,
                        sourceShareUrl: job.sourceShareUrl,
                        noSave: job.noSave,
                        chunks: chunks,
                        updatedAt: Date()
                    )
                    try? writer.flushPendingToKernel()
                    if !stopTelemetry.get(), !Task.isCancelled, !control.isCanceled(job.taskId) {
                        try? ResumeStore.save(snap, to: resumeURL)
                        lastSnapshotBytes = curBytes
                        lastSnapshotTime = now
                    }
                }
            }
        }

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                let workerCount = max(1, targetConnections)
                for workerIdx in 0..<workerCount {
                    group.addTask {
                        try await self.workerLoop(
                            taskId: job.taskId,
                            workerIndex: workerIdx,
                            planner: planner,
                            writer: writer,
                            pool: activePool,
                            panLimit: panLimit,
                            linkState: linkState,
                            supportsRanges: supportsRanges,
                            onRefreshLink: onRefreshLink
                        )
                    }
                }
                try await group.waitForAll()
            }
        } catch {
            stopTelemetry.set(true)
            telemetryTask.cancel()
            _ = await telemetryTask.value

            if control.isCanceled(job.taskId) {
                try? writer.close()
                try? FileManager.default.removeItem(at: partURL)
                ResumeStore.remove(at: resumeURL)
                return .canceled
            }

            if control.isPaused(job.taskId) {
                try? writer.flushAndSync()
                let chunks = planner.snapshotChunks()
                let latestLink = await linkState.current()
                let snap = ResumeSnapshot(
                    taskId: job.taskId,
                    panKind: latestLink.panKind,
                    fid: latestLink.fid,
                    filename: destURL.lastPathComponent,
                    destinationPath: destURL.path,
                    partFilePath: partURL.path,
                    url: latestLink.url,
                    headers: latestLink.headers,
                    totalBytes: totalBytes,
                    etag: probe.etag,
                    accountFingerprint: job.accountFingerprint,
                    sourceShareUrl: job.sourceShareUrl,
                    noSave: job.noSave,
                    chunks: chunks,
                    updatedAt: Date()
                )
                try? ResumeStore.save(snap, to: resumeURL)
                try? writer.close()
                return .paused(downloadedBytes: snap.downloadedBytes, totalBytes: totalBytes)
            }

            // Transient or terminal error: honest flush + keep resume snapshot for auto/manual retry
            try? writer.flushAndSync()
            let chunks = planner.snapshotChunks()
            let latestLink = await linkState.current()
            let snap = ResumeSnapshot(
                taskId: job.taskId,
                panKind: latestLink.panKind,
                fid: latestLink.fid,
                filename: destURL.lastPathComponent,
                destinationPath: destURL.path,
                partFilePath: partURL.path,
                url: latestLink.url,
                headers: latestLink.headers,
                totalBytes: totalBytes,
                etag: probe.etag,
                accountFingerprint: job.accountFingerprint,
                sourceShareUrl: job.sourceShareUrl,
                noSave: job.noSave,
                chunks: chunks,
                updatedAt: Date()
            )
            try? ResumeStore.save(snap, to: resumeURL)
            try? writer.close()
            throw error
        }

        stopTelemetry.set(true)
        telemetryTask.cancel()
        _ = await telemetryTask.value

        // Check pause/cancel that raced right at completion
        if control.isCanceled(job.taskId) {
            try? writer.close()
            try? FileManager.default.removeItem(at: partURL)
            ResumeStore.remove(at: resumeURL)
            return .canceled
        }
        if control.isPaused(job.taskId) {
            try? writer.flushAndSync()
            try? writer.close()
            let dl = planner.totalDownloadedBytes()
            return .paused(downloadedBytes: dl, totalBytes: totalBytes)
        }

        try writer.flushAndSync()
        try writer.close()

        // Optional strict hash verification
        let finalLink = await linkState.current()
        if job.strictHashVerify && DownloadSizing.trustsExpectedHash(for: finalLink.panKind) {
            try verifyFileHashIfAvailable(fileURL: partURL, link: finalLink)
        }

        // Atomic move to final destination (resolving filename collisions)
        let finalURL = uniqueDestinationURL(for: destURL)
        try FileManager.default.createDirectory(at: finalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: finalURL.path) {
            try FileManager.default.removeItem(at: finalURL)
        }
        try FileManager.default.moveItem(at: partURL, to: finalURL)
        ResumeStore.remove(at: resumeURL)

        let finalSize = (try? FileManager.default.attributesOfItem(atPath: finalURL.path)[.size] as? Int64) ?? totalBytes
        onProgress(DownloadTaskProgress(
            taskId: job.taskId,
            downloadedBytes: finalSize,
            totalBytes: finalSize,
            speedBytesPerSec: 0,
            etaSeconds: 0,
            activeConnections: 0,
            lanes: [],
            partFilePath: finalURL.path,
            resumeFilePath: resumeURL.path
        ))
        return .completed(destinationPath: finalURL.path, totalBytes: finalSize)
    }

    // MARK: - Worker Loop

    private final class ChunkAttemptState: @unchecked Sendable {
        let lock = NSLock()
        let chunkId: Int
        let startOffset: Int64
        let supportsRanges: Bool
        let urlHost: String
        let planner: ChunkPlanner
        let writer: CoalescedFileWriter

        var buffer = Data()
        var writeOffset: Int64
        var downloadedDelta: Int64 = 0
        var batchStart: TimeInterval
        var authStatus: Int?
        var httpError: DownloadEngineError?
        var endReachedByPlanner = false

        init(
            chunkId: Int,
            startOffset: Int64,
            supportsRanges: Bool,
            urlHost: String,
            planner: ChunkPlanner,
            writer: CoalescedFileWriter
        ) {
            self.chunkId = chunkId
            self.startOffset = startOffset
            self.writeOffset = startOffset
            self.supportsRanges = supportsRanges
            self.urlHost = urlHost
            self.planner = planner
            self.writer = writer
            self.batchStart = ProcessInfo.processInfo.systemUptime
            self.buffer.reserveCapacity(FusionDownloadEngine.chunkFlushThreshold)
        }

        func handleHeaders(_ httpResp: HTTPURLResponse) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            let code = httpResp.statusCode
            if [401, 403, 410, 412].contains(code) {
                authStatus = code
                return false
            }
            if code == 429 || code >= 500 {
                httpError = DownloadEngineError("CDN 返回 HTTP \(code)", httpStatus: code)
                return false
            }
            guard (200..<300).contains(code) else {
                httpError = DownloadEngineError("下载分片失败 (HTTP \(code))", httpStatus: code)
                return false
            }
            if supportsRanges && startOffset > 0 && code == 200 {
                httpError = DownloadEngineError("服务端忽略了 Range 请求，返回 200", httpStatus: 200)
                return false
            }
            return true
        }

        func handleData(_ data: Data) throws -> Bool {
            lock.lock()
            defer { lock.unlock() }
            buffer.append(data)
            if buffer.count >= FusionDownloadEngine.chunkFlushThreshold {
                try flushBufferLocked()
                return !endReachedByPlanner
            }
            return true
        }

        func flushFinal() throws {
            lock.lock()
            defer { lock.unlock() }
            try flushBufferLocked()
        }

        private func flushBufferLocked() throws {
            guard !buffer.isEmpty else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let dt = max(0.001, now - batchStart)
            let bps = Double(buffer.count) / dt
            batchStart = now

            let (accepted, endReached) = planner.reportProgress(
                chunkId: chunkId,
                additionalBytes: Int64(buffer.count),
                speedBps: bps
            )
            if accepted > 0 {
                try writer.write(offset: writeOffset, data: buffer.prefix(Int(accepted)))
                writeOffset += accepted
                downloadedDelta += accepted
            }
            buffer.removeAll(keepingCapacity: true)
            if endReached {
                endReachedByPlanner = true
            }
        }
    }

    private func workerLoop(
        taskId: String,
        workerIndex: Int,
        planner: ChunkPlanner,
        writer: CoalescedFileWriter,
        pool: [ChunkStreamClient],
        panLimit: Int,
        linkState: LinkBox,
        supportsRanges: Bool,
        onRefreshLink: (@Sendable (Int?) async throws -> DownloadLink?)?
    ) async throws {
        let client = pool[workerIndex % pool.count]

        while true {
            if control.isStopped(taskId) || Task.isCancelled {
                throw CancellationError()
            }
            var chunk: ResumeChunkSnapshot
            switch planner.nextWorkOrder() {
            case .done:
                return
            case .wait(let waitSec):
                let sleepSec = min(max(0.1, waitSec), 5.0)
                let sliceNs: UInt64 = 200_000_000
                var remainingNs = UInt64(sleepSec * 1_000_000_000)
                while remainingNs > 0 {
                    if control.isStopped(taskId) || Task.isCancelled {
                        throw CancellationError()
                    }
                    let step = min(remainingNs, sliceNs)
                    try await Task.sleep(nanoseconds: step)
                    remainingNs -= step
                }
                continue
            case .work(let nextChunk):
                chunk = nextChunk
            }

            var retries = 0
            var authRefreshes = 0
            while true {
                if control.isStopped(taskId) || Task.isCancelled {
                    planner.markChunkStopped(chunkId: chunk.id)
                    throw CancellationError()
                }

                // Refresh local end in case work-stealing shrank this chunk
                if let latestEnd = planner.currentEnd(for: chunk.id) {
                    chunk.end = latestEnd
                }
                if chunk.end >= 0 && chunk.currentOffset > chunk.end {
                    planner.markChunkStopped(chunkId: chunk.id)
                    break
                }

                let link = await linkState.current()
                guard let url = URL(string: link.url) else {
                    planner.markChunkStopped(chunkId: chunk.id)
                    throw DownloadEngineError("无效的下载直链")
                }

                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                for (k, v) in link.headers {
                    req.setValue(v, forHTTPHeaderField: k)
                }
                if supportsRanges && chunk.end >= 0 {
                    req.setValue("bytes=\(chunk.currentOffset)-\(chunk.end)", forHTTPHeaderField: "Range")
                }

                let attempt = ChunkAttemptState(
                    chunkId: chunk.id,
                    startOffset: chunk.currentOffset,
                    supportsRanges: supportsRanges,
                    urlHost: url.host ?? "",
                    planner: planner,
                    writer: writer
                )

                var bytesReadThisAttempt: Int64 = 0
                do {
                    try await withConnectionPermit(panKind: link.panKind, limit: panLimit) {
                        try await client.stream(
                            request: req,
                            taskId: taskId,
                            control: control,
                            rateLimiter: rateLimiter,
                            onHeaders: { resp in attempt.handleHeaders(resp) },
                            onData: { data in try attempt.handleData(data) }
                        )
                    }

                    if let status = attempt.authStatus {
                        if authRefreshes < 2,
                           (await linkState.refresh(failedLink: link, httpStatus: status, using: onRefreshLink)) != nil {
                            authRefreshes += 1
                            continue
                        }
                        let suffix = attempt.urlHost.isEmpty ? "" : " · \(attempt.urlHost)"
                        planner.markChunkStopped(chunkId: chunk.id)
                        throw DownloadEngineError("直链鉴权失败 (HTTP \(status)\(suffix))", httpStatus: status)
                    }

                    if let httpError = attempt.httpError {
                        throw httpError
                    }

                    try attempt.flushFinal()
                    bytesReadThisAttempt = attempt.downloadedDelta
                    chunk.downloaded += bytesReadThisAttempt
                    planner.markChunkStopped(chunkId: chunk.id)
                    break
                } catch is CancellationError {
                    try? attempt.flushFinal()
                    chunk.downloaded += attempt.downloadedDelta
                    planner.markChunkStopped(chunkId: chunk.id)
                    throw CancellationError()
                } catch {
                    try? attempt.flushFinal()
                    bytesReadThisAttempt = attempt.downloadedDelta
                    chunk.downloaded += bytesReadThisAttempt

                    if control.isStopped(taskId) || Task.isCancelled {
                        planner.markChunkStopped(chunkId: chunk.id)
                        throw CancellationError()
                    }

                    if let de = error as? DownloadEngineError {
                        let status = de.httpStatus ?? 0
                        if status == 404 || (status == 200 && de.message.contains("忽略了 Range")) {
                            planner.markChunkStopped(chunkId: chunk.id)
                            throw de
                        }
                        if [401, 403, 410, 412].contains(status) {
                            planner.markChunkStopped(chunkId: chunk.id)
                            throw de
                        }
                    }

                    if bytesReadThisAttempt > 0 {
                        retries = 1
                    } else {
                        retries += 1
                    }

                    let httpStatus = (error as? DownloadEngineError)?.httpStatus
                    if let status = httpStatus, (500...504).contains(status), retries == 2 {
                        _ = await linkState.refresh(failedLink: link, httpStatus: status, using: onRefreshLink)
                    }

                    if retries <= 4 {
                        let baseDelay = min(5.0, 0.4 * pow(2.0, Double(retries - 1)))
                        let jitter = Double.random(in: 0.75...1.25)
                        let delayNs = UInt64(baseDelay * jitter * 1_000_000_000)
                        try await Task.sleep(nanoseconds: delayNs)
                        if control.isStopped(taskId) || Task.isCancelled {
                            planner.markChunkStopped(chunkId: chunk.id)
                            throw CancellationError()
                        }
                        continue
                    }

                    let deferred = planner.deferChunk(chunkId: chunk.id, cooldownSeconds: 5.0)
                    if deferred {
                        break
                    }
                    throw error
                }
            }
        }
    }

    // MARK: - Preflight Probe

    private func preflightProbe(
        taskId: String,
        link: DownloadLink,
        pool: [ChunkStreamClient],
        panLimit: Int,
        linkState: LinkBox,
        onRefreshLink: (@Sendable (Int?) async throws -> DownloadLink?)?
    ) async throws -> (totalBytes: Int64, supportsRanges: Bool, etag: String?) {
        let probeClient = pool[0]
        var current = link
        var didAuthRefresh = false
        for attempt in 1...5 {
            if control.isStopped(taskId) || Task.isCancelled {
                throw CancellationError()
            }
            guard let url = URL(string: current.url) else {
                throw DownloadEngineError("无效的下载直链")
            }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            req.httpMethod = "GET"
            for (k, v) in current.headers {
                req.setValue(v, forHTTPHeaderField: k)
            }
            req.setValue("bytes=0-0", forHTTPHeaderField: "Range")

            let httpResp: HTTPURLResponse?
            do {
                httpResp = try await withConnectionPermit(panKind: current.panKind, limit: panLimit) {
                    try await probeClient.probe(request: req, taskId: taskId, control: control)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if attempt < 4 {
                    let baseDelay = min(4.0, 0.4 * pow(2.0, Double(attempt - 1)))
                    let jitter = Double.random(in: 0.75...1.25)
                    try await Task.sleep(nanoseconds: UInt64(baseDelay * jitter * 1_000_000_000))
                    continue
                }
                throw error
            }

            guard let httpResp else {
                return (current.size, false, nil)
            }

            if [401, 403, 410, 412].contains(httpResp.statusCode) {
                if !didAuthRefresh {
                    didAuthRefresh = true
                    if let refreshed = await linkState.refresh(failedLink: current, httpStatus: httpResp.statusCode, using: onRefreshLink) {
                        current = refreshed
                        continue
                    }
                }
                let host = (httpResp.url ?? url).host ?? ""
                let suffix = host.isEmpty ? "" : " · \(host)"
                throw DownloadEngineError("预检直链失败 (HTTP \(httpResp.statusCode)\(suffix))", httpStatus: httpResp.statusCode)
            }

            if httpResp.statusCode == 429 || (500...504).contains(httpResp.statusCode) {
                if attempt < 5 {
                    if attempt >= 2,
                       let refreshed = await linkState.refresh(failedLink: current, httpStatus: httpResp.statusCode, using: onRefreshLink) {
                        current = refreshed
                    }
                    let baseDelay = min(4.0, 0.35 * pow(2.0, Double(attempt - 1)))
                    let jitter = Double.random(in: 0.75...1.25)
                    try await Task.sleep(nanoseconds: UInt64(baseDelay * jitter * 1_000_000_000))
                    continue
                }
                let host = (httpResp.url ?? url).host ?? ""
                let suffix = host.isEmpty ? "" : " · \(host)"
                throw DownloadEngineError("预检直链失败 (HTTP \(httpResp.statusCode)\(suffix))", httpStatus: httpResp.statusCode)
            }

            guard (200..<300).contains(httpResp.statusCode) || httpResp.statusCode == 416 else {
                let host = (httpResp.url ?? url).host ?? ""
                let suffix = host.isEmpty ? "" : " · \(host)"
                throw DownloadEngineError("预检直链失败 (HTTP \(httpResp.statusCode)\(suffix))", httpStatus: httpResp.statusCode)
            }

            let etag = httpResp.value(forHTTPHeaderField: "ETag")
            if httpResp.statusCode == 206 {
                if let cr = httpResp.value(forHTTPHeaderField: "Content-Range"),
                   let slash = cr.lastIndex(of: "/"),
                   let total = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)) {
                    return (total, true, etag)
                }
                return (current.size, true, etag)
            }

            let cl = httpResp.expectedContentLength
            let acceptRanges = (httpResp.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased() == "bytes"
            return (cl > 0 ? cl : current.size, acceptRanges, etag)
        }
        return (current.size, false, nil)
    }

    // MARK: - Verification & Path Helpers

    private func verifyFileHashIfAvailable(fileURL: URL, link: DownloadLink) throws {
        if let expectedSha256 = link.sha256, !expectedSha256.isEmpty {
            let actual = try streamHash(fileURL: fileURL) { hasher, chunk in hasher.update(data: chunk) } finalize: { (hasher: inout SHA256) in
                hasher.finalize().map { String(format: "%02x", $0) }.joined()
            }
            if actual.caseInsensitiveCompare(expectedSha256) != .orderedSame {
                throw DownloadEngineError("文件 SHA-256 校验失败（期望 \(expectedSha256.prefix(8))…，实际 \(actual.prefix(8))…）")
            }
            return
        }
        if let expectedSha1 = link.sha1, !expectedSha1.isEmpty {
            let actual = try streamHash(fileURL: fileURL) { (hasher: inout Insecure.SHA1, chunk) in hasher.update(data: chunk) } finalize: { hasher in
                hasher.finalize().map { String(format: "%02x", $0) }.joined()
            }
            if actual.caseInsensitiveCompare(expectedSha1) != .orderedSame {
                throw DownloadEngineError("文件 SHA-1 校验失败")
            }
            return
        }
        if let expectedMd5 = link.md5, !expectedMd5.isEmpty {
            let actual = try streamHash(fileURL: fileURL) { (hasher: inout Insecure.MD5, chunk) in hasher.update(data: chunk) } finalize: { hasher in
                hasher.finalize().map { String(format: "%02x", $0) }.joined()
            }
            if actual.caseInsensitiveCompare(expectedMd5) != .orderedSame {
                throw DownloadEngineError("文件 MD5 校验失败")
            }
        }
    }

    private func streamHash<H>(
        fileURL: URL,
        update: (inout H, Data) -> Void,
        finalize: (inout H) -> String
    ) throws -> String where H: HashFunction {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = H()
        while true {
            let chunk = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            update(&hasher, chunk)
        }
        return finalize(&hasher)
    }

    private func sanitizeRelativePath(_ raw: String) -> String {
        let parts = raw
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            .map { $0.replacingOccurrences(of: ":", with: "_") }
        if parts.isEmpty { return "download.bin" }
        return parts.joined(separator: "/")
    }

    private func uniqueDestinationURL(for url: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) { return url }
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        for idx in 1...999 {
            let name = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return url
    }
}

// MARK: - TaskControlRegistry (Lock-Based, Instant Cancel)

private final class TaskControlRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var pausedTasks: Set<String> = []
    private var canceledTasks: Set<String> = []
    private var activeURLTasks: [String: [Int: URLSessionTask]] = [:]

    func markPaused(_ id: String) {
        lock.lock()
        pausedTasks.insert(id)
        let toCancel = Array(activeURLTasks[id]?.values ?? [:].values)
        lock.unlock()
        for t in toCancel { t.cancel() }
    }

    func markCanceled(_ id: String) {
        lock.lock()
        canceledTasks.insert(id)
        let toCancel = Array(activeURLTasks[id]?.values ?? [:].values)
        lock.unlock()
        for t in toCancel { t.cancel() }
    }

    func clear(_ id: String) {
        lock.lock()
        pausedTasks.remove(id)
        canceledTasks.remove(id)
        activeURLTasks.removeValue(forKey: id)
        lock.unlock()
    }

    func isPaused(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return pausedTasks.contains(id)
    }

    func isCanceled(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return canceledTasks.contains(id)
    }

    func isStopped(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return pausedTasks.contains(id) || canceledTasks.contains(id)
    }

    func registerTask(_ task: URLSessionTask, for taskId: String) -> Bool {
        lock.lock()
        if pausedTasks.contains(taskId) || canceledTasks.contains(taskId) {
            lock.unlock()
            return false
        }
        activeURLTasks[taskId, default: [:]][task.taskIdentifier] = task
        lock.unlock()
        return true
    }

    func unregisterTask(identifier: Int, for taskId: String) {
        lock.lock()
        activeURLTasks[taskId]?.removeValue(forKey: identifier)
        if activeURLTasks[taskId]?.isEmpty == true {
            activeURLTasks.removeValue(forKey: taskId)
        }
        lock.unlock()
    }
}

// MARK: - Pooled Bulk URLSessionDataDelegate Client

private final class ChunkStreamClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let preservedHeaders = ["User-Agent", "Referer", "Origin", "Accept", "Range"]
    private static let knownCloudDomains = ["quark.cn", "uc.cn", "alipan.com", "aliyundrive.com", "xunlei.com"]

    private final class TaskStreamHandler: @unchecked Sendable {
        let lock = NSLock()
        let taskId: String
        let control: TaskControlRegistry
        let rateLimiter: GlobalRateLimiter
        let onHeaders: @Sendable (HTTPURLResponse) -> Bool
        let onData: @Sendable (Data) throws -> Bool
        var continuation: CheckedContinuation<Void, Error>?
        var finished = false
        var stoppedByCaller = false
        var recordedError: Error?
        var suspendCount = 0

        init(
            taskId: String,
            control: TaskControlRegistry,
            rateLimiter: GlobalRateLimiter,
            onHeaders: @escaping @Sendable (HTTPURLResponse) -> Bool,
            onData: @escaping @Sendable (Data) throws -> Bool
        ) {
            self.taskId = taskId
            self.control = control
            self.rateLimiter = rateLimiter
            self.onHeaders = onHeaders
            self.onData = onData
        }

        func markStoppedByCaller(error: Error? = nil) {
            lock.lock()
            stoppedByCaller = true
            if let error, recordedError == nil {
                recordedError = error
            }
            lock.unlock()
        }

        func isStoppedOrFinished() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return finished || stoppedByCaller
        }

        func suspendIfActive(_ task: URLSessionTask) {
            lock.lock()
            if finished || stoppedByCaller {
                lock.unlock()
                return
            }
            suspendCount += 1
            lock.unlock()
            task.suspend()
        }

        func resumeIfActive(_ task: URLSessionTask) {
            lock.lock()
            if suspendCount > 0 { suspendCount -= 1 }
            if finished || stoppedByCaller {
                lock.unlock()
                return
            }
            lock.unlock()
            task.resume()
        }

        func complete(error: Error?) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let cont = continuation
            continuation = nil
            let errToThrow: Error?
            if let recordedError {
                errToThrow = recordedError
            } else if stoppedByCaller {
                errToThrow = nil
            } else if control.isStopped(taskId) {
                errToThrow = CancellationError()
            } else if let urlErr = error as? URLError, urlErr.code == .cancelled {
                errToThrow = CancellationError()
            } else {
                errToThrow = error
            }
            lock.unlock()

            if let errToThrow {
                cont?.resume(throwing: errToThrow)
            } else {
                cont?.resume()
            }
        }
    }

    private final class ProbeHandler: @unchecked Sendable {
        let lock = NSLock()
        let taskId: String
        let control: TaskControlRegistry
        var continuation: CheckedContinuation<HTTPURLResponse?, Error>?
        var finished = false

        init(taskId: String, control: TaskControlRegistry) {
            self.taskId = taskId
            self.control = control
        }

        func finish(response: HTTPURLResponse?, error: Error?) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let cont = continuation
            continuation = nil
            lock.unlock()

            if let error {
                cont?.resume(throwing: error)
            } else {
                cont?.resume(returning: response)
            }
        }
    }

    private let handlersLock = NSLock()
    private var streamHandlers: [Int: TaskStreamHandler] = [:]
    private var probeHandlers: [Int: ProbeHandler] = [:]
    private var session: URLSession!

    init(followSystemProxy: Bool, index: Int) {
        super.init()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        cfg.httpMaximumConnectionsPerHost = 128
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 3600 * 6
        if !followSystemProxy {
            cfg.connectionProxyDictionary = [:]
        }
        // Serial delegateQueue per URLSession guarantees strict in-order byte delivery.
        let queue = OperationQueue()
        queue.name = "com.gezi.dl.\(followSystemProxy ? "proxy" : "direct").\(index)"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        self.session = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
    }

    func probe(request: URLRequest, taskId: String, control: TaskControlRegistry) async throws -> HTTPURLResponse? {
        if control.isStopped(taskId) || Task.isCancelled {
            throw CancellationError()
        }
        let dataTask = session.dataTask(with: request)
        let handler = ProbeHandler(taskId: taskId, control: control)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<HTTPURLResponse?, Error>) in
                handler.lock.lock()
                handler.continuation = cont
                handler.lock.unlock()

                handlersLock.lock()
                probeHandlers[dataTask.taskIdentifier] = handler
                handlersLock.unlock()

                guard control.registerTask(dataTask, for: taskId), !Task.isCancelled else {
                    handlersLock.lock()
                    probeHandlers.removeValue(forKey: dataTask.taskIdentifier)
                    handlersLock.unlock()
                    control.unregisterTask(identifier: dataTask.taskIdentifier, for: taskId)
                    dataTask.cancel()
                    handler.finish(response: nil, error: CancellationError())
                    return
                }
                dataTask.resume()
            }
        } onCancel: {
            dataTask.cancel()
        }
    }

    func stream(
        request: URLRequest,
        taskId: String,
        control: TaskControlRegistry,
        rateLimiter: GlobalRateLimiter,
        onHeaders: @escaping @Sendable (HTTPURLResponse) -> Bool,
        onData: @escaping @Sendable (Data) throws -> Bool
    ) async throws {
        if control.isStopped(taskId) || Task.isCancelled {
            throw CancellationError()
        }
        let dataTask = session.dataTask(with: request)
        let handler = TaskStreamHandler(
            taskId: taskId,
            control: control,
            rateLimiter: rateLimiter,
            onHeaders: onHeaders,
            onData: onData
        )

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                handler.lock.lock()
                handler.continuation = cont
                handler.lock.unlock()

                handlersLock.lock()
                streamHandlers[dataTask.taskIdentifier] = handler
                handlersLock.unlock()

                guard control.registerTask(dataTask, for: taskId), !Task.isCancelled else {
                    handlersLock.lock()
                    streamHandlers.removeValue(forKey: dataTask.taskIdentifier)
                    handlersLock.unlock()
                    control.unregisterTask(identifier: dataTask.taskIdentifier, for: taskId)
                    dataTask.cancel()
                    handler.complete(error: CancellationError())
                    return
                }
                dataTask.resume()
            }
        } onCancel: {
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let tid = dataTask.taskIdentifier
        handlersLock.lock()
        let probe = probeHandlers.removeValue(forKey: tid)
        let stream = streamHandlers[tid]
        handlersLock.unlock()

        if let probe {
            probe.control.unregisterTask(identifier: tid, for: probe.taskId)
            completionHandler(.cancel)
            probe.finish(response: response as? HTTPURLResponse, error: nil)
            return
        }

        guard let stream else {
            completionHandler(.cancel)
            return
        }

        if stream.isStoppedOrFinished() || stream.control.isStopped(stream.taskId) {
            stream.markStoppedByCaller(error: stream.control.isStopped(stream.taskId) ? CancellationError() : nil)
            completionHandler(.cancel)
            return
        }

        if let httpResp = response as? HTTPURLResponse {
            if !stream.onHeaders(httpResp) {
                stream.markStoppedByCaller()
                completionHandler(.cancel)
                return
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let tid = dataTask.taskIdentifier
        handlersLock.lock()
        let stream = streamHandlers[tid]
        handlersLock.unlock()
        guard let stream, !data.isEmpty else { return }

        if stream.isStoppedOrFinished() || stream.control.isStopped(stream.taskId) {
            stream.markStoppedByCaller(error: stream.control.isStopped(stream.taskId) ? CancellationError() : nil)
            dataTask.cancel()
            return
        }

        do {
            let keepGoing = try stream.onData(data)
            if !keepGoing {
                stream.markStoppedByCaller()
                dataTask.cancel()
                return
            }
        } catch {
            stream.markStoppedByCaller(error: error)
            dataTask.cancel()
            return
        }

        if stream.rateLimiter.isRateLimited {
            let byteCount = data.count
            let limiter = stream.rateLimiter
            stream.suspendIfActive(dataTask)
            Task {
                await limiter.consume(bytes: byteCount)
                stream.resumeIfActive(dataTask)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let tid = task.taskIdentifier
        handlersLock.lock()
        let probe = probeHandlers.removeValue(forKey: tid)
        let stream = streamHandlers.removeValue(forKey: tid)
        handlersLock.unlock()

        if let probe {
            probe.control.unregisterTask(identifier: tid, for: probe.taskId)
            if let urlErr = error as? URLError, urlErr.code == .cancelled {
                probe.finish(response: nil, error: CancellationError())
            } else {
                probe.finish(response: nil, error: error)
            }
            return
        }

        if let stream {
            stream.control.unregisterTask(identifier: tid, for: stream.taskId)
            stream.complete(error: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var redirected = request
        if let original = task.originalRequest {
            for header in Self.preservedHeaders {
                if redirected.value(forHTTPHeaderField: header) == nil,
                   let value = original.value(forHTTPHeaderField: header), !value.isEmpty {
                    redirected.setValue(value, forHTTPHeaderField: header)
                }
            }
            if let origCookie = original.value(forHTTPHeaderField: "Cookie"), !origCookie.isEmpty,
               let origHost = (response.url ?? original.url)?.host?.lowercased(),
               let newHost = redirected.url?.host?.lowercased(),
               Self.shouldForwardCookie(from: origHost, to: newHost) {
                redirected.setValue(origCookie, forHTTPHeaderField: "Cookie")
            } else if let origHost = (response.url ?? original.url)?.host?.lowercased(),
                      let newHost = redirected.url?.host?.lowercased(),
                      !Self.shouldForwardCookie(from: origHost, to: newHost) {
                redirected.setValue(nil, forHTTPHeaderField: "Cookie")
            }
        }
        completionHandler(redirected)
    }

    private static func shouldForwardCookie(from origHost: String, to newHost: String) -> Bool {
        if origHost == newHost { return true }
        for domain in knownCloudDomains {
            let origMatches = origHost == domain || origHost.hasSuffix(".\(domain)")
            let newMatches = newHost == domain || newHost.hasSuffix(".\(domain)")
            if origMatches && newMatches { return true }
        }
        return false
    }
}

private actor PanConnectionPool {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private var activeCounts: [PanKind: Int] = [:]
    private var waiters: [PanKind: [Waiter]] = [:]

    func acquire(panKind: PanKind, limit: Int) async throws {
        let cap = max(1, limit)
        if Task.isCancelled {
            throw CancellationError()
        }
        let current = activeCounts[panKind] ?? 0
        if current < cap {
            activeCounts[panKind] = current + 1
            return
        }

        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let latest = activeCounts[panKind] ?? 0
                if latest < cap {
                    activeCounts[panKind] = latest + 1
                    continuation.resume()
                    return
                }
                waiters[panKind, default: []].append(Waiter(id: waiterId, continuation: continuation))
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterId, panKind: panKind)
            }
        }
    }

    private func cancelWaiter(id: UUID, panKind: PanKind) {
        guard var queue = waiters[panKind],
              let idx = queue.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = queue.remove(at: idx)
        waiters[panKind] = queue
        waiter.continuation.resume(throwing: CancellationError())
    }

    func release(panKind: PanKind) {
        if var queue = waiters[panKind], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[panKind] = queue
            next.continuation.resume()
            return
        }
        let current = activeCounts[panKind] ?? 0
        activeCounts[panKind] = max(0, current - 1)
    }
}

private actor LinkBox {
    private var link: DownloadLink
    private var lastRefreshAt: Date = .distantPast
    private var inFlight: Task<DownloadLink?, Never>?

    init(link: DownloadLink) { self.link = link }
    func current() -> DownloadLink { link }

    func update(_ newLink: DownloadLink) {
        link = newLink
        lastRefreshAt = Date()
    }

    func refresh(
        failedLink: DownloadLink,
        httpStatus: Int?,
        using provider: (@Sendable (Int?) async throws -> DownloadLink?)?
    ) async -> DownloadLink? {
        guard let provider else { return nil }
        if let inFlight {
            return await inFlight.value
        }
        // 3-second reuse window when another concurrent lane already refreshed the link
        if Date().timeIntervalSince(lastRefreshAt) < 3.0,
           (failedLink.url != link.url || failedLink.headers != link.headers) {
            return link
        }
        let task = Task<DownloadLink?, Never> {
            try? await provider(httpStatus)
        }
        inFlight = task
        let rawResult = await task.value
        inFlight = nil
        if var result = rawResult {
            if !link.outputPath.isEmpty {
                result.outputPath = link.outputPath
            }
            link = result
            lastRefreshAt = Date()
            return result
        }
        return nil
    }
}

private final class ManagedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ initial: Bool) { self.value = initial }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: Bool) { lock.lock(); defer { lock.unlock() }; value = newValue }
}
