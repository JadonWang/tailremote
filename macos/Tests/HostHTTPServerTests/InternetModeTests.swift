import CTailRTC
import Foundation
import XCTest
@testable import TailRemote

final class InternetModeTests: XCTestCase {
    private let origin = "https://mac.example.ts.net:8443"
    private let host = "mac.example.ts.net:8443"
    private var root: URL!
    private var server: HostHTTPServer!
    private var runTask: Task<Void, Error>!
    private var config = InternetConfig()
    private var port: UInt16 = 0

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TailRemote-internet-\(UUID())")
        let web = root.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        try Data("""
        <!doctype html><html><head><link rel="manifest" href="/viewer.webmanifest">\
        <link rel="apple-touch-icon" href="/icon-180.png"><script></script></head></html>
        """.utf8).write(to: web.appendingPathComponent("index.html"))
        try FileManager.default.createDirectory(at: web.appendingPathComponent("i18n"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: web.appendingPathComponent("i18n/zh-Hant.json"))
        try Data("app".utf8).write(to: web.appendingPathComponent("app.js"))
        try Data("png".utf8).write(to: web.appendingPathComponent("icon-180.png"))
        server = HostHTTPServer(
            webRoot: web,
            port: 0,
            handler: { req in
                try .json(["internet": req.internet, "direct": req.direct, "local": req.local, "client": req.clientIP ?? ""])
            },
            createUpload: { _, _, _, _, _, _ in throw PlatformError("unused", status: 500) },
            downloadLookup: { _ in nil }
        )
        runTask = Task { try await server.run() }
        try await server.waitUntilListening()
        config.enabled = true
        config.token = InternetConfig.generateToken()
        await server.setInternetOrigin(origin)
        try await server.configureInternet(config, port: 0)
        port = try await XCTUnwrapAsync(await server.internetListeningPort)
    }

    override func tearDown() async throws {
        await server.stop()
        runTask.cancel()
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func XCTUnwrapAsync<T>(_ value: T?) async throws -> T { try XCTUnwrap(value) }

    private func request(_ path: String, method: String = "GET", host: String? = nil,
                         headers: [String: String] = [:], body: String = "") throws -> WireResponse {
        let client = try TCPClient(port: port)
        var lines = ["\(method) \(path) HTTP/1.1", "Host: \(host ?? self.host)", "Connection: close"]
        for (k, v) in headers { lines.append("\(k): \(v)") }
        if !body.isEmpty { lines.append("Content-Length: \(body.utf8.count)") }
        try client.write(lines.joined(separator: "\r\n") + "\r\n\r\n" + body)
        return try client.response()
    }

    private var cookie: [String: String] { ["Cookie": "a=b; tr_wan=\(config.token)"] }

    func testStrangersSeeNothing() throws {
        for path in ["/", "/display/1", "/t/WRONG", "/t/\(config.token)X"] {
            let response = try request(path)
            XCTAssertEqual(response.status, 404, path)
            XCTAssertNil(response.headers["set-cookie"], path)
            XCTAssertFalse(String(decoding: response.body, as: UTF8.self).contains("__trInitialStatus"), path)
        }
        XCTAssertEqual(try request("/app.js").status, 404)
        XCTAssertEqual(try request("/api/status").status, 401)
        XCTAssertEqual(try request("/api/status", headers: ["Cookie": "tr_wan=WRONG"]).status, 401)
        XCTAssertEqual(try request("/t/WRONG/icon-180.png").status, 404)
    }

    func testOtherHostNamesAreRefused() throws {
        XCTAssertEqual(try request("/t/\(config.token)", host: "evil.example").status, 404)
        XCTAssertEqual(try request("/api/status", host: "127.0.0.1:\(port)", headers: cookie).status, 404)
    }

    func testLinkOpensPageThatKeepsToken() throws {
        for path in ["/t/\(config.token)", "/t/\(config.token)/", "/t/\(config.token)/display/1"] {
            let response = try request(path)
            XCTAssertEqual(response.status, 200, path)
            let set = try XCTUnwrap(response.headers["set-cookie"])
            XCTAssertTrue(set.hasPrefix("tr_wan=\(config.token); HttpOnly; Secure"), set)
            let html = String(decoding: response.body, as: UTF8.self)
            XCTAssertTrue(html.contains("href=\"/t/\(config.token)/viewer.webmanifest\""))
            XCTAssertTrue(html.contains("href=\"/t/\(config.token)/icon-180.png\""))
            XCTAssertTrue(html.contains("\"internet\":true"))
        }
        let manifest = try request("/t/\(config.token)/viewer.webmanifest")
        XCTAssertEqual(manifest.json["start_url"] as? String, "/t/\(config.token)")
        XCTAssertEqual(try request("/t/\(config.token)/icon-180.png").status, 200)
    }

    func testPastedLinkAndOldAddressesLeadToTheLink() throws {
        let link = "https%3A%2F%2Fmac.example.ts.net%3A8443%2Ft%2F\(config.token)%2Fdisplay%2F1"
        for value in [config.token, link] {
            let response = try request("/?k=\(value)")
            XCTAssertEqual(response.status, 302)
            XCTAssertEqual(response.headers["location"], "/t/\(config.token)")
        }
        XCTAssertEqual(try request("/?k=WRONG").status, 404)
        XCTAssertEqual(try request("/display/1", headers: cookie).headers["location"], "/t/\(config.token)/display/1")
    }

    func testCookieGivesAccessButNotAsLocal() throws {
        XCTAssertEqual(try request("/app.js", headers: cookie).status, 200)
        XCTAssertEqual(try request("/i18n/zh-Hant.json?v=1", headers: cookie).status, 200)
        XCTAssertEqual(try request("/i18n/../index.json", headers: cookie).status, 404)
        let status = try request("/api/status", headers: cookie).json
        XCTAssertEqual(status["internet"] as? Bool, true)
        XCTAssertEqual(status["direct"] as? Bool, true)
        XCTAssertEqual(status["local"] as? Bool, false)
        XCTAssertEqual(status["client"] as? String, "internet")
    }

    func testChangesNeedTheRightOrigin() throws {
        XCTAssertEqual(try request("/api/offer", method: "POST", headers: cookie, body: "{}").status, 403)
        var headers = cookie
        headers["Origin"] = "https://evil.example"
        XCTAssertEqual(try request("/api/offer", method: "POST", headers: headers, body: "{}").status, 403)
        headers["Origin"] = origin
        XCTAssertEqual(try request("/api/offer", method: "POST", headers: headers, body: "{}").status, 200)
    }

    func testNewTokenAndSwitchingOffRevokeAccess() async throws {
        let old = cookie
        config.token = InternetConfig.generateToken()
        try await server.configureInternet(config, port: 0)
        XCTAssertEqual(try request("/api/status", headers: old).status, 401)
        XCTAssertEqual(try request("/api/status", headers: cookie).status, 200)
        config.enabled = false
        try await server.configureInternet(config, port: 0)
        XCTAssertThrowsError(try request("/api/status", headers: cookie))
    }

    @MainActor
    func testControlIsLocalOnlyAndStatusTellsTheViewer() async throws {
        let host = HostController()
        var remote = HostRequest(method: "POST", path: "/api/wan", body: Data("{}".utf8), local: false, direct: true,
                                 directToken: nil, clientIP: "internet", hostHeader: nil)
        remote.internet = true
        let refused = await host.handle(remote)
        XCTAssertEqual(refused.status, 403)
        let ice = HostRequest(method: "GET", path: "/api/ice", body: Data(), local: false, direct: true,
                              directToken: nil, clientIP: nil, hostHeader: nil)
        let plain = await host.handle(ice)
        XCTAssertEqual(plain.status, 404)
        var internetICE = ice
        internetICE.internet = true
        let servers = await host.handle(internetICE)
        XCTAssertEqual(servers.status, 200)
        XCTAssertTrue(String(decoding: servers.body, as: UTF8.self).contains("stun:"))
    }

    func testSettingsAndTokens() throws {
        let url = root.appendingPathComponent("settings.json")
        XCTAssertEqual(SettingsStore.loadInternet(from: url), InternetConfig())
        config.turnURL = "turn:relay.example:3478"
        try SettingsStore.saveInternet(config, to: url)
        XCTAssertEqual(SettingsStore.loadInternet(from: url), config)
        XCTAssertEqual(config.token.count, 20)
        XCTAssertNotEqual(InternetConfig.generateToken(), InternetConfig.generateToken())
        XCTAssertFalse(InternetConfig(dictionary: ["enabled": true, "token": "short"]).enabled)
        XCTAssertEqual(HostHTTPServer.pastedToken(" https://a/t/ABC/display/1?x "), "ABC")
        XCTAssertEqual(HostHTTPServer.pastedToken(" ABC\n"), "ABC")
        XCTAssertEqual(InternetMode.consentURL(in: "Visit:\n\n   https://login.tailscale.com/f/funnel?node=x\n"),
                       "https://login.tailscale.com/f/funnel?node=x")
    }

    func testPublicAddressFromStun() async {
        // Needs a network; the result depends on it, a crash or hang does not.
        let nat = await InternetMode.probeNAT()
        print("NAT:", nat)
        XCTAssertTrue(["unknown", "single", "cone", "symmetric"].contains(nat))
    }

    /// Plays a tone as if from a viewer, and holds it so that CI can record the microphone.
    func testMicrophone() async throws {
        let owner = UnsafeRawPointer(bitPattern: 1)
        var packet = [UInt8](repeating: 0, count: 640)
        print("microphone driver:", tr_mic_available())
        let seconds = Int(ProcessInfo.processInfo.environment["TR_MIC_SECONDS"] ?? "") ?? 1
        for n in 0..<(seconds * 50) {
            for i in 0..<320 {
                let sample = Int16(12000 * sin(2 * Double.pi * 440 * Double(n * 320 + i) / 16000))
                packet[i * 2] = UInt8(truncatingIfNeeded: sample)
                packet[i * 2 + 1] = UInt8(truncatingIfNeeded: sample >> 8)
            }
            tr_mic_write(owner, packet, 320)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        tr_mic_stop(owner)
    }
}
