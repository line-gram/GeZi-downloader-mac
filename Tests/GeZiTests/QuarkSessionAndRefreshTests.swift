import Foundation
import XCTest
@testable import GeZiCore
@testable import GeZiProviders

private actor CookieCallbackBox {
    var events: [(kind: PanKind, accountKey: String, cookie: String, refreshedAt: String?)] = []

    func record(kind: PanKind, accountKey: String, cookie: String, refreshedAt: String?) {
        events.append((kind, accountKey, cookie, refreshedAt))
    }

    func latest() -> (kind: PanKind, accountKey: String, cookie: String, refreshedAt: String?)? {
        events.last
    }
}

final class QuarkSessionAndRefreshTests: XCTestCase {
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

    private func startMockQuarkServer() throws -> Int {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("gezi-quark-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let script = """
        import http.server, json, threading

        state = {
            "download_calls": 0,
            "config_calls": 0,
            "mode": "set_cookie"
        }
        lock = threading.Lock()

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format, *args): pass

            def _read_json(self):
                length = int(self.headers.get("Content-Length", "0"))
                if length <= 0:
                    return {}
                return json.loads(self.rfile.read(length).decode("utf-8"))

            def _send_json(self, code, payload, extra_headers=None):
                body = json.dumps(payload).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                if extra_headers:
                    for k, v in extra_headers:
                        self.send_header(k, v)
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                if self.path.startswith("/1/clouddrive/config"):
                    cookie = self.headers.get("Cookie", "")
                    with lock:
                        state["config_calls"] += 1
                    # Upstream contract: __puus must be stripped to mint a fresh one
                    if "__puus=" in cookie:
                        self._send_json(200, {"status": 200, "code": 0, "data": {}})
                        return
                    self._send_json(200, {"status": 200, "code": 0, "data": {}}, [
                        ("Set-Cookie", "__puus=fresh-puus-after-412; Path=/; HttpOnly"),
                        ("Set-Cookie", "__pugs=fresh-pugs-after-412; Path=/; HttpOnly")
                    ])
                    return
                self._send_json(404, {"status": 404, "code": 404, "message": "not found"})

            def do_POST(self):
                if self.path.startswith("/test/reset"):
                    body = self._read_json()
                    with lock:
                        state["download_calls"] = 0
                        state["config_calls"] = 0
                        state["mode"] = body.get("mode", "set_cookie")
                    self._send_json(200, {"ok": True})
                    return

                if self.path.startswith("/1/clouddrive/file/download"):
                    cookie = self.headers.get("Cookie", "")
                    with lock:
                        state["download_calls"] += 1
                        call_no = state["download_calls"]
                        mode = state["mode"]

                    if mode == "set_cookie":
                        self._send_json(200, {
                            "status": 200,
                            "code": 0,
                            "data": [{
                                "fid": "fid-1",
                                "file_name": "demo.mp4",
                                "size": 1024,
                                "download_url": "https://dl-pc-zb.quark.cn/file/demo.mp4?auth_key=1893456000-0-0-abc"
                            }]
                        }, [
                            ("Set-Cookie", "__puus=fresh-puus-2; Path=/; Domain=.quark.cn"),
                            ("Set-Cookie", "__pugs=fresh-pugs-2; Path=/; Domain=.quark.cn")
                        ])
                        return

                    if mode == "412_then_refresh":
                        if "fresh-puus-after-412" not in cookie:
                            self._send_json(412, {
                                "status": 412,
                                "code": 412,
                                "message": "precondition failed"
                            })
                            return
                        self._send_json(200, {
                            "status": 200,
                            "code": 0,
                            "data": [{
                                "fid": "fid-2",
                                "file_name": "retry.mp4",
                                "size": 2048,
                                "download_url": "https://dl-pc-zb.quark.cn/file/retry.mp4?auth_key=1893456000-0-0-def"
                            }]
                        })
                        return

                self._send_json(404, {"status": 404, "code": 404, "message": "unknown"})

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        print(server.server_address[1], flush=True)
        server.serve_forever()
        """
        let scriptFile = tempDir.appendingPathComponent("mock_quark.py")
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

    private func setServerMode(_ mode: String) async throws {
        let url = URL(string: "http://127.0.0.1:\(serverPort)/test/reset")!
        _ = try await PanHttp.send(method: "POST", url: url, headers: [:], jsonBody: ["mode": mode])
    }

    func testExtractSetCookiesHandlesFoldedExpiresAndFiltersEmptyAttributes() {
        let url = URL(string: "https://drive-pc.quark.cn/1/clouddrive/file/download")!
        let headers: [String: String] = [
            "Set-Cookie": "__puus=abc123; Expires=Sat, 19 Dec 2026 15:00:00 GMT; Path=/; HttpOnly, __pugs=xyz789; Max-Age=3600; Path=/, empty_key=; Path=/, deleted=; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/"
        ]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        let parsed = PanHttp.extractSetCookies(from: response)

        XCTAssertEqual(parsed["__puus"], "abc123")
        XCTAssertEqual(parsed["__pugs"], "xyz789")
        XCTAssertNil(parsed["empty_key"])
        XCTAssertNil(parsed["deleted"])
        XCTAssertNil(parsed["Expires"])
        XCTAssertNil(parsed["Path"])
        XCTAssertNil(parsed["Max-Age"])
    }

    func testDownloadHeadersUseWildcardAcceptForQuarkAndUc() {
        let quarkHeaders = PanClientProfile.for(.quark).downloadHeaders(cookie: "__pus=a; __puus=b")
        XCTAssertEqual(quarkHeaders["Accept"], "*/*")
        XCTAssertEqual(quarkHeaders["Referer"], "https://pan.quark.cn/")
        XCTAssertEqual(quarkHeaders["Cookie"], "__pus=a; __puus=b")

        let ucHeaders = PanClientProfile.for(.uc).downloadHeaders(cookie: "__pus=c; __puus=d")
        XCTAssertEqual(ucHeaders["Accept"], "*/*")
        XCTAssertEqual(ucHeaders["Referer"], "https://drive.uc.cn/")
        XCTAssertEqual(ucHeaders["Cookie"], "__pus=c; __puus=d")
    }

    func testLinkQualityDoesNotTreatQuarkAuthKeyAsExpired() {
        let soonTs = Int64(Date().timeIntervalSince1970) + 300
        let quarkURL = "https://dl-pc-zb.quark.cn/file/video.mp4?auth_key=\(soonTs)-0-0-0123456789abcdef"
        XCTAssertTrue(LinkQuality.hasAdequateLifetime(quarkURL))
        XCTAssertGreaterThanOrEqual(LinkQuality.score(quarkURL), 130)

        let expiredTs = Int64(Date().timeIntervalSince1970) - 60
        let expiredOSS = "https://oss.example.com/file.mp4?Expires=\(expiredTs)&Signature=abc"
        XCTAssertFalse(LinkQuality.hasAdequateLifetime(expiredOSS))
        XCTAssertLessThan(LinkQuality.score(expiredOSS), 0)
    }

    func testQuarkProviderAbsorbsSetCookieFromFileDownload() async throws {
        let port = try startMockQuarkServer()
        try await setServerMode("set_cookie")

        let provider = QuarkProvider(
            apiBase: "http://127.0.0.1:\(port)",
            accountURL: "http://127.0.0.1:\(port)/account/info",
            configURL: "http://127.0.0.1:\(port)/1/clouddrive/config?pr=ucpro&fr=pc"
        )
        let box = CookieCallbackBox()
        provider.setCredentialUpdateHandler { kind, key, cookie, refreshedAt in
            Task {
                await box.record(kind: kind, accountKey: key, cookie: cookie, refreshedAt: refreshedAt)
            }
        }

        let acc = PanAccount(id: "acc-q1", panKind: .quark, credential: "__pus=pus-1; __puus=stale-puus-1")
        let entry = PanFileEntry(fid: "fid-1", name: "demo.mp4", size: 1024)
        let res = try await provider.resolveDownloadLinks(
            files: [entry],
            shareSession: nil,
            account: acc,
            noSave: true,
            saveFolderName: "GeZi"
        )

        XCTAssertEqual(res.links.count, 1)
        let dlCookie = res.links[0].headers["Cookie"] ?? ""
        XCTAssertTrue(dlCookie.contains("__puus=fresh-puus-2"), "Expected fresh __puus in download headers, got: \(dlCookie)")
        XCTAssertTrue(dlCookie.contains("__pugs=fresh-pugs-2"), "Expected fresh __pugs in download headers, got: \(dlCookie)")
        XCTAssertEqual(res.links[0].headers["Accept"], "*/*")

        try await Task.sleep(nanoseconds: 100_000_000)
        let event = await box.latest()
        XCTAssertEqual(event?.kind, .quark)
        XCTAssertEqual(event?.accountKey, "acc-q1")
        XCTAssertTrue(event?.cookie.contains("__puus=fresh-puus-2") ?? false)
    }

    func testQuarkProviderRefreshesPuusOn412AndRetries() async throws {
        let port = try startMockQuarkServer()
        try await setServerMode("412_then_refresh")

        let provider = QuarkProvider(
            apiBase: "http://127.0.0.1:\(port)",
            accountURL: "http://127.0.0.1:\(port)/account/info",
            configURL: "http://127.0.0.1:\(port)/1/clouddrive/config?pr=ucpro&fr=pc"
        )

        let acc = PanAccount(id: "acc-q2", panKind: .quark, credential: "__pus=pus-2; __puus=expired-puus")
        let entry = PanFileEntry(fid: "fid-2", name: "retry.mp4", size: 2048)
        let res = try await provider.resolveDownloadLinks(
            files: [entry],
            shareSession: nil,
            account: acc,
            noSave: true,
            saveFolderName: "GeZi"
        )

        XCTAssertEqual(res.links.count, 1)
        let dlCookie = res.links[0].headers["Cookie"] ?? ""
        XCTAssertTrue(dlCookie.contains("__puus=fresh-puus-after-412"), "Expected refreshed __puus, got: \(dlCookie)")
        XCTAssertTrue(dlCookie.contains("__pugs=fresh-pugs-after-412"), "Expected refreshed __pugs, got: \(dlCookie)")
    }
}
