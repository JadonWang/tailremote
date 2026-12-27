import CTailRTC
import Darwin
import Foundation

/// Internet mode lets a browser on any network connect without Tailscale.
///
/// The page and signalling come in through a public HTTPS address (Tailscale Funnel) that
/// forwards to a separate loopback listener, on which everything requires a long token.
/// The tokenless tailnet address stays private. Video and input never pass through the
/// Funnel: STUN tells both sides their public address and WebRTC punches through the
/// routers, or uses a TURN relay if one is set up.
struct InternetConfig: Equatable, Sendable {
    /// 100 bits: guessing is hopeless, so no lockout is needed that strangers could use
    /// to shut the owner out.
    static let tokenLength = 20

    var enabled = false
    var token = ""
    var turnURL = "" // "", "cloudflare" or a turn:/turns: URL
    var turnUser = "" // for Cloudflare: the key id
    var turnSecret = ""

    static func generateToken() -> String {
        var token = ""
        while token.count < tokenLength { token += DirectNetworkConfig.generateToken() }
        return String(token.prefix(tokenLength))
    }

    var dictionary: [String: Any] {
        ["enabled": enabled, "token": token, "turnUrl": turnURL, "turnUser": turnUser, "turnSecret": turnSecret]
    }

    init() {}

    init(dictionary dict: [String: Any]) {
        enabled = JSONObject.bool(dict, "enabled") == true
        token = dict["token"] as? String ?? ""
        turnURL = dict["turnUrl"] as? String ?? ""
        turnUser = dict["turnUser"] as? String ?? ""
        turnSecret = dict["turnSecret"] as? String ?? ""
        if token.utf8.count != Self.tokenLength {
            token = ""
            enabled = false
        }
    }
}

extension SettingsStore {
    static func loadInternet(from url: URL = defaultURL) -> InternetConfig {
        InternetConfig(dictionary: readDictionary(from: url)["internet"] as? [String: Any] ?? [:])
    }

    static func saveInternet(_ config: InternetConfig, to url: URL = defaultURL) throws {
        try update(at: url) { $0["internet"] = config.dictionary }
    }
}

enum InternetMode {
    static let localPort: UInt16 = 17582
    static let remotePort = 8443 // Funnel allows only 443, 8443 and 10000
    /// Stands in for the viewer's address, which can change during a session.
    static let clientIP = "internet"

    /// "https://host[:port]" of another HTTPS proxy in front of 127.0.0.1:17582, instead of Funnel.
    static let customOrigin: String? = {
        guard let url = ProcessInfo.processInfo.environment["TAILREMOTE_WAN_URL"], url.hasPrefix("https://") else { return nil }
        return url.hasSuffix("/") ? String(url.dropLast()) : url
    }()

    static func origin(for access: TSAccess?) -> String? {
        customOrigin ?? access?.url.host.map { "https://\($0):\(remotePort)" }
    }

    // MARK: Public addresses

    struct StunServer: Sendable {
        let ip: String
        let port: UInt16
    }

    static let stunHosts: [(host: String, port: UInt16)] = [
        ("stun.cloudflare.com", 3478), ("stun.l.google.com", 19302),
        ("stun.chat.bilibili.com", 3478), ("stun.sipgate.net", 10000)
    ]

    private static let stunCache = StunCache()

    private final class StunCache: @unchecked Sendable {
        private let lock = NSLock()
        private var servers: [StunServer] = []
        private var resolvedAt = Date.distantPast

        /// Resolving can take seconds on a bad network, so the answer is kept a while.
        func get() -> [StunServer] {
            lock.withLock {
                if servers.isEmpty || Date().timeIntervalSince(resolvedAt) > 30 * 60 {
                    let fresh = InternetMode.stunHosts.compactMap { host, port in
                        InternetMode.resolveIPv4(host).map { StunServer(ip: $0, port: port) }
                    }
                    if !fresh.isEmpty {
                        servers = fresh
                        resolvedAt = Date()
                    }
                }
                return servers
            }
        }
    }

    private static func resolveIPv4(_ host: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(first) }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen, &buffer, socklen_t(buffer.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(cString: buffer)
    }

    struct RTCHandle: @unchecked Sendable {
        let rtc: OpaquePointer
    }

    /// Learns the session's public address. Blocks for up to 1.2 seconds, plus DNS.
    @discardableResult
    static func gather(_ handle: RTCHandle) -> tailrtc_nat_t {
        let servers = stunCache.get()
        guard !servers.isEmpty else { return TAILRTC_NAT_UNKNOWN }
        let strings = servers.map { strdup($0.ip) }
        defer { strings.forEach { free($0) } }
        let ips: [UnsafePointer<CChar>?] = strings.map { $0.map { UnsafePointer($0) } }
        let ports = servers.map(\.port)
        return ips.withUnsafeBufferPointer { ipsBuffer in
            ports.withUnsafeBufferPointer { portsBuffer in
                tailrtc_gather_reflexive(handle.rtc, ipsBuffer.baseAddress, portsBuffer.baseAddress, servers.count, 1200)
            }
        }
    }

    static func natName(_ nat: tailrtc_nat_t) -> String {
        switch nat {
        case TAILRTC_NAT_SINGLE: return "single"
        case TAILRTC_NAT_CONE: return "cone"
        case TAILRTC_NAT_SYMMETRIC: return "symmetric"
        default: return "unknown"
        }
    }

    static func probeNAT() async -> String {
        await Task.detached(priority: .userInitiated) { () -> String in
            var config = tailrtc_config_t()
            guard let rtc = tailrtc_create(&config) else { return "unknown" }
            defer { tailrtc_destroy(rtc) }
            return natName(gather(RTCHandle(rtc: rtc)))
        }.value
    }

    /// Public IPv6 addresses need no hole punching beyond the firewall's.
    static func publicIPv6Addresses(limit: Int = 4) -> [String] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(first) }
        var found: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor, found.count < limit {
            defer { cursor = current.pointee.ifa_next }
            guard Int32(current.pointee.ifa_flags) & IFF_UP != 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET6) else { continue }
            var v6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            let lead = withUnsafeBytes(of: &v6) { $0[0] }
            guard lead & 0xE0 == 0x20 else { continue } // 2000::/3
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &v6, &buffer, socklen_t(buffer.count)) != nil else { continue }
            let ip = String(cString: buffer)
            if !found.contains(ip) { found.append(ip) }
        }
        return found
    }

    // MARK: ICE servers for the browser

    static func iceServers(_ config: InternetConfig) async -> [[String: Any]] {
        if config.turnURL == "cloudflare", let servers = await CloudflareTURN.shared.servers(config) {
            return servers
        }
        // Browsers slow down with many servers.
        var servers: [[String: Any]] = stunHosts.prefix(3).map { ["urls": "stun:\($0.host):\($0.port)"] }
        if !config.turnURL.isEmpty, config.turnURL != "cloudflare" {
            servers.append(["urls": config.turnURL, "username": config.turnUser, "credential": config.turnSecret])
        }
        return servers
    }

    static func turnState(_ config: InternetConfig) async -> String {
        if config.turnURL.isEmpty { return "none" }
        guard config.turnURL == "cloudflare" else { return "custom" }
        return await CloudflareTURN.shared.servers(config) == nil ? "cloudflare-failed" : "cloudflare"
    }

    /// Cloudflare hands out short-lived relay credentials for a key; the key itself never
    /// leaves this computer.
    private actor CloudflareTURN {
        static let shared = CloudflareTURN()
        private var cached: Data?
        private var key = ""
        private var fetchedAt = Date.distantPast

        func servers(_ config: InternetConfig) async -> [[String: Any]]? {
            let wanted = config.turnUser + "\n" + config.turnSecret
            if wanted != key { cached = nil }
            if cached == nil || Date().timeIntervalSince(fetchedAt) > 6 * 60 * 60 {
                if let fresh = await Self.fetch(config) {
                    cached = fresh
                    key = wanted
                    fetchedAt = Date()
                }
            }
            return cached.flatMap(Self.parse)
        }

        private static func parse(_ data: Data) -> [[String: Any]]? {
            (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["iceServers"] as? [[String: Any]]
        }

        private static func fetch(_ config: InternetConfig) async -> Data? {
            guard let id = config.turnUser.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
                  let url = URL(string: "https://rtc.live.cloudflare.com/v1/turn/keys/\(id)/credentials/generate-ice-servers")
            else { return nil }
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.httpMethod = "POST"
            request.setValue("Bearer \(config.turnSecret)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("{\"ttl\":86400}".utf8)
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  parse(data) != nil else { return nil }
            return data
        }
    }

    // MARK: Tailscale Funnel

    struct FunnelError: LocalizedError {
        let errorDescription: String?
        let consentURL: String?
    }

    static func setFunnel(_ on: Bool) async throws {
        guard customOrigin == nil else { return }
        try await Task.detached(priority: .userInitiated) {
            let cli = try TSAccess.executable()
            let arguments = on
                ? ["funnel", "--bg", "--https=\(remotePort)", "http://127.0.0.1:\(localPort)"]
                : ["funnel", "--https=\(remotePort)", "off"]
            let (status, output) = try runWithTimeout(cli, arguments, seconds: 20)
            guard status != 0 else { return }
            // The first time, Tailscale prints a page to approve Funnel on, and waits for it.
            let consent = consentURL(in: output)
            throw FunnelError(
                errorDescription: consent == nil
                    ? (output.isEmpty ? "Tailscale Funnel did not start." : output)
                    : "Tailscale needs your approval for Funnel. Approve it in the browser, then try again.",
                consentURL: consent
            )
        }.value
    }

    static func consentURL(in output: String) -> String? {
        output.split(whereSeparator: { $0.isWhitespace })
            .first { $0.hasPrefix("https://login.tailscale.com/") }
            .map(String.init)
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ more: Data) { lock.withLock { data.append(more) } }
        var text: String {
            lock.withLock { String(decoding: data, as: UTF8.self) }
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func runWithTimeout(_ cli: String, _ arguments: [String], seconds: Int) throws -> (Int32, String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: cli)
        task.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "dumb" // makes Tailscale.app act as its CLI
        task.environment = environment
        task.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        let box = OutputBox()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { box.append(data) }
        }
        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }
        try task.run()
        if done.wait(timeout: .now() + .seconds(seconds)) == .timedOut {
            task.terminate()
            _ = done.wait(timeout: .now() + .seconds(2))
            pipe.fileHandleForReading.readabilityHandler = nil
            return (-1, box.text)
        }
        Thread.sleep(forTimeInterval: 0.1) // let the last output arrive
        pipe.fileHandleForReading.readabilityHandler = nil
        return (task.terminationStatus, box.text)
    }
}

// MARK: - HTTP

extension HostHTTPServer {
    private static let internetCookieName = "tr_wan"

    func httpResponseInternet(to request: HTTPRequest) async -> HostResponse {
        let token = internetToken
        guard !token.isEmpty, let origin = internetOrigin,
              let host = request.headers["host"], origin.lowercased() == "https://" + host.lowercased() else {
            return .error("Not found.", status: 404)
        }
        let isGet = request.method == "GET"
        if !isGet, request.method != "HEAD", !originMatches(request.headers["origin"], expected: origin) {
            return .error("Open this action from TailRemote.", status: 403)
        }
        let path = request.path
        let isPage = isGet && (path == "/" || path.hasPrefix("/display/"))

        if isGet, path.hasPrefix("/t/") {
            let rest = path.dropFirst(3)
            let given = String(rest.prefix { $0 != "/" })
            let tail = String(rest.dropFirst(given.count))
            guard DirectNetworkConfig.constantTimeEqual(given, token) else { return Self.linkForm() }
            switch tail {
            case "/viewer.webmanifest":
                return Self.internetManifest(token: token)
            case "/icon-180.png":
                return await internetAsset(request.replacingPath(tail), origin: origin, host: host)
            case "", "/":
                break
            default:
                guard tail.hasPrefix("/display/") else { return .error("Not found.", status: 404) }
            }
            // No redirect: the address has to keep the token for "Add to Home Screen".
            return await internetPage(request, origin: origin, host: host, token: token)
        }

        if isPage, let pasted = request.query["k"],
           DirectNetworkConfig.constantTimeEqual(Self.pastedToken(pasted), token) {
            return Self.internetRedirect(to: "/t/\(token)", token: token)
        }

        if path == "/api/auth", request.method == "POST" {
            let body = (try? await request.readBodyData(maxBytes: 4096)).flatMap { try? JSONObject.decode($0) }
            let candidate = Self.pastedToken(body?["token"] as? String ?? "")
            guard DirectNetworkConfig.constantTimeEqual(candidate, token) else {
                return .error("Incorrect passcode.", status: 401, authRequired: true)
            }
            return (try? .json(["ok": true], extraHeaders: Self.internetHeaders(token: token)))
                ?? .error("Internal error.", status: 500)
        }

        guard let cookie = Self.cookie(Self.internetCookieName, in: request),
              DirectNetworkConfig.constantTimeEqual(cookie, token) else {
            // Give passers-by nothing to look at.
            if path.hasPrefix("/api/") { return .error("Authentication required.", status: 401, authRequired: true) }
            return isPage ? Self.linkForm() : .error("Not found.", status: 404)
        }
        if isPage {
            let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "/"
            return Self.internetRedirect(to: "/t/\(token)" + (path == "/" ? "" : encoded), token: token)
        }
        return await internetAsset(request, origin: origin, host: host)
    }

    private func internetAsset(_ request: HTTPRequest, origin: String, host: String) async -> HostResponse {
        await response(to: request, local: false, direct: true, internet: true, origin: origin,
                       clientIP: InternetMode.clientIP, hostHeader: host)
    }

    private func internetPage(_ request: HTTPRequest, origin: String, host: String, token: String) async -> HostResponse {
        let base = await internetAsset(request.replacingPath("/"), origin: origin, host: host)
        guard base.status == 200, var html = String(data: base.body, encoding: .utf8) else { return base }
        // iPadOS gives a home-screen app its own cookies, and reads the manifest without any.
        for name in ["/viewer.webmanifest", "/icon-180.png"] {
            if let range = html.range(of: name) { html.replaceSubrange(range, with: "/t/\(token)\(name)") }
        }
        return HostResponse(status: 200, type: "text/html; charset=utf-8", body: Data(html.utf8),
                            extraHeaders: Self.internetHeaders(token: token))
    }

    private static func internetHeaders(token: String) -> [String: String] {
        [
            "cache-control": "no-store",
            "referrer-policy": "no-referrer",
            "set-cookie": "\(internetCookieName)=\(token); HttpOnly; Secure; SameSite=Lax; Path=/; Max-Age=2592000"
        ]
    }

    private static func internetRedirect(to location: String, token: String) -> HostResponse {
        HostResponse(status: 302, type: "text/plain", body: Data(),
                     extraHeaders: internetHeaders(token: token).merging(["location": location]) { $1 })
    }

    private static func internetManifest(token: String) -> HostResponse {
        let json = """
        {"id":"/","name":"TailRemote","short_name":"TailRemote","start_url":"/t/\(token)","scope":"/",\
        "display":"standalone","background_color":"#101114","theme_color":"#111214","icons":[\
        {"src":"/t/\(token)/icon-180.png","sizes":"180x180","type":"image/png"}]}
        """
        return HostResponse(status: 200, type: "application/manifest+json", body: Data(json.utf8))
    }

    /// For an icon or bookmark that has lost its token: the link can be pasted here.
    private static func linkForm() -> HostResponse {
        let page = """
        <!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'>\
        <meta name=robots content=noindex><title>Link needed</title>\
        <form action=/ style='font:18px system-ui;max-width:26em;margin:20vh auto;padding:0 1em'>\
        <p>請貼上完整連結或令牌<br>Paste the full link or its token</p>\
        <input name=k autocomplete=off autocapitalize=characters autofocus \
        style='font:inherit;width:100%;box-sizing:border-box;padding:.5em'>\
        <p><button style='font:inherit;padding:.4em 1.4em'>OK</button></form>
        """
        return HostResponse(status: 404, type: "text/html; charset=utf-8", body: Data(page.utf8),
                            extraHeaders: ["referrer-policy": "no-referrer"])
    }

    /// The token in a pasted link, or the text itself.
    static func pastedToken(_ text: String) -> String {
        var rest = text[...]
        if let marker = text.range(of: "/t/") { rest = text[marker.upperBound...] }
        let trimmed = rest.drop { $0.isWhitespace }
        return String(trimmed.prefix { !$0.isWhitespace && $0 != "/" && $0 != "?" && $0 != "#" })
    }

    private static func cookie(_ name: String, in request: HTTPRequest) -> String? {
        for part in (request.headers["cookie"] ?? "").split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(name + "=") { return String(trimmed.dropFirst(name.count + 1)) }
        }
        return nil
    }
}

// MARK: - Control

extension HostController {
    private func internetURL() -> String? {
        guard internetConfig.enabled, let origin = InternetMode.origin(for: access) else { return nil }
        return "\(origin)/t/\(internetConfig.token)"
    }

    var internetLink: String? { internetURL() }

    func updateInternet(
        enabled: Bool? = nil, rotate: Bool = false, turn: (url: String, user: String, secret: String)? = nil
    ) async throws {
        while let running = internetTask { _ = await running.result }
        let task = Task { @MainActor in
            defer { internetTask = nil }
            var next = internetConfig
            if let enabled { next.enabled = enabled }
            if rotate || (next.enabled && next.token.isEmpty) { next.token = InternetConfig.generateToken() }
            if let turn { (next.turnURL, next.turnUser, next.turnSecret) = turn }

            if !next.enabled { try? await InternetMode.setFunnel(false) }
            try await onInternetConfigChanged?(next)
            try SettingsStore.saveInternet(next)
            let revoked = !next.enabled || next.token != internetConfig.token
            internetConfig = next
            if revoked { media.endInternetViewers() }
            onInternetModeUpdated?()
            if next.enabled { try await InternetMode.setFunnel(true) }
        }
        internetTask = task
        try await task.value
    }

    func handleInternetPost(_ req: HostRequest) async throws -> Any {
        guard req.local else { throw PlatformError("Local access required.", status: 403) }
        let body = try JSONObject.decode(req.body)
        let enabled = try JSONObject.optBool(body, "enabled")
        let rotate = try JSONObject.optBool(body, "rotate") == true
        var turn: (url: String, user: String, secret: String)?
        if let url = body["turnUrl"] as? String {
            turn = (url, body["turnUser"] as? String ?? "", body["turnSecret"] as? String ?? "")
        }
        var payload: [String: Any] = [:]
        if enabled != nil || rotate || turn != nil {
            do {
                try await updateInternet(enabled: enabled, rotate: rotate, turn: turn)
            } catch let error as InternetMode.FunnelError {
                payload["funnelError"] = error.localizedDescription
                if let consent = error.consentURL { payload["consentUrl"] = consent }
            }
        }
        payload["enabled"] = internetConfig.enabled
        payload["turn"] = await InternetMode.turnState(internetConfig)
        if internetConfig.enabled {
            payload["url"] = internetURL() ?? ""
            payload["nat"] = await InternetMode.probeNAT()
            payload["ipv6"] = !InternetMode.publicIPv6Addresses(limit: 1).isEmpty
        }
        return payload
    }
}
