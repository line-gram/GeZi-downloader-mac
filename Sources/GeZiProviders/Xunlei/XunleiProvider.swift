import Foundation
import GeZiCore

public final class XunleiProvider: PanProvider, @unchecked Sendable {
    public let kind: PanKind = .xunlei
    public let capabilities = PanKind.xunlei.capabilities

    private actor State {
        var captchaToken: String = ""
        var sharePassCodeTokens: [String: String] = [:]

        func setCaptcha(_ token: String) {
            self.captchaToken = token
        }

        func setPassCodeToken(_ token: String, for shareId: String) {
            self.sharePassCodeTokens[shareId] = token
        }

        func passCodeToken(for shareId: String) -> String {
            self.sharePassCodeTokens[shareId] ?? ""
        }
    }

    private let state = State()

    public init() {}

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

    private func resolveClientId(accessToken: String) -> String {
        if let claims = XunleiProtocol.extractJwtClaims(token: accessToken),
           let aud = PanJSON.str(claims, "aud"), !aud.isEmpty {
            return aud
        }
        return XunleiConstants.webClientId
    }

    private func resolveUserId(accessToken: String) -> String {
        if let claims = XunleiProtocol.extractJwtClaims(token: accessToken),
           let sub = PanJSON.str(claims, "sub"), !sub.isEmpty {
            return sub
        }
        return ""
    }

    private func resolveDeviceId(_ account: PanAccount?) -> String {
        if let account {
            let parsed = Self.parseCredential(account.credential)
            if !parsed.deviceId.isEmpty { return parsed.deviceId }
            if let d = account.extraMeta["deviceId"], !d.isEmpty { return d }
        }
        return XunleiProtocol.newDeviceId()
    }

    // MARK: - Account Verification & Renew

    public func verifyAccount(_ account: PanAccount) async -> AccountVerifyResult {
        var acc = account
        var parsed = Self.parseCredential(acc.credential)
        var devId = !parsed.deviceId.isEmpty ? parsed.deviceId : (acc.extraMeta["deviceId"] ?? "")
        if devId.isEmpty {
            devId = XunleiProtocol.newDeviceId()
            acc.extraMeta["deviceId"] = devId
        }
        if !parsed.captchaToken.isEmpty {
            await state.setCaptcha(parsed.captchaToken)
        }

        if parsed.accessToken.isEmpty && !parsed.refreshToken.isEmpty {
            if let renewed = try? await refreshTokens(refreshToken: parsed.refreshToken, deviceId: devId, clientIdHint: "") {
                parsed.accessToken = renewed.accessToken
                parsed.refreshToken = renewed.refreshToken
                acc.credential = Self.encodeCredential(
                    accessToken: renewed.accessToken,
                    refreshToken: renewed.refreshToken,
                    deviceId: devId,
                    captchaToken: parsed.captchaToken
                )
            }
        }

        guard !parsed.accessToken.isEmpty else {
            acc.status = .expired
            acc.statusMessage = "缺少 pan_token"
            return AccountVerifyResult(account: acc, isValid: false, errorMessage: acc.statusMessage)
        }

        let clientId = resolveClientId(accessToken: parsed.accessToken)
        let uid = resolveUserId(accessToken: parsed.accessToken)
        if !uid.isEmpty { acc.accountId = uid }

        do {
            let res = try await sendWithCaptcha(
                url: "\(XunleiConstants.apiBase)/drive/v1/about",
                query: [("device_id", devId), ("client_id", clientId)],
                method: "GET",
                body: nil,
                accessToken: parsed.accessToken,
                deviceId: devId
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
            // Fallback: try refreshing if 401 and refresh_token exists
            if err.httpStatus == 401 && !parsed.refreshToken.isEmpty {
                if let renewed = try? await refreshTokens(refreshToken: parsed.refreshToken, deviceId: devId, clientIdHint: clientId) {
                    acc.credential = Self.encodeCredential(
                        accessToken: renewed.accessToken,
                        refreshToken: renewed.refreshToken,
                        deviceId: devId,
                        captchaToken: parsed.captchaToken
                    )
                    return await verifyAccount(acc)
                }
                acc.status = .needsRenew
                acc.statusMessage = "迅雷令牌已过期，请点击续期或重新登录"
                return AccountVerifyResult(account: acc, isValid: false, errorMessage: acc.statusMessage)
            }

            // Captcha failure on /about fallback: verify by listing root directory
            let lower = err.message.lowercased()
            if lower.contains("captcha") || lower.contains("验证码") {
                if (try? await listMyDrive(parentFid: "", account: acc)) != nil {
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
        let parsed = Self.parseCredential(acc.credential)
        let devId = resolveDeviceId(acc)
        guard !parsed.refreshToken.isEmpty else {
            throw PanApiError("缺少 refresh_token，请通过「内嵌登录」重新授权迅雷云盘。")
        }
        let clientId = resolveClientId(accessToken: parsed.accessToken)
        let renewed = try await refreshTokens(refreshToken: parsed.refreshToken, deviceId: devId, clientIdHint: clientId)
        acc.credential = Self.encodeCredential(
            accessToken: renewed.accessToken,
            refreshToken: renewed.refreshToken,
            deviceId: devId,
            captchaToken: parsed.captchaToken
        )
        let res = await verifyAccount(acc)
        if !res.isValid {
            throw PanApiError(res.errorMessage ?? "迅雷续期后校验失败")
        }
        return res.account
    }

    private func refreshTokens(refreshToken: String, deviceId: String, clientIdHint: String) async throws -> (accessToken: String, refreshToken: String) {
        let isApp = clientIdHint == XunleiConstants.appClientId
        guard let url = URL(string: "\(XunleiConstants.authBase)/v1/auth/token") else {
            throw PanApiError("无效的迅雷认证 URL")
        }

        if isApp {
            let headers: [String: String] = [
                "User-Agent": XunleiConstants.appUa,
                "Accept": "application/json;charset=UTF-8",
                "X-Client-Id": XunleiConstants.appClientId,
                "X-Device-Id": deviceId,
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
                throw PanApiError("刷新迅雷令牌失败 (HTTP \(resp.statusCode))", httpStatus: resp.statusCode)
            }
            let rt = PanJSON.str(json, "refresh_token") ?? PanJSON.str(json, "refreshToken") ?? refreshToken
            return (at, rt)
        } else {
            // Web refresh: NO client_secret, Desktop UA, NO Sec-Ch-Ua mismatch (must match DesktopUa Chrome/131)
            let headers: [String: String] = [
                "User-Agent": XunleiConstants.desktopUa,
                "Accept": "application/json, text/plain, */*",
                "Origin": "https://pan.xunlei.com",
                "Referer": "https://pan.xunlei.com/",
                "X-Client-Id": XunleiConstants.webClientId,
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
                    "client_id": XunleiConstants.webClientId,
                    "refresh_token": refreshToken
                ]
            )
            let json = PanHttp.parseJSON(data) ?? [:]
            guard (200..<300).contains(resp.statusCode),
                  let at = PanJSON.str(json, "access_token") ?? PanJSON.str(json, "accessToken"), !at.isEmpty else {
                throw PanApiError("刷新迅雷网页令牌失败 (HTTP \(resp.statusCode))", httpStatus: resp.statusCode)
            }
            let rt = PanJSON.str(json, "refresh_token") ?? PanJSON.str(json, "refreshToken") ?? refreshToken
            return (at, rt)
        }
    }

    // MARK: - Share Parsing & Listing

    public func parseShare(_ ref: PanShareRef, account: PanAccount?) async throws -> ShareSessionInfo {
        let devId = resolveDeviceId(account)
        let parsed = account.map { Self.parseCredential($0.credential) }
        let at = parsed?.accessToken ?? ""
        let clientId = at.isEmpty ? XunleiConstants.webClientId : resolveClientId(accessToken: at)

        let res = try await sendWithCaptcha(
            url: "\(XunleiConstants.apiBase)/drive/v1/share",
            query: [
                ("share_id", ref.shareId),
                ("pass_code", ref.passcode),
                ("limit", "1"),
                ("page_token", ""),
                ("device_id", devId),
                ("client_id", clientId)
            ],
            method: "GET",
            body: nil,
            accessToken: at,
            deviceId: devId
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
        let devId = resolveDeviceId(account)
        let parsed = account.map { Self.parseCredential($0.credential) }
        let at = parsed?.accessToken ?? ""
        let clientId = at.isEmpty ? XunleiConstants.webClientId : resolveClientId(accessToken: at)
        let parent = (parentFid.isEmpty || parentFid == "0") ? "" : parentFid
        let isRoot = parent.isEmpty

        var merged: [PanFileEntry] = []
        var seen: Set<String> = []
        var pageToken = ""

        for _ in 0..<100 {
            var query: [(String, String)] = [
                ("share_id", session.shareId),
                ("limit", "100"),
                ("page_token", pageToken),
                ("device_id", devId),
                ("client_id", clientId)
            ]
            let url: String
            if isRoot {
                query.append(("pass_code", session.passcode))
                url = "\(XunleiConstants.apiBase)/drive/v1/share"
            } else {
                let cachedPct = await state.passCodeToken(for: session.shareId)
                let pct = session.stoken.isEmpty ? cachedPct : session.stoken
                query.append(("parent_id", parent))
                query.append(("pass_code_token", pct))
                url = "\(XunleiConstants.apiBase)/drive/v1/share/detail"
            }

            let res = try await sendWithCaptcha(
                url: url,
                query: query,
                method: "GET",
                body: nil,
                accessToken: at,
                deviceId: devId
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
        let parsed = Self.parseCredential(account.credential)
        guard !parsed.accessToken.isEmpty else {
            throw PanApiError("迅雷云盘未登录：缺少 pan_token", httpStatus: 401)
        }
        let devId = resolveDeviceId(account)
        let clientId = resolveClientId(accessToken: parsed.accessToken)
        let parent = (parentFid.isEmpty || parentFid == "0") ? "" : parentFid

        var merged: [PanFileEntry] = []
        var pageToken = ""
        var offset = 0

        for _ in 0..<200 {
            var query: [(String, String)] = [
                ("device_id", devId),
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
                url: "\(XunleiConstants.apiBase)/drive/v1/files",
                query: query,
                method: "GET",
                body: nil,
                accessToken: parsed.accessToken,
                deviceId: devId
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
        let parsed = Self.parseCredential(account.credential)
        guard !parsed.accessToken.isEmpty else {
            throw PanApiError("迅雷云盘未登录", httpStatus: 401)
        }
        let devId = resolveDeviceId(account)
        _ = try await sendWithCaptcha(
            url: "\(XunleiConstants.apiBase)/drive/v1/files:batchDelete",
            query: [],
            method: "POST",
            body: ["ids": fids, "space": ""],
            accessToken: parsed.accessToken,
            deviceId: devId
        )
    }

    public func renameMyDriveFile(fid: String, newName: String, account: PanAccount) async throws {
        let parsed = Self.parseCredential(account.credential)
        guard !parsed.accessToken.isEmpty else {
            throw PanApiError("迅雷云盘未登录", httpStatus: 401)
        }
        let devId = resolveDeviceId(account)
        _ = try await sendWithCaptcha(
            url: "\(XunleiConstants.apiBase)/drive/v1/files/\(fid)",
            query: [("device_id", devId), ("client_id", resolveClientId(accessToken: parsed.accessToken))],
            method: "PATCH",
            body: ["name": newName],
            accessToken: parsed.accessToken,
            deviceId: devId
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
            let parsed = Self.parseCredential(account.credential)
            guard !parsed.accessToken.isEmpty else {
                throw PanApiError("迅雷云盘未登录：缺少 pan_token")
            }
            let devId = resolveDeviceId(account)
            let clientId = resolveClientId(accessToken: parsed.accessToken)
            let tempFolderId = try await ensureTempFolder(
                name: saveFolderName.isEmpty ? XunleiConstants.tempFolderName : saveFolderName,
                accessToken: parsed.accessToken,
                deviceId: devId,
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
                    accessToken: parsed.accessToken,
                    deviceId: devId
                )
                savedIds.append(restoredId)
                let detail = try await fetchFileDetail(fid: restoredId, accessToken: parsed.accessToken, deviceId: devId, clientId: clientId)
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
            return LinkResolveResult(links: links, savedCleanupFids: savedIds)
        } else {
            guard let account else {
                throw PanApiError("获取迅雷网盘直链请先登录账号")
            }
            let parsed = Self.parseCredential(account.credential)
            guard !parsed.accessToken.isEmpty else {
                throw PanApiError("迅雷云盘未登录：缺少 pan_token")
            }
            let devId = resolveDeviceId(account)
            let clientId = resolveClientId(accessToken: parsed.accessToken)
            for f in flatFiles {
                try Task.checkCancellation()
                let detail = try await fetchFileDetail(fid: f.fid, accessToken: parsed.accessToken, deviceId: devId, clientId: clientId)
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

    private func ensureTempFolder(name: String, accessToken: String, deviceId: String, clientId: String) async throws -> String {
        let listRes = try await sendWithCaptcha(
            url: "\(XunleiConstants.apiBase)/drive/v1/files",
            query: [("parent_id", ""), ("limit", "100"), ("page_token", ""), ("device_id", deviceId), ("client_id", clientId), ("filters", XunleiConstants.notTrashedFilter)],
            method: "GET",
            body: nil,
            accessToken: accessToken,
            deviceId: deviceId
        )
        for item in PanJSON.array(listRes, "files") ?? [] {
            let n = PanJSON.str(item, "name") ?? ""
            let k = (PanJSON.str(item, "kind") ?? "").lowercased()
            if n == name && k.contains("folder"), let id = PanJSON.str(item, "id"), !id.isEmpty {
                return id
            }
        }
        let mkRes = try await sendWithCaptcha(
            url: "\(XunleiConstants.apiBase)/drive/v1/files",
            query: [],
            method: "POST",
            body: ["name": name, "parent_id": "", "kind": "drive#folder"],
            accessToken: accessToken,
            deviceId: deviceId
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
        accessToken: String,
        deviceId: String
    ) async throws -> String {
        let res = try await sendWithCaptcha(
            url: "\(XunleiConstants.apiBase)/drive/v1/share/restore",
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
            ],
            accessToken: accessToken,
            deviceId: deviceId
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

    private func fetchFileDetail(fid: String, accessToken: String, deviceId: String, clientId: String) async throws -> [String: Any] {
        let escaped = fid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fid
        let url = "\(XunleiConstants.apiBase)/drive/v1/files/\(escaped)"
        let accelQuery: [(String, String)] = [
            ("device_id", deviceId),
            ("client_id", clientId),
            ("_magic", "2021"),
            ("usage", "PLAY"),
            ("thumbnail_size", "SIZE_LARGE"),
            ("with", "[\"hdr10\",\"subtitle_files\",\"task\",\"public_share_tag\"]")
        ]
        if let res = try? await sendWithCaptcha(url: url, query: accelQuery, method: "GET", body: nil, accessToken: accessToken, deviceId: deviceId),
           let u = extractDownloadURL(res), !u.isEmpty {
            return res
        }
        return try await sendWithCaptcha(
            url: url,
            query: [("device_id", deviceId), ("client_id", clientId)],
            method: "GET",
            body: nil,
            accessToken: accessToken,
            deviceId: deviceId
        )
    }

    private func sendWithCaptcha(
        url: String,
        query: [(String, String)],
        method: String,
        body: Any?,
        accessToken: String,
        deviceId: String
    ) async throws -> [String: Any] {
        let (firstOK, firstPayload, _) = try await sendOnce(url: url, query: query, method: method, body: body, accessToken: accessToken, deviceId: deviceId)
        if firstOK { return firstPayload }

        let path = URL(string: url)?.path ?? "/"
        let action = "\(method):\(path)"
        let freshCaptcha = try await initCaptcha(action: action, accessToken: accessToken, deviceId: deviceId)
        await state.setCaptcha(freshCaptcha)

        let (secondOK, secondPayload, secondErr) = try await sendOnce(url: url, query: query, method: method, body: body, accessToken: accessToken, deviceId: deviceId)
        if secondOK { return secondPayload }
        throw PanApiError("迅雷云盘要求验证码，刷新后仍失败：\(secondErr)")
    }

    private func sendOnce(
        url: String,
        query: [(String, String)],
        method: String,
        body: Any?,
        accessToken: String,
        deviceId: String
    ) async throws -> (ok: Bool, payload: [String: Any], errorText: String) {
        guard let target = PanHttp.buildURL(url, query: query) else {
            throw PanApiError("迅雷 URL 构造失败")
        }
        let captcha = await state.captchaToken
        var headers: [String: String] = [
            "X-Device-Id": deviceId,
            "X-Client-Version": XunleiConstants.clientVersion
        ]
        if !accessToken.isEmpty {
            headers["Authorization"] = "Bearer \(accessToken)"
        }
        if !captcha.isEmpty {
            headers["x-captcha-token"] = captcha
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

    private func initCaptcha(action: String, accessToken: String, deviceId: String) async throws -> String {
        let ts = XunleiProtocol.nowTimestamp()
        let sign = try XunleiProtocol.captchaSign(deviceId: deviceId, timestamp: ts)
        let uid = resolveUserId(accessToken: accessToken)
        let currentCap = await state.captchaToken

        let body: [String: Any] = [
            "client_id": XunleiConstants.appClientId,
            "action": action,
            "device_id": deviceId,
            "redirect_uri": "xlaccsdk01://xunlei.com/callback?state=harbor",
            "meta": [
                "client_version": XunleiConstants.appVersion,
                "package_name": XunleiConstants.appPackageName,
                "timestamp": ts,
                "captcha_sign": sign,
                "user_id": uid
            ],
            "captcha_token": currentCap
        ]
        guard let url = URL(string: "\(XunleiConstants.authBase)/v1/shield/captcha/init") else {
            throw PanApiError("无效的迅雷验证码 URL")
        }
        let headers: [String: String] = [
            "User-Agent": XunleiConstants.appUa,
            "Accept": "application/json;charset=UTF-8",
            "X-Client-Id": XunleiConstants.appClientId,
            "X-Device-Id": deviceId,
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
