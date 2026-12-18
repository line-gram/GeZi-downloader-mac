import AppKit
import GeZiCore
import GeZiProviders
import WebKit

@MainActor
public final class WebLoginWindowController: NSObject, NSWindowDelegate {
    public static let shared = WebLoginWindowController()

    private var window: NSWindow?
    private var webView: WKWebView?
    private var statusLabel: NSTextField?
    private var pollTimer: Timer?
    private var currentPan: PanKind = .quark
    private var onComplete: ((String, [String: String]) -> Void)?
    private var completed = false

    private static let desktopChromeUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    public func open(panKind: PanKind, onComplete: @escaping (String, [String: String]) -> Void) {
        closeCurrent()
        self.currentPan = panKind
        self.onComplete = onComplete
        self.completed = false

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()

        let wv = WKWebView(frame: NSRect(x: 0, y: 44, width: 960, height: 640), configuration: cfg)
        wv.customUserAgent = Self.desktopChromeUA
        wv.autoresizingMask = [.width, .height]

        let footer = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 44))
        footer.autoresizingMask = [.width, .maxYMargin]

        let label = NSTextField(labelWithString: "请在上方网页中登录 \(panKind.displayName)，登录完成后将自动捕获凭据…")
        label.frame = NSRect(x: 16, y: 12, width: 620, height: 20)
        label.font = NSFont.systemFont(ofSize: 12)
        label.autoresizingMask = [.width]
        footer.addSubview(label)

        let manualBtn = NSButton(title: "手动读取当前凭据", target: self, action: #selector(onManualExtract))
        manualBtn.bezelStyle = .rounded
        manualBtn.frame = NSRect(x: 780, y: 8, width: 164, height: 28)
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
        wv.load(URLRequest(url: targetURL))

        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollCredentials()
            }
        }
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

    private func pollCredentials(forceFeedback: Bool = false) {
        guard !completed, let wv = webView else { return }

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
                        self.finishLogin(credential: PanHttp.joinCookies(dict), meta: [:])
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
                            self.finishLogin(credential: parsed.refreshToken, meta: [:])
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
                    var credRaw = localStorage.getItem('credentials_Xqp0kJBXWhwaTpB6');
                    if (!credRaw) {
                        for (var i=0; i<localStorage.length; i++){
                            var k = localStorage.key(i);
                            if (k && k.indexOf('credentials_') === 0) { credRaw = localStorage.getItem(k); break; }
                        }
                    }
                    if (!credRaw) return '';
                    var o = JSON.parse(credRaw);
                    var at = o.access_token || o.accessToken || '';
                    var rt = o.refresh_token || o.refreshToken || '';
                    if (!at) return '';
                    var dev = localStorage.getItem('deviceid') || '';
                    if (dev.indexOf('.') !== -1) dev = dev.split('.').pop();
                    var capRaw = localStorage.getItem('captcha_Xqp0kJBXWhwaTpB6') || '';
                    var cap = '';
                    try { var co = JSON.parse(capRaw); cap = co.token || co.captcha_token || ''; } catch(e){ cap = capRaw; }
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
                            self.finishLogin(credential: jsonStr, meta: parsed.deviceId.isEmpty ? [:] : ["deviceId": parsed.deviceId])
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

    private func finishLogin(credential: String, meta: [String: String]) {
        guard !completed else { return }
        completed = true
        pollTimer?.invalidate()
        pollTimer = nil
        let cb = onComplete
        onComplete = nil
        closeCurrent()
        cb?(credential, meta)
    }

    private func closeCurrent() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            webView = nil
        }
        statusLabel = nil
        onComplete = nil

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
        pollTimer?.invalidate()
        pollTimer = nil
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            webView = nil
        }
        statusLabel = nil
        onComplete = nil
        if let win = window {
            window = nil
            win.delegate = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                _ = win
            }
        }
    }
}
