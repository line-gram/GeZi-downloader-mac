import CryptoKit
import Foundation
import GeZiCore

public enum XunleiConstants {
    public static let apiBase = "https://api-pan.xunlei.com"
    public static let authBase = "https://xluser-ssl.xunlei.com"

    public static let webClientId = "Xqp0kJBXWhwaTpB6"
    public static let appClientId = "Xp6vsxz_7IYVw2BB"
    public static let appClientSecret = "Xp6vsy4tN9toTVdMSpomVdXpRmES"
    public static let appVersion = "8.31.0.9726"
    public static let appPackageName = "com.xunlei.downloadprovider"
    public static let deviceSignSalt = "4034a062aaa22f906fca4fefe9fb3a3021"
    public static let clientVersion = "8.31.0.9726"
    public static let notTrashedFilter = "{\"trashed\":{\"eq\":false}}"
    public static let tempFolderName = "GeZi"

    public static let appUa = "ANDROID-com.xunlei.downloadprovider/8.31.0.9726 netWorkType/5G appid/40 deviceName/Xiaomi_M2004j7ac deviceModel/M2004J7AC OSVersion/12 protocolVersion/301 platformVersion/10 sdkVersion/512000 Oauth2Client/0.9 (Linux 4_14_186-perf-gddfs8vbb238b) (JAVA 0)"
    public static let desktopUa = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    /// Exact 10-salt chain from upstream XunleiConstants.CaptchaSalts — order MUST NOT change.
    public static let captchaSalts: [String] = [
        "9uJNVj/wLmdwKrJaVj/omlQ",
        "Oz64Lp0GigmChHMf/6TNfxx7O9PyopcczMsnf",
        "Eb+L7Ce+Ej48u",
        "jKY0",
        "ASr0zCl6v8W4aidjPK5KHd1Lq3t+vBFf41dqv5+fnOd",
        "wQlozdg6r1qxh0eRmt3QgNXOvSZO6q/GXK",
        "gmirk+ciAvIgA/cxUUCema47jr/YToixTT+Q6O",
        "5IiCoM9B1/788ntB",
        "P07JH0h6qoM6TSUAK2aL9T5s2QBVeY9JWvalf",
        "+oK0AN"
    ]
}

public enum XunleiProtocol {
    /// `"div101." + id + md5(sha1Hex(id + pkg + salt))`, fixed 71 characters for 32-hex deviceId.
    public static func deviceSign(deviceId: String) throws -> String {
        guard !deviceId.isEmpty else {
            throw PanApiError("迅雷设备标识不能为空")
        }
        let inner = deviceId + XunleiConstants.appPackageName + XunleiConstants.deviceSignSalt
        let sha1Hex = sha1HexString(inner)
        return "div101." + deviceId + md5HexString(sha1Hex)
    }

    /// `"1." + 10-round chained md5(digest + salt)`
    public static func captchaSign(deviceId: String, timestamp: String) throws -> String {
        guard !deviceId.isEmpty, !timestamp.isEmpty else {
            throw PanApiError("迅雷设备标识或时间戳不能为空")
        }
        var digest = XunleiConstants.appClientId + XunleiConstants.appVersion + XunleiConstants.appPackageName + deviceId + timestamp
        for salt in XunleiConstants.captchaSalts {
            digest = md5HexString(digest + salt)
        }
        return "1." + digest
    }

    public static func peerIdFor(deviceId: String) -> String {
        md5HexString("gezi-peer:" + deviceId)
    }

    public static func nowTimestamp() -> String {
        String(Int64(Date().timeIntervalSince1970 * 1000))
    }

    public static func newDeviceId() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Strict check for 32-character lowercase hex identifier required by Xunlei App captcha/init.
    public static func isAppDeviceId(_ value: String) -> Bool {
        guard value.count == 32 else { return false }
        return value.unicodeScalars.allSatisfy { s in
            (s.value >= 48 && s.value <= 57) || (s.value >= 97 && s.value <= 102)
        }
    }

    /// Normalizes Cookie `deviceid` (e.g. `div101.<64hex>` -> first 32 chars after `.`).
    public static func normalizeCookieDeviceId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var d = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !d.isEmpty else { return nil }
        if let dot = d.firstIndex(of: "."), dot > d.startIndex, d.count > 32 {
            d = String(d[d.index(after: dot)...])
        }
        if d.count > 32 {
            d = String(d.prefix(32))
        }
        return d.isEmpty ? nil : d
    }

    /// Guarantees a valid 32-hex lowercase device_id for App-side `captcha/init`.
    public static func normalizeAppDeviceId(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isAppDeviceId(trimmed) {
            return trimmed
        }
        if let normalized = normalizeCookieDeviceId(trimmed)?.lowercased(), isAppDeviceId(normalized) {
            return normalized
        }
        return md5HexString(trimmed.isEmpty ? newDeviceId() : trimmed)
    }

    public static func extractJwtClaims(token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func sha1HexString(_ input: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func md5HexString(_ input: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
