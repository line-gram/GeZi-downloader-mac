import Foundation

public enum LogRedactor {
    public static let mask = "***"
    private static let minSecretLength = 8

    private static let querySecretRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])(Signature|sign|st|auth_key|authkey|token|access_token|refresh_token|pan_token|__puus|__pus|ckey|expires_key|x-captcha-token)[=:]([^&\s"'<>]{4,})"#,
        options: [.caseInsensitive]
    )

    private static let queryExpiryRegex = try! NSRegularExpression(
        pattern: #"(?<=[?&])e=([^&\s"'<>]{4,})"#,
        options: [.caseInsensitive]
    )

    private static let headerSecretRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])(Authorization|Cookie|Set-Cookie|Bearer|x-share-token|x-signature|x-captcha-token)\s*[:=]\s*([^\r\n，。]{8,})"#,
        options: [.caseInsensitive]
    )

    private static let jwtRegex = try! NSRegularExpression(
        pattern: #"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{4,}"#,
        options: []
    )

    private static let passcodeRegex = try! NSRegularExpression(
        pattern: #"(?<![/A-Za-z0-9])(提取码|提取碼|密码|密碼|访问码|訪問碼|pwd|passcode)\s*[=:：]\s*([A-Za-z0-9]{2,16})"#,
        options: [.caseInsensitive]
    )

    public static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var s = text

        s = replaceMatches(in: s, regex: querySecretRegex) { match, nsText in
            let name = nsText.substring(with: match.range(at: 1))
            let val = nsText.substring(with: match.range(at: 2))
            return "\(name)=\(maskValue(val))"
        }

        s = replaceMatches(in: s, regex: queryExpiryRegex) { match, nsText in
            let val = nsText.substring(with: match.range(at: 1))
            return "e=\(maskValue(val))"
        }

        s = replaceMatches(in: s, regex: headerSecretRegex) { match, nsText in
            let name = nsText.substring(with: match.range(at: 1))
            return "\(name)=\(mask)"
        }

        s = replaceMatches(in: s, regex: passcodeRegex) { match, nsText in
            let name = nsText.substring(with: match.range(at: 1))
            return "\(name)=\(mask)"
        }

        s = replaceMatches(in: s, regex: jwtRegex) { _, _ in mask }

        return s
    }

    private static func maskValue(_ value: String) -> String {
        guard !value.isEmpty else { return value }
        if value.contains(mask) { return value }
        if value.count < minSecretLength { return mask }
        return String(value.prefix(4)) + mask
    }

    private static func replaceMatches(
        in text: String,
        regex: NSRegularExpression,
        transform: (NSTextCheckingResult, NSString) -> String
    ) -> String {
        let nsText = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let replacement = transform(match, nsText)
            mutable.replaceCharacters(in: match.range, with: replacement)
        }
        return mutable as String
    }
}
