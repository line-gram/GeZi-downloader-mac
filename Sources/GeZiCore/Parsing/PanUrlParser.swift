import Foundation

public struct ShareUrlInfo: Sendable, Equatable {
    public var pwdId: String
    public var passcode: String
    public var startFid: String
    public var kouling: String

    public var isKouling: Bool {
        !kouling.isEmpty && pwdId.isEmpty
    }

    public init(pwdId: String = "", passcode: String = "", startFid: String = "0", kouling: String = "") {
        self.pwdId = pwdId
        self.passcode = passcode
        self.startFid = startFid
        self.kouling = kouling
    }
}

public enum PanUrlParser {
    private static let quarkHostRegex = try! NSRegularExpression(pattern: #"^(?:[\w-]+\.)*quark\.cn$"#, options: [.caseInsensitive])
    private static let ucHostRegex = try! NSRegularExpression(pattern: #"^(?:[\w-]+\.)*uc\.cn$"#, options: [.caseInsensitive])
    private static let aliyunHostRegex = try! NSRegularExpression(pattern: #"^(?:[\w-]+\.)*(?:aliyundrive\.com|alipan\.com)$"#, options: [.caseInsensitive])
    private static let xunleiHostRegex = try! NSRegularExpression(pattern: #"^(?:[\w-]+\.)*xunlei\.com$"#, options: [.caseInsensitive])

    private static let shareIdRegex = try! NSRegularExpression(pattern: #"/s/([A-Za-z0-9_-]{4,64})"#, options: [])
    private static let startFidRegex = try! NSRegularExpression(pattern: #"/s/[A-Za-z0-9_-]{4,64}/([A-Za-z0-9]{16,64})"#, options: [])
    private static let passcodeQueryRegex = try! NSRegularExpression(pattern: #"[?&](?:pwd|password|passcode|code)=([A-Za-z0-9]{1,16})"#, options: [.caseInsensitive])
    private static let passcodeCnRegex = try! NSRegularExpression(
        pattern: #"(?<![/A-Za-z0-9])(?:提取码|提取碼|密码|密碼|访问码|訪問碼|分享码|口令)\s*[=:：]?\s*([A-Za-z0-9]{1,16})"#,
        options: []
    )
    private static let urlExtractRegex = try! NSRegularExpression(pattern: #"https?://[^\s"'<>，。；、）】]+"#, options: [.caseInsensitive])
    private static let bareUrlExtractRegex = try! NSRegularExpression(
        pattern: #"(?:[\w-]+\.)*(?:quark\.cn|uc\.cn|aliyundrive\.com|alipan\.com|xunlei\.com)/[^\s"'<>，。；、）】]+"#,
        options: [.caseInsensitive]
    )
    private static let koulingRegex = try! NSRegularExpression(pattern: #"/~([A-Za-z0-9]{4,32})~:?/?"#, options: [])
    private static let fid32Regex = try! NSRegularExpression(pattern: #"/([A-Za-z0-9]{32})(?:-[^/?#]*)?"#, options: [])

    public static func parse(_ text: String?) -> PanShareRef? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        guard let rawFirstUrl = extractFirstUrl(from: trimmed) else {
            return nil
        }
        let cleanedUrl = cleanGluedUrl(rawFirstUrl)
        guard let url = URL(string: cleanedUrl), let host = url.host else {
            return nil
        }
        guard let kind = detectKind(host: host) else {
            return nil
        }
        let abs = url.absoluteString
        guard var shareId = firstCapture(in: abs, regex: shareIdRegex) else {
            return nil
        }
        if let httpCut = shareId.range(of: "http") {
            shareId = String(shareId[..<httpCut.lowerBound])
        }
        guard !shareId.isEmpty else { return nil }

        let startFid = firstCapture(in: abs, regex: startFidRegex) ?? "0"

        var passcode = ""
        if let query = url.query {
            let queryWithPrefix = "?" + query
            if let qCode = firstCapture(in: queryWithPrefix, regex: passcodeQueryRegex) {
                passcode = qCode
            }
        }
        if passcode.isEmpty, let cnCode = firstCapture(in: trimmed, regex: passcodeCnRegex) {
            passcode = cnCode
        }

        return PanShareRef(
            kind: kind,
            shareId: shareId,
            passcode: passcode,
            startFid: startFid,
            rawUrl: trimmed
        )
    }

    public static func parseShareInfo(_ text: String?) -> ShareUrlInfo {
        guard let text, !text.isEmpty else { return ShareUrlInfo() }
        let cleaned = cleanGluedUrl(text)
        var info = ShareUrlInfo()

        if let ref = parse(cleaned) {
            info.pwdId = ref.shareId
            info.passcode = ref.passcode
            info.startFid = ref.startFid
        } else {
            let fids = allCaptures(in: cleaned, regex: fid32Regex)
            if let last = fids.last {
                info.startFid = last
            }
        }

        if let kl = firstCapture(in: text, regex: koulingRegex) {
            info.kouling = kl
        }
        return info
    }

    public static func detectKind(host: String?) -> PanKind? {
        guard let host, !host.isEmpty else { return nil }
        if matches(host, regex: quarkHostRegex) { return .quark }
        if matches(host, regex: ucHostRegex) { return .uc }
        if matches(host, regex: aliyunHostRegex) { return .aliyun }
        if matches(host, regex: xunleiHostRegex) { return .xunlei }
        return nil
    }

    /// Unified passcode resolution:
    /// - If manual input has passcode, use it.
    /// - Otherwise use URL passcode, and return `autoFilledPasscode` so the UI updates the passcode field.
    public static func resolvePasscode(manualInput: String, parsedFromUrl: String) -> (effective: String, autoFilled: String?) {
        let manual = manualInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty {
            return (manual, nil)
        }
        let fromUrl = parsedFromUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fromUrl.isEmpty {
            return (fromUrl, fromUrl)
        }
        return ("", nil)
    }

    /// Cleans dirty URLs where two links were pasted together (`...aqzecRA1FGBhttps://...`)
    /// and re-normalizes canonical domain when `PanKind` is known.
    public static func cleanGluedUrl(_ raw: String) -> String {
        guard let firstRange = raw.range(of: "http", options: [.caseInsensitive]) else {
            return raw
        }
        let searchStart = raw.index(firstRange.upperBound, offsetBy: 0)
        if let secondRange = raw[searchStart...].range(of: "http") {
            return String(raw[..<secondRange.lowerBound])
        }
        return raw
    }

    public static func normalizeHistoryEntry(shareUrl: String, kind: PanKind?) -> (kind: PanKind, shareId: String, canonicalUrl: String)? {
        let cleaned = cleanGluedUrl(shareUrl)
        if let parsed = parse(cleaned) {
            return (parsed.kind, parsed.shareId, parsed.canonicalUrl)
        }
        if let kind, let shareId = firstCapture(in: cleaned, regex: shareIdRegex) {
            let cut = shareId.range(of: "http").map { String(shareId[..<$0.lowerBound]) } ?? shareId
            let ref = PanShareRef(kind: kind, shareId: cut)
            return (kind, cut, ref.canonicalUrl)
        }
        return nil
    }

    private static func extractFirstUrl(from text: String) -> String? {
        let trimSet = CharacterSet(charactersIn: ".,;)]}")
        if let match = firstMatch(in: text, regex: urlExtractRegex) {
            return match.trimmingCharacters(in: trimSet)
        }
        if let match = firstMatch(in: text, regex: bareUrlExtractRegex) {
            return "https://" + match.trimmingCharacters(in: trimSet)
        }
        return nil
    }

    private static func matches(_ text: String, regex: NSRegularExpression) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func firstMatch(in text: String, regex: NSRegularExpression) -> String? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    private static func firstCapture(in text: String, regex: NSRegularExpression) -> String? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let swiftRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    private static func allCaptures(in text: String, regex: NSRegularExpression) -> [String] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: range).compactMap { match in
            guard match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }
}
