import CryptoKit
import Foundation
import XCTest
@testable import GeZiCore
@testable import GeZiDownloadEngine

final class DownloadEngineTests: XCTestCase {
    private var serverProcess: Process?
    private var serverPort: Int = 0
    private var tempDir: URL!
    private var sourcePayload: Data!
    private var sourceSha256: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("gezi-dl-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // Create deterministic 3 MB payload
        let totalSize = 3 * 1024 * 1024
        var bytes = [UInt8](repeating: 0, count: totalSize)
        for i in 0..<totalSize {
            bytes[i] = UInt8((i &* 31 &+ 7) & 0xFF)
        }
        sourcePayload = Data(bytes)
        sourceSha256 = SHA256.hash(data: sourcePayload).map { String(format: "%02x", $0) }.joined()

        let srcFile = tempDir.appendingPathComponent("fixture.bin")
        try sourcePayload.write(to: srcFile)

        let bulkFile = tempDir.appendingPathComponent("bulk16mb.bin")
        var bulkData = Data()
        bulkData.reserveCapacity(16 * 1024 * 1024)
        for _ in 0..<16 {
            bulkData.append(sourcePayload.prefix(1024 * 1024))
        }
        try bulkData.write(to: bulkFile)

        // Start local Python HTTP server supporting Range requests
        let script = """
        import http.server, os, re, sys, threading
        FILE_PATH = sys.argv[1]
        FILE_SIZE = os.path.getsize(FILE_PATH)
        BULK_PATH = sys.argv[2]
        BULK_SIZE = os.path.getsize(BULK_PATH)
        STATE_LOCK = threading.Lock()
        COUNTERS = {'flaky_preflight': 0, 'flaky_mid': 0}

        class RangeHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format, *args): pass
            def do_GET(self):
                serve_path = BULK_PATH if self.path == '/bulk16mb.bin' else FILE_PATH
                serve_size = BULK_SIZE if self.path == '/bulk16mb.bin' else FILE_SIZE
                if self.path == '/expired.bin':
                    self.send_response(412)
                    self.send_header('Content-Length', '0')
                    self.end_headers()
                    return
                if self.path == '/stale.bin':
                    self.send_response(403)
                    self.send_header('Content-Length', '0')
                    self.end_headers()
                    return
                if self.path == '/overloaded-node.bin':
                    self.send_response(503)
                    self.send_header('Content-Length', '0')
                    self.end_headers()
                    return
                if self.path == '/flaky-preflight.bin':
                    with STATE_LOCK:
                        COUNTERS['flaky_preflight'] += 1
                        hit = COUNTERS['flaky_preflight']
                    if hit <= 2:
                        self.send_response(503)
                        self.send_header('Content-Length', '0')
                        self.end_headers()
                        return
                if self.path == '/fresh.bin':
                    cookie = self.headers.get('Cookie', '')
                    if '__puus=refreshed' not in cookie:
                        self.send_response(403)
                        self.send_header('Content-Length', '0')
                        self.end_headers()
                        return
                rng = self.headers.get('Range')
                if rng:
                    m = re.match(r'bytes=(\\d+)-(\\d*)', rng)
                    if m:
                        start = int(m.group(1))
                        end = int(m.group(2)) if m.group(2) else serve_size - 1
                        end = min(end, serve_size - 1)
                        if self.path == '/flaky-mid.bin' and start > 0:
                            with STATE_LOCK:
                                COUNTERS['flaky_mid'] += 1
                                hit_mid = COUNTERS['flaky_mid']
                            if hit_mid <= 3:
                                self.send_response(503)
                                self.send_header('Content-Length', '0')
                                self.end_headers()
                                return
                        length = max(0, end - start + 1)
                        self.send_response(206)
                        self.send_header('Content-Type', 'application/octet-stream')
                        self.send_header('Accept-Ranges', 'bytes')
                        self.send_header('Content-Range', f'bytes {start}-{end}/{serve_size}')
                        self.send_header('Content-Length', str(length))
                        self.send_header('ETag', '"test-etag-v1"')
                        self.end_headers()
                        with open(serve_path, 'rb') as f:
                            f.seek(start)
                            rem = length
                            while rem > 0:
                                chunk = f.read(min(262144, rem))
                                if not chunk: break
                                self.wfile.write(chunk)
                                rem -= len(chunk)
                        return
                self.send_response(200)
                self.send_header('Content-Type', 'application/octet-stream')
                self.send_header('Accept-Ranges', 'bytes')
                self.send_header('Content-Length', str(serve_size))
                self.send_header('ETag', '"test-etag-v1"')
                self.end_headers()
                with open(serve_path, 'rb') as f:
                    self.wfile.write(f.read())

        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), RangeHandler)
        print(server.server_address[1], flush=True)
        server.serve_forever()
        """
        let scriptFile = tempDir.appendingPathComponent("range_server.py")
        try script.write(to: scriptFile, atomically: true, encoding: .utf8)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [scriptFile.path, srcFile.path, bulkFile.path]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()
        try proc.run()
        serverProcess = proc

        // Read ephemeral port line
        var lineData = Data()
        let handle = outPipe.fileHandleForReading
        while true {
            let byte = handle.readData(ofLength: 1)
            if byte.isEmpty { break }
            if byte[0] == 10 { break }
            lineData.append(byte)
        }
        let portStr = String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
        serverPort = Int(portStr) ?? 0
        XCTAssertGreaterThan(serverPort, 0, "Local range test server must bind a valid port")
    }

    override func tearDownWithError() throws {
        serverProcess?.terminate()
        serverProcess?.waitUntilExit()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testMultiConnectionDownloadAndSha256Integrity() async throws {
        let outDir = tempDir.appendingPathComponent("out_multi", isDirectory: true)
        let engine = FusionDownloadEngine()
        let link = DownloadLink(
            panKind: .aliyun,
            fid: "f-multi",
            filename: "multi.bin",
            outputPath: "multi.bin",
            url: "http://127.0.0.1:\(serverPort)/fixture.bin",
            size: Int64(sourcePayload.count),
            sha256: sourceSha256
        )
        let job = DownloadJobRequest(
            taskId: "t-multi",
            link: link,
            destinationDirectory: outDir.path,
            accountFingerprint: "aliyun:id:test1",
            connections: 8,
            strictHashVerify: true,
            followSystemProxy: false
        )

        let outcome = try await engine.download(job: job, onProgress: { _ in })
        switch outcome {
        case .completed(let destPath, let totalBytes):
            XCTAssertEqual(totalBytes, Int64(sourcePayload.count))
            let downloaded = try Data(contentsOf: URL(fileURLWithPath: destPath))
            XCTAssertEqual(downloaded, sourcePayload)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destPath + ".gezi.part"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: destPath + ".gezi.resume"))
        default:
            XCTFail("Expected completed outcome, got \(outcome)")
        }
    }

    func testCancelRemovesPartAndResumeFiles() async throws {
        let outDir = tempDir.appendingPathComponent("out_cancel", isDirectory: true)
        // Rate limit to 256 KB/s so we have plenty of time to cancel mid-download
        let limiter = GlobalRateLimiter(limitBytesPerSec: 256 * 1024)
        let engine = FusionDownloadEngine(rateLimiter: limiter)
        let link = DownloadLink(
            panKind: .quark,
            fid: "f-cancel",
            filename: "cancel.bin",
            outputPath: "cancel.bin",
            url: "http://127.0.0.1:\(serverPort)/fixture.bin",
            size: Int64(sourcePayload.count)
        )
        let job = DownloadJobRequest(
            taskId: "t-cancel",
            link: link,
            destinationDirectory: outDir.path,
            accountFingerprint: "quark:id:test",
            connections: 4,
            followSystemProxy: false
        )

        Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            await engine.requestCancel(taskId: "t-cancel")
        }

        let outcome = try await engine.download(job: job, onProgress: { _ in })
        switch outcome {
        case .canceled:
            let dest = outDir.appendingPathComponent("cancel.bin").path
            XCTAssertFalse(FileManager.default.fileExists(atPath: dest))
            XCTAssertFalse(FileManager.default.fileExists(atPath: dest + ".gezi.part"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: dest + ".gezi.resume"))
        default:
            XCTFail("Expected canceled outcome, got \(outcome)")
        }
    }

    func testPauseAndEncryptedResumeCompletesWithIntegrity() async throws {
        let outDir = tempDir.appendingPathComponent("out_resume", isDirectory: true)
        let limiter = GlobalRateLimiter(limitBytesPerSec: 512 * 1024)
        let engine = FusionDownloadEngine(rateLimiter: limiter)
        let link = DownloadLink(
            panKind: .aliyun,
            fid: "f-resume",
            filename: "resume.bin",
            outputPath: "resume.bin",
            url: "http://127.0.0.1:\(serverPort)/fixture.bin",
            size: Int64(sourcePayload.count),
            sha256: sourceSha256
        )
        let job1 = DownloadJobRequest(
            taskId: "t-resume",
            link: link,
            destinationDirectory: outDir.path,
            accountFingerprint: "aliyun:id:test1",
            connections: 4,
            strictHashVerify: true,
            followSystemProxy: false
        )

        Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            await engine.requestPause(taskId: "t-resume")
        }

        let pausedOutcome = try await engine.download(job: job1, onProgress: { _ in })
        guard case .paused = pausedOutcome else {
            XCTFail("Expected paused outcome, got \(pausedOutcome)")
            return
        }

        let dest = outDir.appendingPathComponent("resume.bin").path
        let resumeURL = URL(fileURLWithPath: dest + ".gezi.resume")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest + ".gezi.part"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: resumeURL.path))

        let loadedSnap = ResumeStore.load(from: resumeURL)
        XCTAssertNotNil(loadedSnap)

        await limiter.updateLimit(0)
        let job2 = DownloadJobRequest(
            taskId: "t-resume",
            link: link,
            destinationDirectory: outDir.path,
            accountFingerprint: "aliyun:id:test1",
            connections: 4,
            strictHashVerify: true,
            followSystemProxy: false,
            existingResume: loadedSnap
        )
        let completedOutcome = try await engine.download(job: job2, onProgress: { _ in })
        guard case .completed(let finalPath, _) = completedOutcome else {
            XCTFail("Expected completed outcome after resume")
            return
        }
        let downloaded = try Data(contentsOf: URL(fileURLWithPath: finalPath))
        XCTAssertEqual(downloaded, sourcePayload)
    }

    func testPreflight412TriggersRefreshAndCompletes() async throws {
        let outDir = tempDir.appendingPathComponent("out_412_refresh", isDirectory: true)
        let engine = FusionDownloadEngine()
        let initialLink = DownloadLink(
            panKind: .quark,
            fid: "f-412",
            filename: "refresh.bin",
            outputPath: "refresh.bin",
            url: "http://127.0.0.1:\(serverPort)/expired.bin",
            headers: ["Cookie": "__puus=stale", "Accept": "*/*"],
            size: Int64(sourcePayload.count)
        )
        let job = DownloadJobRequest(
            taskId: "t-412",
            link: initialLink,
            destinationDirectory: outDir.path,
            accountFingerprint: "quark:id:test",
            connections: 4,
            followSystemProxy: false
        )

        final class StatusCapture: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int?
            func set(_ v: Int?) { lock.lock(); value = v; lock.unlock() }
            func get() -> Int? { lock.lock(); defer { lock.unlock() }; return value }
        }
        let captured = StatusCapture()
        let port = serverPort
        let expectedSize = Int64(sourcePayload.count)

        let outcome = try await engine.download(
            job: job,
            onProgress: { _ in },
            onRefreshLink: { status in
                captured.set(status)
                return DownloadLink(
                    panKind: .quark,
                    fid: "f-412",
                    filename: "refresh.bin",
                    outputPath: "refresh.bin",
                    url: "http://127.0.0.1:\(port)/fresh.bin",
                    headers: ["Cookie": "__puus=refreshed", "Accept": "*/*"],
                    size: expectedSize
                )
            }
        )

        XCTAssertEqual(captured.get(), 412)
        guard case .completed(let finalPath, let totalBytes) = outcome else {
            XCTFail("Expected completed outcome after 412 refresh, got \(outcome)")
            return
        }
        XCTAssertEqual(totalBytes, expectedSize)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: finalPath)), sourcePayload)
    }

    func testFreshJobLinkIsNotOverwrittenByExistingResume() async throws {
        let outDir = tempDir.appendingPathComponent("out_no_stale_override", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let dest = outDir.appendingPathComponent("fresh.bin")
        let part = URL(fileURLWithPath: dest.path + ".gezi.part")
        let staleSnap = ResumeSnapshot(
            taskId: "t-stale",
            panKind: .quark,
            fid: "f-stale",
            filename: "fresh.bin",
            destinationPath: dest.path,
            partFilePath: part.path,
            url: "http://127.0.0.1:\(serverPort)/stale.bin",
            headers: ["Cookie": "__puus=stale"],
            totalBytes: Int64(sourcePayload.count),
            etag: nil,
            accountFingerprint: "quark:id:test",
            sourceShareUrl: "https://pan.quark.cn/s/abc",
            noSave: false,
            chunks: [],
            updatedAt: Date()
        )

        let engine = FusionDownloadEngine()
        let freshLink = DownloadLink(
            panKind: .quark,
            fid: "f-stale",
            filename: "fresh.bin",
            outputPath: "fresh.bin",
            url: "http://127.0.0.1:\(serverPort)/fixture.bin",
            headers: ["Cookie": "__puus=fresh"],
            size: Int64(sourcePayload.count)
        )
        let job = DownloadJobRequest(
            taskId: "t-stale",
            link: freshLink,
            destinationDirectory: outDir.path,
            accountFingerprint: "quark:id:test",
            connections: 4,
            followSystemProxy: false,
            existingResume: staleSnap
        )

        let outcome = try await engine.download(job: job, onProgress: { _ in })
        guard case .completed(let finalPath, _) = outcome else {
            XCTFail("Expected completed outcome using fresh job link, got \(outcome)")
            return
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: finalPath)), sourcePayload)
    }

    func testPreflight503RetriesAndRefreshesToHealthyNode() async throws {
        let outDir = tempDir.appendingPathComponent("out_503_refresh", isDirectory: true)
        let engine = FusionDownloadEngine()
        let initialLink = DownloadLink(
            panKind: .xunlei,
            fid: "f-503",
            filename: "node503.bin",
            outputPath: "node503.bin",
            url: "http://127.0.0.1:\(serverPort)/overloaded-node.bin",
            size: Int64(sourcePayload.count),
            sha256: sourceSha256
        )
        let job = DownloadJobRequest(
            taskId: "t-503",
            link: initialLink,
            destinationDirectory: outDir.path,
            accountFingerprint: "xunlei:id:test",
            connections: 4,
            strictHashVerify: true,
            followSystemProxy: false,
            panConnectionLimit: 16
        )

        final class StatusCapture: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int?
            func set(_ v: Int?) { lock.lock(); value = v; lock.unlock() }
            func get() -> Int? { lock.lock(); defer { lock.unlock() }; return value }
        }
        let captured = StatusCapture()
        let port = serverPort
        let expectedSize = Int64(sourcePayload.count)
        let expectedHash = sourceSha256

        let outcome = try await engine.download(
            job: job,
            onProgress: { _ in },
            onRefreshLink: { status in
                captured.set(status)
                return DownloadLink(
                    panKind: .xunlei,
                    fid: "f-503",
                    filename: "node503.bin",
                    outputPath: "node503.bin",
                    url: "http://127.0.0.1:\(port)/fixture.bin",
                    size: expectedSize,
                    sha256: expectedHash
                )
            }
        )

        XCTAssertEqual(captured.get(), 503)
        guard case .completed(let finalPath, let totalBytes) = outcome else {
            XCTFail("Expected completed outcome after 503 node refresh, got \(outcome)")
            return
        }
        XCTAssertEqual(totalBytes, expectedSize)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: finalPath)), sourcePayload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: finalPath + ".gezi.resume"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: finalPath + ".gezi.part"))
    }

    func testMidDownload503RecoversWithoutFailingTask() async throws {
        let outDir = tempDir.appendingPathComponent("out_mid_503", isDirectory: true)
        let engine = FusionDownloadEngine()
        let link = DownloadLink(
            panKind: .xunlei,
            fid: "f-mid-503",
            filename: "mid503.bin",
            outputPath: "mid503.bin",
            url: "http://127.0.0.1:\(serverPort)/flaky-mid.bin",
            size: Int64(sourcePayload.count),
            sha256: sourceSha256
        )
        let job = DownloadJobRequest(
            taskId: "t-mid-503",
            link: link,
            destinationDirectory: outDir.path,
            accountFingerprint: "xunlei:id:test",
            connections: 4,
            strictHashVerify: true,
            followSystemProxy: false,
            panConnectionLimit: 16
        )

        let outcome = try await engine.download(job: job, onProgress: { _ in })
        guard case .completed(let finalPath, let totalBytes) = outcome else {
            XCTFail("Expected completed outcome after mid-download 503s, got \(outcome)")
            return
        }
        XCTAssertEqual(totalBytes, Int64(sourcePayload.count))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: finalPath)), sourcePayload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: finalPath + ".gezi.resume"))
    }

    func testSubfolderAutoResumeWithoutExistingSnapshotAndCleansUpResumeFile() async throws {
        let outDir = tempDir.appendingPathComponent("out_sub_resume", isDirectory: true)
        let relPath = "sub/nested/resume.bin"
        let limiter = GlobalRateLimiter(limitBytesPerSec: 512 * 1024)
        let engine = FusionDownloadEngine(rateLimiter: limiter)
        let initialLink = DownloadLink(
            panKind: .xunlei,
            fid: "f-sub",
            filename: "resume.bin",
            outputPath: relPath,
            url: "http://127.0.0.1:\(serverPort)/fixture.bin",
            size: Int64(sourcePayload.count),
            sha256: sourceSha256
        )
        let job1 = DownloadJobRequest(
            taskId: "t-sub-resume",
            link: initialLink,
            destinationDirectory: outDir.path,
            accountFingerprint: "xunlei:id:test",
            connections: 4,
            strictHashVerify: true,
            followSystemProxy: false,
            panConnectionLimit: 16
        )

        Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            await engine.requestPause(taskId: "t-sub-resume")
        }

        let pausedOutcome = try await engine.download(job: job1, onProgress: { _ in })
        guard case .paused = pausedOutcome else {
            XCTFail("Expected paused outcome, got \(pausedOutcome)")
            return
        }

        let nestedDest = outDir.appendingPathComponent(relPath).path
        XCTAssertTrue(FileManager.default.fileExists(atPath: nestedDest + ".gezi.part"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: nestedDest + ".gezi.resume"))

        // Resume with existingResume == nil AND force link refresh whose returned link omits outputPath
        await limiter.updateLimit(0)
        final class ProgressTracker: @unchecked Sendable {
            private let lock = NSLock()
            var firstDownloaded: Int64?
            func record(_ bytes: Int64) {
                lock.lock()
                if firstDownloaded == nil && bytes > 0 { firstDownloaded = bytes }
                lock.unlock()
            }
        }
        let tracker = ProgressTracker()
        let port = serverPort
        let expectedSize = Int64(sourcePayload.count)
        let expectedHash = sourceSha256
        let staleNodeLink = DownloadLink(
            panKind: .xunlei,
            fid: "f-sub",
            filename: "resume.bin",
            outputPath: relPath,
            url: "http://127.0.0.1:\(port)/overloaded-node.bin",
            size: expectedSize,
            sha256: expectedHash
        )
        let job2 = DownloadJobRequest(
            taskId: "t-sub-resume",
            link: staleNodeLink,
            destinationDirectory: outDir.path,
            accountFingerprint: "xunlei:id:test",
            connections: 4,
            strictHashVerify: true,
            followSystemProxy: false,
            existingResume: nil,
            panConnectionLimit: 16
        )

        let outcome = try await engine.download(
            job: job2,
            onProgress: { progress in tracker.record(progress.downloadedBytes) },
            onRefreshLink: { _ in
                // Deliberately omit outputPath to verify LinkBox preserves subfolder path
                return DownloadLink(
                    panKind: .xunlei,
                    fid: "f-sub",
                    filename: "resume.bin",
                    outputPath: "",
                    url: "http://127.0.0.1:\(port)/fixture.bin",
                    size: expectedSize,
                    sha256: expectedHash
                )
            }
        )

        guard case .completed(let finalPath, _) = outcome else {
            XCTFail("Expected completed outcome from subfolder auto-resume, got \(outcome)")
            return
        }
        XCTAssertEqual(finalPath, nestedDest)
        XCTAssertNotNil(tracker.firstDownloaded)
        XCTAssertGreaterThan(tracker.firstDownloaded ?? 0, 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: finalPath)), sourcePayload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("resume.bin").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nestedDest + ".gezi.part"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nestedDest + ".gezi.resume"))
    }

    func testHighThroughputBulkStreamingSaturatesLocalhost() async throws {
        let bulkFile = tempDir.appendingPathComponent("bulk16mb.bin")
        let bulkData = try Data(contentsOf: bulkFile)
        let expectedSha = SHA256.hash(data: bulkData).map { String(format: "%02x", $0) }.joined()
        let expectedSize = Int64(bulkData.count)

        let outDir = tempDir.appendingPathComponent("out_bench", isDirectory: true)
        let engine = FusionDownloadEngine()
        let link = DownloadLink(
            panKind: .xunlei,
            fid: "f-bench",
            filename: "bulk16mb.bin",
            outputPath: "bulk16mb.bin",
            url: "http://127.0.0.1:\(serverPort)/bulk16mb.bin",
            size: expectedSize,
            sha256: expectedSha
        )
        let job = DownloadJobRequest(
            taskId: "t-bench",
            link: link,
            destinationDirectory: outDir.path,
            accountFingerprint: "xunlei:id:bench",
            connections: 8,
            strictHashVerify: true,
            followSystemProxy: false,
            panConnectionLimit: 16
        )

        let start = ProcessInfo.processInfo.systemUptime
        let outcome = try await engine.download(job: job, onProgress: { _ in })
        let elapsed = max(0.001, ProcessInfo.processInfo.systemUptime - start)
        let mbps = (Double(expectedSize) / (1024.0 * 1024.0)) / elapsed
        print(String(format: "[BENCH] 16MB localhost download: %.1f MB/s (%.3fs)", mbps, elapsed))

        guard case .completed(let finalPath, let totalBytes) = outcome else {
            XCTFail("Expected completed outcome, got \(outcome)")
            return
        }
        XCTAssertEqual(totalBytes, expectedSize)
        XCTAssertFalse(FileManager.default.fileExists(atPath: finalPath + ".gezi.part"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: finalPath + ".gezi.resume"))
        XCTAssertGreaterThanOrEqual(mbps, 25.0, "Expected bulk streaming >= 25 MB/s on localhost, got \(mbps) MB/s")
    }
}
