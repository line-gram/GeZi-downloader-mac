import XCTest
@testable import GeZiProviders

final class AliyunSignatureTests: XCTestCase {
    func testPrivateKeyOneProducesGeneratorPoint() throws {
        let oneHex = "0000000000000000000000000000000000000000000000000000000000000001"
        let pub = try AliyunSignature.derivePublicKeyHex(privateKeyHex: oneHex)
        let expected = "04" + AliyunSignature.gx.hexString + AliyunSignature.gy.hexString
        XCTAssertEqual(pub, expected)
    }

    func testDeterministicSignAndVerifyRoundTrip() throws {
        let priv = AliyunSignature.newPrivateKeyHex()
        XCTAssertEqual(priv.count, 64)

        let sig1 = try AliyunSignature.sign(privateKeyHex: priv, deviceId: "dev1234", userId: "user5678", nonce: 0)
        let sig2 = try AliyunSignature.sign(privateKeyHex: priv, deviceId: "dev1234", userId: "user5678", nonce: 0)
        XCTAssertEqual(sig1, sig2)
        XCTAssertEqual(sig1.signature.count, 130)
        XCTAssertEqual(sig1.publicKey.count, 130)
        XCTAssertTrue(sig1.publicKey.hasPrefix("04"))

        XCTAssertTrue(AliyunSignature.verify(
            signatureHex: sig1.signature,
            publicKeyHex: sig1.publicKey,
            deviceId: "dev1234",
            userId: "user5678",
            nonce: 0
        ))

        XCTAssertFalse(AliyunSignature.verify(
            signatureHex: sig1.signature,
            publicKeyHex: sig1.publicKey,
            deviceId: "tampered",
            userId: "user5678",
            nonce: 0
        ))
    }
}
