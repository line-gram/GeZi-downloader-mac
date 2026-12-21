import Foundation
import XCTest
@testable import GeZiCore
@testable import GeZiProviders

private actor XunleiCallbackBox {
    var events: [(PanKind, String, String)] = []
    func record(_ kind: PanKind, _ key: String, _ cred: String) {
        events.append((kind, key, cred))
    }
    func latest() -> (PanKind, String, String)? {
        events.last
    }
}

final class XunleiProtocolTests: XCTestCase {
    private var serverProcess: Process?
    private var serverPort: Int = 0
    private var tempDir: URL!

    override func tearDownWithError() throws {
        serverProcess?.terminate()
        serverProcess?.waitUntilExit()
        serverProcess = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
            self.tempDir = nil
        }
        try super.tearDownWithError()
    }

    private func makeFakeJWT(aud: String, sub: String = "user-123") -> String {
        func b64url(_ dict: [String: Any]) -> String {
            let data = try! JSONSerialization.data(withJSONObject: dict)
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = b64url(["alg": "HS256", "typ": "JWT"])
        let payload = b64url(["aud": aud, "sub": sub])
        return "\(header).\(payload).sig"
    }

    private func startMockXunleiServer() throws -> Int {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("gezi-xl-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let script = """
        import http.server, json, re, urllib.parse

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format, *args): pass

            def _read_json(self):
                length = int(self.headers.get("Content-Length", "0"))
                if length <= 0:
                    return {}
                return json.loads(self.rfile.read(length).decode("utf-8"))

            def _send_json(self, code, payload):
                body = json.dumps(payload).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                parsed = urllib.parse.urlparse(self.path)
                qs = urllib.parse.parse_qs(parsed.query)
                q_dev = (qs.get("device_id") or [""])[0]
                h_dev = self.headers.get("X-Device-Id", "")
                cap = self.headers.get("x-captcha-token", "")

                if parsed.path == "/drive/v1/files/file-web-1":
                    if not cap:
                        self._send_json(400, {"error": "captcha_required", "error_description": "captcha required"})
                        return
                    if cap == "web-cap-primary" and h_dev == "wdi10.primary" and q_dev == "wdi10.primary":
                        self._send_json(200, {"id": "file-web-1", "name": "demo.zip", "web_content_link": "https://cdn.xunlei.com/demo.zip"})
                        return
                    self._send_json(400, {"error": "captcha_invalid", "error_description": f"mismatch h={h_dev} q={q_dev}"})
                    return

                if parsed.path == "/drive/v1/files/file-web-alt":
                    if not cap:
                        self._send_json(400, {"error": "captcha_required", "error_description": "captcha required"})
                        return
                    if cap == "web-cap-alt" and h_dev == "alt32hexdeviceid0000000000000000" and q_dev == "alt32hexdeviceid0000000000000000":
                        self._send_json(200, {"id": "file-web-alt", "name": "alt.zip", "web_content_link": "https://cdn.xunlei.com/alt.zip"})
                        return
                    self._send_json(400, {"error": "captcha_invalid", "error_description": f"mismatch h={h_dev} q={q_dev}"})
                    return

                if parsed.path == "/drive/v1/files/file-app-1":
                    if cap != "app-cap-ok":
                        self._send_json(400, {"error": "captcha_required", "error_description": "captcha required"})
                        return
                    self._send_json(200, {"id": "file-app-1", "name": "app.zip", "web_content_link": "https://cdn.xunlei.com/app.zip"})
                    return

                if parsed.path == "/drive/v1/files/file-auth-recover":
                    auth = self.headers.get("Authorization", "")
                    if "expired-token" in auth or not auth.startswith("Bearer "):
                        self._send_json(401, {"error": "unauthenticated", "error_description": "token expired"})
                        return
                    if "recovered-token" in auth:
                        self._send_json(200, {"id": "file-auth-recover", "name": "recover.zip", "web_content_link": "https://cdn.xunlei.com/recover.zip"})
                        return
                    self._send_json(401, {"error": "unauthenticated"})
                    return

                if parsed.path == "/drive/v1/share":
                    auth = self.headers.get("Authorization", "")
                    if "expired-token" in auth:
                        self._send_json(401, {"error": "unauthenticated", "error_description": "token expired"})
                        return
                    if cap != "web-cap-anon":
                        self._send_json(400, {"error": "captcha_required", "error_description": "captcha token is empty"})
                        return
                    self._send_json(200, {
                        "share_status": "OK",
                        "title": "Demo Share",
                        "pass_code_token": "pct-1",
                        "files": [{"id": "sfile-1", "name": "shared.zip", "size": "2048", "kind": "drive#file"}]
                    })
                    return

                if parsed.path == "/drive/v1/about":
                    auth = self.headers.get("Authorization", "")
                    if "recovered-token" in auth:
                        self._send_json(200, {"name": "FreshUser", "quota": {"limit": 1000, "usage": 100}})
                        return
                    self._send_json(401, {"error": "unauthenticated", "error_description": "token expired"})
                    return

                self._send_json(404, {"error": "not_found"})

            def do_POST(self):
                parsed = urllib.parse.urlparse(self.path)
                if parsed.path == "/v1/auth/token":
                    body = self._read_json()
                    rt = body.get("refresh_token", "")
                    if rt == "stale-rt":
                        self._send_json(400, {"error": "invalid_grant", "error_description": "refresh token expired"})
                        return
                    if rt == "rotated-rt":
                        self._send_json(200, {"access_token": "recovered-token", "refresh_token": "new-rt"})
                        return
                    self._send_json(400, {"error": "invalid_grant", "error_description": "unknown refresh token"})
                    return
                if parsed.path == "/v1/shield/captcha/init":
                    body = self._read_json()
                    dev = body.get("device_id", "")
                    h_dev = self.headers.get("X-Device-Id", "")
                    if not re.fullmatch(r"[0-9a-f]{32}", dev) or dev != h_dev:
                        self._send_json(400, {"error": "invalid_argument", "error_description": "invalid captcha_sign"})
                        return
                    self._send_json(200, {"captcha_token": "app-cap-ok", "expires_in": 300})
                    return
                self._send_json(404, {"error": "not_found"})

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        print(server.server_address[1], flush=True)
        server.serve_forever()
        """
        let scriptFile = tempDir.appendingPathComponent("mock_xunlei.py")
        try script.write(to: scriptFile, atomically: true, encoding: .utf8)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [scriptFile.path]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()
        try proc.run()
        serverProcess = proc

        var lineData = Data()
        let handle = outPipe.fileHandleForReading
        while true {
            let byte = handle.readData(ofLength: 1)
            if byte.isEmpty || byte[0] == 10 { break }
            lineData.append(byte)
        }
        let port = Int(String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0") ?? 0
        XCTAssertGreaterThan(port, 0)
        serverPort = port
        return port
    }

    func testDeviceSignFormat() throws {
        let devId = "0123456789abcdef0123456789abcdef"
        let sign = try XunleiProtocol.deviceSign(deviceId: devId)
        XCTAssertTrue(sign.hasPrefix("div101." + devId))
        XCTAssertEqual(sign.count, 71)
    }

    func testCaptchaSignDeterministic() throws {
        let devId = "0123456789abcdef0123456789abcdef"
        let ts = "1700000000000"
        let s1 = try XunleiProtocol.captchaSign(deviceId: devId, timestamp: ts)
        let s2 = try XunleiProtocol.captchaSign(deviceId: devId, timestamp: ts)
        XCTAssertEqual(s1, s2)
        XCTAssertTrue(s1.hasPrefix("1."))
        XCTAssertEqual(s1.count, 34)
    }

    func testPeerIdFormat() {
        let peer = XunleiProtocol.peerIdFor(deviceId: "abc")
        XCTAssertEqual(peer.count, 32)
    }

    func testDeviceIdNormalizationHelpers() {
        let valid32 = "0123456789abcdef0123456789abcdef"
        XCTAssertTrue(XunleiProtocol.isAppDeviceId(valid32))
        XCTAssertFalse(XunleiProtocol.isAppDeviceId(valid32.uppercased()))
        XCTAssertFalse(XunleiProtocol.isAppDeviceId(valid32 + valid32))
        XCTAssertFalse(XunleiProtocol.isAppDeviceId("wdi10." + valid32 + valid32))

        XCTAssertEqual(
            XunleiProtocol.normalizeCookieDeviceId("div101." + valid32 + "fedcba"),
            valid32
        )
        XCTAssertEqual(XunleiProtocol.normalizeCookieDeviceId("  "), nil)

        XCTAssertEqual(XunleiProtocol.normalizeAppDeviceId(valid32), valid32)
        let from64 = XunleiProtocol.normalizeAppDeviceId("wdi10." + valid32 + "00112233")
        XCTAssertEqual(from64, valid32)
        let hashed = XunleiProtocol.normalizeAppDeviceId("non-hex-device-id-value")
        XCTAssertTrue(XunleiProtocol.isAppDeviceId(hashed))
    }

    func testWebTokenPrefersCaptchaRefresherAndPersistsDeviceId() async throws {
        let port = try startMockXunleiServer()
        let provider = XunleiProvider(
            apiBase: "http://127.0.0.1:\(port)",
            authBase: "http://127.0.0.1:\(port)"
        )
        let cbBox = XunleiCallbackBox()
        provider.setCredentialUpdateHandler { kind, key, cred, _ in
            Task { await cbBox.record(kind, key, cred) }
        }
        provider.setCaptchaRefresher { _ in
            XunleiWebCaptchaResult(captchaToken: "web-cap-primary", primaryDeviceId: "wdi10.primary", altDeviceId: nil)
        }

        let jwt = makeFakeJWT(aud: XunleiConstants.webClientId)
        let acc = PanAccount(
            id: "xl-web-1",
            panKind: .xunlei,
            credential: XunleiProvider.encodeCredential(accessToken: jwt, deviceId: "old-bad-dev")
        )
        let entry = PanFileEntry(fid: "file-web-1", name: "demo.zip", size: 100)
        let res = try await provider.resolveDownloadLinks(files: [entry], shareSession: nil, account: acc, noSave: true, saveFolderName: "GeZi")

        XCTAssertEqual(res.links.first?.url, "https://cdn.xunlei.com/demo.zip")
        try await Task.sleep(nanoseconds: 100_000_000)
        let latest = await cbBox.latest()
        XCTAssertEqual(latest?.0, .xunlei)
        XCTAssertEqual(latest?.1, "xl-web-1")
        let parsed = XunleiProvider.parseCredential(latest?.2 ?? "")
        XCTAssertEqual(parsed.deviceId, "wdi10.primary")
        XCTAssertEqual(parsed.captchaToken, "web-cap-primary")
    }

    func testWebTokenRetriesWithAltDeviceIdOnCaptchaInvalid() async throws {
        let port = try startMockXunleiServer()
        let provider = XunleiProvider(
            apiBase: "http://127.0.0.1:\(port)",
            authBase: "http://127.0.0.1:\(port)"
        )
        provider.setCaptchaRefresher { _ in
            XunleiWebCaptchaResult(
                captchaToken: "web-cap-alt",
                primaryDeviceId: "wdi10.wrongprimary",
                altDeviceId: "alt32hexdeviceid0000000000000000"
            )
        }

        let jwt = makeFakeJWT(aud: XunleiConstants.webClientId)
        let acc = PanAccount(
            id: "xl-web-alt",
            panKind: .xunlei,
            credential: XunleiProvider.encodeCredential(accessToken: jwt, deviceId: "old-dev")
        )
        let entry = PanFileEntry(fid: "file-web-alt", name: "alt.zip", size: 100)
        let res = try await provider.resolveDownloadLinks(files: [entry], shareSession: nil, account: acc, noSave: true, saveFolderName: "GeZi")

        XCTAssertEqual(res.links.first?.url, "https://cdn.xunlei.com/alt.zip")
    }

    func testAppTokenNormalizes64HexDeviceIdForCaptchaInit() async throws {
        let port = try startMockXunleiServer()
        let provider = XunleiProvider(
            apiBase: "http://127.0.0.1:\(port)",
            authBase: "http://127.0.0.1:\(port)"
        )

        let jwt = makeFakeJWT(aud: XunleiConstants.appClientId)
        let bad64Hex = String(repeating: "a", count: 64)
        let acc = PanAccount(
            id: "xl-app-1",
            panKind: .xunlei,
            credential: XunleiProvider.encodeCredential(accessToken: jwt, deviceId: bad64Hex)
        )
        let entry = PanFileEntry(fid: "file-app-1", name: "app.zip", size: 100)
        let res = try await provider.resolveDownloadLinks(files: [entry], shareSession: nil, account: acc, noSave: true, saveFolderName: "GeZi")

        XCTAssertEqual(res.links.first?.url, "https://cdn.xunlei.com/app.zip")
    }

    func testWebToken401RecoversRotatedTokensFromCaptchaRefresher() async throws {
        let port = try startMockXunleiServer()
        let provider = XunleiProvider(
            apiBase: "http://127.0.0.1:\(port)",
            authBase: "http://127.0.0.1:\(port)"
        )
        let cbBox = XunleiCallbackBox()
        provider.setCredentialUpdateHandler { kind, key, cred, _ in
            Task { await cbBox.record(kind, key, cred) }
        }
        let recoveredJwt = makeFakeJWT(aud: XunleiConstants.webClientId) + ".recovered-token"
        provider.setCaptchaRefresher { req in
            XCTAssertTrue(req.preferFreshTokens)
            return XunleiWebCaptchaResult(
                captchaToken: "web-cap-fresh",
                primaryDeviceId: "wdi10.recovered",
                altDeviceId: nil,
                accessToken: recoveredJwt,
                refreshToken: "new-rt-from-web"
            )
        }

        let expiredJwt = makeFakeJWT(aud: XunleiConstants.webClientId) + ".expired-token"
        let acc = PanAccount(
            id: "xl-recover-1",
            panKind: .xunlei,
            credential: XunleiProvider.encodeCredential(accessToken: expiredJwt, refreshToken: "stale-rt", deviceId: "wdi10.old")
        )
        let entry = PanFileEntry(fid: "file-auth-recover", name: "recover.zip", size: 100)
        let res = try await provider.resolveDownloadLinks(files: [entry], shareSession: nil, account: acc, noSave: true, saveFolderName: "GeZi")

        XCTAssertEqual(res.links.first?.url, "https://cdn.xunlei.com/recover.zip")
        try await Task.sleep(nanoseconds: 100_000_000)
        let latest = await cbBox.latest()
        let parsed = XunleiProvider.parseCredential(latest?.2 ?? "")
        XCTAssertEqual(parsed.accessToken, recoveredJwt)
        XCTAssertEqual(parsed.refreshToken, "new-rt-from-web")
        XCTAssertEqual(parsed.deviceId, "wdi10.recovered")
    }

    func testShareParseFallsBackToAnonymousWhenRefreshFails400() async throws {
        let port = try startMockXunleiServer()
        let provider = XunleiProvider(
            apiBase: "http://127.0.0.1:\(port)",
            authBase: "http://127.0.0.1:\(port)"
        )
        provider.setCaptchaRefresher { _ in
            XunleiWebCaptchaResult(
                captchaToken: "web-cap-anon",
                primaryDeviceId: "wdi10.anon",
                altDeviceId: nil
            )
        }

        let expiredJwt = makeFakeJWT(aud: XunleiConstants.webClientId) + ".expired-token"
        let acc = PanAccount(
            id: "xl-anon-fallback",
            panKind: .xunlei,
            credential: XunleiProvider.encodeCredential(accessToken: expiredJwt, refreshToken: "stale-rt", deviceId: "wdi10.old")
        )
        let ref = PanShareRef(kind: .xunlei, shareId: "VP8PEPNvVnyUgHPq5Lk6W02sA1", passcode: "tkk2", rawUrl: "https://pan.xunlei.com/s/VP8PEPNvVnyUgHPq5Lk6W02sA1?pwd=tkk2")
        let session = try await provider.parseShare(ref, account: acc)
        XCTAssertEqual(session.title, "Demo Share")
        XCTAssertEqual(session.stoken, "pct-1")

        let files = try await provider.listShareFiles(session: session, parentFid: "", account: acc)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files.first?.name, "shared.zip")
    }

    func testVerifyAccountRejectsExpiredCandidateAndAcceptsFreshCandidate() async throws {
        let port = try startMockXunleiServer()
        let provider = XunleiProvider(
            apiBase: "http://127.0.0.1:\(port)",
            authBase: "http://127.0.0.1:\(port)"
        )

        let expiredJwt = makeFakeJWT(aud: XunleiConstants.webClientId) + ".expired-token"
        let expiredAcc = PanAccount(
            id: "xl-verify-expired",
            panKind: .xunlei,
            credential: XunleiProvider.encodeCredential(accessToken: expiredJwt, refreshToken: "stale-rt", deviceId: "wdi10.old")
        )
        let expiredResult = await provider.verifyAccount(expiredAcc)
        XCTAssertFalse(expiredResult.isValid)
        XCTAssertEqual(expiredResult.account.status, .needsRenew)

        let freshJwt = makeFakeJWT(aud: XunleiConstants.webClientId) + ".recovered-token"
        let freshAcc = PanAccount(
            id: "xl-verify-fresh",
            panKind: .xunlei,
            credential: XunleiProvider.encodeCredential(accessToken: freshJwt, refreshToken: "new-rt", deviceId: "wdi10.fresh")
        )
        let freshResult = await provider.verifyAccount(freshAcc)
        XCTAssertTrue(freshResult.isValid)
        XCTAssertEqual(freshResult.account.nickname, "FreshUser")
        XCTAssertEqual(freshResult.account.status, .loggedIn)
    }
}
