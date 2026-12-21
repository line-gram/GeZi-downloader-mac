import AppKit
import Foundation
import GeZiProviders
import WebKit

/// Shared persistent WebKit data store for Xunlei so the login window and
/// background captcha fetcher share the same `deviceid` and `captcha_*` origin state.
public enum XunleiWebStore {
    public static let profileId = UUID(uuidString: "7E9B4C12-5A3D-4F81-9E2B-1A6C3D8F0E54")!

    @MainActor
    public static func makeDataStore() -> WKWebsiteDataStore {
        if #available(macOS 14.0, *) {
            return WKWebsiteDataStore(forIdentifier: profileId)
        }
        return .default()
    }
}

private final class OffscreenCaptchaWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Fetches a web-origin `captcha_<clientId>` token and matching `deviceid` from
/// `https://pan.xunlei.com/` using a hidden offscreen WKWebView (aligned with
/// upstream v2.4.5 `XunleiCaptchaFetcher.cs`).
@MainActor
public final class XunleiCaptchaFetcher {
    public static let shared = XunleiCaptchaFetcher()

    private static let targetURL = URL(string: "https://pan.xunlei.com/")!
    private static let maxWaitSeconds: TimeInterval = 25.0
    private static let pollIntervalNs: UInt64 = 700_000_000

    private var inFlightTask: Task<XunleiWebCaptchaResult?, Never>?

    private init() {}

    public func fetch(request: XunleiCaptchaFetchRequest) async -> XunleiWebCaptchaResult? {
        guard !WebLoginWindowController.shared.isXunleiLoginWindowOpen else {
            return nil
        }

        if let existing = inFlightTask {
            return await existing.value
        }

        let task = Task<XunleiWebCaptchaResult?, Never> { @MainActor in
            await self.fetchOffscreen(request: request)
        }
        inFlightTask = task
        let result = await task.value
        inFlightTask = nil
        return result
    }

    private func fetchOffscreen(request: XunleiCaptchaFetchRequest) async -> XunleiWebCaptchaResult? {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = XunleiWebStore.makeDataStore()

        let contentController = WKUserContentController()
        if !request.preferFreshTokens, !request.accessToken.isEmpty, let seedScript = Self.buildSeedScript(request: request) {
            contentController.addUserScript(WKUserScript(
                source: seedScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }
        cfg.userContentController = contentController

        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 420, height: 320), configuration: cfg)
        wv.customUserAgent = XunleiConstants.desktopUa

        let win = OffscreenCaptchaWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 420, height: 320),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.alphaValue = 0.0
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.transient, .ignoresCycle]
        win.contentView = wv
        win.orderBack(nil)

        defer {
            Self.dispose(webView: wv, window: win)
        }

        wv.load(URLRequest(url: Self.targetURL))

        let cid = request.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? XunleiConstants.webClientId
            : request.clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let deadline = Date().addingTimeInterval(Self.maxWaitSeconds)
        let tokenWaitDeadline = Date().addingTimeInterval(8.0)
        var askedReload = false
        var lastTokenProbe: StorageProbeResult?

        while Date() < deadline {
            if WebLoginWindowController.shared.isXunleiLoginWindowOpen {
                return nil
            }
            try? await Task.sleep(nanoseconds: Self.pollIntervalNs)

            guard let probe = await Self.probeStorage(webView: wv, clientId: cid) else {
                continue
            }

            let gotFresherToken = !probe.accessToken.isEmpty && probe.accessToken != request.accessToken
            let gotFresherRefresh = !probe.refreshToken.isEmpty && probe.refreshToken != request.refreshToken
            if gotFresherToken || gotFresherRefresh {
                lastTokenProbe = probe
            }

            switch probe.state {
            case "expired":
                if !askedReload, !probe.key.isEmpty {
                    askedReload = true
                    await Self.removeLocalStorageKey(webView: wv, key: probe.key)
                    wv.reload()
                }
            case "ok":
                guard probe.token.count >= 16 else { continue }
                if request.preferFreshTokens && !gotFresherToken && !gotFresherRefresh && Date() < tokenWaitDeadline {
                    continue
                }
                var rawCookieDev = probe.cookieDeviceId
                if rawCookieDev.isEmpty {
                    rawCookieDev = await Self.readStoreCookieDeviceId(webView: wv)
                }
                let normCookieDev = XunleiProtocol.normalizeCookieDeviceId(rawCookieDev)
                let localDev = probe.deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
                let primary: String? = !localDev.isEmpty ? localDev : normCookieDev
                let alt: String? = (!localDev.isEmpty && normCookieDev != nil && normCookieDev != localDev)
                    ? normCookieDev
                    : nil
                return XunleiWebCaptchaResult(
                    captchaToken: probe.token,
                    primaryDeviceId: primary,
                    altDeviceId: alt,
                    accessToken: probe.accessToken.isEmpty ? nil : probe.accessToken,
                    refreshToken: probe.refreshToken.isEmpty ? nil : probe.refreshToken
                )
            default:
                if request.preferFreshTokens && (gotFresherToken || gotFresherRefresh) && Date() >= tokenWaitDeadline {
                    var rawCookieDev = probe.cookieDeviceId
                    if rawCookieDev.isEmpty {
                        rawCookieDev = await Self.readStoreCookieDeviceId(webView: wv)
                    }
                    let normCookieDev = XunleiProtocol.normalizeCookieDeviceId(rawCookieDev)
                    let localDev = probe.deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
                    let primary: String? = !localDev.isEmpty ? localDev : normCookieDev
                    let alt: String? = (!localDev.isEmpty && normCookieDev != nil && normCookieDev != localDev)
                        ? normCookieDev
                        : nil
                    return XunleiWebCaptchaResult(
                        captchaToken: "",
                        primaryDeviceId: primary,
                        altDeviceId: alt,
                        accessToken: probe.accessToken.isEmpty ? nil : probe.accessToken,
                        refreshToken: probe.refreshToken.isEmpty ? nil : probe.refreshToken
                    )
                }
                continue
            }
        }

        if request.preferFreshTokens, let probe = lastTokenProbe {
            var rawCookieDev = probe.cookieDeviceId
            if rawCookieDev.isEmpty {
                rawCookieDev = await Self.readStoreCookieDeviceId(webView: wv)
            }
            let normCookieDev = XunleiProtocol.normalizeCookieDeviceId(rawCookieDev)
            let localDev = probe.deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
            let primary: String? = !localDev.isEmpty ? localDev : normCookieDev
            let alt: String? = (!localDev.isEmpty && normCookieDev != nil && normCookieDev != localDev)
                ? normCookieDev
                : nil
            return XunleiWebCaptchaResult(
                captchaToken: probe.state == "ok" && probe.token.count >= 16 ? probe.token : "",
                primaryDeviceId: primary,
                altDeviceId: alt,
                accessToken: probe.accessToken.isEmpty ? nil : probe.accessToken,
                refreshToken: probe.refreshToken.isEmpty ? nil : probe.refreshToken
            )
        }

        return nil
    }

    private struct StorageProbeResult {
        let state: String
        let key: String
        let token: String
        let deviceId: String
        let cookieDeviceId: String
        let accessToken: String
        let refreshToken: String
    }

    private static func buildSeedScript(request: XunleiCaptchaFetchRequest) -> String? {
        let cid = request.clientId.isEmpty ? XunleiConstants.webClientId : request.clientId
        let seedObj: [String: String] = [
            "cid": cid,
            "at": request.accessToken,
            "rt": request.refreshToken,
            "uid": request.userId
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: seedObj),
              let jsonLiteral = String(data: data, encoding: .utf8) else {
            return nil
        }
        return """
        (function(){
            try {
                var seed = \(jsonLiteral);
                if (!seed.at || !seed.cid) return;
                var baseKey = 'credentials_' + seed.cid;
                var subKey = seed.uid ? (baseKey + '@' + seed.uid) : '';
                if (!localStorage.getItem(baseKey) && (!subKey || !localStorage.getItem(subKey))) {
                    var payload = JSON.stringify({
                        access_token: seed.at,
                        refresh_token: seed.rt || '',
                        sub: seed.uid || '',
                        token_type: 'Bearer'
                    });
                    localStorage.setItem(baseKey, payload);
                    if (subKey) localStorage.setItem(subKey, payload);
                    if (seed.uid && !localStorage.getItem('current_sub')) {
                        localStorage.setItem('current_sub', seed.uid);
                    }
                }
            } catch (e) {}
        })();
        """
    }

    private static func probeStorage(webView: WKWebView, clientId: String) async -> StorageProbeResult? {
        guard let cidData = try? JSONSerialization.data(withJSONObject: [clientId, XunleiConstants.webClientId]),
              let cidArrayLiteral = String(data: cidData, encoding: .utf8) else {
            return nil
        }
        let js = """
        (function(){
            try {
                var cids = \(cidArrayLiteral);
                var keys = [];
                for (var i = 0; i < cids.length; i++) {
                    if (cids[i]) {
                        var k = 'captcha_' + cids[i];
                        if (keys.indexOf(k) === -1) keys.push(k);
                    }
                }
                for (var j = 0; j < localStorage.length; j++) {
                    var lk = localStorage.key(j);
                    if (lk && lk.indexOf('captcha_') === 0 && keys.indexOf(lk) === -1) {
                        keys.push(lk);
                    }
                }
                var expiredKey = '';
                var foundToken = '';
                var foundKey = '';
                for (var r = 0; r < keys.length; r++) {
                    var raw = localStorage.getItem(keys[r]);
                    if (!raw) continue;
                    var parsed = null;
                    try { parsed = JSON.parse(raw); } catch (e) { continue; }
                    if (!parsed || typeof parsed.token !== 'string' || parsed.token.length < 16) continue;
                    var expMs = 0;
                    if (parsed.expires_at) {
                        var t = Date.parse(parsed.expires_at);
                        if (!isNaN(t)) expMs = t;
                    }
                    if (!expMs || expMs <= Date.now() + 5000) {
                        if (!expiredKey) expiredKey = keys[r];
                        continue;
                    }
                    foundToken = parsed.token;
                    foundKey = keys[r];
                    break;
                }
                var dev = (localStorage.getItem('deviceid') || '').trim();
                var cdev = '';
                try {
                    var parts = String(document.cookie || '').split(';');
                    for (var c = 0; c < parts.length; c++) {
                        var item = parts[c].replace(/^\\s+/, '');
                        if (item.indexOf('deviceid=') === 0) {
                            cdev = item.substring(9).trim();
                            break;
                        }
                    }
                } catch (e) {}

                function parseObj(v) {
                    if (!v) return null;
                    if (typeof v === 'object') return v;
                    try { return JSON.parse(String(v)); } catch (e) { return null; }
                }
                function deep(o, d) {
                    if (!o || typeof o !== 'object' || d > 2) return o;
                    if (o.access_token || o.accessToken || o.token) return o;
                    var nests = ['value', 'data', 'credentials', 'token', 'auth'];
                    for (var n = 0; n < nests.length; n++) {
                        if (o[nests[n]]) {
                            var inner = parseObj(o[nests[n]]);
                            if (inner) {
                                var got = deep(inner, d + 1);
                                if (got && (got.access_token || got.accessToken || got.token)) return got;
                            }
                        }
                    }
                    return o;
                }
                function pickStr(o, ks) {
                    if (!o) return '';
                    for (var i = 0; i < ks.length; i++) {
                        var v = o[ks[i]];
                        if (typeof v === 'string' && v.trim()) return v.trim();
                    }
                    return '';
                }
                var outAt = '';
                var outRt = '';
                try {
                    var primaryCid = cids[0] || '';
                    var sub = (localStorage.getItem('current_sub') || '').trim();
                    var credKeys = [];
                    if (primaryCid && sub) credKeys.push('credentials_' + primaryCid + '@' + sub);
                    if (primaryCid) credKeys.push('credentials_' + primaryCid);
                    var webCid = cids[1] || '';
                    if (webCid && webCid !== primaryCid) {
                        if (sub) credKeys.push('credentials_' + webCid + '@' + sub);
                        credKeys.push('credentials_' + webCid);
                    }
                    var credObj = null;
                    for (var ck = 0; ck < credKeys.length; ck++) {
                        var p = deep(parseObj(localStorage.getItem(credKeys[ck])), 0);
                        if (p && pickStr(p, ['access_token', 'accessToken', 'token'])) { credObj = p; break; }
                    }
                    if (!credObj) {
                        for (var sk = 0; sk < localStorage.length; sk++) {
                            var lk2 = String(localStorage.key(sk) || '');
                            var lower2 = lk2.toLowerCase();
                            if (lower2.indexOf('credential') < 0 && lower2.indexOf('xunlei') < 0) continue;
                            var p2 = deep(parseObj(localStorage.getItem(lk2)), 0);
                            if (p2 && pickStr(p2, ['access_token', 'accessToken', 'token'])) { credObj = p2; break; }
                        }
                    }
                    if (credObj) {
                        outAt = pickStr(credObj, ['access_token', 'accessToken', 'token']);
                        outRt = pickStr(credObj, ['refresh_token', 'refreshToken']);
                    }
                } catch (e) {}

                if (foundToken) {
                    return JSON.stringify({ state: 'ok', key: foundKey, token: foundToken, deviceId: dev, cookieDeviceId: cdev, accessToken: outAt, refreshToken: outRt });
                }
                if (expiredKey) {
                    return JSON.stringify({ state: 'expired', key: expiredKey, token: '', deviceId: dev, cookieDeviceId: cdev, accessToken: outAt, refreshToken: outRt });
                }
                return JSON.stringify({ state: 'missing', key: '', token: '', deviceId: dev, cookieDeviceId: cdev, accessToken: outAt, refreshToken: outRt });
            } catch (e) {
                return '';
            }
        })();
        """

        guard let raw = try? await evalJS(webView: webView, script: js),
              !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        return StorageProbeResult(
            state: (json["state"] as? String) ?? "missing",
            key: (json["key"] as? String) ?? "",
            token: (json["token"] as? String) ?? "",
            deviceId: (json["deviceId"] as? String) ?? "",
            cookieDeviceId: (json["cookieDeviceId"] as? String) ?? "",
            accessToken: (json["accessToken"] as? String) ?? "",
            refreshToken: (json["refreshToken"] as? String) ?? ""
        )
    }

    private static func removeLocalStorageKey(webView: WKWebView, key: String) async {
        guard let data = try? JSONSerialization.data(withJSONObject: [key]),
              let lit = String(data: data, encoding: .utf8) else {
            return
        }
        let js = "(function(){try{var k=\(lit)[0];localStorage.removeItem(k);return 'ok';}catch(e){return '';}})();"
        _ = try? await evalJS(webView: webView, script: js)
    }

    private static func evalJS(webView: WKWebView, script: String) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { value, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: value as? String)
                }
            }
        }
    }

    private static func readStoreCookieDeviceId(webView: WKWebView) async -> String {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                let hit = cookies.first {
                    $0.domain.lowercased().contains("xunlei.com")
                        && $0.name.caseInsensitiveCompare("deviceid") == .orderedSame
                        && !$0.value.isEmpty
                }
                continuation.resume(returning: hit?.value ?? "")
            }
        }
    }

    private static func dispose(webView: WKWebView, window: NSWindow) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        window.contentView = nil
        window.orderOut(nil)
        window.close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            _ = window
        }
    }
}
