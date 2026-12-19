import Foundation
import GeZiCore

public final class UcProvider: PanProvider, @unchecked Sendable {
    public let kind: PanKind = .uc
    public let capabilities = PanKind.uc.capabilities

    private let core: QuarkProvider

    public init(
        apiBase: String = "https://pc-api.uc.cn",
        accountURL: String = "https://drive.uc.cn/account/info",
        configURL: String = "https://pc-api.uc.cn/1/clouddrive/config?pr=UCBrowser&fr=pc"
    ) {
        self.core = QuarkProvider(
            kind: .uc,
            apiBase: apiBase,
            accountURL: accountURL,
            configURL: configURL,
            pr: "UCBrowser",
            shareDetailIsPost: true
        )
    }

    public func setCredentialUpdateHandler(_ handler: @escaping PanCredentialUpdateHandler) {
        core.setCredentialUpdateHandler(handler)
    }

    public func liveCredential(for account: PanAccount) async -> String? {
        await core.liveCredential(for: account)
    }

    public func forceRefreshSession(for account: PanAccount) async -> PanAccount? {
        await core.forceRefreshSession(for: account)
    }

    public func verifyAccount(_ account: PanAccount) async -> AccountVerifyResult {
        var acc = account
        let cookie = acc.credential.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = PanHttp.parseCookies(cookie)
        let pus = parsed["__pus"] ?? ""
        let puus = parsed["__puus"] ?? ""

        guard !pus.isEmpty && !puus.isEmpty else {
            acc.status = .expired
            acc.statusMessage = "Cookie 不完整：需要同时包含非空的 __pus 与 __puus。"
            return AccountVerifyResult(account: acc, isValid: false, errorMessage: acc.statusMessage)
        }

        // Proactively refresh __puus if missing timestamp or older than 90 minutes
        if let refreshedAcc = await shouldProactivelyRefresh(acc) {
            acc = refreshedAcc
        }

        // Network check is best-effort for nickname/avatar/space (per upstream v2.4.5 UcDriveClient.ValidateCookieAsync)
        let netResult = await coreVerifyWithUcKind(acc)
        if netResult.isValid {
            return netResult
        }

        // Even if account/info returned empty data, complete __pus + __puus is valid for UC
        acc.credential = await core.liveCredential(for: acc) ?? acc.credential
        acc.status = .loggedIn
        if acc.nickname.isEmpty { acc.nickname = "UC网盘用户" }
        if acc.accountId.isEmpty { acc.accountId = "uc:" + String(pus.prefix(12)) }
        acc.statusMessage = nil
        acc.lastVerifiedAt = Date()
        return AccountVerifyResult(account: acc, isValid: true)
    }

    private func shouldProactivelyRefresh(_ account: PanAccount) async -> PanAccount? {
        let needsRefresh: Bool
        if let raw = account.extraMeta["puusRefreshedAt"],
           let date = ISO8601DateFormatter().date(from: raw) {
            needsRefresh = Date().timeIntervalSince(date) >= 90 * 60
        } else {
            needsRefresh = true
        }
        guard needsRefresh else { return nil }
        return await core.forceRefreshSession(for: account)
    }

    private func coreVerifyWithUcKind(_ account: PanAccount) async -> AccountVerifyResult {
        var acc = account
        let key = core.sessionKey(for: acc)
        var cookie = await core.seedCookieJar(sessionKey: key, rawCookie: acc.credential)
        guard let url = PanHttp.buildURL(core.accountURL, query: [("fr", "pc"), ("platform", "pc")]) else {
            return AccountVerifyResult(account: acc, isValid: false)
        }
        var headers: [String: String] = [
            "Cookie": cookie,
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
            "Referer": "https://drive.uc.cn/",
            "Origin": "https://drive.uc.cn"
        ]
        PanClientProfile.for(.uc).apply(to: &headers)
        if let (data, resp) = try? await PanHttp.send(method: "GET", url: url, headers: headers, timeout: 15) {
            cookie = await core.absorbResponseCookies(sessionKey: key, accountId: acc.id, from: resp)
            if !cookie.isEmpty { acc.credential = cookie }
            if (200..<300).contains(resp.statusCode),
               let json = PanHttp.parseJSON(data),
               let dataNode = PanJSON.dict(json, "data"),
               !dataNode.isEmpty {
                let nick = PanJSON.str(dataNode, "nickname") ?? "UC网盘用户"
                let uid = PanJSON.str(dataNode, "id")
                    ?? PanJSON.str(dataNode, "account_id")
                    ?? PanJSON.str(dataNode, "uid")
                    ?? PanJSON.str(dataNode, "user_id")
                    ?? nick
                let avatar = PanJSON.str(dataNode, "avatarUri") ?? PanJSON.str(dataNode, "avatar")
                acc.accountId = uid
                acc.nickname = nick
                acc.avatarUrl = avatar
                acc.status = .loggedIn
                acc.statusMessage = nil
                acc.lastVerifiedAt = Date()
                if let cap = await fetchUcCapacity(sessionKey: key, accountId: acc.id, cookie: acc.credential) {
                    acc.totalBytes = cap.total
                    acc.usedBytes = cap.used
                    acc.credential = await core.liveCredential(for: acc) ?? acc.credential
                }
                return AccountVerifyResult(account: acc, isValid: true)
            }
        }
        return AccountVerifyResult(account: acc, isValid: false)
    }

    private func fetchUcCapacity(sessionKey: String, accountId: String, cookie: String) async -> (total: Int64, used: Int64)? {
        guard let url = PanHttp.buildURL("\(core.apiBase)/1/clouddrive/member", query: [("pr", "UCBrowser"), ("fr", "pc")]) else {
            return nil
        }
        var headers: [String: String] = ["Cookie": cookie]
        PanClientProfile.for(.uc).apply(to: &headers)
        guard let (data, resp) = try? await PanHttp.send(method: "GET", url: url, headers: headers, timeout: 15) else {
            return nil
        }
        _ = await core.absorbResponseCookies(sessionKey: sessionKey, accountId: accountId, from: resp)
        guard (200..<300).contains(resp.statusCode),
              let json = PanHttp.parseJSON(data),
              let dataNode = PanJSON.dict(json, "data") else {
            return nil
        }
        let total = max(PanJSON.int64(dataNode, "total_capacity"), PanJSON.int64(dataNode, "total"))
        let used = max(PanJSON.int64(dataNode, "use_capacity"), PanJSON.int64(dataNode, "used_capacity"))
        return (total, used)
    }

    public func renewAccount(_ account: PanAccount) async throws -> PanAccount {
        try await core.renewAccount(account)
    }

    public func parseShare(_ ref: PanShareRef, account: PanAccount?) async throws -> ShareSessionInfo {
        var session = try await core.parseShare(ref, account: account)
        session.kind = .uc
        return session
    }

    public func listShareFiles(session: ShareSessionInfo, parentFid: String, account: PanAccount?) async throws -> [PanFileEntry] {
        try await core.listShareFiles(session: session, parentFid: parentFid, account: account)
    }

    public func listMyDrive(parentFid: String, account: PanAccount) async throws -> [PanFileEntry] {
        try await core.listMyDrive(parentFid: parentFid, account: account)
    }

    public func deleteMyDriveFiles(fids: [String], account: PanAccount) async throws {
        try await core.deleteMyDriveFiles(fids: fids, account: account)
    }

    public func renameMyDriveFile(fid: String, newName: String, account: PanAccount) async throws {
        try await core.renameMyDriveFile(fid: fid, newName: newName, account: account)
    }

    public func resolveDownloadLinks(
        files: [PanFileEntry],
        shareSession: ShareSessionInfo?,
        account: PanAccount?,
        noSave: Bool,
        saveFolderName: String
    ) async throws -> LinkResolveResult {
        // core already uses kind == .uc and attaches the latest merged Cookie + UC download headers
        return try await core.resolveDownloadLinks(
            files: files,
            shareSession: shareSession,
            account: account,
            noSave: noSave,
            saveFolderName: saveFolderName
        )
    }

    public func cleanupSavedFiles(fids: [String], account: PanAccount) async {
        await core.cleanupSavedFiles(fids: fids, account: account)
    }
}
