import XCTest
@testable import GeZiCore

final class LinkExporterAndCoreTests: XCTestCase {
    func testLinkExporterFormats() {
        let link = DownloadLink(
            panKind: .quark,
            fid: "f1",
            filename: "movie.mp4",
            outputPath: "folder/movie.mp4",
            url: "https://cdn.example.com/movie.mp4?auth_key=123",
            headers: ["Cookie": "__puus=abc", "Referer": "https://pan.quark.cn/", "User-Agent": "GeZiUA"],
            size: 1024
        )

        let plainSingle = LinkExporter.export([link], format: .plain)
        XCTAssertEqual(plainSingle, link.url)

        let plainMulti = LinkExporter.export([link, link], format: .plain)
        XCTAssertTrue(plainMulti.contains("folder/movie.mp4\t\(link.url)"))

        let aria2 = LinkExporter.export([link], format: .aria2)
        XCTAssertTrue(aria2.contains("mkdir -p \"folder\" && aria2c -c -x 16 -s 16"))
        XCTAssertTrue(aria2.contains("--header=\"Cookie: __puus=abc\""))

        let curl = LinkExporter.export([link], format: .curl)
        XCTAssertTrue(curl.contains("curl -L -C -"))
        XCTAssertTrue(curl.contains("-b \"__puus=abc\""))

        let motrix = LinkExporter.export([link], format: .motrixGui)
        XCTAssertTrue(motrix.contains("【Cookie】"))
    }

    func testSecretProtectorRoundTrip() throws {
        let tmpKey = FileManager.default.temporaryDirectory.appendingPathComponent("gezi-test-key-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tmpKey) }

        let protector = SecretProtector(service: "com.gezi.mac.test.\(UUID().uuidString)", account: "test", fallbackKeyURL: tmpKey)
        let secret = "__pus=longtoken123456; __puus=shorttoken987654"
        let sealed = try protector.protect(secret)
        XCTAssertNotEqual(sealed, secret)
        XCTAssertTrue(sealed.hasPrefix("gezi-gcm-v1:"))
        let unsealed = try protector.unprotect(sealed)
        XCTAssertEqual(unsealed, secret)
    }

    func testLogRedactorPreservesPathsAndRedactsSecrets() {
        let line = "GET https://cdn.example.com/file.mp4?auth_key=abcdef1234567890&e=1999999999&Signature=xyz123456789 Cookie: __puus=secret123456789"
        let redacted = LogRedactor.redact(line)
        XCTAssertFalse(redacted.contains("abcdef1234567890"))
        XCTAssertFalse(redacted.contains("secret123456789"))
        XCTAssertTrue(redacted.contains("auth_key=abcd***"))
        XCTAssertTrue(redacted.contains("Cookie=***"))
        // Idempotent
        XCTAssertEqual(LogRedactor.redact(redacted), redacted)

        // Does not corrupt normal words containing "sign"
        let normal = "design signed file at /Volumes/E/test"
        XCTAssertEqual(LogRedactor.redact(normal), normal)
    }

    func testSpeedTierAndConnBudgets() {
        XCTAssertEqual(SpeedTier.ceiling(for: SpeedTier.standard), 512)
        XCTAssertEqual(SpeedTier.ceiling(for: SpeedTier.boost), 1024)
        XCTAssertEqual(SpeedTier.ceiling(for: SpeedTier.overload), 3000)
        XCTAssertEqual(SpeedTier.clamp(2048, tier: SpeedTier.standard), 512)

        let hddEff = PanConnBudget.effectiveConnections(panKind: .quark, configured: 512, speedTier: SpeedTier.standard, isHdd: true, hddCap: 32)
        XCTAssertEqual(hddEff, 32)

        XCTAssertFalse(DownloadSizing.trustsExpectedHash(for: .quark))
        XCTAssertTrue(DownloadSizing.trustsExpectedHash(for: .aliyun))
    }

    func testShareProbeClassifierAndAutoRetry() {
        let rateLimit = ShareProbeClassifier.classify(httpStatus: 429, message: "Too Many Requests", panName: "阿里云盘")
        XCTAssertEqual(rateLimit.status, .unknown)

        let invalid = ShareProbeClassifier.classify(httpStatus: 404, message: "分享已失效或不存在", panName: "夸克网盘")
        XCTAssertEqual(invalid.status, .invalid)

        XCTAssertFalse(AutoRetryPolicy.shouldRetry(retryable: true, roundsDone: 0, sinceFailure: 60))
        XCTAssertTrue(AutoRetryPolicy.shouldRetry(retryable: true, roundsDone: 0, sinceFailure: 185))
        XCTAssertFalse(AutoRetryPolicy.shouldRetry(retryable: true, roundsDone: 2, sinceFailure: 300))
    }
}
