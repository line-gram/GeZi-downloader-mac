import Foundation
import GeZiCore

public final class QuarkProvider: PanProvider, @unchecked Sendable {
    public let kind: PanKind = .quark
    public let capabilities = PanKind.quark.capabilities

    internal let apiBase: String
    internal let accountURL: String
    internal let configURL: String
    internal let pr: String
    internal let shareDetailIsPost: Bool

    private let refreshLock = NSLock()

    public init(
        apiBase: String = "https://drive-pc.quark.cn",
        accountURL: String = "https://pan.quark.cn/account/info",
        configURL: String = "https://drive-pc.quark.cn/1/clouddrive/config?pr=ucpro&fr=pc",
        pr: String = "ucpro",
        shareDetailIsPost: Bool = false
    ) {
        self.apiBase = apiBase
        self.accountURL = accountURL
        self.configURL = configURL
        self.pr = pr
        self.shareDetailIsPost = shareDetailIsPost
    }

    // MARK: - Account Verification & Refresh

    public func verifyAccount(_ account: PanAccount) async -> AccountVerifyResult {
        var acc = account
        var cookie = acc.credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cookie.isEmpty else {
            acc.status = .expired
            acc.statusMessage = "未填写 Cookie"
            return AccountVerifyResult(account: acc, isValid: false, errorMessage: acc.statusMessage)
        }

        if let info = await fetchAccountInfo(cookie: cookie) {
            acc.accountId = info.accountId
            acc.nickname = info.nickname
            acc.avatarUrl = info.avatarUrl
            acc.status = .loggedIn
            acc.statusMessage = nil
            acc.lastVerifiedAt = Date()
            let space = await fetchCapacity(cookie: cookie)
            acc.totalBytes = space.total
            acc.usedBytes = space.used
            return AccountVerifyResult(account: acc, isValid: true)
        }

        if let refreshed = await refreshPuus(cookie: cookie) {
            cookie = refreshed
            acc.credential = refreshed
            if let info = await fetchAccountInfo(cookie: cookie) {
                acc.accountId = info.accountId
                acc.nickname = info.nickname
                acc.avatarUrl = info.avatarUrl
                acc.status = .loggedIn
                acc.statusMessage = nil
                acc.lastVerifiedAt = Date()
                let space = await fetchCapacity(cookie: cookie)
                acc.totalBytes = space.total
                acc.usedBytes = space.used
                return AccountVerifyResult(account: acc, isValid: true)
            }
        }

        do {
            _ = try await listMyDrive(parentFid: "0", account: acc)
            acc.status = .loggedIn
            if acc.nickname.isEmpty { acc.nickname = "\(kind.shortName)用户" }
            acc.lastVerifiedAt = Date()
            return AccountVerifyResult(account: acc, isValid: true)
        } catch let err as PanApiError {
            if err.httpStatus == 401 || err.httpStatus == 403 || ShareProbeClassifier.looksLikeAccountIssue(err.message) {
                acc.status = .expired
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
        guard let refreshed = await refreshPuus(cookie: account.credential) else {
            throw PanApiError("\(kind.displayName)刷新会话失败，请重新登录。")
        }
        var updated = account
        updated.credential = refreshed
        let res = await verifyAccount(updated)
        if !res.isValid {
            throw PanApiError(res.errorMessage ?? "续期后校验失败")
        }
        return res.account
    }

    private func fetchAccountInfo(cookie: String) async -> (accountId: String, nickname: String, avatarUrl: String?)? {
        guard let url = PanHttp.buildURL(accountURL, query: [("fr", "pc"), ("platform", "pc")]) else { return nil }
        var headers: [String: String] = ["Cookie": cookie]
        if kind == .uc {
            headers["User-Agent"] = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        }
        PanClientProfile.for(kind).apply(to: &headers)

        do {
            let (data, resp) = try await PanHttp.send(method: "GET", url: url, headers: headers, timeout: 15)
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

    private func fetchCapacity(cookie: String) async -> (total: Int64, used: Int64) {
        do {
            let res = try await requestJSON(
                method: "GET",
                path: "/1/clouddrive/member",
                query: [("pr", pr), ("fr", "pc")],
                cookie: cookie
            )
            let data = PanJSON.dict(res, "data")
            let total = firstPositive(data, keys: ["total_capacity", "secret_total_capacity", "total"])
            let used = firstPositive(data, keys: ["use_capacity", "secret_use_capacity", "used_capacity", "used"])
            return (total, used)
        } catch {
            return (0, 0)
        }
    }

    private func refreshPuus(cookie: String) async -> String? {
        let parsed = PanHttp.parseCookies(cookie)
        guard let pus = parsed["__pus"], !pus.isEmpty else { return nil }
        let stripped = PanHttp.stripCookie(cookie, key: "__puus")
        guard !stripped.isEmpty, let url = URL(string: configURL) else { return nil }

        var headers: [String: String] = ["Cookie": stripped]
        PanClientProfile.for(kind).apply(to: &headers)

        do {
            let (_, resp) = try await PanHttp.send(method: "GET", url: url, headers: headers, timeout: 20)
            let setCookies = PanHttp.extractSetCookies(from: resp)
            guard let freshPuus = setCookies["__puus"], !freshPuus.isEmpty else {
                return nil
            }
            var merged = parsed
            merged["__puus"] = freshPuus
            if let freshPus = setCookies["__pus"], !freshPus.isEmpty {
                merged["__pus"] = freshPus
            }
            return PanHttp.joinCookies(merged)
        } catch {
            return nil
        }
    }

    // MARK: - Share Parsing & Listing

    public func parseShare(_ ref: PanShareRef, account: PanAccount?) async throws -> ShareSessionInfo {
        let cookie = account?.credential ?? ""
        let res = try await requestJSON(
            method: "POST",
            path: "/1/clouddrive/share/sharepage/token",
            query: [("pr", pr), ("fr", "pc")],
            body: ["pwd_id": ref.shareId, "passcode": ref.passcode],
            cookie: cookie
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
        let cookie = account?.credential ?? ""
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
                    cookie: cookie
                )
            } else {
                res = try await requestJSON(
                    method: "GET",
                    path: "/1/clouddrive/share/sharepage/detail",
                    query: query,
                    cookie: cookie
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
        let cookie = try requireCookie(account)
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
            let res = try await requestJSON(method: "GET", path: "/1/clouddrive/file/sort", query: query, cookie: cookie)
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
        let cookie = try requireCookie(account)
        _ = try await requestJSON(
            method: "POST",
            path: "/1/clouddrive/file/delete",
            query: [("pr", pr), ("fr", "pc"), ("uc_param_str", "")],
            body: ["action_type": 2, "filelist": fids, "exclude_fids": []],
            cookie: cookie
        )
    }

    public func renameMyDriveFile(fid: String, newName: String, account: PanAccount) async throws {
        let cookie = try requireCookie(account)
        _ = try await requestJSON(
            method: "POST",
            path: "/1/clouddrive/file/rename",
            query: [("pr", pr), ("fr", "pc"), ("uc_param_str", "")],
            body: ["fid": fid, "file_name": newName],
            cookie: cookie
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
        let cookie = account?.credential ?? ""

        // Expand directories recursively into flat list with relative paths
        let flatFiles = try await flattenFiles(files: files, shareSession: shareSession, account: account)
        guard !flatFiles.isEmpty else {
            throw PanApiError("所选目录中没有可下载的文件")
        }

        if let shareSession {
            if noSave {
                let links = try await fetchShareDirectLinks(
                    files: flatFiles,
                    shareSession: shareSession,
                    cookie: cookie
                )
                return LinkResolveResult(links: links)
            } else {
                guard !cookie.isEmpty else {
                    throw PanApiError("转存下载需要先登录\(kind.displayName)账号，或右键选择「免转存下载」")
                }
                let folderFid = try await ensureFolder(named: saveFolderName.isEmpty ? "GeZi" : saveFolderName, cookie: cookie)
                let fids = flatFiles.map(\.fid)
                let tokens = flatFiles.map(\.token)
                let savedFids = try await saveShareAndWait(
                    fids: fids,
                    tokens: tokens,
                    toPdirFid: folderFid,
                    pwdId: shareSession.shareId,
                    stoken: shareSession.stoken,
                    cookie: cookie
                )
                let links = try await fetchOwnDirectLinks(
                    fids: savedFids,
                    originalEntries: flatFiles,
                    cookie: cookie
                )
                return LinkResolveResult(links: links, savedCleanupFids: savedFids, saveRootFolderId: folderFid)
            }
        } else {
            guard !cookie.isEmpty else {
                throw PanApiError("获取网盘直链请先登录\(kind.displayName)")
            }
            let links = try await fetchOwnDirectLinks(
                fids: flatFiles.map(\.fid),
                originalEntries: flatFiles,
                cookie: cookie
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

    private func ensureFolder(named name: String, cookie: String) async throws -> String {
        let path = "/\(name)"
        if let res = try? await requestJSON(
            method: "POST",
            path: "/1/clouddrive/file/info/path_list",
            query: [("pr", pr), ("fr", "pc")],
            body: ["file_path": [path], "namespace": "0"],
            cookie: cookie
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
            cookie: cookie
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
        cookie: String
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
            cookie: cookie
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
                cookie: cookie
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
        cookie: String
    ) async throws -> [DownloadLink] {
        let attempts: [[(String, String)]] = [
            downloadQuery(extra: [("entry", "ft")]),
            downloadQuery(extra: [("uc_param_str", "")]),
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
                    body: [
                        "fids": files.map(\.fid),
                        "fids_token": files.map(\.token),
                        "pwd_id": shareSession.shareId,
                        "stoken": shareSession.stoken
                    ],
                    cookie: cookie
                )
                let links = parseDownloadData(res["data"], originalEntries: files, cookie: cookie)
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
        cookie: String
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
                    cookie: cookie
                )
                let links = parseDownloadData(res["data"], originalEntries: originalEntries, cookie: cookie)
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

    private func parseDownloadData(_ rawData: Any?, originalEntries: [PanFileEntry], cookie: String) -> [DownloadLink] {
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
            let orig = idx < originalEntries.count ? originalEntries[idx] : nil
            let fid = PanJSON.str(item, "fid") ?? orig?.fid ?? ""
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

    // MARK: - HTTP Request Helper

    private func requestJSON(
        method: String,
        path: String,
        query: [(String, String)] = [],
        body: Any? = nil,
        cookie: String
    ) async throws -> [String: Any] {
        guard let url = PanHttp.buildURL(apiBase + path, query: query) else {
            throw PanApiError("请求地址构造失败: \(path)")
        }
        var headers: [String: String] = [:]
        if !cookie.isEmpty {
            headers["Cookie"] = cookie
        }
        if kind == .uc {
            let parsed = PanHttp.parseCookies(cookie)
            if let ctoken = parsed["ctoken"] ?? parsed["csrf"], !ctoken.isEmpty {
                headers["x-csrf-token"] = ctoken
            }
        }
        PanClientProfile.for(kind).apply(to: &headers)

        var lastError: Error?
        for attempt in 1...3 {
            do {
                let (data, resp) = try await PanHttp.send(method: method, url: url, headers: headers, jsonBody: body)
                if let json = PanHttp.parseJSON(data) {
                    let code = PanJSON.int64(json, "code")
                    let status = PanJSON.int64(json, "status")
                    if (200..<300).contains(resp.statusCode) && (code == 0 || status == 200) {
                        return json
                    }
                    let msg = PanJSON.str(json, "message") ?? PanJSON.str(json, "error") ?? "HTTP \(resp.statusCode)"
                    if (resp.statusCode == 429 || resp.statusCode >= 500) && attempt < 3 {
                        try await Task.sleep(nanoseconds: UInt64(attempt) * 800_000_000)
                        continue
                    }
                    throw PanApiError(msg, code: "\(code)", httpStatus: resp.statusCode)
                } else {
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
        throw PanApiError(lastError?.localizedDescription ?? "网络请求失败")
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
