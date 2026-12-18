import XCTest
@testable import GeZiProviders

final class XunleiProtocolTests: XCTestCase {
    func testDeviceSignFormat() throws {
        let devId = "0123456789abcdef0123456789abcdef"
        let sign = try XunleiProtocol.deviceSign(deviceId: devId)
        XCTAssertTrue(sign.hasPrefix("div101." + devId))
        XCTAssertEqual(sign.count, 71)
    }

    func testCaptchaSignDeterministic() throws {
        let devId = "0123456789abcdef0123456789abcdef"
        let ts = "1700000000000"
        let s1 = try XunleiProtocol.captchaSign(deviceId: devId, timestamp: ts)
        let s2 = try XunleiProtocol.captchaSign(deviceId: devId, timestamp: ts)
        XCTAssertEqual(s1, s2)
        XCTAssertTrue(s1.hasPrefix("1."))
        XCTAssertEqual(s1.count, 34)
    }

    func testPeerIdFormat() {
        let peer = XunleiProtocol.peerIdFor(deviceId: "abc")
        XCTAssertEqual(peer.count, 32)
    }
}
