import Foundation
import GeZiCore

public enum QuarkQrStage: String, Sendable {
    case waitingScan
    case scannedWaitConfirm
    case expired
    case gotTicket
}

public struct QuarkQrPollState: Sendable {
    public let stage: QuarkQrStage
    public let status: Int64
    public let message: String
    public let ticket: String?
}

public struct QuarkQrCodeInfo: Sendable {
    public let token: String
    public let qrUrl: String
}

public enum QuarkQrLoginService {
    private static let getTokenURL = "https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin"
    private static let getTicketURL = "https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken"
    private static let scanBase = "https://su.quark.cn/4_eMHBJ"
    private static let accountInfoURL = "https://pan.quark.cn/account/info"
    private static let casLoginURL = "https://uop.quark.cn/cas/login"

    public static func fetchQrCode() async throws -> QuarkQrCodeInfo {
        let requestId = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        guard let url = PanHttp.buildURL(getTokenURL, query: [
            ("client_id", "532"),
            ("v", "1.2"),
            ("request_id", requestId)
        ]) else {
            throw PanApiError("无效的二维码接口 URL")
        }
        var headers: [String: String] = [:]
        PanClientProfile.for(.quark).apply(to: &headers)

        let (data, _) = try await PanHttp.send(method: "GET", url: url, headers: headers, timeout: 15)
        guard let json = PanHttp.parseJSON(data) else {
            throw PanApiError("扫码二维码接口返回无法解析")
        }
        let status = PanJSON.int64(json, "status")
        let members = PanJSON.dict(PanJSON.dict(json, "data"), "members")
        let token = PanJSON.str(members, "token") ?? ""
        guard status == 2_000_000, !token.isEmpty else {
            let msg = PanJSON.str(json, "message") ?? "无 token"
            throw PanApiError("获取扫码登录二维码失败: \(msg)")
        }

        let escaped = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        let qrUrl = "\(scanBase)?token=\(escaped)&client_id=532&ssb=weblogin&uc_param_str=&uc_biz_str=S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0"
        return QuarkQrCodeInfo(token: token, qrUrl: qrUrl)
    }

    public static func pollOnce(token: String) async throws -> QuarkQrPollState {
        guard let url = PanHttp.buildURL(getTicketURL, query: [
            ("token", token),
            ("client_id", "532"),
            ("v", "1.2")
        ]) else {
            throw PanApiError("无效的扫码轮询 URL")
        }
        var headers: [String: String] = [:]
        PanClientProfile.for(.quark).apply(to: &headers)

        let (data, _) = try await PanHttp.send(method: "GET", url: url, headers: headers, timeout: 15)
        guard let json = PanHttp.parseJSON(data) else {
            return QuarkQrPollState(stage: .waitingScan, status: -1, message: "响应解析失败", ticket: nil)
        }
        let status = PanJSON.int64(json, "status")
        let message = PanJSON.str(json, "message") ?? ""
        let members = PanJSON.dict(PanJSON.dict(json, "data"), "members")
        let ticket = PanJSON.str(members, "service_ticket") ?? ""

        if !ticket.isEmpty {
            return QuarkQrPollState(stage: .gotTicket, status: status, message: message, ticket: ticket)
        }
        if status == 50004002 || status == 50004003 {
            return QuarkQrPollState(stage: .expired, status: status, message: message, ticket: nil)
        }
        if status == 50004001 {
            return QuarkQrPollState(stage: .waitingScan, status: status, message: message, ticket: nil)
        }
        return QuarkQrPollState(stage: .scannedWaitConfirm, status: status, message: message, ticket: nil)
    }

    /// Exchanges `service_ticket` for `__pus` / `__puus` cookies using an ephemeral cookie jar
    /// isolated to this single login attempt.
    public static func exchangeTicket(ticket: String) async throws -> String {
        var collected: [String: String] = [:]
        let cfg = URLSessionConfiguration.ephemeral
        let jar = HTTPCookieStorage()
        cfg.httpCookieStorage = jar
        cfg.httpShouldSetCookies = true
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        let encodedTicket = ticket.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ticket
        let urls = [
            URL(string: "\(accountInfoURL)?st=\(encodedTicket)&fr=pc&platform=pc")!,
            URL(string: "\(casLoginURL)?st=\(encodedTicket)&lw=scan")!
        ]

        for target in urls {
            var req = URLRequest(url: target, timeoutInterval: 20)
            req.setValue(PanClientProfile.for(.quark).apiUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")
            req.setValue("https://pan.quark.cn", forHTTPHeaderField: "Origin")
            if let (_, resp) = try? await session.data(for: req),
               let httpResp = resp as? HTTPURLResponse {
                for (k, v) in PanHttp.extractSetCookies(from: httpResp) where !v.isEmpty {
                    collected[k] = v
                }
            }
            for c in jar.cookies ?? [] where !c.value.isEmpty {
                collected[c.name] = c.value
            }
            if collected["__puus"] != nil {
                break
            }
        }

        // Fallback: hit config endpoint without __puus if we have __pus to mint __puus
        if collected["__puus"] == nil, collected["__pus"] != nil,
           let configURL = URL(string: "https://drive-pc.quark.cn/1/clouddrive/config?pr=ucpro&fr=pc") {
            var req = URLRequest(url: configURL, timeoutInterval: 15)
            req.setValue(PanHttp.joinCookies(collected), forHTTPHeaderField: "Cookie")
            req.setValue(PanClientProfile.for(.quark).apiUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")
            if let (_, resp) = try? await session.data(for: req),
               let httpResp = resp as? HTTPURLResponse {
                for (k, v) in PanHttp.extractSetCookies(from: httpResp) where !v.isEmpty {
                    collected[k] = v
                }
            }
        }

        let cookieStr = PanHttp.joinCookies(collected)
        if collected["__puus"] == nil && collected["__pus"] == nil {
            throw PanApiError("扫码登录未能取回 __pus / __puus Cookie，请改用「内嵌登录」或手动粘贴 Cookie。")
        }
        return cookieStr
    }
}
