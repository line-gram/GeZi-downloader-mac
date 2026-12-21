import Foundation
import GeZiCore

// MARK: - PanApiError

public struct PanApiError: Error, LocalizedError, Sendable {
    public let message: String
    public let code: String?
    public let httpStatus: Int?

    public init(_ message: String, code: String? = nil, httpStatus: Int? = nil) {
        self.message = message
        self.code = code
        self.httpStatus = httpStatus
    }

    public var errorDescription: String? { message }
}

// MARK: - PanClientProfile

public struct PanProfileSpec: Sendable {
    public let kind: PanKind
    public let apiUserAgent: String
    public let downloadUserAgent: String
    public let referer: String
    public let origin: String
    public let commonHeaders: [String: String]
    public let forbiddenHeaders: Set<String>

    public func apply(to headers: inout [String: String]) {
        for (k, v) in commonHeaders {
            if forbiddenHeaders.contains(where: { $0.caseInsensitiveCompare(k) == .orderedSame }) {
                continue
            }
            if !headers.keys.contains(where: { $0.caseInsensitiveCompare(k) == .orderedSame }) {
                headers[k] = v
            }
        }
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare("User-Agent") == .orderedSame }) {
            headers["User-Agent"] = apiUserAgent
        }
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare("Referer") == .orderedSame }) {
            headers["Referer"] = referer
        }
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare("Origin") == .orderedSame }) {
            headers["Origin"] = origin
        }
    }

    public func downloadHeaders(cookie: String? = nil, extra: [String: String] = [:]) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": downloadUserAgent,
            "Accept": "*/*",
            "Referer": referer,
            "Origin": origin
        ]
        for (k, v) in extra {
            h[k] = v
        }
        if let cookie, !cookie.isEmpty {
            h["Cookie"] = cookie
        }
        apply(to: &h)
        return h
    }
}

public enum PanClientProfile {
    public static func `for`(_ kind: PanKind) -> PanProfileSpec {
        switch kind {
        case .quark:
            let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/3.14.2 Chrome/112.0.5615.165 Electron/24.1.3.8 Safari/537.36 Channel/pckk_other_ch"
            return PanProfileSpec(
                kind: .quark,
                apiUserAgent: ua,
                downloadUserAgent: ua,
                referer: "https://pan.quark.cn/",
                origin: "https://pan.quark.cn",
                commonHeaders: baseCommonHeaders(secChUa: nil),
                forbiddenHeaders: []
            )
        case .uc:
            let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/ucpan_other_ch"
            let secChUa = "\"Not=A?Brand\";v=\"99\", \"Chromium\";v=\"100\", \"Google Chrome\";v=\"100\""
            return PanProfileSpec(
                kind: .uc,
                apiUserAgent: ua,
                downloadUserAgent: ua,
                referer: "https://drive.uc.cn/",
                origin: "https://drive.uc.cn",
                commonHeaders: baseCommonHeaders(secChUa: secChUa),
                forbiddenHeaders: []
            )
        case .aliyun:
            let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
            return PanProfileSpec(
                kind: .aliyun,
                apiUserAgent: ua,
                downloadUserAgent: ua,
                referer: "https://www.alipan.com/",
                origin: "https://www.alipan.com",
                commonHeaders: baseCommonHeaders(secChUa: nil),
                forbiddenHeaders: []
            )
        case .xunlei:
            let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
            return PanProfileSpec(
                kind: .xunlei,
                apiUserAgent: ua,
                downloadUserAgent: ua,
                referer: "https://pan.xunlei.com/",
                origin: "https://pan.xunlei.com",
                commonHeaders: baseCommonHeaders(secChUa: nil),
                forbiddenHeaders: ["Sec-Ch-Ua", "Sec-Ch-Ua-Mobile", "Sec-Ch-Ua-Platform"]
            )
        }
    }

    private static func baseCommonHeaders(secChUa: String?) -> [String: String] {
        var h: [String: String] = [
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
            "Cache-Control": "no-cache",
            "Pragma": "no-cache",
            "Sec-Fetch-Dest": "empty",
            "Sec-Fetch-Mode": "cors",
            "Sec-Fetch-Site": "same-site"
        ]
        if let secChUa, !secChUa.isEmpty {
            h["Sec-Ch-Ua"] = secChUa
        }
        return h
    }
}

// MARK: - Ephemeral HTTP & Cookie Helpers

public enum PanHttp {
    /// Dedicated ephemeral URLSession with cookie storage completely disabled so accounts never leak cookies.
    public static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 120
        return URLSession(configuration: cfg)
    }()

    public static func buildURL(_ base: String, query: [(String, String)]) -> URL? {
        guard var comps = URLComponents(string: base) else { return nil }
        if !query.isEmpty {
            var items = comps.queryItems ?? []
            for (k, v) in query {
                items.append(URLQueryItem(name: k, value: v))
            }
            comps.queryItems = items
        }
        return comps.url
    }

    public static func parseCookies(_ cookieStr: String) -> [String: String] {
        var dict: [String: String] = [:]
        for part in cookieStr.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = String(trimmed[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                dict[name] = value
            }
        }
        return dict
    }

    public static func joinCookies(_ cookies: [String: String]) -> String {
        cookies.keys.sorted().compactMap { key in
            guard let val = cookies[key], !val.isEmpty else { return nil }
            return "\(key)=\(val)"
        }.joined(separator: "; ")
    }

    public static func stripCookie(_ cookieStr: String, key: String) -> String {
        var dict = parseCookies(cookieStr)
        for existingKey in Array(dict.keys) where existingKey.caseInsensitiveCompare(key) == .orderedSame {
            dict.removeValue(forKey: existingKey)
        }
        return joinCookies(dict)
    }

    private static let cookieAttributes: Set<String> = [
        "expires", "max-age", "path", "domain", "samesite", "secure", "httponly", "priority", "partitioned"
    ]

    public static func extractSetCookies(from response: HTTPURLResponse) -> [String: String] {
        var out: [String: String] = [:]
        var stringHeaders: [String: String] = [:]
        var rawSetCookieValues: [String] = []

        for (rawKey, rawVal) in response.allHeaderFields {
            guard let keyStr = rawKey as? String, let valStr = rawVal as? String else { continue }
            stringHeaders[keyStr] = valStr
            if keyStr.caseInsensitiveCompare("Set-Cookie") == .orderedSame {
                rawSetCookieValues.append(valStr)
            }
        }

        if let url = response.url ?? URL(string: "https://localhost/") {
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: stringHeaders, for: url) {
                let name = cookie.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let val = cookie.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty && !val.isEmpty && !cookieAttributes.contains(name.lowercased()) {
                    out[name] = val
                }
            }
        }

        // Fallback parser to capture any cookies missed by HTTPCookie.cookies
        for valStr in rawSetCookieValues {
            let candidates = splitSetCookieHeader(valStr)
            for c in candidates {
                let pair: String
                if let firstSemi = c.firstIndex(of: ";") {
                    pair = String(c[..<firstSemi])
                } else {
                    pair = c
                }
                guard let eq = pair.firstIndex(of: "=") else { continue }
                let name = String(pair[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
                let val = String(pair[pair.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty && !val.isEmpty && !cookieAttributes.contains(name.lowercased()) && out[name] == nil {
                    out[name] = val
                }
            }
        }
        return out
    }

    private static func splitSetCookieHeader(_ raw: String) -> [String] {
        // Split only on comma followed by a cookie token `name=` outside `expires=...`
        let pattern = #",\s*(?=[A-Za-z0-9_!#$%&'*+.^`|~-]+=)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return [raw]
        }
        let ns = raw as NSString
        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return [raw] }
        var parts: [String] = []
        var last = 0
        for m in matches {
            let chunk = ns.substring(with: NSRange(location: last, length: m.range.location - last))
            parts.append(chunk)
            last = m.range.location + m.range.length
        }
        parts.append(ns.substring(from: last))
        return parts
    }

    public static func send(
        method: String,
        url: URL,
        headers: [String: String],
        jsonBody: Any? = nil,
        formBody: [(String, String)]? = nil,
        timeout: TimeInterval = 30
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        if let jsonBody {
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
            if req.value(forHTTPHeaderField: "Content-Type") == nil {
                req.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
            }
        } else if let formBody {
            var comps = URLComponents()
            comps.queryItems = formBody.map { URLQueryItem(name: $0.0, value: $0.1) }
            req.httpBody = comps.percentEncodedQuery?.data(using: .utf8)
            if req.value(forHTTPHeaderField: "Content-Type") == nil {
                req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        }

        let (data, resp) = try await session.data(for: req)
        guard let httpResp = resp as? HTTPURLResponse else {
            throw PanApiError("无效的网络响应")
        }
        return (data, httpResp)
    }

    public static func parseJSON(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
    }
}

// MARK: - JSON Tolerance Helpers

public enum PanJSON {
    public static func str(_ dict: [String: Any]?, _ key: String) -> String? {
        guard let v = dict?[key] else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    public static func int64(_ dict: [String: Any]?, _ key: String) -> Int64 {
        guard let v = dict?[key] else { return 0 }
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String, let parsed = Int64(s) { return parsed }
        return 0
    }

    public static func int(_ dict: [String: Any]?, _ key: String) -> Int {
        Int(int64(dict, key))
    }

    public static func bool(_ dict: [String: Any]?, _ key: String) -> Bool {
        guard let v = dict?[key] else { return false }
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.intValue != 0 }
        if let s = v as? String { return s.lowercased() == "true" || s == "1" }
        return false
    }

    public static func dict(_ dict: [String: Any]?, _ key: String) -> [String: Any]? {
        dict?[key] as? [String: Any]
    }

    public static func array(_ dict: [String: Any]?, _ key: String) -> [[String: Any]]? {
        dict?[key] as? [[String: Any]]
    }

    public static func anyArray(_ dict: [String: Any]?, _ key: String) -> [Any]? {
        dict?[key] as? [Any]
    }
}

// MARK: - LinkQuality

public enum LinkQuality {
    public static let shortLifetimeSeconds: TimeInterval = 600
    private static let minExpiresUnix: TimeInterval = 946_684_800
    private static let maxExpiresUnix: TimeInterval = 7_258_118_400
    private static let expireKeys = ["expires=", "expire=", "x-oss-expires="]

    public static func score(_ urlString: String?) -> Int {
        guard let urlString, urlString.count > 20 else { return -1 }
        let lower = urlString.lowercased()
        var score = 0

        if lower.hasPrefix("https://") { score += 100 }
        if lower.contains("auth_key=") { score += 30 }
        if lower.contains("expires=") { score += 15 }
        if lower.contains("signature=") { score += 15 }
        if lower.contains(".quark.cn") { score += 10 }
        if lower.contains(".uc.cn") { score += 6 }
        if lower.contains("cdn") { score += 5 }

        if let rem = remainingSeconds(urlString) {
            if rem <= 0 { score -= 300 }
            else if rem < shortLifetimeSeconds { score -= 60 }
            else if rem < 3600 { }
            else if rem < 21600 { score += 15 }
            else { score += 25 }
        }

        if lower.contains("error") || lower.contains("denied") || lower.contains("forbidden") {
            score -= 200
        }
        if urlString.count < 60 {
            score -= 20
        }
        return score
    }

    public static func expiresUnix(_ urlString: String?) -> TimeInterval? {
        guard let urlString, !urlString.isEmpty else { return nil }
        let lower = urlString.lowercased()

        for key in expireKeys {
            guard let range = lower.range(of: key) else { continue }
            var idx = range.upperBound
            while idx < lower.endIndex && lower[idx] != "&" && lower[idx] != "#" {
                idx = lower.index(after: idx)
            }
            let raw = String(lower[range.upperBound..<idx])
            if raw.count < 6 { continue }

            if var v = Double(raw) {
                if v > 100_000_000_000 { v /= 1000 }
                if v >= minExpiresUnix && v <= maxExpiresUnix { return v }
            }
            if let hex = UInt64(raw, radix: 16) {
                let v = TimeInterval(hex)
                if v >= minExpiresUnix && v <= maxExpiresUnix { return v }
            }
        }
        return nil
    }

    public static func remainingSeconds(_ urlString: String?) -> TimeInterval? {
        guard let exp = expiresUnix(urlString) else { return nil }
        return exp - Date().timeIntervalSince1970
    }

    public static func hasAdequateLifetime(_ urlString: String?, minRemainingSeconds: TimeInterval = shortLifetimeSeconds) -> Bool {
        guard let rem = remainingSeconds(urlString) else { return true }
        return rem >= minRemainingSeconds
    }
}

// MARK: - Xunlei Web Captcha Bridge Types

public struct XunleiCaptchaFetchRequest: Sendable {
    public let clientId: String
    public let accessToken: String
    public let refreshToken: String
    public let userId: String
    public let preferFreshTokens: Bool

    public init(
        clientId: String,
        accessToken: String,
        refreshToken: String = "",
        userId: String = "",
        preferFreshTokens: Bool = false
    ) {
        self.clientId = clientId
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.userId = userId
        self.preferFreshTokens = preferFreshTokens
    }
}

public struct XunleiWebCaptchaResult: Sendable, Equatable {
    public let captchaToken: String
    public let primaryDeviceId: String?
    public let altDeviceId: String?
    public let accessToken: String?
    public let refreshToken: String?

    public init(
        captchaToken: String,
        primaryDeviceId: String? = nil,
        altDeviceId: String? = nil,
        accessToken: String? = nil,
        refreshToken: String? = nil
    ) {
        self.captchaToken = captchaToken
        self.primaryDeviceId = primaryDeviceId
        self.altDeviceId = altDeviceId
        self.accessToken = accessToken
        self.refreshToken = refreshToken
    }
}

public typealias XunleiCaptchaRefresher = @Sendable (XunleiCaptchaFetchRequest) async -> XunleiWebCaptchaResult?

// MARK: - PanProvider Protocol & Registry

public protocol PanProvider: Sendable {
    var kind: PanKind { get }
    var capabilities: PanCapabilities { get }

    func verifyAccount(_ account: PanAccount) async -> AccountVerifyResult
    func renewAccount(_ account: PanAccount) async throws -> PanAccount
    func parseShare(_ ref: PanShareRef, account: PanAccount?) async throws -> ShareSessionInfo
    func listShareFiles(session: ShareSessionInfo, parentFid: String, account: PanAccount?) async throws -> [PanFileEntry]
    func listMyDrive(parentFid: String, account: PanAccount) async throws -> [PanFileEntry]
    func deleteMyDriveFiles(fids: [String], account: PanAccount) async throws
    func renameMyDriveFile(fid: String, newName: String, account: PanAccount) async throws
    func resolveDownloadLinks(
        files: [PanFileEntry],
        shareSession: ShareSessionInfo?,
        account: PanAccount?,
        noSave: Bool,
        saveFolderName: String
    ) async throws -> LinkResolveResult
    func cleanupSavedFiles(fids: [String], account: PanAccount) async
    func forceRefreshSession(for account: PanAccount) async -> PanAccount?
    func liveCredential(for account: PanAccount) async -> String?
}

public extension PanProvider {
    func forceRefreshSession(for account: PanAccount) async -> PanAccount? { nil }
    func liveCredential(for account: PanAccount) async -> String? { nil }
}

public final class PanProviderRegistry: Sendable {
    public static let shared = PanProviderRegistry()

    private let providers: [PanKind: any PanProvider]

    public init() {
        let q = QuarkProvider()
        let u = UcProvider()
        let a = AliyunProvider()
        let x = XunleiProvider()
        self.providers = [
            .quark: q,
            .uc: u,
            .aliyun: a,
            .xunlei: x
        ]
    }

    public func provider(for kind: PanKind) -> any PanProvider {
        providers[kind]!
    }

    public func setCredentialUpdateHandler(_ handler: @escaping @Sendable (PanKind, String, String, String?) -> Void) {
        if let q = providers[.quark] as? QuarkProvider {
            q.setCredentialUpdateHandler(handler)
        }
        if let u = providers[.uc] as? UcProvider {
            u.setCredentialUpdateHandler(handler)
        }
        if let x = providers[.xunlei] as? XunleiProvider {
            x.setCredentialUpdateHandler(handler)
        }
    }

    public func setXunleiCaptchaRefresher(_ refresher: @escaping XunleiCaptchaRefresher) {
        if let x = providers[.xunlei] as? XunleiProvider {
            x.setCaptchaRefresher(refresher)
        }
    }

    public func verifyAllConcurrently(_ accounts: [PanAccount]) async -> [AccountVerifyResult] {
        await withTaskGroup(of: AccountVerifyResult.self) { group in
            for acc in accounts {
                let p = provider(for: acc.panKind)
                group.addTask {
                    await p.verifyAccount(acc)
                }
            }
            var results: [AccountVerifyResult] = []
            for await r in group {
                results.append(r)
            }
            return results
        }
    }
}
