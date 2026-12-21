import AppKit
import GeZiCore
import GeZiProviders
import WebKit

@MainActor
public final class WebLoginWindowController: NSObject, NSWindowDelegate, WKUIDelegate {
    public static let shared = WebLoginWindowController()

    private var window: NSWindow?
    private var webView: WKWebView?
    private var statusLabel: NSTextField?
    private var pollTimer: Timer?
    private var currentPan: PanKind = .quark
    private var validator: ((String, [String: String]) async -> AccountVerifyResult)?
    private var onVerified: ((PanAccount) -> Void)?
    private var openGeneration: Int = 0
    private var isValidating = false
    private var lastFailedCredential: String?
    private var completed = false
    public private(set) var isXunleiLoginWindowOpen = false

    private static let sessionDataTypes: Set<String> = [
        WKWebsiteDataTypeCookies,
        WKWebsiteDataTypeLocalStorage,
        WKWebsiteDataTypeSessionStorage,
        WKWebsiteDataTypeIndexedDBDatabases
    ]

    private static let desktopChromeUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    public func open(
        panKind: PanKind,
        clearSessionOnStart: Bool = true,
        validator: @escaping (String, [String: String]) async -> AccountVerifyResult,
        onVerified: @escaping (PanAccount) -> Void
    ) {
        closeCurrent()
        openGeneration &+= 1
        let myGen = openGeneration

        self.currentPan = panKind
        self.validator = validator
        self.onVerified = onVerified
        self.completed = false
        self.isValidating = false
        self.lastFailedCredential = nil
        self.isXunleiLoginWindowOpen = (panKind == .xunlei)

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = (panKind == .xunlei) ? XunleiWebStore.makeDataStore() : .nonPersistent()

        let wv = WKWebView(frame: NSRect(x: 0, y: 44, width: 960, height: 640), configuration: cfg)
        wv.customUserAgent = (panKind == .xunlei) ? XunleiConstants.desktopUa : Self.desktopChromeUA
        wv.uiDelegate = self
        wv.autoresizingMask = [.width, .height]

        let footer = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 44))
        footer.autoresizingMask = [.width, .maxYMargin]

        let label = NSTextField(labelWithString: "请在上方网页中登录 \(panKind.displayName)，登录验证通过后将自动保存并关闭窗口…")
        label.frame = NSRect(x: 16, y: 12, width: 640, height: 20)
        label.font = NSFont.systemFont(ofSize: 12)
        label.autoresizingMask = [.width]
        footer.addSubview(label)

        let clearBtn = NSButton(title: "清空会话", target: self, action: #selector(onClearSession))
        clearBtn.bezelStyle = .rounded
        clearBtn.frame = NSRect(x: 668, y: 8, width: 100, height: 28)
        clearBtn.autoresizingMask = [.minXMargin]
        footer.addSubview(clearBtn)

        let manualBtn = NSButton(title: "手动读取当前凭据", target: self, action: #selector(onManualExtract))
        manualBtn.bezelStyle = .rounded
        manualBtn.frame = NSRect(x: 778, y: 8, width: 166, height: 28)
        manualBtn.autoresizingMask = [.minXMargin]
        footer.addSubview(manualBtn)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 684))
        container.addSubview(wv)
        container.addSubview(footer)

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 684),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.identifier = NSUserInterfaceItemIdentifier("GeZiWebLoginWindow")
        win.title = "\(panKind.displayName) · 内嵌网页登录"
        win.contentView = container
        win.center()
        win.delegate = self
        win.makeKeyAndOrderFront(nil)

        self.window = win
        self.webView = wv
        self.statusLabel = label

        let targetURL = loginURL(for: panKind)
        Task { @MainActor [weak self] in
            if clearSessionOnStart && panKind == .xunlei {
                self?.statusLabel?.stringValue = "正在清理上次的网页会话…"
                await cfg.websiteDataStore.removeData(ofTypes: Self.sessionDataTypes, modifiedSince: .distantPast)
            }
            guard let self, self.openGeneration == myGen, !self.completed, let activeWV = self.webView else { return }
            self.statusLabel?.stringValue = "请在上方网页中登录 \(panKind.displayName)，登录验证通过后将自动保存并关闭窗口…"
            activeWV.load(URLRequest(url: targetURL))
            self.startPollingTimer()
        }
    }

    private func startPollingTimer() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollCredentials()
            }
        }
    }

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }

    private func loginURL(for pan: PanKind) -> URL {
        switch pan {
        case .quark: return URL(string: "https://pan.quark.cn/")!
        case .uc: return URL(string: "https://drive.uc.cn/")!
        case .aliyun: return URL(string: "https://www.alipan.com/drive")!
        case .xunlei: return URL(string: "https://pan.xunlei.com/")!
        }
    }

    @objc private func onManualExtract() {
        pollCredentials(forceFeedback: true)
    }

    @objc private func onClearSession() {
        guard let wv = webView else { return }
        let myGen = openGeneration
        pollTimer?.invalidate()
        pollTimer = nil
        isValidating = false
        lastFailedCredential = nil
        statusLabel?.stringValue = "正在清空内嵌浏览器会话…"
        let pan = currentPan
        let baseURL = loginURL(for: pan)

        Task { @MainActor [weak self] in
            await wv.configuration.websiteDataStore.removeData(ofTypes: Self.sessionDataTypes, modifiedSince: .distantPast)
            _ = try? await wv.evaluateJavaScript("try{localStorage.clear();}catch(e){}try{sessionStorage.clear();}catch(e){}")
            guard let self, self.openGeneration == myGen, !self.completed, let activeWV = self.webView else { return }
            let sep = baseURL.absoluteString.contains("?") ? "&" : "?"
            if let reloadURL = URL(string: "\(baseURL.absoluteString)\(sep)_r=\(Int64(Date().timeIntervalSince1970 * 1000))") {
                activeWV.load(URLRequest(url: reloadURL))
            } else {
                activeWV.load(URLRequest(url: baseURL))
            }
            self.statusLabel?.stringValue = "已清空会话，请重新登录 \(pan.displayName)…"
            self.startPollingTimer()
        }
    }

    private func pollCredentials(forceFeedback: Bool = false) {
        guard !completed, !isValidating, let wv = webView else { return }

        switch currentPan {
        case .quark, .uc:
            wv.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                Task { @MainActor in
                    guard let self, !self.completed else { return }
                    let targetDomain = self.currentPan == .quark ? "quark.cn" : "uc.cn"
                    let filtered = cookies.filter { $0.domain.lowercased().contains(targetDomain) && !$0.value.isEmpty }
                    var dict: [String: String] = [:]
                    for c in filtered { dict[c.name] = c.value }
                    if let pus = dict["__pus"], !pus.isEmpty,
                       let puus = dict["__puus"], !puus.isEmpty {
                        self.verifyAndMaybeFinish(credential: PanHttp.joinCookies(dict), meta: [:], forceFeedback: forceFeedback)
                    } else if forceFeedback {
                        self.statusLabel?.stringValue = "尚未检测到完整登录 Cookie（已读到 \(dict.count) 项），请先完成网页登录。"
                    }
                }
            }

        case .aliyun:
            let js = """
            (function(){
                var stores = [sessionStorage, localStorage];
                var keys = ['token','aliyundrive_token','aliyun_token','token_v2','openToken'];
                var bestAccess = '';
                for (var s=0; s<stores.length; s++){
                    for (var k=0; k<keys.length; k++){
                        try {
                            var raw = stores[s].getItem(keys[k]);
                            if (!raw) continue;
                            var o = JSON.parse(raw);
                            if (o && (o.refresh_token || o.refreshToken)) return JSON.stringify({refresh_token: o.refresh_token || o.refreshToken, access_token: o.access_token || o.accessToken || ''});
                            if (o && (o.access_token || o.accessToken) && !bestAccess) bestAccess = o.access_token || o.accessToken;
                        } catch(e){}
                    }
                }
                if (bestAccess) return JSON.stringify({refresh_token:'', access_token: bestAccess});
                return '';
            })();
            """
            wv.evaluateJavaScript(js) { [weak self] result, _ in
                Task { @MainActor in
                    guard let self, !self.completed else { return }
                    if let jsonStr = result as? String, !jsonStr.isEmpty {
                        let parsed = AliyunProvider.parseCredential(jsonStr)
                        if !parsed.refreshToken.isEmpty {
                            self.verifyAndMaybeFinish(credential: parsed.refreshToken, meta: [:], forceFeedback: forceFeedback)
                            return
                        }
                    }
                    if forceFeedback {
                        self.statusLabel?.stringValue = "尚未读到阿里云盘 refresh_token，请确认已在页面内完成登录。"
                    }
                }
            }

        case .xunlei:
            let js = """
            (function(){
                try {
                    var CID = 'Xqp0kJBXWhwaTpB6';
                    function raw(k){
                        try { var v = localStorage.getItem(k); if (v !== null && v !== '') return v; } catch(e){}
                        try { var sv = sessionStorage.getItem(k); if (sv !== null && sv !== '') return sv; } catch(e){}
                        return '';
                    }
                    function allKeys(){
                        var ks = [];
                        try { for (var i=0; i<localStorage.length; i++) ks.push(localStorage.key(i)); } catch(e){}
                        try { for (var j=0; j<sessionStorage.length; j++) { var sk = sessionStorage.key(j); if (ks.indexOf(sk) === -1) ks.push(sk); } } catch(e){}
                        return ks;
                    }
                    function parseObj(s){
                        if (!s || typeof s !== 'string') return null;
                        try { var o = JSON.parse(s); return (o && typeof o === 'object') ? o : null; } catch(e){ return null; }
                    }
                    function deep(o, depth){
                        if (!o || typeof o !== 'object' || depth > 3) return null;
                        if (o.access_token || o.accessToken || o.token) return o;
                        var keys = Object.keys(o);
                        for (var i=0; i<keys.length; i++) {
                            var v = o[keys[i]];
                            if (typeof v === 'string' && v.charAt(0) === '{') {
                                var p = deep(parseObj(v), depth + 1);
                                if (p) return p;
                            } else if (v && typeof v === 'object') {
                                var p2 = deep(v, depth + 1);
                                if (p2) return p2;
                            }
                        }
                        return null;
                    }
                    function str(o, names){
                        if (!o) return '';
                        for (var i=0; i<names.length; i++){
                            var v = o[names[i]];
                            if (typeof v === 'string' && v.trim()) return v.trim();
                        }
                        return '';
                    }
                    function good(t){
                        if (!t || typeof t !== 'string') return '';
                        t = t.trim();
                        if (t.length < 16 || t === 'null' || t === 'undefined') return '';
                        return t;
                    }
                    function decodeAud(jwt){
                        try {
                            var parts = String(jwt || '').split('.');
                            if (parts.length < 2) return '';
                            var b64 = parts[1].replace(/-/g, '+').replace(/_/g, '/');
                            while (b64.length % 4) b64 += '=';
                            var payload = JSON.parse(atob(b64));
                            if (typeof payload.aud === 'string') return payload.aud;
                            if (Array.isArray(payload.aud) && payload.aud.length > 0) return String(payload.aud[0] || '');
                        } catch(e){}
                        return '';
                    }

                    var sub = raw('current_sub') || '';
                    var cands = [];
                    if (sub) cands.push('credentials_' + CID + '@' + sub);
                    cands.push('credentials_' + CID);
                    var o = null;
                    for (var i=0; i<cands.length; i++) {
                        var p = deep(parseObj(raw(cands[i])), 0);
                        if (p && good(str(p, ['access_token', 'accessToken', 'token']))) { o = p; break; }
                    }
                    if (!o) {
                        var ks = allKeys();
                        for (var j=0; j<ks.length; j++) {
                            var lk = String(ks[j] || '').toLowerCase();
                            if (lk.indexOf('credential') < 0 && lk.indexOf('xunlei') < 0) continue;
                            var p2 = deep(parseObj(raw(ks[j])), 0);
                            if (p2 && good(str(p2, ['access_token', 'accessToken', 'token']))) { o = p2; break; }
                        }
                    }
                    if (!o) return '';
                    var at = good(str(o, ['access_token', 'accessToken', 'token']));
                    if (!at) return '';
                    var rt = good(str(o, ['refresh_token', 'refreshToken']));

                    var aud = decodeAud(at);
                    var cap = '';
                    try {
                        var ckeys = [];
                        if (aud) ckeys.push('captcha_' + aud);
                        ckeys.push('captcha_' + CID);
                        var allks = allKeys();
                        for (var q=0; q<allks.length; q++) {
                            var qk = String(allks[q] || '');
                            if (qk.indexOf('captcha_') === 0 && ckeys.indexOf(qk) === -1) ckeys.push(qk);
                        }
                        for (var r=0; r<ckeys.length && !cap; r++) {
                            var c = parseObj(raw(ckeys[r]));
                            if (c && c.token) {
                                var exp = c.expires_at ? Date.parse(c.expires_at) : 0;
                                if (!exp || exp > Date.now()) cap = good(String(c.token));
                            }
                        }
                    } catch(e){}

                    // Keep localStorage 'deviceid' verbatim (do NOT strip wdi10. prefix!)
                    var dev = '';
                    try { dev = good(raw('deviceid')); } catch(e){}
                    if (!dev) {
                        try {
                            var cs = String(document.cookie || '').split(';');
                            for (var m=0; m<cs.length; m++) {
                                var d = cs[m].replace(/^\\s+/, '');
                                if (d.indexOf('deviceid=') === 0) { dev = good(d.substring(9)); break; }
                            }
                        } catch(e){}
                    }
                    return JSON.stringify({access_token: at, refresh_token: rt, device_id: dev, captcha_token: cap});
                } catch(e){ return ''; }
            })();
            """
            wv.evaluateJavaScript(js) { [weak self] result, _ in
                Task { @MainActor in
                    guard let self, !self.completed else { return }
                    if let jsonStr = result as? String, !jsonStr.isEmpty {
                        let parsed = XunleiProvider.parseCredential(jsonStr)
                        if !parsed.accessToken.isEmpty {
                            self.verifyAndMaybeFinish(
                                credential: jsonStr,
                                meta: parsed.deviceId.isEmpty ? [:] : ["deviceId": parsed.deviceId],
                                forceFeedback: forceFeedback
                            )
                            return
                        }
                    }
                    if forceFeedback {
                        self.statusLabel?.stringValue = "尚未读到迅雷云盘凭证，请确认已登录并进入网盘主页。"
                    }
                }
            }
        }
    }

    private func verifyAndMaybeFinish(credential: String, meta: [String: String], forceFeedback: Bool) {
        guard !completed, !isValidating, let validator else { return }
        if !forceFeedback && credential == lastFailedCredential {
            return
        }
        let myGen = openGeneration
        isValidating = true
        statusLabel?.stringValue = "已检测到凭据，正在向服务端验证…"

        Task { @MainActor [weak self] in
            let result = await validator(credential, meta)
            guard let self, self.openGeneration == myGen, !self.completed else { return }
            self.isValidating = false
            if result.isValid {
                self.finishVerifiedLogin(account: result.account)
                return
            }
            self.lastFailedCredential = credential
            if forceFeedback {
                let reason = result.errorMessage ?? "已过期或未登录"
                self.statusLabel?.stringValue = "当前凭据未通过验证（\(reason)），请先完成网页登录或点「清空会话」。"
            } else if self.currentPan == .xunlei && XunleiProvider.parseCredential(credential).captchaToken.isEmpty {
                self.statusLabel?.stringValue = "已检测到登录态，正在等待迅雷页面初始化安全凭证…"
            } else {
                self.statusLabel?.stringValue = "检测到旧会话已失效，请在上方网页重新登录（或点「清空会话」）…"
            }
        }
    }

    private func finishVerifiedLogin(account: PanAccount) {
        guard !completed else { return }
        completed = true
        pollTimer?.invalidate()
        pollTimer = nil
        let cb = onVerified
        onVerified = nil
        closeCurrent()
        cb?(account)
    }

    private func closeCurrent() {
        openGeneration &+= 1
        pollTimer?.invalidate()
        pollTimer = nil
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            webView = nil
        }
        statusLabel = nil
        validator = nil
        onVerified = nil
        isValidating = false
        lastFailedCredential = nil
        isXunleiLoginWindowOpen = false

        guard let win = window else { return }
        window = nil
        win.delegate = nil
        win.orderOut(nil)
        win.close()
        // Keep a strong ref through the current CA transaction / close transform animation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            _ = win
        }
    }

    public func windowWillClose(_ notification: Notification) {
        openGeneration &+= 1
        pollTimer?.invalidate()
        pollTimer = nil
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            webView = nil
        }
        statusLabel = nil
        validator = nil
        onVerified = nil
        isValidating = false
        lastFailedCredential = nil
        isXunleiLoginWindowOpen = false
        if let win = window {
            window = nil
            win.delegate = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                _ = win
            }
        }
    }
}
