import Foundation
import GeZiCore

public typealias PanCredentialUpdateHandler = @Sendable (PanKind, String, String, String?) -> Void

// MARK: - Per-Account Cookie Session Jar & Single-Flight Refresh Gate

private actor CookieSessionJar {
    private var jars: [String: [String: String]] = [:]
    private var lastExternalSeed: [String: String] = [:]
    private var lastRefreshAt: [String: Date] = [:]
    private var lastRefreshOk: [String: Bool] = [:]
    private var inFlightRefresh: [String: Task<String?, Never>] = [:]

    func seedAndRead(key: String, rawCookie: String) -> String {
        let trimmed = rawCookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return trimmed }
        guard !trimmed.isEmpty else {
            if let existing = jars[key], !existing.isEmpty {
                return PanHttp.joinCookies(existing)
            }
            return ""
        }

        if lastExternalSeed[key] != trimmed {
            jars[key] = PanHttp.parseCookies(trimmed)
            lastExternalSeed[key] = trimmed
        }
        return PanHttp.joinCookies(jars[key] ?? [:])
    }

    func currentCookie(key: String) -> String? {
        guard !key.isEmpty, let jar = jars[key], !jar.isEmpty else { return nil }
        return PanHttp.joinCookies(jar)
    }

    func absorb(key: String, setCookies: [String: String]) -> (changed: Bool, cookie: String) {
        guard !key.isEmpty else { return (false, "") }
        var jar = jars[key] ?? [:]
        var changed = false
        for (name, value) in setCookies where !name.isEmpty && !value.isEmpty {
            if jar[name] != value {
                jar[name] = value
                changed = true
            }
        }
        if changed {
            jars[key] = jar
        }
        return (changed, PanHttp.joinCookies(jar))
    }

    func applyRefreshedCookies(key: String, updates: [String: String], baseCookie: String) -> String {
        var jar = (key.isEmpty ? nil : jars[key]) ?? PanHttp.parseCookies(baseCookie)
        for (name, value) in updates where !name.isEmpty && !value.isEmpty {
            jar[name] = value
        }
        if !key.isEmpty {
            jars[key] = jar
            lastRefreshAt[key] = Date()
            lastRefreshOk[key] = true
        }
        return PanHttp.joinCookies(jar)
    }

    func coalescedRefresh(
        key: String,
        minCooldown: TimeInterval = 15,
        operation: @escaping @Sendable () async -> String?
    ) async -> String? {
        guard !key.isEmpty else { return await operation() }

        if let existing = inFlightRefresh[key] {
            return await existing.value
        }

        if minCooldown > 0, let last = lastRefreshAt[key], Date().timeIntervalSince(last) < minCooldown {
            return (lastRefreshOk[key] == true) ? currentCookie(key: key) : nil
        }

        let task = Task<String?, Never> {
            await operation()
        }
        inFlightRefresh[key] = task
        let result = await task.value
        inFlightRefresh[key] = nil
        lastRefreshAt[key] = Date()
        lastRefreshOk[key] = (result != nil)
        return result
    }
}

// MARK: - QuarkProvider (shared by Quark & UC ucpro backend)

public final class QuarkProvider: PanProvider, @unchecked Sendable {
    public let kind: PanKind
    public let capabilities: PanCapabilities

    internal let apiBase: String
    internal let accountURL: String
    internal let configURL: String
    internal let pr: String
    internal let shareDetailIsPost: Bool

    private static let puusRefreshInterval: TimeInterval = 90 * 60
    private let cookieJar = CookieSessionJar()
    private let handlerLock = NSLock()
    private var credentialUpdateHandler: PanCredentialUpdateHandler?

    public init(
        kind: PanKind = .quark,
        apiBase: String = "https://drive-pc.quark.cn",
        accountURL: String = "https://pan.quark.cn/account/info",
        configURL: String = "https://drive-pc.quark.cn/1/clouddrive/config?pr=ucpro&fr=pc",
        pr: String = "ucpro",
        shareDetailIsPost: Bool = false
    ) {
        self.kind = kind
        self.capabilities = kind.capabilities
        self.apiBase = apiBase
        self.accountURL = accountURL
        self.configURL = configURL
        self.pr = pr
        self.shareDetailIsPost = shareDetailIsPost
    }

    public func setCredentialUpdateHandler(_ handler: @escaping PanCredentialUpdateHandler) {
        handlerLock.lock()
        credentialUpdateHandler = handler
        handlerLock.unlock()
    }

    private func notifyCredentialUpdated(accountKey: String, cookie: String, refreshedAt: String? = nil) {
        guard !accountKey.isEmpty, !cookie.isEmpty else { return }
        handlerLock.lock()
        let handler = credentialUpdateHandler
        handlerLock.unlock()
        handler?(kind, accountKey, cookie, refreshedAt)
    }

    internal func sessionKey(for account: PanAccount?) -> String {
        guard let account else { return "" }
        let id = account.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !id.isEmpty { return id }
        let parsed = PanHttp.parseCookies(account.credential)
        if let pus = parsed["__pus"], !pus.isEmpty {
            return "pus:\(pus.prefix(16))"
        }
        return ""
    }

    private static func isoNow() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    private static func needsProactivePuusRefresh(_ account: PanAccount) -> Bool {
        let parsed = PanHttp.parseCookies(account.credential)
        guard let pus = parsed["__pus"], !pus.isEmpty else { return false }
        guard let raw = account.extraMeta["puusRefreshedAt"], !raw.isEmpty else { return true }
        guard let date = ISO8601DateFormatter().date(from: raw) else { return true }
        return Date().timeIntervalSince(date) >= puusRefreshInterval
    }

    internal func seedCookieJar(sessionKey: String, rawCookie: String) async -> String {
        await cookieJar.seedAndRead(key: sessionKey, rawCookie: rawCookie)
    }

    internal func absorbResponseCookies(
        sessionKey: String,
        accountId: String,
        from response: HTTPURLResponse
    ) async -> String {
        let setCookies = PanHttp.extractSetCookies(from: response)
        let (changed, merged) = await cookieJar.absorb(key: sessionKey, setCookies: setCookies)
        if changed && !accountId.isEmpty {
            notifyCredentialUpdated(accountKey: accountId, cookie: merged)
        }
        return merged
    }

    // MARK: - Live Credential & Forced Refresh

    public func liveCredential(for account: PanAccount) async -> String? {
        let key = sessionKey(for: account)
        guard !key.isEmpty else { return nil }
        return await cookieJar.currentCookie(key: key)
    }

    public func forceRefreshSession(for account: PanAccount) async -> PanAccount? {
        let key = sessionKey(for: account)
        guard !key.isEmpty else { return nil }
        let seeded = await cookieJar.seedAndRead(key: key, rawCookie: account.credential)
        guard let refreshed = await refreshPuus(sessionKey: key, accountId: account.id, fallbackCookie: seeded, minCooldown: 0) else {
            return nil
        }
        var updated = account
        updated.credential = refreshed
        updated.extraMeta["puusRefreshedAt"] = Self.isoNow()
        return updated
    }

    // MARK: - Account Verification & Refresh

    public func verifyAccount(_ account: PanAccount) async -> AccountVerifyResult {
        var acc = account
        let key = sessionKey(for: acc)
        var cookie = await cookieJar.seedAndRead(key: key, rawCookie: acc.credential)
        guard !cookie.isEmpty else {
            acc.status = .expired
            acc.statusMessage = "未填写 Cookie"
            return AccountVerifyResult(account: acc, isValid: false, errorMessage: acc.statusMessage)
        }

        var didProactiveRefresh = false
        if Self.needsProactivePuusRefresh(acc),
           let refreshed = await refreshPuus(sessionKey: key, accountId: acc.id, fallbackCookie: cookie, minCooldown: 0) {
            cookie = refreshed
            acc.credential = refreshed
            acc.extraMeta["puusRefreshedAt"] = Self.isoNow()
            didProactiveRefresh = true
        }

        if let info = await fetchAccountInfo(sessionKey: key, accountId: acc.id, cookie: cookie) {
            cookie = await cookieJar.currentCookie(key: key) ?? cookie
            acc.credential = cookie
            acc.accountId = info.accountId
            acc.nickname = info.nickname
            acc.avatarUrl = info.avatarUrl
            acc.status = .loggedIn
            acc.statusMessage = nil
            acc.lastVerifiedAt = Date()
            let space = await fetchCapacity(sessionKey: key, accountId: acc.id, cookie: cookie)
            acc.credential = await cookieJar.currentCookie(key: key) ?? acc.credential
            acc.totalBytes = space.total
            acc.usedBytes = space.used
            return AccountVerifyResult(account: acc, isValid: true)
        }

        if !didProactiveRefresh,
           let refreshed = await refreshPuus(sessionKey: key, accountId: acc.id, fallbackCookie: cookie, minCooldown: 0) {
            cookie = refreshed
            acc.credential = refreshed
            acc.extraMeta["puusRefreshedAt"] = Self.isoNow()
            if let info = await fetchAccountInfo(sessionKey: key, accountId: acc.id, cookie: cookie) {
                cookie = await cookieJar.currentCookie(key: key) ?? cookie
                acc.credential = cookie
                acc.accountId = info.accountId
                acc.nickname = info.nickname
                acc.avatarUrl = info.avatarUrl
                acc.status = .loggedIn
                acc.statusMessage = nil
                acc.lastVerifiedAt = Date()
                let space = await fetchCapacity(sessionKey: key, accountId: acc.id, cookie: cookie)
                acc.credential = await cookieJar.currentCookie(key: key) ?? acc.credential
                acc.totalBytes = space.total
                acc.usedBytes = space.used
                return AccountVerifyResult(account: acc, isValid: true)
            }
        }

        do {
            _ = try await listMyDrive(parentFid: "0", account: acc)
            acc.credential = await cookieJar.currentCookie(key: key) ?? acc.credential
            acc.status = .loggedIn
            if acc.nickname.isEmpty { acc.nickname = "\(kind.shortName)用户" }
            acc.lastVerifiedAt = Date()
            return AccountVerifyResult(account: acc, isValid: true)
        } catch let err as PanApiError {
            acc.credential = await cookieJar.currentCookie(key: key) ?? acc.credential
            if err.httpStatus == 401 || err.httpStatus == 403 || ShareProbeClassifier.looksLikeAccountIssue(err.message) {
                acc.status = .expired
            } else {
                acc.status = .unknown
            }
            acc.statusMessage = err.message
            return AccountVerifyResult(account: acc, isValid: false, errorMessage: err.message)
        } catch {
            acc.credential = await cookieJar.currentCookie(key: key) ?? acc.credential
            acc.status = .unknown
            acc.statusMessage = error.localizedDescription
            return AccountVerifyResult(account: acc, isValid: false, errorMessage: error.localizedDescription)
        }
    }

    public func renewAccount(_ account: PanAccount) async throws -> PanAccount {
        let key = sessionKey(for: account)
        let seeded = await cookieJar.seedAndRead(key: key, rawCookie: account.credential)
        guard let refreshed = await refreshPuus(sessionKey: key, accountId: account.id, fallbackCookie: seeded, minCooldown: 0) else {
            throw PanApiError("\(kind.displayName)刷新会话失败，请重新登录。")
        }
        var updated = account
        updated.credential = refreshed
        updated.extraMeta["puusRefreshedAt"] = Self.isoNow()
        let res = await verifyAccount(updated)
        if !res.isValid {
            throw PanApiError(res.errorMessage ?? "续期后校验失败")
        }
        return res.account
    }

    private func fetchAccountInfo(
        sessionKey: String,
        accountId: String,
        cookie: String
    ) async -> (accountId: String, nickname: String, avatarUrl: String?)? {
        guard let url = PanHttp.buildURL(accountURL, query: [("fr", "pc"), ("platform", "pc")]) else { return nil }
        let liveCookie = await cookieJar.currentCookie(key: sessionKey) ?? cookie
        var headers: [String: String] = ["Cookie": liveCookie]
        if kind == .uc {
            headers["User-Agent"] = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        }
        PanClientProfile.for(kind).apply(to: &headers)

        do {
            let (data, resp) = try await PanHttp.send(method: "GET", url: url, headers: headers, timeout: 15)
            _ = await absorbResponseCookies(sessionKey: sessionKey, accountId: accountId, from: resp)
            guard (200..<300).contains(resp.statusCode),
                  let json = PanHttp.parseJSON(data),
                  let dataNode = PanJSON.dict(json, "data"),
                  !dataNode.isEmpty else {
                return nil
            }
            let nick = PanJSON.str(dataNode, "nickname") ?? "\(kind.shortName)用户"
            let uid = PanJSON.str(dataNode, "id")
                ?? PanJSON.str(dataNode, "account_id")
                ?? PanJSON.str(dataNode, "uid")
                ?? PanJSON.str(dataNode, "user_id")
                ?? nick
            let avatar = PanJSON.str(dataNode, "avatarUri")
                ?? PanJSON.str(dataNode, "avatar")
                ?? PanJSON.str(dataNode, "avatar_url")
            return (uid, nick, avatar)
        } catch {
            return nil
        }
    }

    private func fetchCapacity(sessionKey: String, accountId: String, cookie: String) async -> (total: Int64, used: Int64) {
        do {
            let res = try await requestJSON(
                method: "GET",
                path: "/1/clouddrive/member",
                query: [("pr", pr), ("fr", "pc")],
                sessionKey: sessionKey,
                accountId: accountId,
                fallbackCookie: cookie
            )
            let data = PanJSON.dict(res, "data")
            let total = firstPositive(data, keys: ["total_capacity", "secret_total_capacity", "total"])
            let used = firstPositive(data, keys: ["use_capacity", "secret_use_capacity", "used_capacity", "used"])
            return (total, used)
        } catch {
            return (0, 0)
        }
    }

    internal func refreshPuus(
        sessionKey: String,
        accountId: String,
        fallbackCookie: String,
        minCooldown: TimeInterval = 15
    ) async -> String? {
        await cookieJar.coalescedRefresh(key: sessionKey, minCooldown: minCooldown) { [self] in
            let current = await self.cookieJar.currentCookie(key: sessionKey) ?? fallbackCookie
            let parsed = PanHttp.parseCookies(current)
            guard let pus = parsed["__pus"], !pus.isEmpty else { return nil }
            let stripped = PanHttp.stripCookie(current, key: "__puus")
            guard !stripped.isEmpty, let url = URL(string: self.configURL) else { return nil }

            var headers: [String: String] = ["Cookie": stripped]
            PanClientProfile.for(self.kind).apply(to: &headers)

            do {
                let (_, resp) = try await PanHttp.send(method: "GET", url: url, headers: headers, timeout: 20)
                let setCookies = PanHttp.extractSetCookies(from: resp)
                guard let freshPuus = setCookies["__puus"], !freshPuus.isEmpty else {
                    return nil
                }
                let merged = await self.cookieJar.applyRefreshedCookies(
                    key: sessionKey,
                    updates: setCookies,
                    baseCookie: current
                )
                if !accountId.isEmpty {
                    self.notifyCredentialUpdated(accountKey: accountId, cookie: merged, refreshedAt: Self.isoNow())
                }
                return merged
            } catch {
                return nil
            }
        }
    }

    // MARK: - Share Parsing & Listing

    public func parseShare(_ ref: PanShareRef, account: PanAccount?) async throws -> ShareSessionInfo {
        let key = sessionKey(for: account)
        let cookie = await cookieJar.seedAndRead(key: key, rawCookie: account?.credential ?? "")
        let res = try await requestJSON(
            method: "POST",
            path: "/1/clouddrive/share/sharepage/token",
            query: [("pr", pr), ("fr", "pc")],
            body: ["pwd_id": ref.shareId, "passcode": ref.passcode],
            sessionKey: key,
            accountId: account?.id ?? "",
            fallbackCookie: cookie
        )
        let data = PanJSON.dict(res, "data")
        let stoken = PanJSON.str(data, "stoken") ?? ""
        let title = PanJSON.str(data, "title") ?? ""
        guard !stoken.isEmpty else {
            throw PanApiError("未能获取分享凭证 (stoken)")
        }
        return ShareSessionInfo(
            kind: kind,
            shareId: ref.shareId,
            stoken: stoken,
            title: title,
            rootFid: ref.startFid.isEmpty ? "0" : ref.startFid,
            passcode: ref.passcode
        )
    }

    public func listShareFiles(session: ShareSessionInfo, parentFid: String, account: PanAccount?) async throws -> [PanFileEntry] {
        let key = sessionKey(for: account)
        let cookie = await cookieJar.seedAndRead(key: key, rawCookie: account?.credential ?? "")
        let pdir = parentFid.isEmpty ? "0" : parentFid
        var merged: [PanFileEntry] = []

        for page in 1...200 {
            let query: [(String, String)] = [
                ("pr", pr), ("fr", "pc"),
                ("pwd_id", session.shareId), ("stoken", session.stoken),
                ("pdir_fid", pdir), ("force", "0"),
                ("_page", "\(page)"), ("_size", "50"),
                ("_fetch_banner", "0"), ("_fetch_share", "0"),
                ("_fetch_total", "1"), ("_sort", "file_type:asc,updated_at:desc"),
                ("ver", "2"), ("fetch_share_full_path", "0")
            ]

            let res: [String: Any]
            if shareDetailIsPost {
                let body: [String: Any] = [
                    "pwd_id": session.shareId,
                    "stoken": session.stoken,
                    "pdir_fid": pdir,
                    "force": "0",
                    "_page": page,
                    "_size": 50,
                    "_fetch_banner": "0",
                    "_fetch_share": "0",
                    "_fetch_total": "1",
                    "_sort": "file_type:asc,updated_at:desc",
                    "ver": "2",
                    "fetch_share_full_path": "0"
                ]
                res = try await requestJSON(
                    method: "POST",
                    path: "/1/clouddrive/share/sharepage/v2/detail",
                    query: query,
                    body: body,
                    sessionKey: key,
                    accountId: account?.id ?? "",
                    fallbackCookie: cookie
                )
            } else {
                res = try await requestJSON(
                    method: "GET",
                    path: "/1/clouddrive/share/sharepage/detail",
                    query: query,
                    sessionKey: key,
                    accountId: account?.id ?? "",
                    fallbackCookie: cookie
                )
            }

            let list = PanJSON.array(PanJSON.dict(res, "data"), "list") ?? []
            for item in list {
                merged.append(normalizeEntry(item, isShare: true))
            }
            let total = PanJSON.int64(PanJSON.dict(res, "metadata"), "_total")
            if list.isEmpty || (total > 0 && Int64(merged.count) >= total) || list.count < 50 {
                break
            }
        }
        return merged
    }

    // MARK: - My Drive

    public func listMyDrive(parentFid: String, account: PanAccount) async throws -> [PanFileEntry] {
        let rawCookie = try requireCookie(account)
        let key = sessionKey(for: account)
        let cookie = await cookieJar.seedAndRead(key: key, rawCookie: rawCookie)
        let pdir = parentFid.isEmpty ? "0" : parentFid
        var merged: [PanFileEntry] = []

        for page in 1...40 {
            let query: [(String, String)] = [
                ("pr", pr), ("fr", "pc"), ("uc_param_str", ""),
                ("pdir_fid", pdir), ("_page", "\(page)"), ("_size", "50"),
                ("_fetch_total", "1"), ("_fetch_sub_dirs", "0"),
                ("_sort", "file_type:asc,updated_at:desc"),
                ("_fetch_full_path", "0"), ("fetch_all_file", "1"), ("fetch_risk_file_name", "1")
            ]
            let res = try await requestJSON(
                method: "GET",
                path: "/1/clouddrive/file/sort",
                query: query,
                sessionKey: key,
                accountId: account.id,
                fallbackCookie: cookie
            )
            let list = PanJSON.array(PanJSON.dict(res, "data"), "list") ?? []
            for item in list {
                merged.append(normalizeEntry(item, isShare: false))
            }
            let total = PanJSON.int64(PanJSON.dict(res, "metadata"), "_total")
            if list.isEmpty || (total > 0 && Int64(merged.count) >= total) || list.count < 50 {
                break
            }
        }
        return merged
    }

    public func deleteMyDriveFiles(fids: [String], account: PanAccount) async throws {
        guard !fids.isEmpty else { return }
        let rawCookie = try requireCookie(account)
        let key = sessionKey(for: account)
        let cookie = await cookieJar.seedAndRead(key: key, rawCookie: rawCookie)
        _ = try await requestJSON(
            method: "POST",
            path: "/1/clouddrive/file/delete",
            query: [("pr", pr), ("fr", "pc"), ("uc_param_str", "")],
            body: ["action_type": 2, "filelist": fids, "exclude_fids": []],
            sessionKey: key,
            accountId: account.id,
            fallbackCookie: cookie
        )
    }

    public func renameMyDriveFile(fid: String, newName: String, account: PanAccount) async throws {
        let rawCookie = try requireCookie(account)
        let key = sessionKey(for: account)
        let cookie = await cookieJar.seedAndRead(key: key, rawCookie: rawCookie)
        _ = try await requestJSON(
            method: "POST",
            path: "/1/clouddrive/file/rename",
            query: [("pr", pr), ("fr", "pc"), ("uc_param_str", "")],
            body: ["fid": fid, "file_name": newName],
            sessionKey: key,
            accountId: account.id,
            fallbackCookie: cookie
        )
    }

    public func cleanupSavedFiles(fids: [String], account: PanAccount) async {
        guard !fids.isEmpty else { return }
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
        let key = sessionKey(for: account)
        let accountId = account?.id ?? ""
        var cookie = await cookieJar.seedAndRead(key: key, rawCookie: account?.credential ?? "")

        // Expand directories recursively into flat list with relative paths
        let flatFiles = try await flattenFiles(files: files, shareSession: shareSession, account: account)
        guard !flatFiles.isEmpty else {
            throw PanApiError("所选目录中没有可下载的文件")
        }
        cookie = await cookieJar.currentCookie(key: key) ?? cookie

        if let shareSession {
            if noSave {
                let links = try await fetchShareDirectLinks(
                    files: flatFiles,
                    shareSession: shareSession,
                    sessionKey: key,
                    accountId: accountId,
                    fallbackCookie: cookie
                )
                return LinkResolveResult(links: links)
            } else {
                guard !cookie.isEmpty else {
                    throw PanApiError("转存下载需要先登录\(kind.displayName)账号，或右键选择「免转存下载」")
                }
                let folderFid = try await ensureFolder(
                    named: saveFolderName.isEmpty ? "GeZi" : saveFolderName,
                    sessionKey: key,
                    accountId: accountId,
                    fallbackCookie: cookie
                )

                var allLinks: [DownloadLink] = []
                var allSavedFids: [String] = []

                // Save & resolve in batches of 50 (aligned with upstream MainWindow.Settings.cs)
                let batchSize = 50
                var idx = 0
                while idx < flatFiles.count {
                    let end = min(idx + batchSize, flatFiles.count)
                    let batch = Array(flatFiles[idx..<end])
                    let savedFids = try await saveShareAndWait(
                        fids: batch.map(\.fid),
                        tokens: batch.map(\.token),
                        toPdirFid: folderFid,
                        pwdId: shareSession.shareId,
                        stoken: shareSession.stoken,
                        sessionKey: key,
                        accountId: accountId,
                        fallbackCookie: await cookieJar.currentCookie(key: key) ?? cookie
                    )
                    allSavedFids.append(contentsOf: savedFids)

                    var entryBySavedFid: [String: PanFileEntry] = [:]
                    for (i, savedFid) in savedFids.enumerated() where i < batch.count {
                        entryBySavedFid[savedFid] = batch[i]
                    }
                    let links = try await fetchOwnDirectLinks(
                        fids: savedFids,
                        originalEntries: batch,
                        entryByFid: entryBySavedFid,
                        sessionKey: key,
                        accountId: accountId,
                        fallbackCookie: await cookieJar.currentCookie(key: key) ?? cookie
                    )
                    allLinks.append(contentsOf: links)
                    idx = end
                }
                return LinkResolveResult(links: allLinks, savedCleanupFids: allSavedFids, saveRootFolderId: folderFid)
            }
        } else {
            guard !cookie.isEmpty else {
                throw PanApiError("获取网盘直链请先登录\(kind.displayName)")
            }
            var entryByFid: [String: PanFileEntry] = [:]
            for entry in flatFiles where !entry.fid.isEmpty {
                entryByFid[entry.fid] = entry
            }
            let links = try await fetchOwnDirectLinks(
                fids: flatFiles.map(\.fid),
                originalEntries: flatFiles,
                entryByFid: entryByFid,
                sessionKey: key,
                accountId: accountId,
                fallbackCookie: cookie
            )
            return LinkResolveResult(links: links)
        }
    }

    private func flattenFiles(
        files: [PanFileEntry],
        shareSession: ShareSessionInfo?,
        account: PanAccount?
    ) async throws -> [PanFileEntry] {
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
            let prefixed = children.map { child -> PanFileEntry in
                var copy = child
                copy.relativePath = "\(item.relativePath)/\(child.name)"
                return copy
            }
            let nested = try await flattenFiles(files: prefixed, shareSession: shareSession, account: account)
            out.append(contentsOf: nested)
        }
        return out
    }

    private func ensureFolder(
        named name: String,
        sessionKey: String,
        accountId: String,
        fallbackCookie: String
    ) async throws -> String {
        let path = "/\(name)"
        if let res = try? await requestJSON(
            method: "POST",
            path: "/1/clouddrive/file/info/path_list",
            query: [("pr", pr), ("fr", "pc")],
            body: ["file_path": [path], "namespace": "0"],
            sessionKey: sessionKey,
            accountId: accountId,
            fallbackCookie: fallbackCookie
        ), let arr = PanJSON.array(res, "data") {
            for d in arr where PanJSON.str(d, "file_path") == path {
                if let fid = PanJSON.str(d, "fid"), !fid.isEmpty { return fid }
            }
        }
        let mk = try await requestJSON(
            method: "POST",
            path: "/1/clouddrive/file",
            query: [("pr", pr), ("fr", "pc"), ("uc_param_str", "")],
            body: ["pdir_fid": "0", "file_name": "", "dir_path": path, "dir_init_lock": false],
            sessionKey: sessionKey,
            accountId: accountId,
            fallbackCookie: await cookieJar.currentCookie(key: sessionKey) ?? fallbackCookie
        )
        guard let fid = PanJSON.str(PanJSON.dict(mk, "data"), "fid"), !fid.isEmpty else {
            throw PanApiError("创建中转目录 /\(name) 失败")
        }
        return fid
    }

    private func saveShareAndWait(
        fids: [String],
        tokens: [String],
        toPdirFid: String,
        pwdId: String,
        stoken: String,
        sessionKey: String,
        accountId: String,
        fallbackCookie: String
    ) async throws -> [String] {
        let dt = "\(Int.random(in: 60_000...300_000))"
        let ts = "\(Int64(Date().timeIntervalSince1970 * 1000))"
        let res = try await requestJSON(
            method: "POST",
            path: "/1/clouddrive/share/sharepage/save",
            query: [("pr", pr), ("fr", "pc"), ("uc_param_str", ""), ("app", "clouddrive"), ("__dt", dt), ("__t", ts)],
            body: [
                "fid_list": fids,
                "fid_token_list": tokens,
                "to_pdir_fid": toPdirFid,
                "pwd_id": pwdId,
                "stoken": stoken,
                "pdir_fid": "0",
                "scene": "link"
            ],
            sessionKey: sessionKey,
            accountId: accountId,
            fallbackCookie: fallbackCookie
        )
        guard let taskId = PanJSON.str(PanJSON.dict(res, "data"), "task_id"), !taskId.isEmpty else {
            throw PanApiError("转存接口未返回 task_id")
        }

        let deadline = Date().addingTimeInterval(180)
        var retry = 0
        while Date() < deadline {
            try Task.checkCancellation()
            let tRes = try await requestJSON(
                method: "GET",
                path: "/1/clouddrive/task",
                query: [
                    ("pr", pr), ("fr", "pc"), ("uc_param_str", ""),
                    ("task_id", taskId), ("retry_index", "\(retry)"),
                    ("__dt", "\(Int.random(in: 60_000...300_000))"),
                    ("__t", "\(Int64(Date().timeIntervalSince1970 * 1000))")
                ],
                sessionKey: sessionKey,
                accountId: accountId,
                fallbackCookie: await cookieJar.currentCookie(key: sessionKey) ?? fallbackCookie
            )
            let data = PanJSON.dict(tRes, "data")
            let status = PanJSON.int64(data, "status")
            if status == 2 {
                let saveAs = PanJSON.dict(data, "save_as")
                let arr = PanJSON.anyArray(saveAs, "save_as_top_fids") ?? []
                let out = arr.compactMap { $0 as? String }.filter { !$0.isEmpty }
                if !out.isEmpty { return out }
                throw PanApiError("转存完成但未返回文件 fid")
            }
            let failedCode = PanJSON.int64(data, "failed_code")
            if status < 0 || failedCode != 0 {
                let msg = PanJSON.str(data, "message") ?? "转存失败 (code \(failedCode))"
                throw PanApiError(msg)
            }
            retry += 1
            try await Task.sleep(nanoseconds: retry < 5 ? 400_000_000 : 1_000_000_000)
        }
        throw PanApiError("转存任务超时")
    }

    private func fetchShareDirectLinks(
        files: [PanFileEntry],
        shareSession: ShareSessionInfo,
        sessionKey: String,
        accountId: String,
        fallbackCookie: String
    ) async throws -> [DownloadLink] {
        let attempts: [[(String, String)]] = [
            downloadQuery(extra: [("entry", "ft")]),
            downloadQuery(extra: [("uc_param_str", "")]),
            downloadQuery(extra: [("uc_param_str", ""), ("fr", "android")])
        ]
        var entryByFid: [String: PanFileEntry] = [:]
        for f in files where !f.fid.isEmpty { entryByFid[f.fid] = f }
        var best: [DownloadLink]?
        var lastError: String?

        for (idx, q) in attempts.enumerated() {
            do {
                let res = try await requestJSON(
                    method: "POST",
                    path: "/1/clouddrive/file/download",
                    query: q,
                    body: [
                        "fids": files.map(\.fid),
                        "fids_token": files.map(\.token),
                        "pwd_id": shareSession.shareId,
                        "stoken": shareSession.stoken
                    ],
                    sessionKey: sessionKey,
                    accountId: accountId,
                    fallbackCookie: await cookieJar.currentCookie(key: sessionKey) ?? fallbackCookie
                )
                // Always pull the latest merged cookie AFTER /file/download finishes (absorbs fresh __puus / __pugs)
                let freshCookie = await cookieJar.currentCookie(key: sessionKey) ?? fallbackCookie
                let links = parseDownloadData(res["data"], originalEntries: files, entryByFid: entryByFid, cookie: freshCookie)
                if !links.isEmpty {
                    let score = links.reduce(0) { $0 + max(0, LinkQuality.score($1.url)) }
                    let bestScore = best?.reduce(0) { $0 + max(0, LinkQuality.score($1.url)) } ?? -1
                    if score > bestScore { best = links }
                    let avg = Double(score) / Double(links.count)
                    let fresh = links.allSatisfy { LinkQuality.hasAdequateLifetime($0.url) }
                    if idx == 0 && avg >= 130 && fresh {
                        return links
                    }
                }
            } catch let err as PanApiError {
                lastError = err.message
            }
        }
        if let best, !best.isEmpty { return best }
        throw PanApiError(lastError ?? "获取免转存直链失败")
    }

    private func fetchOwnDirectLinks(
        fids: [String],
        originalEntries: [PanFileEntry],
        entryByFid: [String: PanFileEntry],
        sessionKey: String,
        accountId: String,
        fallbackCookie: String
    ) async throws -> [DownloadLink] {
        let attempts: [[(String, String)]] = [
            downloadQuery(extra: [("uc_param_str", "")]),
            downloadQuery(extra: [("uc_param_str", ""), ("entry", "ft")]),
            downloadQuery(extra: [("uc_param_str", ""), ("fr", "android")])
        ]
        var best: [DownloadLink]?
        var lastError: String?

        for (idx, q) in attempts.enumerated() {
            do {
                let res = try await requestJSON(
                    method: "POST",
                    path: "/1/clouddrive/file/download",
                    query: q,
                    body: ["fids": fids],
                    sessionKey: sessionKey,
                    accountId: accountId,
                    fallbackCookie: await cookieJar.currentCookie(key: sessionKey) ?? fallbackCookie
                )
                // Always pull the latest merged cookie AFTER /file/download finishes (absorbs fresh __puus / __pugs)
                let freshCookie = await cookieJar.currentCookie(key: sessionKey) ?? fallbackCookie
                let links = parseDownloadData(res["data"], originalEntries: originalEntries, entryByFid: entryByFid, cookie: freshCookie)
                if !links.isEmpty {
                    let score = links.reduce(0) { $0 + max(0, LinkQuality.score($1.url)) }
                    let bestScore = best?.reduce(0) { $0 + max(0, LinkQuality.score($1.url)) } ?? -1
                    if score > bestScore { best = links }
                    let avg = Double(score) / Double(links.count)
                    let fresh = links.allSatisfy { LinkQuality.hasAdequateLifetime($0.url) }
                    if idx == 0 && avg >= 130 && fresh {
                        return links
                    }
                }
            } catch let err as PanApiError {
                lastError = err.message
            }
        }
        if let best, !best.isEmpty { return best }
        throw PanApiError(lastError ?? "获取网盘直链失败")
    }

    private func downloadQuery(extra: [(String, String)]) -> [(String, String)] {
        var q: [(String, String)] = [
            ("pr", pr),
            ("fr", "pc"),
            ("sys", "win32"),
            ("ve", kind == .uc ? "1.8.8" : "3.14.2")
        ]
        for (k, v) in extra {
            q.removeAll { $0.0 == k }
            q.append((k, v))
        }
        return q
    }

    private func parseDownloadData(
        _ rawData: Any?,
        originalEntries: [PanFileEntry],
        entryByFid: [String: PanFileEntry],
        cookie: String
    ) -> [DownloadLink] {
        var items: [[String: Any]] = []
        if let arr = rawData as? [[String: Any]] {
            items = arr
        } else if let d = rawData as? [String: Any] {
            if let list = PanJSON.array(d, "list") { items = list }
            else if let files = PanJSON.array(d, "files") { items = files }
            else { items = [d] }
        }

        let dlHeaders = PanClientProfile.for(kind).downloadHeaders(cookie: cookie)
        var results: [DownloadLink] = []

        for (idx, item) in items.enumerated() {
            let url = PanJSON.str(item, "download_url") ?? ""
            guard !url.isEmpty else { continue }
            let respFid = PanJSON.str(item, "fid") ?? ""
            let orig = (!respFid.isEmpty ? entryByFid[respFid] : nil)
                ?? (idx < originalEntries.count ? originalEntries[idx] : nil)
            let fid = !respFid.isEmpty ? respFid : (orig?.fid ?? "")
            let name = PanJSON.str(item, "file_name") ?? orig?.name ?? "file"
            let size = max(PanJSON.int64(item, "size"), orig?.size ?? 0)
            let outPath = orig?.relativePath ?? name
            let md5 = PanJSON.str(item, "md5") ?? orig?.md5
            results.append(DownloadLink(
                panKind: kind,
                fid: fid,
                filename: name,
                outputPath: outPath,
                url: url,
                headers: dlHeaders,
                size: size,
                md5: md5,
                sha1: orig?.sha1,
                sha256: orig?.sha256
            ))
        }
        return results
    }

    // MARK: - HTTP Request Helper (with Set-Cookie Absorption & 401/412 Single-Flight Refresh)

    private func requestJSON(
        method: String,
        path: String,
        query: [(String, String)] = [],
        body: Any? = nil,
        sessionKey: String,
        accountId: String,
        fallbackCookie: String
    ) async throws -> [String: Any] {
        guard let url = PanHttp.buildURL(apiBase + path, query: query) else {
            throw PanApiError("请求地址构造失败: \(path)")
        }

        var authRetry = 0
        let maxAuthRetry = 1

        while true {
            let activeCookie = await cookieJar.currentCookie(key: sessionKey) ?? fallbackCookie
            var headers: [String: String] = [:]
            if !activeCookie.isEmpty {
                headers["Cookie"] = activeCookie
            }
            if kind == .uc {
                let parsed = PanHttp.parseCookies(activeCookie)
                if let ctoken = parsed["ctoken"] ?? parsed["csrf"], !ctoken.isEmpty {
                    headers["x-csrf-token"] = ctoken
                }
            }
            PanClientProfile.for(kind).apply(to: &headers)

            var lastError: Error?
            var shouldAuthRetry = false

            for attempt in 1...3 {
                do {
                    let (data, resp) = try await PanHttp.send(method: method, url: url, headers: headers, jsonBody: body)
                    _ = await absorbResponseCookies(sessionKey: sessionKey, accountId: accountId, from: resp)

                    if let json = PanHttp.parseJSON(data) {
                        let code = PanJSON.int64(json, "code")
                        let status = PanJSON.int64(json, "status")
                        if (200..<300).contains(resp.statusCode) && (code == 0 || status == 200) {
                            return json
                        }
                        let msg = PanJSON.str(json, "message") ?? PanJSON.str(json, "error") ?? "HTTP \(resp.statusCode)"
                        if (resp.statusCode == 401 || resp.statusCode == 412) && authRetry < maxAuthRetry {
                            let parsed = PanHttp.parseCookies(activeCookie)
                            if let pus = parsed["__pus"], !pus.isEmpty {
                                shouldAuthRetry = true
                                break
                            }
                        }
                        if (resp.statusCode == 429 || resp.statusCode >= 500) && attempt < 3 {
                            try await Task.sleep(nanoseconds: UInt64(attempt) * 800_000_000)
                            continue
                        }
                        throw PanApiError(msg, code: "\(code)", httpStatus: resp.statusCode)
                    } else {
                        if (resp.statusCode == 401 || resp.statusCode == 412) && authRetry < maxAuthRetry {
                            let parsed = PanHttp.parseCookies(activeCookie)
                            if let pus = parsed["__pus"], !pus.isEmpty {
                                shouldAuthRetry = true
                                break
                            }
                        }
                        if (resp.statusCode == 429 || resp.statusCode >= 500) && attempt < 3 {
                            try await Task.sleep(nanoseconds: UInt64(attempt) * 800_000_000)
                            continue
                        }
                        let snippet = String(data: data.prefix(200), encoding: .utf8) ?? ""
                        throw PanApiError("接口返回非 JSON (HTTP \(resp.statusCode)): \(snippet)", httpStatus: resp.statusCode)
                    }
                } catch let err as PanApiError {
                    throw err
                } catch {
                    lastError = error
                    if attempt < 3 {
                        try? await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
                        continue
                    }
                }
            }

            if shouldAuthRetry {
                authRetry += 1
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if await refreshPuus(sessionKey: sessionKey, accountId: accountId, fallbackCookie: activeCookie) != nil {
                    continue
                }
                throw PanApiError("请求被拦截或登录态已失效，请重新登录\(kind.displayName)", httpStatus: 412)
            }

            throw PanApiError(lastError?.localizedDescription ?? "网络请求失败")
        }
    }

    private func normalizeEntry(_ d: [String: Any], isShare: Bool) -> PanFileEntry {
        let fid = PanJSON.str(d, "fid") ?? ""
        let name = PanJSON.str(d, "file_name") ?? PanJSON.str(d, "name") ?? ""
        let size = PanJSON.int64(d, "size")
        let isDir = PanJSON.bool(d, "dir") || PanJSON.int64(d, "file_type") == 0
        let token = isShare ? (PanJSON.str(d, "share_fid_token") ?? "") : ""
        let md5 = PanJSON.str(d, "md5")
        return PanFileEntry(
            fid: fid,
            name: name,
            size: size,
            isDir: isDir,
            token: token,
            md5: md5
        )
    }

    private func firstPositive(_ dict: [String: Any]?, keys: [String]) -> Int64 {
        for k in keys {
            let v = PanJSON.int64(dict, k)
            if v > 0 { return v }
        }
        return 0
    }

    private func requireCookie(_ account: PanAccount) throws -> String {
        let c = account.credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else {
            throw PanApiError("请先登录\(kind.displayName)")
        }
        return c
    }
}
