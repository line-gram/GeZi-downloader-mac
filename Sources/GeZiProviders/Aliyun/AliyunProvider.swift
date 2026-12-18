import Foundation
import GeZiCore

public final class AliyunProvider: PanProvider, @unchecked Sendable {
    public let kind: PanKind = .aliyun
    public let capabilities = PanKind.aliyun.capabilities

    private static let apiBase = "https://api.aliyundrive.com"
    private static let openAuthBase = "https://open.aliyundrive.com"
    private static let authBase = "https://auth.aliyundrive.com"
    private static let userBase = "https://user.aliyundrive.com"
    private static let webClientId = "abe7fc1e4df241678bf7d422e0d930da"
    private static let canary = "client=web,app=adrive,version=v6.8.12"
    private static let downloadExpireSec = 14400

    private actor SessionCache {
        var accessToken: String = ""
        var expiresAt: Date = .distantPast
        var userId: String = ""
        var driveId: String = ""
        var resourceDriveId: String = ""
        var domainId: String = ""
        var deviceId: String = ""
        var privateKeyHex: String = ""
        var deviceSignature: String = ""
        var signatureExpiresAt: Date = .distantPast
        var transitRootCacheId: String = ""

        func setTransitRoot(_ id: String) {
            self.transitRootCacheId = id
        }
    }

    private let cache = SessionCache()

    public init() {}

    // MARK: - Credential Format Helpers

    /// Parses credential string: either a raw `refresh_token`, or JSON `{ "refresh_token": "...", "access_token": "..." }`
    public static func parseCredential(_ raw: String) -> (refreshToken: String, accessToken: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", "") }
        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
           let json = PanHttp.parseJSON(data) {
            let rt = PanJSON.str(json, "refresh_token") ?? ""
            let at = PanJSON.str(json, "access_token") ?? ""
            return (rt, at)
        }
        return (trimmed, "")
    }

    public static func encodeCredential(refreshToken: String, accessToken: String) -> String {
        if refreshToken.isEmpty { return accessToken }
        return refreshToken
    }

    // MARK: - Account Verification & Renew

    public func verifyAccount(_ account: PanAccount) async -> AccountVerifyResult {
        var acc = account
        let (rt, at) = Self.parseCredential(acc.credential)
        guard !rt.isEmpty || !at.isEmpty else {
            acc.status = .expired
            acc.statusMessage = "未填写 refresh_token"
            return AccountVerifyResult(account: acc, isValid: false, errorMessage: acc.statusMessage)
        }

        do {
            let tokens = try await refreshAccessToken(refreshToken: rt, fallbackAccess: at)
            if !tokens.rotatedRefresh.isEmpty && tokens.rotatedRefresh != rt {
                acc.credential = tokens.rotatedRefresh
            }

            let me = try await postJSON(url: "\(Self.apiBase)/v2/user/get", body: [:], accessToken: tokens.accessToken)
            let nick = PanJSON.str(me, "nick_name") ?? PanJSON.str(me, "name") ?? "阿里云盘用户"
            let uid = PanJSON.str(me, "user_id") ?? acc.accountId
            let avatar = PanJSON.str(me, "avatar") ?? PanJSON.str(me, "avatar_url")
            var defaultDrive = PanJSON.str(me, "default_drive_id") ?? ""
            var resourceDrive = PanJSON.str(me, "resource_drive_id") ?? ""
            let domainId = PanJSON.str(me, "domain_id") ?? ""

            if resourceDrive.isEmpty {
                if let mig = try? await postJSON(url: "\(Self.userBase)/v2/user/driveMigrate", body: [:], accessToken: tokens.accessToken) {
                    resourceDrive = PanJSON.str(mig, "resource_drive_id") ?? ""
                    let bak = PanJSON.str(mig, "backup_drive_id") ?? ""
                    if !bak.isEmpty { defaultDrive = bak }
                }
            }

            acc.accountId = uid
            acc.nickname = nick
            acc.avatarUrl = avatar
            acc.extraMeta["userId"] = uid
            acc.extraMeta["driveId"] = defaultDrive
            acc.extraMeta["resourceDriveId"] = resourceDrive
            acc.extraMeta["domainId"] = domainId

            let devMeta = try await ensureDeviceSession(account: &acc, accessToken: tokens.accessToken)
            let space = await fetchSpace(accessToken: tokens.accessToken, deviceId: devMeta.deviceId, signature: devMeta.signature)
            acc.usedBytes = space.used
            acc.totalBytes = space.total
            acc.status = .loggedIn
            acc.statusMessage = nil
            acc.lastVerifiedAt = Date()
            return AccountVerifyResult(account: acc, isValid: true)
        } catch let err as PanApiError {
            if err.httpStatus == 400 || err.httpStatus == 401 || (err.code ?? "").lowercased().contains("invalid_grant") || (err.code ?? "").lowercased().contains("token") {
                acc.status = .needsRenew
            } else {
                acc.status = .unknown
            }
            acc.statusMessage = err.message
            return AccountVerifyResult(account: acc, isValid: false, errorMessage: err.message)
        } catch {
            acc.status = .unknown
            acc.statusMessage = error.localizedDescription
            return AccountVerifyResult(account: acc, isValid: false, errorMessage: error.localizedDescription)
        }
    }

    public func renewAccount(_ account: PanAccount) async throws -> PanAccount {
        let res = await verifyAccount(account)
        if !res.isValid {
            throw PanApiError(res.errorMessage ?? "阿里云盘续期失败，请重新登录")
        }
        return res.account
    }

    private func refreshAccessToken(refreshToken: String, fallbackAccess: String) async throws -> (accessToken: String, rotatedRefresh: String) {
        if refreshToken.isEmpty && !fallbackAccess.isEmpty {
            return (fallbackAccess, "")
        }
        guard !refreshToken.isEmpty else {
            throw PanApiError("阿里云盘未登录：缺少 refresh_token", httpStatus: 401)
        }

        // 1) Try open.aliyundrive.com/oauth/access_token
        if let res = try? await postJSON(
            url: "\(Self.openAuthBase)/oauth/access_token",
            body: ["client_id": Self.webClientId, "grant_type": "refresh_token", "refresh_token": refreshToken],
            accessToken: nil
        ), let at = PanJSON.str(res, "access_token"), !at.isEmpty {
            let rotated = PanJSON.str(res, "refresh_token") ?? refreshToken
            return (at, rotated)
        }

        // 2) Fallback auth.aliyundrive.com/v2/account/token
        let res = try await postJSON(
            url: "\(Self.authBase)/v2/account/token",
            body: ["refresh_token": refreshToken, "grant_type": "refresh_token"],
            accessToken: nil
        )
        guard let at = PanJSON.str(res, "access_token"), !at.isEmpty else {
            let msg = PanJSON.str(res, "message") ?? PanJSON.str(res, "error_description") ?? "refresh_token 已失效"
            let code = PanJSON.str(res, "code") ?? PanJSON.str(res, "error")
            throw PanApiError("阿里云盘刷新登录态失败：\(msg)", code: code, httpStatus: 401)
        }
        let rotated = PanJSON.str(res, "refresh_token") ?? refreshToken
        return (at, rotated)
    }

    private func ensureDeviceSession(account: inout PanAccount, accessToken: String) async throws -> (deviceId: String, signature: String) {
        var devId = account.extraMeta["deviceId"] ?? ""
        if devId.isEmpty {
            devId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            account.extraMeta["deviceId"] = devId
        }
        var priv = account.extraMeta["privateKeyHex"] ?? ""
        if priv.isEmpty {
            priv = AliyunSignature.newPrivateKeyHex()
            account.extraMeta["privateKeyHex"] = priv
        }
        let uid = account.extraMeta["userId"] ?? account.accountId
        guard !uid.isEmpty else {
            throw PanApiError("阿里云盘未返回 user_id，无法建立设备会话")
        }

        let signed = try AliyunSignature.sign(privateKeyHex: priv, deviceId: devId, userId: uid, nonce: 0)
        let res = try await postJSON(
            url: "\(Self.apiBase)/users/v1/users/device/create_session",
            body: ["deviceName": "GeZi", "modelName": "macOS", "pubKey": signed.publicKey],
            accessToken: accessToken,
            deviceId: devId,
            signature: signed.signature
        )
        guard PanJSON.bool(res, "result") else {
            let msg = PanJSON.str(res, "message") ?? "create_session 失败"
            throw PanApiError("阿里云盘设备会话创建失败：\(msg)")
        }
        account.extraMeta["deviceSignature"] = signed.signature
        return (devId, signed.signature)
    }

    private func prepareAuthSession(_ account: PanAccount) async throws -> (account: PanAccount, accessToken: String, driveId: String, deviceId: String, signature: String) {
        var acc = account
        let (rt, at) = Self.parseCredential(acc.credential)
        let tokens = try await refreshAccessToken(refreshToken: rt, fallbackAccess: at)
        if acc.extraMeta["userId"]?.isEmpty ?? true || (acc.extraMeta["resourceDriveId"]?.isEmpty ?? true && acc.extraMeta["driveId"]?.isEmpty ?? true) {
            let verified = await verifyAccount(acc)
            if !verified.isValid {
                throw PanApiError(verified.errorMessage ?? "阿里云盘账号校验失败")
            }
            acc = verified.account
        }
        let dev = try await ensureDeviceSession(account: &acc, accessToken: tokens.accessToken)
        let driveId = !(acc.extraMeta["resourceDriveId"] ?? "").isEmpty
            ? (acc.extraMeta["resourceDriveId"] ?? "")
            : (acc.extraMeta["driveId"] ?? "")
        guard !driveId.isEmpty else {
            throw PanApiError("阿里云盘未获取到盘 ID，请重新验证登录态")
        }
        return (acc, tokens.accessToken, driveId, dev.deviceId, dev.signature)
    }

    private func fetchSpace(accessToken: String, deviceId: String, signature: String) async -> (used: Int64, total: Int64) {
        guard let res = try? await postJSON(
            url: "\(Self.apiBase)/v2/databox/get_personal_info",
            body: [:],
            accessToken: accessToken,
            deviceId: deviceId,
            signature: signature
        ) else {
            return (0, 0)
        }
        let info = PanJSON.dict(res, "personal_space_info") ?? res
        return (PanJSON.int64(info, "used_size"), PanJSON.int64(info, "total_size"))
    }

    // MARK: - Share Parsing & Listing

    public func parseShare(_ ref: PanShareRef, account: PanAccount?) async throws -> ShareSessionInfo {
        let infoRes = try? await postJSON(
            url: "\(Self.apiBase)/adrive/v3/share_link/get_share_by_anonymous",
            body: ["share_id": ref.shareId],
            accessToken: nil
        )
        let title = PanJSON.str(infoRes, "share_name") ?? PanJSON.str(infoRes, "title") ?? ""

        let tokenRes = try await postJSON(
            url: "\(Self.apiBase)/v2/share_link/get_share_token",
            body: ["share_id": ref.shareId, "share_pwd": ref.passcode],
            accessToken: nil
        )
        guard let shareToken = PanJSON.str(tokenRes, "share_token"), !shareToken.isEmpty else {
            let msg = PanJSON.str(tokenRes, "message") ?? "未返回 share_token"
            throw PanApiError("阿里云盘获取分享凭证失败：\(msg)")
        }
        return ShareSessionInfo(
            kind: .aliyun,
            shareId: ref.shareId,
            stoken: shareToken,
            title: title,
            rootFid: "root",
            passcode: ref.passcode
        )
    }

    public func listShareFiles(session: ShareSessionInfo, parentFid: String, account: PanAccount?) async throws -> [PanFileEntry] {
        let parent = (parentFid.isEmpty || parentFid == "0") ? "root" : parentFid
        var merged: [PanFileEntry] = []
        var marker = ""

        for _ in 0..<100 {
            let body: [String: Any] = [
                "share_id": session.shareId,
                "parent_file_id": parent,
                "limit": 100,
                "marker": marker,
                "all": false,
                "fields": "*",
                "url_expire_sec": Self.downloadExpireSec,
                "order_by": "name",
                "order_direction": "ASC"
            ]
            let res = try await postJSON(
                url: "\(Self.apiBase)/adrive/v2/file/list_by_share",
                body: body,
                accessToken: nil,
                shareToken: session.stoken
            )
            let items = PanJSON.array(res, "items") ?? []
            for it in items {
                merged.append(normalizeEntry(it))
            }
            marker = PanJSON.str(res, "next_marker") ?? ""
            if items.isEmpty || marker.isEmpty { break }
        }
        return merged
    }

    // MARK: - My Drive

    public func listMyDrive(parentFid: String, account: PanAccount) async throws -> [PanFileEntry] {
        let ctx = try await prepareAuthSession(account)
        let parent = (parentFid.isEmpty || parentFid == "0") ? "root" : parentFid
        var merged: [PanFileEntry] = []
        var marker = ""

        for _ in 0..<200 {
            var body: [String: Any] = [
                "drive_id": ctx.driveId,
                "parent_file_id": parent,
                "limit": 200,
                "all": false,
                "fields": "*",
                "url_expire_sec": Self.downloadExpireSec,
                "order_by": "name",
                "order_direction": "ASC"
            ]
            if !marker.isEmpty { body["marker"] = marker }
            let res = try await postJSON(
                url: "\(Self.apiBase)/adrive/v3/file/list",
                body: body,
                accessToken: ctx.accessToken,
                deviceId: ctx.deviceId,
                signature: ctx.signature
            )
            let items = PanJSON.array(res, "items") ?? []
            for it in items {
                merged.append(normalizeEntry(it))
            }
            marker = PanJSON.str(res, "next_marker") ?? ""
            if items.isEmpty || marker.isEmpty { break }
        }
        return merged
    }

    public func deleteMyDriveFiles(fids: [String], account: PanAccount) async throws {
        guard !fids.isEmpty else { return }
        let ctx = try await prepareAuthSession(account)
        for fid in fids where !fid.isEmpty && fid != "root" {
            _ = try await postJSON(
                url: "\(Self.apiBase)/v2/recyclebin/trash",
                body: ["drive_id": ctx.driveId, "file_id": fid],
                accessToken: ctx.accessToken,
                deviceId: ctx.deviceId,
                signature: ctx.signature
            )
        }
    }

    public func renameMyDriveFile(fid: String, newName: String, account: PanAccount) async throws {
        let ctx = try await prepareAuthSession(account)
        _ = try await postJSON(
            url: "\(Self.apiBase)/v2/file/update",
            body: ["drive_id": ctx.driveId, "file_id": fid, "name": newName, "check_name_mode": "refuse"],
            accessToken: ctx.accessToken,
            deviceId: ctx.deviceId,
            signature: ctx.signature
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
        guard let account else {
            throw PanApiError("阿里云盘下载需要先登录账号")
        }

        let flatFiles = try await flattenFiles(files: files, shareSession: shareSession, account: account)
        guard !flatFiles.isEmpty else {
            throw PanApiError("所选目录中没有可下载的文件")
        }

        let ctx = try await prepareAuthSession(account)
        let domainId = ctx.account.extraMeta["domainId"] ?? ""
        let dlHeaders = [
            "User-Agent": PanClientProfile.for(.aliyun).downloadUserAgent,
            "Referer": "https://www.alipan.com/",
            "Origin": "https://www.alipan.com"
        ]

        var links: [DownloadLink] = []
        var cleanupIds: [String] = []

        if let shareSession {
            let rootFolderId = try await ensureRootFolder(
                name: saveFolderName.isEmpty ? "GeZi" : saveFolderName,
                ctx: ctx
            )
            for file in flatFiles {
                try Task.checkCancellation()
                var savedFolderId: String?
                var url: String?

                if !noSave {
                    let tempName = "t_" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
                    let mkRes = try await postJSON(
                        url: "\(Self.apiBase)/adrive/v2/file/createWithFolders",
                        body: [
                            "drive_id": ctx.driveId,
                            "parent_file_id": rootFolderId,
                            "name": tempName,
                            "type": "folder",
                            "check_name_mode": "refuse"
                        ],
                        accessToken: ctx.accessToken,
                        deviceId: ctx.deviceId,
                        signature: ctx.signature
                    )
                    if let subFolderId = PanJSON.str(mkRes, "file_id"), !subFolderId.isEmpty {
                        savedFolderId = subFolderId
                        cleanupIds.append(subFolderId)

                        let cpBody: [String: Any] = [
                            "share_id": shareSession.shareId,
                            "file_id": file.fid,
                            "to_drive_id": ctx.driveId,
                            "to_parent_file_id": subFolderId,
                            "auto_rename": true
                        ]
                        let cpRes = try await postBatch(
                            innerPath: "/file/copy",
                            innerBody: cpBody,
                            shareToken: shareSession.stoken,
                            ctx: ctx
                        )
                        let copiedFid = PanJSON.str(cpRes, "file_id")
                        if let resolvedFid = try await waitForSavedFile(
                            folderId: subFolderId,
                            expectedFid: copiedFid,
                            expectedName: file.name,
                            ctx: ctx
                        ) {
                            url = try? await fetchOwnDownloadURL(fileId: resolvedFid, domainId: domainId, ctx: ctx)
                        }
                    }
                }

                // Fallback: anonymous/share direct link if save failed or noSave requested
                if url == nil || url?.isEmpty == true {
                    if let shareUrl = try? await fetchShareDirectURL(shareId: shareSession.shareId, fileId: file.fid, shareToken: shareSession.stoken) {
                        url = shareUrl
                    }
                }

                if let url, !url.isEmpty {
                    links.append(DownloadLink(
                        panKind: .aliyun,
                        fid: file.fid,
                        filename: file.name,
                        outputPath: file.relativePath,
                        url: url,
                        headers: dlHeaders,
                        size: file.size,
                        md5: file.md5,
                        sha1: file.sha1,
                        sha256: file.sha256
                    ))
                } else if let savedFolderId {
                    await cleanupSavedFiles(fids: [savedFolderId], account: ctx.account)
                }
            }
        } else {
            for file in flatFiles {
                try Task.checkCancellation()
                let url = try await fetchOwnDownloadURL(fileId: file.fid, domainId: domainId, ctx: ctx)
                links.append(DownloadLink(
                    panKind: .aliyun,
                    fid: file.fid,
                    filename: file.name,
                    outputPath: file.relativePath,
                    url: url,
                    headers: dlHeaders,
                    size: file.size,
                    md5: file.md5,
                    sha1: file.sha1,
                    sha256: file.sha256
                ))
            }
        }

        guard !links.isEmpty else {
            throw PanApiError("阿里云盘未获取到可用直链")
        }
        return LinkResolveResult(links: links, savedCleanupFids: cleanupIds)
    }

    private func flattenFiles(files: [PanFileEntry], shareSession: ShareSessionInfo?, account: PanAccount) async throws -> [PanFileEntry] {
        var out: [PanFileEntry] = []
        for item in files {
            if !item.isDir {
                out.append(item)
                continue
            }
            let children: [PanFileEntry]
            if let shareSession {
                children = try await listShareFiles(session: shareSession, parentFid: item.fid, account: account)
            } else {
                children = try await listMyDrive(parentFid: item.fid, account: account)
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

    private func ensureRootFolder(
        name: String,
        ctx: (account: PanAccount, accessToken: String, driveId: String, deviceId: String, signature: String)
    ) async throws -> String {
        let cached = await cache.transitRootCacheId
        if !cached.isEmpty { return cached }

        let listRes = try await postJSON(
            url: "\(Self.apiBase)/adrive/v3/file/list",
            body: ["drive_id": ctx.driveId, "parent_file_id": "root", "limit": 100, "order_by": "name", "order_direction": "ASC"],
            accessToken: ctx.accessToken,
            deviceId: ctx.deviceId,
            signature: ctx.signature
        )
        for item in PanJSON.array(listRes, "items") ?? [] {
            if PanJSON.str(item, "name") == name && PanJSON.str(item, "type")?.lowercased() == "folder",
               let fid = PanJSON.str(item, "file_id"), !fid.isEmpty {
                await cache.setTransitRoot(fid)
                return fid
            }
        }

        let mkRes = try await postJSON(
            url: "\(Self.apiBase)/adrive/v2/file/createWithFolders",
            body: ["drive_id": ctx.driveId, "parent_file_id": "root", "name": name, "type": "folder", "check_name_mode": "refuse"],
            accessToken: ctx.accessToken,
            deviceId: ctx.deviceId,
            signature: ctx.signature
        )
        guard let fid = PanJSON.str(mkRes, "file_id"), !fid.isEmpty else {
            throw PanApiError("阿里云盘创建中转文件夹失败")
        }
        await cache.setTransitRoot(fid)
        return fid
    }

    private func postBatch(
        innerPath: String,
        innerBody: [String: Any],
        shareToken: String,
        ctx: (account: PanAccount, accessToken: String, driveId: String, deviceId: String, signature: String)
    ) async throws -> [String: Any] {
        let req: [String: Any] = [
            "id": "0",
            "method": "POST",
            "url": innerPath,
            "headers": ["Content-Type": "application/json"],
            "body": innerBody
        ]
        let res = try await postJSON(
            url: "\(Self.apiBase)/adrive/v4/batch",
            body: ["resource": "file", "requests": [req]],
            accessToken: ctx.accessToken,
            shareToken: shareToken,
            deviceId: ctx.deviceId,
            signature: ctx.signature
        )
        guard let first = PanJSON.array(res, "responses")?.first else {
            throw PanApiError("阿里云盘批量接口未返回 responses")
        }
        let status = PanJSON.int(first, "status")
        let body = PanJSON.dict(first, "body") ?? [:]
        guard (200..<300).contains(status) else {
            let msg = PanJSON.str(body, "message") ?? "HTTP \(status)"
            throw PanApiError("阿里批量操作失败：\(msg)", httpStatus: status)
        }
        if let asyncTaskId = PanJSON.str(body, "async_task_id"), !asyncTaskId.isEmpty {
            try await waitAsyncTask(taskId: asyncTaskId, ctx: ctx)
        }
        return body
    }

    private func waitAsyncTask(
        taskId: String,
        ctx: (account: PanAccount, accessToken: String, driveId: String, deviceId: String, signature: String)
    ) async throws {
        for attempt in 0..<80 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(nanoseconds: 500_000_000) }
            let res = try await postJSON(
                url: "\(Self.apiBase)/v2/async_task/get",
                body: ["async_task_id": taskId],
                accessToken: ctx.accessToken,
                deviceId: ctx.deviceId,
                signature: ctx.signature
            )
            let state = (PanJSON.str(res, "state") ?? "").lowercased()
            if state == "succeed" || state == "success" { return }
            if state == "failed" || state == "fail" || state == "cancelled" {
                throw PanApiError("阿里异步任务失败：\(PanJSON.str(res, "message") ?? state)")
            }
        }
        throw PanApiError("阿里转存任务超时")
    }

    private func waitForSavedFile(
        folderId: String,
        expectedFid: String?,
        expectedName: String,
        ctx: (account: PanAccount, accessToken: String, driveId: String, deviceId: String, signature: String)
    ) async throws -> String? {
        var delayMs: UInt64 = 120
        let deadline = Date().addingTimeInterval(15)
        var first = true

        while Date() < deadline {
            try Task.checkCancellation()
            if !first {
                try await Task.sleep(nanoseconds: delayMs * 1_000_000)
                delayMs = min(delayMs * 2, 1000)
            }
            first = false

            let listRes = try await postJSON(
                url: "\(Self.apiBase)/adrive/v3/file/list",
                body: ["drive_id": ctx.driveId, "parent_file_id": folderId, "limit": 50],
                accessToken: ctx.accessToken,
                deviceId: ctx.deviceId,
                signature: ctx.signature
            )
            for item in PanJSON.array(listRes, "items") ?? [] {
                if PanJSON.str(item, "type")?.lowercased() == "folder" { continue }
                let fid = PanJSON.str(item, "file_id") ?? ""
                let name = PanJSON.str(item, "name") ?? ""
                if let expectedFid, !expectedFid.isEmpty, fid == expectedFid { return fid }
                if name == expectedName { return fid }
            }
        }
        return nil
    }

    private func fetchOwnDownloadURL(
        fileId: String,
        domainId: String,
        ctx: (account: PanAccount, accessToken: String, driveId: String, deviceId: String, signature: String)
    ) async throws -> String {
        let body: [String: Any] = [
            "drive_id": ctx.driveId,
            "file_id": fileId,
            "expire_sec": Self.downloadExpireSec
        ]
        var lastErr: String?

        // Tier 1: legacy /v2/file/get_download_url
        do {
            let res = try await postJSON(
                url: "\(Self.apiBase)/v2/file/get_download_url",
                body: body,
                accessToken: ctx.accessToken,
                deviceId: ctx.deviceId,
                signature: ctx.signature
            )
            if let u = pickDownloadURL(res), !u.isEmpty { return u }
        } catch { lastErr = error.localizedDescription }

        // Tier 2: PDS domain
        if !domainId.isEmpty {
            do {
                let res = try await postJSON(
                    url: "https://\(domainId).api.aliyunpds.com/v2/file/get_download_url",
                    body: body,
                    accessToken: ctx.accessToken,
                    deviceId: ctx.deviceId,
                    signature: ctx.signature
                )
                if let u = pickDownloadURL(res), !u.isEmpty { return u }
            } catch { lastErr = lastErr ?? error.localizedDescription }
        }

        // Tier 3: OpenAPI fallback
        do {
            let res = try await postJSON(
                url: "\(Self.apiBase)/adrive/v1.0/openFile/getDownloadUrl",
                body: body,
                accessToken: ctx.accessToken,
                deviceId: ctx.deviceId,
                signature: ctx.signature
            )
            if let u = pickDownloadURL(res), !u.isEmpty { return u }
        } catch { lastErr = lastErr ?? error.localizedDescription }

        throw PanApiError("阿里云盘三种取链接口均未返回直链：\(lastErr ?? "空响应")")
    }

    private func fetchShareDirectURL(shareId: String, fileId: String, shareToken: String) async throws -> String? {
        let res = try await postJSON(
            url: "\(Self.apiBase)/v2/file/get_share_link_download_url",
            body: ["share_id": shareId, "file_id": fileId, "expire_sec": Self.downloadExpireSec],
            accessToken: nil,
            shareToken: shareToken
        )
        return pickDownloadURL(res)
    }

    private func pickDownloadURL(_ res: [String: Any]) -> String? {
        if let u = PanJSON.str(res, "cdn_url"), !u.isEmpty { return u }
        if let u = PanJSON.str(res, "url"), !u.isEmpty { return u }
        if let u = PanJSON.str(res, "internal_url"), !u.isEmpty { return u }
        return nil
    }

    private func postJSON(
        url urlString: String,
        body: [String: Any],
        accessToken: String?,
        shareToken: String? = nil,
        deviceId: String? = nil,
        signature: String? = nil
    ) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw PanApiError("无效的阿里云盘 URL: \(urlString)")
        }
        var headers: [String: String] = [:]
        PanClientProfile.for(.aliyun).apply(to: &headers)
        if let accessToken, !accessToken.isEmpty {
            headers["Authorization"] = "Bearer \(accessToken)"
        }
        if let shareToken, !shareToken.isEmpty {
            headers["x-share-token"] = shareToken
        }
        if let deviceId, !deviceId.isEmpty {
            headers["X-Device-Id"] = deviceId
            headers["X-Canary"] = Self.canary
            headers["X-Request-Id"] = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            if let signature, !signature.isEmpty {
                headers["X-Signature"] = signature
            }
        }

        for attempt in 1...4 {
            let (data, resp) = try await PanHttp.send(method: "POST", url: url, headers: headers, jsonBody: body)
            let json = PanHttp.parseJSON(data) ?? [:]
            if (200..<300).contains(resp.statusCode) {
                return json
            }
            let code = PanJSON.str(json, "code") ?? ""
            let msg = PanJSON.str(json, "message") ?? PanJSON.str(json, "error_description") ?? "HTTP \(resp.statusCode)"
            let retriable = resp.statusCode == 429 || resp.statusCode >= 500 || code.lowercased().contains("blockexception")
            if retriable && attempt < 4 {
                try await Task.sleep(nanoseconds: UInt64(1 << (attempt - 1)) * 1_000_000_000)
                continue
            }
            throw PanApiError("阿里云盘错误（\(code.isEmpty ? "HTTP \(resp.statusCode)" : code)）：\(msg)", code: code, httpStatus: resp.statusCode)
        }
        throw PanApiError("阿里云盘请求失败")
    }

    private func normalizeEntry(_ d: [String: Any]) -> PanFileEntry {
        let type = PanJSON.str(d, "type") ?? ""
        let fid = PanJSON.str(d, "file_id") ?? ""
        return PanFileEntry(
            fid: fid,
            name: PanJSON.str(d, "name") ?? "",
            size: PanJSON.int64(d, "size"),
            isDir: type.caseInsensitiveCompare("folder") == .orderedSame,
            token: fid,
            sha1: PanJSON.str(d, "content_hash")
        )
    }
}
