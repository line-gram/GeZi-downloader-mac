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

        // Start local Python HTTP server supporting Range requests
        let script = """
        import http.server, os, re, sys
        FILE_PATH = sys.argv[1]
        FILE_SIZE = os.path.getsize(FILE_PATH)

        class RangeHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format, *args): pass
            def do_GET(self):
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
                        end = int(m.group(2)) if m.group(2) else FILE_SIZE - 1
                        end = min(end, FILE_SIZE - 1)
                        length = max(0, end - start + 1)
                        self.send_response(206)
                        self.send_header('Content-Type', 'application/octet-stream')
                        self.send_header('Accept-Ranges', 'bytes')
                        self.send_header('Content-Range', f'bytes {start}-{end}/{FILE_SIZE}')
                        self.send_header('Content-Length', str(length))
                        self.send_header('ETag', '"test-etag-v1"')
                        self.end_headers()
                        with open(FILE_PATH, 'rb') as f:
                            f.seek(start)
                            rem = length
                            while rem > 0:
                                chunk = f.read(min(65536, rem))
                                if not chunk: break
                                self.wfile.write(chunk)
                                rem -= len(chunk)
                        return
                self.send_response(200)
                self.send_header('Content-Type', 'application/octet-stream')
                self.send_header('Accept-Ranges', 'bytes')
                self.send_header('Content-Length', str(FILE_SIZE))
                self.send_header('ETag', '"test-etag-v1"')
                self.end_headers()
                with open(FILE_PATH, 'rb') as f:
                    self.wfile.write(f.read())

        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), RangeHandler)
        print(server.server_address[1], flush=True)
        server.serve_forever()
        """
        let scriptFile = tempDir.appendingPathComponent("range_server.py")
        try script.write(to: scriptFile, atomically: true, encoding: .utf8)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [scriptFile.path, srcFile.path]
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
}
