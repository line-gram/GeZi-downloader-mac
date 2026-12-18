import CryptoKit
import Foundation
import Security

public struct AliyunSignatureResult: Sendable, Equatable {
    /// 64 hex r + 64 hex s + 2 hex recovery id = 130 chars
    public let signature: String
    /// 04 + 64 hex x + 64 hex y = 130 chars
    public let publicKey: String
}

// MARK: - Pure Swift 256-bit Unsigned Integer for secp256k1

public struct UInt256: Equatable, Comparable, Sendable {
    /// Little-endian limbs: limbs[0] is least significant, limbs[3] is most significant.
    public var limbs: (UInt64, UInt64, UInt64, UInt64)

    public static let zero = UInt256(0, 0, 0, 0)
    public static let one = UInt256(1, 0, 0, 0)

    public init(_ l0: UInt64, _ l1: UInt64, _ l2: UInt64, _ l3: UInt64) {
        self.limbs = (l0, l1, l2, l3)
    }

    public init?(hex: String) {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 64 else { return nil }
        let padded = String(repeating: "0", count: 64 - clean.count) + clean
        var parts: [UInt64] = []
        for idx in stride(from: 0, to: 64, by: 16) {
            let start = padded.index(padded.startIndex, offsetBy: idx)
            let end = padded.index(start, offsetBy: 16)
            guard let val = UInt64(padded[start..<end], radix: 16) else { return nil }
            parts.append(val)
        }
        self.limbs = (parts[3], parts[2], parts[1], parts[0])
    }

    public init(bigEndianData data: Data) {
        var padded = Data(repeating: 0, count: max(0, 32 - data.count))
        if data.count > 32 {
            padded.append(data.prefix(32))
        } else {
            padded.append(data)
        }
        func readU64(_ offset: Int) -> UInt64 {
            var val: UInt64 = 0
            for i in 0..<8 {
                val = (val << 8) | UInt64(padded[offset + i])
            }
            return val
        }
        self.limbs = (readU64(24), readU64(16), readU64(8), readU64(0))
    }

    public var hexString: String {
        String(format: "%016llx%016llx%016llx%016llx", limbs.3, limbs.2, limbs.1, limbs.0)
    }

    public var bigEndianData: Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        let arr = [limbs.3, limbs.2, limbs.1, limbs.0]
        for (i, w) in arr.enumerated() {
            for b in 0..<8 {
                bytes[i * 8 + b] = UInt8((w >> ((7 - b) * 8)) & 0xff)
            }
        }
        return Data(bytes)
    }

    public var isZero: Bool {
        limbs.0 == 0 && limbs.1 == 0 && limbs.2 == 0 && limbs.3 == 0
    }

    public var isOdd: Bool {
        (limbs.0 & 1) == 1
    }

    public func bit(at index: Int) -> Bool {
        let word = index >> 6
        let bit = index & 63
        switch word {
        case 0: return ((limbs.0 >> bit) & 1) == 1
        case 1: return ((limbs.1 >> bit) & 1) == 1
        case 2: return ((limbs.2 >> bit) & 1) == 1
        case 3: return ((limbs.3 >> bit) & 1) == 1
        default: return false
        }
    }

    public static func < (lhs: UInt256, rhs: UInt256) -> Bool {
        if lhs.limbs.3 != rhs.limbs.3 { return lhs.limbs.3 < rhs.limbs.3 }
        if lhs.limbs.2 != rhs.limbs.2 { return lhs.limbs.2 < rhs.limbs.2 }
        if lhs.limbs.1 != rhs.limbs.1 { return lhs.limbs.1 < rhs.limbs.1 }
        return lhs.limbs.0 < rhs.limbs.0
    }

    public static func == (lhs: UInt256, rhs: UInt256) -> Bool {
        lhs.limbs.0 == rhs.limbs.0 &&
        lhs.limbs.1 == rhs.limbs.1 &&
        lhs.limbs.2 == rhs.limbs.2 &&
        lhs.limbs.3 == rhs.limbs.3
    }

    public static func addWithCarry(_ a: UInt256, _ b: UInt256) -> (sum: UInt256, carry: Bool) {
        let (l0, c0) = a.limbs.0.addingReportingOverflow(b.limbs.0)
        let (l1a, c1a) = a.limbs.1.addingReportingOverflow(b.limbs.1)
        let (l1, c1b) = l1a.addingReportingOverflow(c0 ? 1 : 0)
        let c1 = c1a || c1b

        let (l2a, c2a) = a.limbs.2.addingReportingOverflow(b.limbs.2)
        let (l2, c2b) = l2a.addingReportingOverflow(c1 ? 1 : 0)
        let c2 = c2a || c2b

        let (l3a, c3a) = a.limbs.3.addingReportingOverflow(b.limbs.3)
        let (l3, c3b) = l3a.addingReportingOverflow(c2 ? 1 : 0)
        return (UInt256(l0, l1, l2, l3), c3a || c3b)
    }

    public static func subWithBorrow(_ a: UInt256, _ b: UInt256) -> (diff: UInt256, borrow: Bool) {
        let (l0, b0) = a.limbs.0.subtractingReportingOverflow(b.limbs.0)
        let (l1a, b1a) = a.limbs.1.subtractingReportingOverflow(b.limbs.1)
        let (l1, b1b) = l1a.subtractingReportingOverflow(b0 ? 1 : 0)
        let b1 = b1a || b1b

        let (l2a, b2a) = a.limbs.2.subtractingReportingOverflow(b.limbs.2)
        let (l2, b2b) = l2a.subtractingReportingOverflow(b1 ? 1 : 0)
        let b2 = b2a || b2b

        let (l3a, b3a) = a.limbs.3.subtractingReportingOverflow(b.limbs.3)
        let (l3, b3b) = l3a.subtractingReportingOverflow(b2 ? 1 : 0)
        return (UInt256(l0, l1, l2, l3), b3a || b3b)
    }

    public func shiftedRightOne() -> UInt256 {
        UInt256(
            (limbs.0 >> 1) | (limbs.1 << 63),
            (limbs.1 >> 1) | (limbs.2 << 63),
            (limbs.2 >> 1) | (limbs.3 << 63),
            limbs.3 >> 1
        )
    }

    public static func addMod(_ a: UInt256, _ b: UInt256, mod m: UInt256) -> UInt256 {
        let (sum, carry) = addWithCarry(a, b)
        if carry || sum >= m {
            return subWithBorrow(sum, m).diff
        }
        return sum
    }

    public static func subMod(_ a: UInt256, _ b: UInt256, mod m: UInt256) -> UInt256 {
        let (diff, borrow) = subWithBorrow(a, b)
        if borrow {
            return addWithCarry(diff, m).sum
        }
        return diff
    }

    public static func mulMod(_ a: UInt256, _ b: UInt256, mod m: UInt256) -> UInt256 {
        var res = UInt256.zero
        var base = a >= m ? reduceOnce(a, mod: m) : a
        let words = [b.limbs.0, b.limbs.1, b.limbs.2, b.limbs.3]
        for wIdx in 0..<4 {
            var w = words[wIdx]
            for _ in 0..<64 {
                if (w & 1) == 1 {
                    res = addMod(res, base, mod: m)
                }
                base = addMod(base, base, mod: m)
                w >>= 1
            }
        }
        return res
    }

    private static func reduceOnce(_ a: UInt256, mod m: UInt256) -> UInt256 {
        var x = a
        while x >= m {
            x = subWithBorrow(x, m).diff
        }
        return x
    }

    /// Fast Binary Extended Euclidean modular inverse for odd prime modulus `m`.
    public static func invMod(_ a: UInt256, mod m: UInt256) -> UInt256 {
        if a.isZero { return .zero }
        var u = a >= m ? reduceOnce(a, mod: m) : a
        var v = m
        var x1 = UInt256.one
        var x2 = UInt256.zero

        while u != .one && v != .one {
            while !u.isOdd {
                u = u.shiftedRightOne()
                if !x1.isOdd {
                    x1 = x1.shiftedRightOne()
                } else {
                    let (sum, carry) = addWithCarry(x1, m)
                    x1 = sum.shiftedRightOne()
                    if carry {
                        x1.limbs.3 |= (1 << 63)
                    }
                }
            }
            while !v.isOdd {
                v = v.shiftedRightOne()
                if !x2.isOdd {
                    x2 = x2.shiftedRightOne()
                } else {
                    let (sum, carry) = addWithCarry(x2, m)
                    x2 = sum.shiftedRightOne()
                    if carry {
                        x2.limbs.3 |= (1 << 63)
                    }
                }
            }
            if u >= v {
                u = subWithBorrow(u, v).diff
                x1 = subMod(x1, x2, mod: m)
            } else {
                v = subWithBorrow(v, u).diff
                x2 = subMod(x2, x1, mod: m)
            }
        }
        return u == .one ? x1 : x2
    }
}

// MARK: - AliyunSignature (secp256k1 with Jacobian coordinates)

public enum AliyunSignature {
    public static let appId = "5dde4e1bdf9e4966b387ba58f4b3fdc3"

    public static let p = UInt256(hex: "FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F")!
    public static let n = UInt256(hex: "FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141")!
    public static let gx = UInt256(hex: "79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798")!
    public static let gy = UInt256(hex: "483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8")!
    public static let halfN = n.shiftedRightOne()

    public struct ECPoint: Equatable, Sendable {
        public let x: UInt256
        public let y: UInt256
        public let isInfinity: Bool

        public static let infinity = ECPoint(x: .zero, y: .zero, isInfinity: true)
        public static let generator = ECPoint(x: gx, y: gy, isInfinity: false)

        public init(x: UInt256, y: UInt256, isInfinity: Bool = false) {
            self.x = x
            self.y = y
            self.isInfinity = isInfinity
        }
    }

    private struct JacobianPoint {
        var x: UInt256
        var y: UInt256
        var z: UInt256

        static let infinity = JacobianPoint(x: .one, y: .one, z: .zero)
        var isInfinity: Bool { z.isZero }

        init(x: UInt256, y: UInt256, z: UInt256) {
            self.x = x; self.y = y; self.z = z
        }

        init(affine: ECPoint) {
            if affine.isInfinity {
                self = .infinity
            } else {
                self = JacobianPoint(x: affine.x, y: affine.y, z: .one)
            }
        }

        func toAffine() -> ECPoint {
            if isInfinity { return .infinity }
            let zInv = UInt256.invMod(z, mod: AliyunSignature.p)
            let zInv2 = UInt256.mulMod(zInv, zInv, mod: AliyunSignature.p)
            let zInv3 = UInt256.mulMod(zInv2, zInv, mod: AliyunSignature.p)
            let ax = UInt256.mulMod(x, zInv2, mod: AliyunSignature.p)
            let ay = UInt256.mulMod(y, zInv3, mod: AliyunSignature.p)
            return ECPoint(x: ax, y: ay)
        }
    }

    public static func newPrivateKeyHex() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        while true {
            let status = SecRandomCopyBytes(kSecRandomDefault, 32, &bytes)
            if status == errSecSuccess {
                let d = UInt256(bigEndianData: Data(bytes))
                if !d.isZero && d < n {
                    return d.hexString
                }
            }
        }
    }

    public static func derivePublicKeyHex(privateKeyHex: String) throws -> String {
        guard let d = UInt256(hex: privateKeyHex), !d.isZero, d < n else {
            throw PanApiError("阿里云盘设备私钥无效")
        }
        let pub = multiply(d, .generator)
        guard !pub.isInfinity else {
            throw PanApiError("阿里设备公钥推导失败")
        }
        return "04" + pub.x.hexString + pub.y.hexString
    }

    public static func sign(
        privateKeyHex: String,
        deviceId: String,
        userId: String,
        nonce: Int = 0
    ) throws -> AliyunSignatureResult {
        guard let d = UInt256(hex: privateKeyHex), !d.isZero, d < n else {
            throw PanApiError("阿里云盘设备私钥无效")
        }
        let pub = multiply(d, .generator)
        let pubHex = "04" + pub.x.hexString + pub.y.hexString

        let payload = "\(appId):\(deviceId):\(userId):\(nonce)"
        let digest = Data(SHA256.hash(data: Data(payload.utf8)))
        var z = UInt256(bigEndianData: digest)
        if z >= n {
            z = UInt256.subWithBorrow(z, n).diff
        }

        // RFC 6979 deterministic k generation
        var v = Data(repeating: 0x01, count: 32)
        var kMac = Data(repeating: 0x00, count: 32)
        let privBytes = d.bigEndianData
        let hashBytes = z.bigEndianData

        func hmac(_ key: Data, _ msg: Data) -> Data {
            let sym = SymmetricKey(data: key)
            return Data(HMAC<SHA256>.authenticationCode(for: msg, using: sym))
        }

        kMac = hmac(kMac, v + Data([0x00]) + privBytes + hashBytes)
        v = hmac(kMac, v)
        kMac = hmac(kMac, v + Data([0x01]) + privBytes + hashBytes)
        v = hmac(kMac, v)

        while true {
            v = hmac(kMac, v)
            let k = UInt256(bigEndianData: v)
            if !k.isZero && k < n {
                let rPoint = multiply(k, .generator)
                if !rPoint.isInfinity {
                    let r = rPoint.x >= n ? UInt256.subWithBorrow(rPoint.x, n).diff : rPoint.x
                    if !r.isZero {
                        let kInv = UInt256.invMod(k, mod: n)
                        let rd = UInt256.mulMod(r, d, mod: n)
                        let zPlusRd = UInt256.addMod(z, rd, mod: n)
                        var s = UInt256.mulMod(kInv, zPlusRd, mod: n)
                        if !s.isZero {
                            var recId = rPoint.y.isOdd ? 1 : 0
                            if s > halfN {
                                s = UInt256.subWithBorrow(n, s).diff
                                recId ^= 1
                            }
                            let sigHex = r.hexString + s.hexString + String(format: "%02x", recId)
                            return AliyunSignatureResult(signature: sigHex, publicKey: pubHex)
                        }
                    }
                }
            }
            kMac = hmac(kMac, v + Data([0x00]))
            v = hmac(kMac, v)
        }
    }

    public static func verify(
        signatureHex: String,
        publicKeyHex: String,
        deviceId: String,
        userId: String,
        nonce: Int = 0
    ) -> Bool {
        guard signatureHex.count == 130,
              publicKeyHex.count == 130,
              publicKeyHex.hasPrefix("04") else {
            return false
        }
        let rHex = String(signatureHex.prefix(64))
        let sHex = String(signatureHex.dropFirst(64).prefix(64))
        let pxHex = String(publicKeyHex.dropFirst(2).prefix(64))
        let pyHex = String(publicKeyHex.dropFirst(66).prefix(64))

        guard let r = UInt256(hex: rHex),
              let s = UInt256(hex: sHex),
              let px = UInt256(hex: pxHex),
              let py = UInt256(hex: pyHex),
              !r.isZero, r < n, !s.isZero, s < n else {
            return false
        }

        let payload = "\(appId):\(deviceId):\(userId):\(nonce)"
        let digest = Data(SHA256.hash(data: Data(payload.utf8)))
        var z = UInt256(bigEndianData: digest)
        if z >= n {
            z = UInt256.subWithBorrow(z, n).diff
        }

        let w = UInt256.invMod(s, mod: n)
        let u1 = UInt256.mulMod(z, w, mod: n)
        let u2 = UInt256.mulMod(r, w, mod: n)

        let p1 = multiply(u1, .generator)
        let p2 = multiply(u2, ECPoint(x: px, y: py))
        let sum = addPoints(p1, p2)
        guard !sum.isInfinity else { return false }
        let vx = sum.x >= n ? UInt256.subWithBorrow(sum.x, n).diff : sum.x
        return vx == r
    }

    public static func addPoints(_ a: ECPoint, _ b: ECPoint) -> ECPoint {
        jacobianAdd(JacobianPoint(affine: a), JacobianPoint(affine: b)).toAffine()
    }

    public static func doublePoint(_ a: ECPoint) -> ECPoint {
        jacobianDouble(JacobianPoint(affine: a)).toAffine()
    }

    public static func multiply(_ k: UInt256, _ point: ECPoint) -> ECPoint {
        if point.isInfinity || k.isZero { return .infinity }
        var result = JacobianPoint.infinity
        var addend = JacobianPoint(affine: point)
        let words = [k.limbs.0, k.limbs.1, k.limbs.2, k.limbs.3]
        for w in words {
            var bits = w
            for _ in 0..<64 {
                if (bits & 1) == 1 {
                    result = jacobianAdd(result, addend)
                }
                addend = jacobianDouble(addend)
                bits >>= 1
            }
        }
        return result.toAffine()
    }

    private static func jacobianDouble(_ pt: JacobianPoint) -> JacobianPoint {
        if pt.isInfinity || pt.y.isZero { return .infinity }
        // a = 0 for secp256k1:
        // S = 4*X*Y^2, M = 3*X^2
        // X' = M^2 - 2*S
        // Y' = M*(S - X') - 8*Y^4
        // Z' = 2*Y*Z
        let y2 = UInt256.mulMod(pt.y, pt.y, mod: p)
        let xy2 = UInt256.mulMod(pt.x, y2, mod: p)
        let twoXY2 = UInt256.addMod(xy2, xy2, mod: p)
        let s = UInt256.addMod(twoXY2, twoXY2, mod: p)

        let x2 = UInt256.mulMod(pt.x, pt.x, mod: p)
        let m = UInt256.addMod(UInt256.addMod(x2, x2, mod: p), x2, mod: p)

        let m2 = UInt256.mulMod(m, m, mod: p)
        let twoS = UInt256.addMod(s, s, mod: p)
        let nx = UInt256.subMod(m2, twoS, mod: p)

        let y4 = UInt256.mulMod(y2, y2, mod: p)
        let twoY4 = UInt256.addMod(y4, y4, mod: p)
        let fourY4 = UInt256.addMod(twoY4, twoY4, mod: p)
        let eightY4 = UInt256.addMod(fourY4, fourY4, mod: p)

        let ny = UInt256.subMod(UInt256.mulMod(m, UInt256.subMod(s, nx, mod: p), mod: p), eightY4, mod: p)
        let twoY = UInt256.addMod(pt.y, pt.y, mod: p)
        let nz = UInt256.mulMod(twoY, pt.z, mod: p)
        return JacobianPoint(x: nx, y: ny, z: nz)
    }

    private static func jacobianAdd(_ a: JacobianPoint, _ b: JacobianPoint) -> JacobianPoint {
        if a.isInfinity { return b }
        if b.isInfinity { return a }

        let z1z1 = UInt256.mulMod(a.z, a.z, mod: p)
        let z2z2 = UInt256.mulMod(b.z, b.z, mod: p)
        let u1 = UInt256.mulMod(a.x, z2z2, mod: p)
        let u2 = UInt256.mulMod(b.x, z1z1, mod: p)
        let s1 = UInt256.mulMod(a.y, UInt256.mulMod(b.z, z2z2, mod: p), mod: p)
        let s2 = UInt256.mulMod(b.y, UInt256.mulMod(a.z, z1z1, mod: p), mod: p)

        if u1 == u2 {
            if s1 == s2 {
                return jacobianDouble(a)
            }
            return .infinity
        }

        let h = UInt256.subMod(u2, u1, mod: p)
        let h2 = UInt256.mulMod(h, h, mod: p)
        let h3 = UInt256.mulMod(h, h2, mod: p)
        let r = UInt256.subMod(s2, s1, mod: p)
        let v = UInt256.mulMod(u1, h2, mod: p)

        let r2 = UInt256.mulMod(r, r, mod: p)
        let twoV = UInt256.addMod(v, v, mod: p)
        let nx = UInt256.subMod(UInt256.subMod(r2, h3, mod: p), twoV, mod: p)

        let ny = UInt256.subMod(
            UInt256.mulMod(r, UInt256.subMod(v, nx, mod: p), mod: p),
            UInt256.mulMod(s1, h3, mod: p),
            mod: p
        )
        let nz = UInt256.mulMod(UInt256.mulMod(a.z, b.z, mod: p), h, mod: p)
        return JacobianPoint(x: nx, y: ny, z: nz)
    }
}
