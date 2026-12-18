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

    public static func extractSetCookies(from response: HTTPURLResponse) -> [String: String] {
        var out: [String: String] = [:]
        for (rawKey, rawVal) in response.allHeaderFields {
            guard let keyStr = rawKey as? String,
                  keyStr.caseInsensitiveCompare("Set-Cookie") == .orderedSame,
                  let valStr = rawVal as? String else { continue }
            // Multiple Set-Cookie headers can be folded by comma, while Expires=Wdy, DD Mon ... also has commas.
            let candidates = splitSetCookieHeader(valStr)
            for c in candidates {
                guard let firstSemi = c.firstIndex(of: ";") else {
                    if let eq = c.firstIndex(of: "=") {
                        let name = String(c[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
                        let val = String(c[c.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !name.isEmpty { out[name] = val }
                    }
                    continue
                }
                let pair = String(c[..<firstSemi])
                if let eq = pair.firstIndex(of: "=") {
                    let name = String(pair[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let val = String(pair[pair.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty { out[name] = val }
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
    public static func score(_ urlString: String?) -> Int {
        guard let urlString, !urlString.isEmpty else { return -1 }
        let lower = urlString.lowercased()
        var score = 0
        if lower.hasPrefix("https://") { score += 100 }
        else if lower.hasPrefix("http://") { score += 20 }
        if lower.contains("auth_key=") || lower.contains("sign=") || lower.contains("signature=") {
            score += 30
        }
        return score
    }

    public static func hasAdequateLifetime(_ urlString: String?, minRemainingSeconds: TimeInterval = 600) -> Bool {
        guard let urlString, let url = URL(string: urlString),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return true
        }
        let now = Date().timeIntervalSince1970
        for item in items {
            let name = item.name.lowercased()
            if name == "auth_key", let val = item.value {
                // auth_key format: {timestamp}-{rand}-{uid}-{hash}
                if let first = val.split(separator: "-").first, let ts = TimeInterval(first), ts > 1_600_000_000 {
                    // Check if expired or < minRemainingSeconds (some CDNs put expire ts, some issue ts; if > now, treat as expire ts)
                    if ts > now && (ts - now) < minRemainingSeconds {
                        return false
                    }
                }
            } else if name == "expires" || name == "x-oss-expires", let val = item.value, let ts = TimeInterval(val), ts > 1_600_000_000 {
                if (ts - now) < minRemainingSeconds {
                    return false
                }
            }
        }
        return true
    }
}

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
