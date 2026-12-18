import XCTest
@testable import GeZiCore

final class PanUrlParserTests: XCTestCase {
    func testAllFourPansDetectionAndShareId() {
        let quark = PanUrlParser.parse("https://pan.quark.cn/s/abcdef123456")
        XCTAssertEqual(quark?.kind, .quark)
        XCTAssertEqual(quark?.shareId, "abcdef123456")

        let uc = PanUrlParser.parse("https://drive.uc.cn/s/uc9876543210?pwd=abcd")
        XCTAssertEqual(uc?.kind, .uc)
        XCTAssertEqual(uc?.shareId, "uc9876543210")
        XCTAssertEqual(uc?.passcode, "abcd")

        let ali1 = PanUrlParser.parse("https://www.aliyundrive.com/s/aliShare123")
        XCTAssertEqual(ali1?.kind, .aliyun)
        XCTAssertEqual(ali1?.shareId, "aliShare123")

        let ali2 = PanUrlParser.parse("https://www.alipan.com/s/aliShare456")
        XCTAssertEqual(ali2?.kind, .aliyun)
        XCTAssertEqual(ali2?.shareId, "aliShare456")

        let xl = PanUrlParser.parse("https://pan.xunlei.com/s/VNx1234567890abcdef?pwd=8899")
        XCTAssertEqual(xl?.kind, .xunlei)
        XCTAssertEqual(xl?.shareId, "VNx1234567890abcdef")
        XCTAssertEqual(xl?.passcode, "8899")
    }

    func testSpoofedDomainRejected() {
        XCTAssertNil(PanUrlParser.parse("https://quark.cn.evil.com/s/abcdef123456"))
        XCTAssertNil(PanUrlParser.parse("https://fakealipan.com/s/abcdef123456"))
    }

    func testNegativeLookbehindDoesNotStealPwdFromShareId() {
        let ref = PanUrlParser.parse("https://pan.quark.cn/s/pwd1234")
        XCTAssertEqual(ref?.shareId, "pwd1234")
        XCTAssertEqual(ref?.passcode, "")
    }

    func testChineseShareCopyAndStartFid() {
        let text = "【资源合集】链接：https://pan.quark.cn/s/11223344aabb/0123456789abcdef0123456789abcdef 提取码：xyz9"
        let ref = PanUrlParser.parse(text)
        XCTAssertEqual(ref?.kind, .quark)
        XCTAssertEqual(ref?.shareId, "11223344aabb")
        XCTAssertEqual(ref?.startFid, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(ref?.passcode, "xyz9")
    }

    func testGluedUrlsAndKouling() {
        let glued = "https://www.alipan.com/s/aqzecRA1FGBhttps://pan.quark.cn/s/12345678"
        let norm = PanUrlParser.normalizeHistoryEntry(shareUrl: glued, kind: .aliyun)
        XCTAssertEqual(norm?.kind, .aliyun)
        XCTAssertEqual(norm?.shareId, "aqzecRA1FGB")

        let kl = PanUrlParser.parseShareInfo("/~469d3M9zTu~:/")
        XCTAssertTrue(kl.isKouling)
        XCTAssertEqual(kl.kouling, "469d3M9zTu")
    }

    func testUnifiedPasscodeResolution() {
        let r1 = PanUrlParser.resolvePasscode(manualInput: "9999", parsedFromUrl: "1234")
        XCTAssertEqual(r1.effective, "9999")
        XCTAssertNil(r1.autoFilled)

        let r2 = PanUrlParser.resolvePasscode(manualInput: "", parsedFromUrl: "1234")
        XCTAssertEqual(r2.effective, "1234")
        XCTAssertEqual(r2.autoFilled, "1234")
    }
}
