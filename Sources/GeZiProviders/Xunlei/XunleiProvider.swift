import Foundation
import GeZiCore

public final class XunleiProvider: PanProvider, @unchecked Sendable {
    public let kind: PanKind = .xunlei
    public let capabilities = PanKind.xunlei.capabilities

    private let apiBase: String
    private let authBase: String

    private let handlerLock = NSLock()
    private var credentialUpdateHandler: PanCredentialUpdateHandler?
    private var captchaRefresher: XunleiCaptchaRefresher?

    private struct AccountSession: Sendable {
        var accessToken: String = ""
        var refreshToken: String = ""
        var deviceId: String = ""
        var captchaToken: String = ""
        var lastSeededRaw: String = ""
    }

    private actor State {
        var sessions: [String: AccountSession] = [:]
        var sharePassCodeTokens: [String: String] = [:]
        var inFlightCaptcha: [String: Task<XunleiWebCaptchaResult?, Never>] = [:]
        var inFlightRefresh: [String: Task<(accessToken: String, refreshToken: String)?, Error>] = [:]

        func seedAndRead(key: String, rawCredential: String, extraDeviceId: String?) -> AccountSession {
            let trimmed = rawCredential.trimmingCharacters(in: .whitespacesAndNewlines)
            var current = sessions[key] ?? AccountSession()

            if !trimmed.isEmpty && current.lastSeededRaw != trimmed {
                let parsed = XunleiProvider.parseCredential(trimmed)
                let tokenChanged = !parsed.accessToken.isEmpty && parsed.accessToken != current.accessToken
                if !parsed.accessToken.isEmpty { current.accessToken = parsed.accessToken }
                if !parsed.refreshToken.isEmpty { current.refreshToken = parsed.refreshToken }
                if !parsed.deviceId.isEmpty {
                    current.deviceId = parsed.deviceId
                } else if current.deviceId.isEmpty, let ext = extraDeviceId, !ext.isEmpty {
                    current.deviceId = ext
                }
                if !parsed.captchaToken.isEmpty {
                    current.captchaToken = parsed.captchaToken
                } else if tokenChanged {
                    current.captchaToken = ""
                }
                current.lastSeededRaw = trimmed
            } else if current.deviceId.isEmpty, let ext = extraDeviceId, !ext.isEmpty {
                current.deviceId = ext
            }

            if current.deviceId.isEmpty {
                current.deviceId = XunleiProtocol.newDeviceId()
            }
            sessions[key] = current
            return current
        }

        func session(for key: String) -> AccountSession {
            sessions[key] ?? AccountSession()
        }

        func updateCaptcha(
            key: String,
            token: String,
            deviceId: String? = nil,
            accessToken: String? = nil,
            refreshToken: String? = nil
        ) -> AccountSession {
            var s = sessions[key] ?? AccountSession()
            if !token.isEmpty { s.captchaToken = token }
            if let deviceId, !deviceId.isEmpty { s.deviceId = deviceId }
            if let accessToken, !accessToken.isEmpty { s.accessToken = accessToken }
            if let refreshToken, !refreshToken.isEmpty { s.refreshToken = refreshToken }
            sessions[key] = s
            return s
        }

        func updateDeviceId(key: String, deviceId: String) -> AccountSession {
            var s = sessions[key] ?? AccountSession()
            if !deviceId.isEmpty { s.deviceId = deviceId }
            sessions[key] = s
            return s
        }

        func updateTokens(key: String, accessToken: String, refreshToken: String) -> AccountSession {
            var s = sessions[key] ?? AccountSession()
            s.accessToken = accessToken
            s.refreshToken = refreshToken
            sessions[key] = s
            return s
        }

        func setPassCodeToken(_ token: String, for shareId: String) {
            sharePassCodeTokens[shareId] = token
        }

        func passCodeToken(for shareId: String) -> String {
            sharePassCodeTokens[shareId] ?? ""
        }

        func coalescedCaptcha(
            key: String,
            operation: @escaping @Sendable () async -> XunleiWebCaptchaResult?
        ) async -> XunleiWebCaptchaResult? {
            if let existing = inFlightCaptcha[key] {
                return await existing.value
            }
            let task = Task<XunleiWebCaptchaResult?, Never> {
                await operation()
            }
            inFlightCaptcha[key] = task
            let res = await task.value
            inFlightCaptcha[key] = nil
            return res
        }

        func coalescedRefresh(
            key: String,
            operation: @escaping @Sendable () async throws -> (accessToken: String, refreshToken: String)
        ) async throws -> (accessToken: String, refreshToken: String) {
            if let existing = inFlightRefresh[key] {
                if let val = try await existing.value {
                    return val
                }
                throw PanApiError("刷新迅雷令牌失败", httpStatus: 401)
            }
            let task = Task<(accessToken: String, refreshToken: String)?, Error> {
                try await operation()
            }
            inFlightRefresh[key] = task
            defer { inFlightRefresh[key] = nil }
            guard let val = try await task.value else {
                throw PanApiError("刷新迅雷令牌失败", httpStatus: 401)
            }
            return val
        }
    }

    private let state = State()

    public init(
        apiBase: String = XunleiConstants.apiBase,
        authBase: String = XunleiConstants.authBase
    ) {
        self.apiBase = apiBase.hasSuffix("/") ? String(apiBase.dropLast()) : apiBase
        self.authBase = authBase.hasSuffix("/") ? String(authBase.dropLast()) : authBase
    }

    public func setCredentialUpdateHandler(_ handler: @escaping PanCredentialUpdateHandler) {
        handlerLock.lock()
        credentialUpdateHandler = handler
        handlerLock.unlock()
    }

    public func setCaptchaRefresher(_ refresher: @escaping XunleiCaptchaRefresher) {
        handlerLock.lock()
        captchaRefresher = refresher
        handlerLock.unlock()
    }

    private func currentCaptchaRefresher() -> XunleiCaptchaRefresher? {
        handlerLock.lock()
        defer { handlerLock.unlock() }
        return captchaRefresher
    }

    private func notifySessionUpdated(accountId: String, session: AccountSession) {
        guard !accountId.isEmpty, !session.accessToken.isEmpty else { return }
        let encoded = Self.encodeCredential(
            accessToken: session.accessToken,
            refreshToken: session.refreshToken,
            deviceId: session.deviceId,
            captchaToken: session.captchaToken
        )
        handlerLock.lock()
        let handler = credentialUpdateHandler
        handlerLock.unlock()
        handler?(.xunlei, accountId, encoded, nil)
    }

    public func liveCredential(for account: PanAccount) async -> String? {
        let key = sessionKey(for: account)
        guard key != "guest" else { return nil }
        let s = await state.session(for: key)
        guard !s.accessToken.isEmpty else { return nil }
        return Self.encodeCredential(
            accessToken: s.accessToken,
            refreshToken: s.refreshToken,
            deviceId: s.deviceId,
            captchaToken: s.captchaToken
        )
    }

    // MARK: - Credential Helpers

    /// Parses credential: JSON `{"access_token": "...", "refresh_token": "...", "device_id": "...", "captcha_token": "..."}`
    /// or bare `pan_token` string.
    public static func parseCredential(_ raw: String) -> (accessToken: String, refreshToken: String, deviceId: String, captchaToken: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", "", "", "") }
        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
           let json = PanHttp.parseJSON(data) {
            let at = PanJSON.str(json, "access_token") ?? PanJSON.str(json, "pan_token") ?? ""
            let rt = PanJSON.str(json, "refresh_token") ?? ""
            let dev = PanJSON.str(json, "device_id") ?? ""
            let cap = PanJSON.str(json, "captcha_token") ?? ""
            return (at, rt, dev, cap)
        }
        return (trimmed, "", "", "")
    }

    public static func encodeCredential(accessToken: String, refreshToken: String = "", deviceId: String = "", captchaToken: String = "") -> String {
        if refreshToken.isEmpty && deviceId.isEmpty && captchaToken.isEmpty {
            return accessToken
        }
        var dict: [String: String] = ["access_token": accessToken]
        if !refreshToken.isEmpty { dict["refresh_token"] = refreshToken }
        if !deviceId.isEmpty { dict["device_id"] = deviceId }
        if !captchaToken.isEmpty { dict["captcha_token"] = captchaToken }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return accessToken
        }
        return str
    }

    private func sessionKey(for account: PanAccount?) -> String {
        guard let account else { return "guest" }
        let id = account.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !id.isEmpty { return id }
        let parsed = Self.parseCredential(account.credential)
        let uid = resolveUserId(accessToken: parsed.accessToken)
        if !uid.isEmpty { return "sub:\(uid)" }
        return "default"
    }

    private func resolveClientId(accessToken: String) -> String {
        if let claims = XunleiProtocol.extractJwtClaims(token: accessToken) {
            if let aud = PanJSON.str(claims, "aud"), !aud.isEmpty {
                return aud
            }
            if let arr = PanJSON.anyArray(claims, "aud"),
               let first = arr.first(where: { ($0 as? String)?.isEmpty == false }) as? String {
                return first
            }
        }
        return XunleiConstants.webClientId
    }

    private func resolveUserId(accessToken: String) -> String {
        if let claims = XunleiProtocol.extractJwtClaims(token: accessToken) {
            if let sub = PanJSON.str(claims, "sub"), !sub.isEmpty {
                return sub
            }
            if let uid = PanJSON.str(claims, "user_id"), !uid.isEmpty {
                return uid
            }
        }
        return ""
    }

    private func resolveSession(for account: PanAccount?) async -> (key: String, accountId: String, session: AccountSession) {
        let key = sessionKey(for: account)
        let raw = account?.credential ?? ""
        let extraDev = account?.extraMeta["deviceId"]
        let session = await state.seedAndRead(key: key, rawCredential: raw, extraDeviceId: extraDev)
        return (key, account?.id ?? "", session)
    }

    private func syncDeviceId(in query: inout [(String, String)], deviceId: String) {
        guard !deviceId.isEmpty else { return }
        for idx in query.indices where query[idx].0.caseInsensitiveCompare("device_id") == .orderedSame {
            query[idx].1 = deviceId
        }
    }

    private func syncClientId(in query: inout [(String, String)], clientId: String) {
        guard !clientId.isEmpty else { return }
        for idx in query.indices where query[idx].0.caseInsensitiveCompare("client_id") == .orderedSame {
            query[idx].1 = clientId
        }
    }

    // MARK: - Account Verification & Renew

    public func verifyAccount(_ account: PanAccount) async -> AccountVerifyResult {
        var acc = account
        let key = sessionKey(for: acc)
        var session = await state.seedAndRead(key: key, rawCredential: acc.credential, extraDeviceId: acc.extraMeta["deviceId"])
        acc.extraMeta["deviceId"] = session.deviceId

        if session.accessToken.isEmpty && !session.refreshToken.isEmpty {
            if let renewed = try? await refreshTokens(refreshToken: session.refreshToken, deviceId: session.deviceId, clientIdHint: "") {
                session = await state.updateTokens(key: key, accessToken: renewed.accessToken, refreshToken: renewed.refreshToken)
                acc.credential = Self.encodeCredential(
                    accessToken: session.accessToken,
                    refreshToken: session.refreshToken,
                    deviceId: session.deviceId,
                    captchaToken: session.captchaToken
                )
            }
        }

        guard !session.accessToken.isEmpty else {
            acc.status = .expired
            acc.statusMessage = "缺少 pan_token"
            return AccountVerifyResult(account: acc, isValid: false, errorMessage: acc.statusMessage)
        }

        let clientId = resolveClientId(accessToken: session.accessToken)
        let uid = resolveUserId(accessToken: session.accessToken)
        if !uid.isEmpty { acc.accountId = uid }

        do {
            let res = try await sendWithCaptcha(
                sessionKey: key,
                accountId: acc.id,
                url: "\(apiBase)/drive/v1/about",
                query: [("device_id", session.deviceId), ("client_id", clientId)],
                method: "GET",
                body: nil
            )

            let latest = await state.session(for: key)
            acc.extraMeta["deviceId"] = latest.deviceId
            acc.credential = Self.encodeCredential(
                accessToken: latest.accessToken,
                refreshToken: latest.refreshToken,
                deviceId: latest.deviceId,
                captchaToken: latest.captchaToken
            )

            let name = PanJSON.str(res, "name") ?? PanJSON.str(res, "nick_name") ?? PanJSON.str(res, "user_name") ?? "迅雷用户"
            let userNode = PanJSON.dict(res, "user")
            let avatar = PanJSON.str(res, "icon") ?? PanJSON.str(res, "avatar") ?? PanJSON.str(res, "avatar_url")
                ?? PanJSON.str(userNode, "icon") ?? PanJSON.str(userNode, "avatar")
            let quota = PanJSON.dict(res, "quota")
            let total = max(PanJSON.int64(quota, "limit"), PanJSON.int64(res, "space"))
            let used = max(PanJSON.int64(quota, "usage"), PanJSON.int64(res, "space_used"))

            acc.nickname = name.isEmpty ? "迅雷用户" : name
            acc.avatarUrl = avatar
            if acc.accountId.isEmpty { acc.accountId = acc.nickname }
            acc.totalBytes = total
            acc.usedBytes = used
            acc.status = .loggedIn
            acc.statusMessage = nil
            acc.lastVerifiedAt = Date()
            return AccountVerifyResult(account: acc, isValid: true)
        } catch let err as PanApiError {
            let latest = await state.session(for: key)
            acc.extraMeta["deviceId"] = latest.deviceId
            if !latest.accessToken.isEmpty {
                acc.credential = Self.encodeCredential(
                    accessToken: latest.accessToken,
                    refreshToken: latest.refreshToken,
                    deviceId: latest.deviceId,
                    captchaToken: latest.captchaToken
                )
            }

            if err.httpStatus == 401 && !latest.refreshToken.isEmpty {
                acc.status = .needsRenew
                acc.statusMessage = "迅雷令牌已过期，请点击续期或重新登录"
                return AccountVerifyResult(account: acc, isValid: false, errorMessage: acc.statusMessage)
            }

            // Captcha failure on /about fallback: verify by listing root directory
            let lower = err.message.lowercased()
            if lower.contains("captcha") || lower.contains("验证码") {
                if (try? await listMyDrive(parentFid: "", account: acc)) != nil {
                    let afterList = await state.session(for: key)
                    acc.extraMeta["deviceId"] = afterList.deviceId
                    acc.credential = Self.encodeCredential(
                        accessToken: afterList.accessToken,
                        refreshToken: afterList.refreshToken,
                        deviceId: afterList.deviceId,
                        captchaToken: afterList.captchaToken
                    )
                    if acc.nickname.isEmpty { acc.nickname = "迅雷用户" }
                    acc.status = .loggedIn
                    acc.statusMessage = nil
                    acc.lastVerifiedAt = Date()
                    return AccountVerifyResult(account: acc, isValid: true)
                }
            }

            acc.status = (err.httpStatus == 401) ? .needsRenew : .unknown
            acc.statusMessage = err.message
            return AccountVerifyResult(account: acc, isValid: false, errorMessage: err.message)
        } catch {
            acc.status = .unknown
            acc.statusMessage = error.localizedDescription
            return AccountVerifyResult(account: acc, isValid: false, errorMessage: error.localizedDescription)
        }
    }

    public func renewAccount(_ account: PanAccount) async throws -> PanAccount {
        var acc = account
        let key = sessionKey(for: acc)
        var session = await state.seedAndRead(key: key, rawCredential: acc.credential, extraDeviceId: acc.extraMeta["deviceId"])
        let clientId = resolveClientId(accessToken: session.accessToken)
        var renewed: (accessToken: String, refreshToken: String)?
        var refreshError: Error?

        if !session.refreshToken.isEmpty {
            do {
                renewed = try await refreshTokens(refreshToken: session.refreshToken, deviceId: session.deviceId, clientIdHint: clientId)
            } catch {
                refreshError = error
            }
        }

        if renewed == nil, let refresher = currentCaptchaRefresher() {
            let req = XunleiCaptchaFetchRequest(
                clientId: clientId,
                accessToken: session.accessToken,
                refreshToken: session.refreshToken,
                userId: resolveUserId(accessToken: session.accessToken),
                preferFreshTokens: true
            )
            if let webRes = await state.coalescedCaptcha(key: key, operation: { await refresher(req) }) {
                let newAt = (webRes.accessToken?.isEmpty == false && webRes.accessToken != session.accessToken) ? webRes.accessToken : nil
                let newRt = (webRes.refreshToken?.isEmpty == false && webRes.refreshToken != session.refreshToken) ? webRes.refreshToken : nil
                session = await state.updateCaptcha(
                    key: key,
                    token: webRes.captchaToken,
                    deviceId: webRes.primaryDeviceId,
                    accessToken: newAt,
                    refreshToken: newRt
                )
                notifySessionUpdated(accountId: acc.id, session: session)
                if let newAt {
                    renewed = (newAt, newRt ?? session.refreshToken)
                } else if let newRt {
                    renewed = try? await refreshTokens(refreshToken: newRt, deviceId: session.deviceId, clientIdHint: clientId)
                }
            }
        }

        if let renewed {
            session = await state.updateTokens(key: key, accessToken: renewed.accessToken, refreshToken: renewed.refreshToken)
            notifySessionUpdated(accountId: acc.id, session: session)
        } else if let refreshError {
            throw refreshError
        } else {
            throw PanApiError("缺少 refresh_token，请通过「内嵌登录」重新授权迅雷云盘。")
        }

        acc.extraMeta["deviceId"] = session.deviceId
        acc.credential = Self.encodeCredential(
            accessToken: session.accessToken,
            refreshToken: session.refreshToken,
            deviceId: session.deviceId,
            captchaToken: session.captchaToken
        )
        let res = await verifyAccount(acc)
        if !res.isValid {
            throw PanApiError(res.errorMessage ?? "迅雷续期后校验失败")
        }
        return res.account
    }

    private func refreshTokens(refreshToken: String, deviceId: String, clientIdHint: String) async throws -> (accessToken: String, refreshToken: String) {
        let isApp = clientIdHint == XunleiConstants.appClientId
        guard let url = URL(string: "\(authBase)/v1/auth/token") else {
            throw PanApiError("无效的迅雷认证 URL")
        }

        if isApp {
            let appDeviceId = XunleiProtocol.normalizeAppDeviceId(deviceId)
            let headers: [String: String] = [
                "User-Agent": XunleiConstants.appUa,
                "Accept": "application/json;charset=UTF-8",
                "X-Client-Id": XunleiConstants.appClientId,
                "X-Device-Id": appDeviceId,
                "X-Client-Version": XunleiConstants.appVersion
            ]
            let (data, resp) = try await PanHttp.send(
                method: "POST",
                url: url,
                headers: headers,
                formBody: [
                    ("client_id", XunleiConstants.appClientId),
                    ("client_secret", XunleiConstants.appClientSecret),
                    ("grant_type", "refresh_token"),
                    ("refresh_token", refreshToken)
                ]
            )
            let json = PanHttp.parseJSON(data) ?? [:]
            guard (200..<300).contains(resp.statusCode),
                  let at = PanJSON.str(json, "access_token") ?? PanJSON.str(json, "accessToken"), !at.isEmpty else {
                let errCode = PanJSON.str(json, "error")
                let detail = PanJSON.str(json, "error_description") ?? PanJSON.str(json, "message") ?? errCode ?? ""
                let suffix = detail.isEmpty ? "" : "：\(detail)"
                throw PanApiError("刷新迅雷令牌失败 (HTTP \(resp.statusCode)\(suffix))", code: errCode, httpStatus: resp.statusCode)
            }
            let rt = PanJSON.str(json, "refresh_token") ?? PanJSON.str(json, "refreshToken") ?? refreshToken
            return (at, rt)
        } else {
            // Web refresh: NO client_secret, Desktop UA, matching Sec-Ch-Ua headers
            let webCid = (!clientIdHint.isEmpty && clientIdHint != XunleiConstants.appClientId)
                ? clientIdHint
                : XunleiConstants.webClientId
            let headers: [String: String] = [
                "User-Agent": XunleiConstants.desktopUa,
                "Accept": "application/json, text/plain, */*",
                "Origin": "https://pan.xunlei.com",
                "Referer": "https://pan.xunlei.com/",
                "X-Client-Id": webCid,
                "X-Device-Id": deviceId,
                "Sec-Ch-Ua": "\"Google Chrome\";v=\"131\", \"Chromium\";v=\"131\", \"Not_A Brand\";v=\"24\"",
                "Sec-Ch-Ua-Mobile": "?0",
                "Sec-Ch-Ua-Platform": "\"Windows\""
            ]
            let (data, resp) = try await PanHttp.send(
                method: "POST",
                url: url,
                headers: headers,
                jsonBody: [
                    "grant_type": "refresh_token",
                    "client_id": webCid,
                    "refresh_token": refreshToken
                ]
            )
            let json = PanHttp.parseJSON(data) ?? [:]
            guard (200..<300).contains(resp.statusCode),
                  let at = PanJSON.str(json, "access_token") ?? PanJSON.str(json, "accessToken"), !at.isEmpty else {
                let errCode = PanJSON.str(json, "error")
                let detail = PanJSON.str(json, "error_description") ?? PanJSON.str(json, "message") ?? errCode ?? ""
                let suffix = detail.isEmpty ? "" : "：\(detail)"
                throw PanApiError("刷新迅雷网页令牌失败 (HTTP \(resp.statusCode)\(suffix))", code: errCode, httpStatus: resp.statusCode)
            }
            let rt = PanJSON.str(json, "refresh_token") ?? PanJSON.str(json, "refreshToken") ?? refreshToken
            return (at, rt)
        }
    }

    // MARK: - Share Parsing & Listing

    public func parseShare(_ ref: PanShareRef, account: PanAccount?) async throws -> ShareSessionInfo {
        let ctx = await resolveSession(for: account)
        let clientId = ctx.session.accessToken.isEmpty ? XunleiConstants.webClientId : resolveClientId(accessToken: ctx.session.accessToken)

        let res = try await sendWithCaptcha(
            sessionKey: ctx.key,
            accountId: ctx.accountId,
            url: "\(apiBase)/drive/v1/share",
            query: [
                ("share_id", ref.shareId),
                ("pass_code", ref.passcode),
                ("limit", "1"),
                ("page_token", ""),
                ("device_id", ctx.session.deviceId),
                ("client_id", clientId)
            ],
            method: "GET",
            body: nil,
            allowAnonymousFallback: true
        )

        let status = PanJSON.str(res, "share_status") ?? ""
        if status == "PASS_CODE_EMPTY" || status == "PASS_CODE_NEED" {
            throw PanApiError("该迅雷分享需要提取码，请在提取码框填写后重试")
        }
        if status == "PASS_CODE_ERROR" {
            throw PanApiError("迅雷分享提取码错误")
        }

        let pct = PanJSON.str(res, "pass_code_token") ?? ""
        if !pct.isEmpty {
            await state.setPassCodeToken(pct, for: ref.shareId)
        }
        let title = PanJSON.str(res, "title") ?? ""
        return ShareSessionInfo(
            kind: .xunlei,
            shareId: ref.shareId,
            stoken: pct,
            title: title,
            rootFid: "",
            passcode: ref.passcode
        )
    }

    public func listShareFiles(session: ShareSessionInfo, parentFid: String, account: PanAccount?) async throws -> [PanFileEntry] {
        let ctx = await resolveSession(for: account)
        let clientId = ctx.session.accessToken.isEmpty ? XunleiConstants.webClientId : resolveClientId(accessToken: ctx.session.accessToken)
        let parent = (parentFid.isEmpty || parentFid == "0") ? "" : parentFid
        let isRoot = parent.isEmpty

        var merged: [PanFileEntry] = []
        var seen: Set<String> = []
        var pageToken = ""

        for _ in 0..<100 {
            let liveDev = (await state.session(for: ctx.key)).deviceId
            var query: [(String, String)] = [
                ("share_id", session.shareId),
                ("limit", "100"),
                ("page_token", pageToken),
                ("device_id", liveDev),
                ("client_id", clientId)
            ]
            let url: String
            if isRoot {
                query.append(("pass_code", session.passcode))
                url = "\(apiBase)/drive/v1/share"
            } else {
                let cachedPct = await state.passCodeToken(for: session.shareId)
                let pct = session.stoken.isEmpty ? cachedPct : session.stoken
                query.append(("parent_id", parent))
                query.append(("pass_code_token", pct))
                url = "\(apiBase)/drive/v1/share/detail"
            }

            let res = try await sendWithCaptcha(
                sessionKey: ctx.key,
                accountId: ctx.accountId,
                url: url,
                query: query,
                method: "GET",
                body: nil,
                allowAnonymousFallback: true
            )

            if isRoot {
                let status = PanJSON.str(res, "share_status") ?? ""
                if status == "PASS_CODE_EMPTY" || status == "PASS_CODE_NEED" {
                    throw PanApiError("该迅雷分享需要提取码")
                }
                if status == "PASS_CODE_ERROR" {
                    throw PanApiError("迅雷分享提取码错误")
                }
                if let pct = PanJSON.str(res, "pass_code_token"), !pct.isEmpty {
                    await state.setPassCodeToken(pct, for: session.shareId)
                }
            }

            let files = PanJSON.array(res, "files") ?? PanJSON.array(res, "list") ?? []
            var added = 0
            for item in files {
                let entry = normalizeEntry(item)
                if !entry.fid.isEmpty && !seen.insert(entry.fid).inserted { continue }
                merged.append(entry)
                added += 1
            }

            pageToken = PanJSON.str(res, "next_page_token") ?? ""
            if added == 0 || pageToken.isEmpty { break }
        }
        return merged
    }

    // MARK: - My Drive

    public func listMyDrive(parentFid: String, account: PanAccount) async throws -> [PanFileEntry] {
        let ctx = await resolveSession(for: account)
        guard !ctx.session.accessToken.isEmpty else {
            throw PanApiError("迅雷云盘未登录：缺少 pan_token", httpStatus: 401)
        }
        let clientId = resolveClientId(accessToken: ctx.session.accessToken)
        let parent = (parentFid.isEmpty || parentFid == "0") ? "" : parentFid

        var merged: [PanFileEntry] = []
        var pageToken = ""
        var offset = 0

        for _ in 0..<200 {
            let liveDev = (await state.session(for: ctx.key)).deviceId
            var query: [(String, String)] = [
                ("device_id", liveDev),
                ("client_id", clientId),
                ("parent_id", parent),
                ("limit", "100"),
                ("with_audit", "true"),
                ("filters", XunleiConstants.notTrashedFilter)
            ]
            if !pageToken.isEmpty {
                query.append(("page_token", pageToken))
            } else {
                query.append(("offset", "\(offset)"))
            }

            let res = try await sendWithCaptcha(
                sessionKey: ctx.key,
                accountId: ctx.accountId,
                url: "\(apiBase)/drive/v1/files",
                query: query,
                method: "GET",
                body: nil
            )
            let files = PanJSON.array(res, "files") ?? PanJSON.array(res, "list") ?? []
            for item in files {
                merged.append(normalizeEntry(item))
            }
            pageToken = PanJSON.str(res, "next_page_token") ?? ""
            if !pageToken.isEmpty { continue }
            if files.count < 100 { break }
            offset += files.count
        }
        return merged
    }

    public func deleteMyDriveFiles(fids: [String], account: PanAccount) async throws {
        guard !fids.isEmpty else { return }
        let ctx = await resolveSession(for: account)
        guard !ctx.session.accessToken.isEmpty else {
            throw PanApiError("迅雷云盘未登录", httpStatus: 401)
        }
        _ = try await sendWithCaptcha(
            sessionKey: ctx.key,
            accountId: ctx.accountId,
            url: "\(apiBase)/drive/v1/files:batchDelete",
            query: [],
            method: "POST",
            body: ["ids": fids, "space": ""]
        )
    }

    public func renameMyDriveFile(fid: String, newName: String, account: PanAccount) async throws {
        let ctx = await resolveSession(for: account)
        guard !ctx.session.accessToken.isEmpty else {
            throw PanApiError("迅雷云盘未登录", httpStatus: 401)
        }
        _ = try await sendWithCaptcha(
            sessionKey: ctx.key,
            accountId: ctx.accountId,
            url: "\(apiBase)/drive/v1/files/\(fid)",
            query: [("device_id", ctx.session.deviceId), ("client_id", resolveClientId(accessToken: ctx.session.accessToken))],
            method: "PATCH",
            body: ["name": newName]
        )
    }

    public func cleanupSavedFiles(fids: [String], account: PanAccount) async {
        try? await deleteMyDriveFiles(fids: fids, account: account)
    }

    // MARK: - Direct Link Resolution

    public func resolveDownloadLinks(
        files: [PanFileEntry],
        shareSession: ShareSessionInfo?,
        account: PanAccount?,
        noSave: Bool,
        saveFolderName: String
    ) async throws -> LinkResolveResult {
        guard !files.isEmpty else { return LinkResolveResult(links: []) }
        let flatFiles = try await flattenFiles(files: files, shareSession: shareSession, account: account)
        guard !flatFiles.isEmpty else {
            throw PanApiError("所选目录中没有可下载的文件")
        }

        let dlHeaders = PanClientProfile.for(.xunlei).downloadHeaders()
        var links: [DownloadLink] = []
        var pendingSave: [PanFileEntry] = []

        if let shareSession {
            for f in flatFiles {
                if let direct = f.directUrl, !direct.isEmpty, LinkQuality.hasAdequateLifetime(direct) {
                    links.append(DownloadLink(
                        panKind: .xunlei,
                        fid: f.fid,
                        filename: f.name,
                        outputPath: f.relativePath,
                        url: direct,
                        headers: dlHeaders,
                        size: f.size,
                        md5: f.md5,
                        sha1: f.sha1,
                        sha256: f.sha256
                    ))
                } else {
                    pendingSave.append(f)
                }
            }

            if pendingSave.isEmpty {
                return LinkResolveResult(links: links)
            }

            if noSave {
                if links.isEmpty {
                    throw PanApiError("这些迅雷分享文件未提供免转存直链，请使用普通「下载」先临时转存到自己网盘后再下载。")
                }
                return LinkResolveResult(links: links)
            }

            guard let account else {
                throw PanApiError("迅雷云盘转存下载需要先登录账号")
            }
            let ctx = await resolveSession(for: account)
            guard !ctx.session.accessToken.isEmpty else {
                throw PanApiError("迅雷云盘未登录：缺少 pan_token")
            }
            let clientId = resolveClientId(accessToken: ctx.session.accessToken)
            let tempFolderId = try await ensureTempFolder(
                name: saveFolderName.isEmpty ? XunleiConstants.tempFolderName : saveFolderName,
                sessionKey: ctx.key,
                accountId: ctx.accountId,
                deviceId: ctx.session.deviceId,
                clientId: clientId
            )

            let pct = shareSession.stoken.isEmpty ? await state.passCodeToken(for: shareSession.shareId) : shareSession.stoken
            var savedIds: [String] = []

            for f in pendingSave {
                try Task.checkCancellation()
                let restoredId = try await restoreShareFile(
                    shareId: shareSession.shareId,
                    passcode: shareSession.passcode,
                    passCodeToken: pct,
                    fileId: f.fid,
                    parentId: tempFolderId,
                    sessionKey: ctx.key,
                    accountId: ctx.accountId
                )
                savedIds.append(restoredId)
                let liveDev = (await state.session(for: ctx.key)).deviceId
                let detail = try await fetchFileDetail(
                    fid: restoredId,
                    sessionKey: ctx.key,
                    accountId: ctx.accountId,
                    deviceId: liveDev,
                    clientId: clientId
                )
                guard let url = extractDownloadURL(detail), !url.isEmpty else {
                    throw PanApiError("「\(f.name)」未能取得迅雷下载直链")
                }
                links.append(DownloadLink(
                    panKind: .xunlei,
                    fid: restoredId,
                    filename: f.name,
                    outputPath: f.relativePath,
                    url: url,
                    headers: dlHeaders,
                    size: f.size,
                    md5: f.md5,
                    sha1: f.sha1,
                    sha256: f.sha256
                ))
            }
            return LinkResolveResult(links: links, savedCleanupFids: savedIds)
        } else {
            guard let account else {
                throw PanApiError("获取迅雷网盘直链请先登录账号")
            }
            let ctx = await resolveSession(for: account)
            guard !ctx.session.accessToken.isEmpty else {
                throw PanApiError("迅雷云盘未登录：缺少 pan_token")
            }
            let clientId = resolveClientId(accessToken: ctx.session.accessToken)
            for f in flatFiles {
                try Task.checkCancellation()
                let liveDev = (await state.session(for: ctx.key)).deviceId
                let detail = try await fetchFileDetail(
                    fid: f.fid,
                    sessionKey: ctx.key,
                    accountId: ctx.accountId,
                    deviceId: liveDev,
                    clientId: clientId
                )
                guard let url = extractDownloadURL(detail), !url.isEmpty else {
                    throw PanApiError("「\(f.name)」未能取得迅雷下载直链")
                }
                links.append(DownloadLink(
                    panKind: .xunlei,
                    fid: f.fid,
                    filename: f.name,
                    outputPath: f.relativePath,
                    url: url,
                    headers: dlHeaders,
                    size: f.size,
                    md5: f.md5,
                    sha1: f.sha1,
                    sha256: f.sha256
                ))
            }
            return LinkResolveResult(links: links)
        }
    }

    private func flattenFiles(files: [PanFileEntry], shareSession: ShareSessionInfo?, account: PanAccount?) async throws -> [PanFileEntry] {
        var out: [PanFileEntry] = []
        for item in files {
            if !item.isDir {
                out.append(item)
                continue
            }
            let children: [PanFileEntry]
            if let shareSession {
                children = try await listShareFiles(session: shareSession, parentFid: item.fid, account: account)
            } else if let account {
                children = try await listMyDrive(parentFid: item.fid, account: account)
            } else {
                children = []
            }
            let prefixed = children.map { c -> PanFileEntry in
                var copy = c
                copy.relativePath = "\(item.relativePath)/\(c.name)"
                return copy
            }
            out.append(contentsOf: try await flattenFiles(files: prefixed, shareSession: shareSession, account: account))
        }
        return out
    }

    private func ensureTempFolder(
        name: String,
        sessionKey: String,
        accountId: String,
        deviceId: String,
        clientId: String
    ) async throws -> String {
        let listRes = try await sendWithCaptcha(
            sessionKey: sessionKey,
            accountId: accountId,
            url: "\(apiBase)/drive/v1/files",
            query: [("parent_id", ""), ("limit", "100"), ("page_token", ""), ("device_id", deviceId), ("client_id", clientId), ("filters", XunleiConstants.notTrashedFilter)],
            method: "GET",
            body: nil
        )
        for item in PanJSON.array(listRes, "files") ?? [] {
            let n = PanJSON.str(item, "name") ?? ""
            let k = (PanJSON.str(item, "kind") ?? "").lowercased()
            if n == name && k.contains("folder"), let id = PanJSON.str(item, "id"), !id.isEmpty {
                return id
            }
        }
        let mkRes = try await sendWithCaptcha(
            sessionKey: sessionKey,
            accountId: accountId,
            url: "\(apiBase)/drive/v1/files",
            query: [],
            method: "POST",
            body: ["name": name, "parent_id": "", "kind": "drive#folder"]
        )
        let node = PanJSON.dict(mkRes, "file") ?? mkRes
        guard let id = PanJSON.str(node, "id"), !id.isEmpty else {
            throw PanApiError("迅雷云盘创建中转文件夹失败")
        }
        return id
    }

    private func restoreShareFile(
        shareId: String,
        passcode: String,
        passCodeToken: String,
        fileId: String,
        parentId: String,
        sessionKey: String,
        accountId: String
    ) async throws -> String {
        let res = try await sendWithCaptcha(
            sessionKey: sessionKey,
            accountId: accountId,
            url: "\(apiBase)/drive/v1/share/restore",
            query: [],
            method: "POST",
            body: [
                "share_id": shareId,
                "pass_code": passcode,
                "pass_code_token": passCodeToken,
                "parent_id": parentId,
                "ancestor_ids": [],
                "file_ids": [fileId],
                "specify_parent_id": true
            ]
        )
        if let params = PanJSON.dict(res, "params"),
           let trace = PanJSON.str(params, "trace_file_ids"),
           let data = trace.data(using: .utf8),
           let map = PanHttp.parseJSON(data),
           let mapped = PanJSON.str(map, fileId), !mapped.isEmpty {
            return mapped
        }
        for key in ["recycle_files", "restore_files", "files"] {
            if let arr = PanJSON.array(res, key), let first = arr.first, let id = PanJSON.str(first, "id"), !id.isEmpty {
                return id
            }
        }
        if let id = PanJSON.str(res, "file_id"), !id.isEmpty {
            return id
        }
        throw PanApiError("迅雷转存后未返回文件 ID")
    }

    private func fetchFileDetail(
        fid: String,
        sessionKey: String,
        accountId: String,
        deviceId: String,
        clientId: String
    ) async throws -> [String: Any] {
        let escaped = fid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fid
        let url = "\(apiBase)/drive/v1/files/\(escaped)"
        let accelQuery: [(String, String)] = [
            ("device_id", deviceId),
            ("client_id", clientId),
            ("_magic", "2021"),
            ("usage", "PLAY"),
            ("thumbnail_size", "SIZE_LARGE"),
            ("with", "[\"hdr10\",\"subtitle_files\",\"task\",\"public_share_tag\"]")
        ]
        // Do not swallow errors from accelQuery with try? (avoids double failed captcha flows)
        let accelRes = try await sendWithCaptcha(
            sessionKey: sessionKey,
            accountId: accountId,
            url: url,
            query: accelQuery,
            method: "GET",
            body: nil
        )
        if let u = extractDownloadURL(accelRes), !u.isEmpty {
            return accelRes
        }
        let liveDev = (await state.session(for: sessionKey)).deviceId
        return try await sendWithCaptcha(
            sessionKey: sessionKey,
            accountId: accountId,
            url: url,
            query: [("device_id", liveDev), ("client_id", clientId)],
            method: "GET",
            body: nil
        )
    }

    // MARK: - Captcha & Token Refresh Transport

    private func sendWithCaptcha(
        sessionKey: String,
        accountId: String,
        url: String,
        query: [(String, String)],
        method: String,
        body: Any?,
        allowAnonymousFallback: Bool = false
    ) async throws -> [String: Any] {
        var mutableQuery = query
        var didTryAuthRecovery = false
        var forceAnonymous = false
        var captchaAttempts = 0
        var pendingAltDeviceId: String?

        while true {
            var session = await state.session(for: sessionKey)
            var effectiveSession = session
            if forceAnonymous {
                effectiveSession.accessToken = ""
                syncClientId(in: &mutableQuery, clientId: XunleiConstants.webClientId)
            }
            syncDeviceId(in: &mutableQuery, deviceId: effectiveSession.deviceId)

            let first: (ok: Bool, payload: [String: Any], errorText: String)
            do {
                first = try await sendOnce(
                    url: url,
                    query: mutableQuery,
                    method: method,
                    body: body,
                    session: effectiveSession
                )
            } catch let err as PanApiError where err.httpStatus == 401 && !forceAnonymous {
                if didTryAuthRecovery {
                    if allowAnonymousFallback {
                        forceAnonymous = true
                        captchaAttempts = 0
                        pendingAltDeviceId = nil
                        continue
                    }
                    throw err
                }

                didTryAuthRecovery = true
                let clientId = resolveClientId(accessToken: session.accessToken)
                var refreshFailureReason = err.message

                if !session.refreshToken.isEmpty {
                    let dev = session.deviceId
                    let rt = session.refreshToken
                    do {
                        let renewed = try await state.coalescedRefresh(key: sessionKey) { [self] in
                            try await self.refreshTokens(refreshToken: rt, deviceId: dev, clientIdHint: clientId)
                        }
                        session = await state.updateTokens(key: sessionKey, accessToken: renewed.accessToken, refreshToken: renewed.refreshToken)
                        notifySessionUpdated(accountId: accountId, session: session)
                        continue
                    } catch {
                        refreshFailureReason = error.localizedDescription
                    }
                }

                if let refresher = currentCaptchaRefresher() {
                    let req = XunleiCaptchaFetchRequest(
                        clientId: clientId,
                        accessToken: session.accessToken,
                        refreshToken: session.refreshToken,
                        userId: resolveUserId(accessToken: session.accessToken),
                        preferFreshTokens: true
                    )
                    if let webRes = await state.coalescedCaptcha(key: sessionKey, operation: {
                        await refresher(req)
                    }) {
                        let newAt = (webRes.accessToken?.isEmpty == false && webRes.accessToken != session.accessToken)
                            ? webRes.accessToken
                            : nil
                        let newRt = (webRes.refreshToken?.isEmpty == false && webRes.refreshToken != session.refreshToken)
                            ? webRes.refreshToken
                            : nil
                        let hadUpdate = !webRes.captchaToken.isEmpty
                            || (webRes.primaryDeviceId?.isEmpty == false)
                            || newAt != nil
                            || newRt != nil
                        if hadUpdate {
                            session = await state.updateCaptcha(
                                key: sessionKey,
                                token: webRes.captchaToken,
                                deviceId: webRes.primaryDeviceId,
                                accessToken: newAt,
                                refreshToken: newRt
                            )
                            syncDeviceId(in: &mutableQuery, deviceId: session.deviceId)
                            notifySessionUpdated(accountId: accountId, session: session)
                        }
                        if newAt != nil {
                            captchaAttempts = 0
                            pendingAltDeviceId = nil
                            continue
                        }
                        if let newRt {
                            let dev = session.deviceId
                            if let renewed = try? await state.coalescedRefresh(key: sessionKey, operation: { [self] in
                                try await self.refreshTokens(refreshToken: newRt, deviceId: dev, clientIdHint: clientId)
                            }) {
                                session = await state.updateTokens(key: sessionKey, accessToken: renewed.accessToken, refreshToken: renewed.refreshToken)
                                notifySessionUpdated(accountId: accountId, session: session)
                                captchaAttempts = 0
                                pendingAltDeviceId = nil
                                continue
                            }
                        }
                    }
                }

                if allowAnonymousFallback {
                    forceAnonymous = true
                    captchaAttempts = 0
                    pendingAltDeviceId = nil
                    continue
                }
                throw PanApiError(
                    "迅雷登录态已过期，请前往「登录」页重新登录迅雷云盘（\(refreshFailureReason)）",
                    code: "token_expired",
                    httpStatus: 401
                )
            }

            if first.ok {
                return first.payload
            }

            // Fallback: web stores two distinct deviceIds (localStorage vs Cookie)
            if let alt = pendingAltDeviceId, !alt.isEmpty, alt != session.deviceId {
                pendingAltDeviceId = nil
                session = await state.updateDeviceId(key: sessionKey, deviceId: alt)
                syncDeviceId(in: &mutableQuery, deviceId: session.deviceId)
                notifySessionUpdated(accountId: accountId, session: session)
                continue
            }

            if captchaAttempts >= 1 {
                throw PanApiError("迅雷云盘要求验证码，刷新后仍失败：\(first.errorText.prefix(200))")
            }
            captchaAttempts += 1

            // Captcha required / invalid: branch strictly by token client_id family (upstream XunleiClient.cs:1358-1422)
            let effClientId = forceAnonymous ? XunleiConstants.webClientId : resolveClientId(accessToken: effectiveSession.accessToken)
            let isAppToken = !forceAnonymous && (effClientId == XunleiConstants.appClientId)
            let path = URL(string: url)?.path ?? "/"
            let action = "\(method):\(path)"

            var freshCaptcha: String?
            var lastAppCaptchaError: String?

            if isAppToken {
                do {
                    freshCaptcha = try await initCaptcha(
                        action: action,
                        accessToken: effectiveSession.accessToken,
                        deviceId: effectiveSession.deviceId,
                        currentCaptcha: effectiveSession.captchaToken
                    )
                    session = await state.updateCaptcha(key: sessionKey, token: freshCaptcha!)
                    notifySessionUpdated(accountId: accountId, session: session)
                } catch {
                    lastAppCaptchaError = error.localizedDescription
                }
            }

            if freshCaptcha == nil, let refresher = currentCaptchaRefresher() {
                let req = XunleiCaptchaFetchRequest(
                    clientId: effClientId,
                    accessToken: effectiveSession.accessToken,
                    refreshToken: forceAnonymous ? "" : effectiveSession.refreshToken,
                    userId: forceAnonymous ? "" : resolveUserId(accessToken: effectiveSession.accessToken)
                )
                if let webRes = await state.coalescedCaptcha(key: sessionKey, operation: {
                    await refresher(req)
                }), !webRes.captchaToken.isEmpty {
                    freshCaptcha = webRes.captchaToken
                    let syncAt = (!forceAnonymous && webRes.accessToken?.isEmpty == false) ? webRes.accessToken : nil
                    let syncRt = (!forceAnonymous && webRes.refreshToken?.isEmpty == false) ? webRes.refreshToken : nil
                    session = await state.updateCaptcha(
                        key: sessionKey,
                        token: webRes.captchaToken,
                        deviceId: webRes.primaryDeviceId,
                        accessToken: syncAt,
                        refreshToken: syncRt
                    )
                    syncDeviceId(in: &mutableQuery, deviceId: session.deviceId)
                    notifySessionUpdated(accountId: accountId, session: session)
                    if let alt = webRes.altDeviceId, !alt.isEmpty, alt != session.deviceId {
                        pendingAltDeviceId = alt
                    }
                }
            }

            if freshCaptcha == nil && !isAppToken {
                do {
                    freshCaptcha = try await initCaptcha(
                        action: action,
                        accessToken: effectiveSession.accessToken,
                        deviceId: effectiveSession.deviceId,
                        currentCaptcha: effectiveSession.captchaToken
                    )
                    session = await state.updateCaptcha(key: sessionKey, token: freshCaptcha!)
                    notifySessionUpdated(accountId: accountId, session: session)
                } catch {
                    lastAppCaptchaError = error.localizedDescription
                }
            }

            guard let freshCaptcha, !freshCaptcha.isEmpty else {
                if let lastAppCaptchaError, !lastAppCaptchaError.isEmpty {
                    throw PanApiError(lastAppCaptchaError)
                }
                throw PanApiError("迅雷云盘要求验证码，但自动申请 captcha_token 失败：\(first.errorText.prefix(200))")
            }

            continue
        }
    }

    private func sendOnce(
        url: String,
        query: [(String, String)],
        method: String,
        body: Any?,
        session: AccountSession
    ) async throws -> (ok: Bool, payload: [String: Any], errorText: String) {
        guard let target = PanHttp.buildURL(url, query: query) else {
            throw PanApiError("迅雷 URL 构造失败")
        }
        var headers: [String: String] = [
            "X-Device-Id": session.deviceId,
            "X-Client-Version": XunleiConstants.clientVersion
        ]
        if !session.accessToken.isEmpty {
            headers["Authorization"] = "Bearer \(session.accessToken)"
        }
        if !session.captchaToken.isEmpty {
            headers["x-captcha-token"] = session.captchaToken
        }
        PanClientProfile.for(.xunlei).apply(to: &headers)

        for attempt in 1...3 {
            let (data, resp) = try await PanHttp.send(method: method, url: target, headers: headers, jsonBody: body)
            let text = String(data: data, encoding: .utf8) ?? ""
            let json = PanHttp.parseJSON(data) ?? [:]
            let err = PanJSON.str(json, "error") ?? ""
            if err == "captcha_required" || err == "captcha_invalid" {
                return (false, [:], text)
            }
            if (200..<300).contains(resp.statusCode) {
                return (true, json, "")
            }
            if (resp.statusCode == 429 || resp.statusCode >= 500) && attempt < 3 {
                try await Task.sleep(nanoseconds: UInt64(attempt) * 800_000_000)
                continue
            }
            let msg = PanJSON.str(json, "error_description") ?? PanJSON.str(json, "message") ?? "HTTP \(resp.statusCode)"
            throw PanApiError("迅雷云盘错误（HTTP \(resp.statusCode)）：\(msg)", code: err, httpStatus: resp.statusCode)
        }
        throw PanApiError("迅雷云盘请求失败")
    }

    private func initCaptcha(
        action: String,
        accessToken: String,
        deviceId: String,
        currentCaptcha: String
    ) async throws -> String {
        let appDeviceId = XunleiProtocol.normalizeAppDeviceId(deviceId)
        let ts = XunleiProtocol.nowTimestamp()
        let sign = try XunleiProtocol.captchaSign(deviceId: appDeviceId, timestamp: ts)
        let uid = resolveUserId(accessToken: accessToken)

        let body: [String: Any] = [
            "client_id": XunleiConstants.appClientId,
            "action": action,
            "device_id": appDeviceId,
            "redirect_uri": "xlaccsdk01://xunlei.com/callback?state=harbor",
            "meta": [
                "client_version": XunleiConstants.appVersion,
                "package_name": XunleiConstants.appPackageName,
                "timestamp": ts,
                "captcha_sign": sign,
                "user_id": uid
            ],
            "captcha_token": currentCaptcha
        ]
        guard let url = URL(string: "\(authBase)/v1/shield/captcha/init") else {
            throw PanApiError("无效的迅雷验证码 URL")
        }
        let headers: [String: String] = [
            "User-Agent": XunleiConstants.appUa,
            "Accept": "application/json;charset=UTF-8",
            "X-Client-Id": XunleiConstants.appClientId,
            "X-Device-Id": appDeviceId,
            "X-Client-Version": XunleiConstants.appVersion
        ]
        let (data, resp) = try await PanHttp.send(method: "POST", url: url, headers: headers, jsonBody: body)
        let json = PanHttp.parseJSON(data) ?? [:]
        guard (200..<300).contains(resp.statusCode),
              let token = PanJSON.str(json, "captcha_token"), !token.isEmpty else {
            let reason = PanJSON.str(json, "error_description") ?? PanJSON.str(json, "message") ?? "HTTP \(resp.statusCode)"
            throw PanApiError("自动申请迅雷 captcha_token 失败：\(reason)")
        }
        return token
    }

    private func extractDownloadURL(_ res: [String: Any]) -> String? {
        if let direct = PanJSON.str(res, "web_content_link"), !direct.isEmpty { return direct }
        if let links = PanJSON.dict(res, "links"),
           let octet = PanJSON.dict(links, "application/octet-stream"),
           let u = PanJSON.str(octet, "url"), !u.isEmpty {
            return u
        }
        if let medias = PanJSON.array(res, "medias") {
            for m in medias {
                if let link = PanJSON.dict(m, "link"), let u = PanJSON.str(link, "url"), !u.isEmpty {
                    return u
                }
            }
        }
        return PanJSON.str(res, "download_url")
    }

    private func normalizeEntry(_ d: [String: Any]) -> PanFileEntry {
        let fid = PanJSON.str(d, "id") ?? PanJSON.str(d, "file_id") ?? ""
        let name = PanJSON.str(d, "name") ?? ""
        let size = PanJSON.int64(d, "size")
        let kindStr = (PanJSON.str(d, "kind") ?? "").lowercased()
        let isDir = kindStr.contains("folder")
        let directUrl = isDir ? nil : extractDownloadURL(d)
        let md5 = PanJSON.str(d, "hash") ?? PanJSON.str(d, "md5_checksum")
        return PanFileEntry(
            fid: fid,
            name: name,
            size: size,
            isDir: isDir,
            token: fid,
            directUrl: directUrl,
            md5: md5
        )
    }
}
