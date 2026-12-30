import Foundation

extension HostHTTPServer {
    // Cookies do not isolate by port. Keep this browser's saved sessions from
    // overwriting those of the upstream app or another mapped L18 host.
    private var directCookieName: String {
        campus == nil ? "tr_direct" : "tr_l18_\(directConfig.campusPort)"
    }
    private static let authWindowSeconds: TimeInterval = 60
    private static let authMaxFailures = 5
    private static let authMaxTrackedPeers = 256

    // MARK: - Direct Network (LAN / VPN) Handler

    func httpResponseDirect(to request: HTTPRequest) async -> HostResponse {
        guard directConfig.enabled, !directConfig.token.isEmpty else {
            return .error("Direct Network is disabled.", status: 403)
        }
        let headers = request.headers
        guard headers["tailscale-funnel-request"] == nil,
              let host = headers["host"], !host.isEmpty else {
            return .error("Direct connection required.", status: 403)
        }

        // Direct Network listener is plain HTTP exposed directly on LAN/VPN; never trust
        // client-supplied X-Forwarded-Proto or X-Forwarded-For headers.
        let origin = "http://" + host
        let peerIP = DirectNetwork.normalizeMappedIPv4(String(request.clientIP.prefix { $0 != "%" }))
        let requestIsCampus = host == "\(directConfig.campusAddress):\(directConfig.campusPort)"
        if let campus {
            // The router preserves the browser's HTTP Host. Do not accept arbitrary
            // names, public sources or forwarding headers as identity.
            let isLAN = host == "\(directConfig.lanAddress):\(directConfig.port)"
            guard requestIsCampus || isLAN,
                  CampusRoute.isPrivateIPv4(peerIP) || (directLoopbackOnly && peerIP == "127.0.0.1")
            else { return .error("请使用 Mac 上显示的私网 IP 和端口。", status: 403) }
            if requestIsCampus && request.method == "GET" && request.path == "/" { campus.record(\.page) }
        }

        // Short QR/link bootstrap: GET /T/<token> or /t/<token> sets HttpOnly cookie and redirects to /.
        if request.method == "GET",
           (request.path.hasPrefix("/T/") || request.path.hasPrefix("/t/")) {
            let pathToken = String(request.path.dropFirst(3))
            if !pathToken.isEmpty && !pathToken.contains("/") {
                if let retryAfter = rateLimitRetryAfter(peerIP) {
                    return rateLimitedResponse(retryAfter: retryAfter)
                }
                let matchedToken = directConfig.token
                if DirectNetworkConfig.tokenMatches(pathToken, expected: matchedToken) {
                    clearAuthFailures(peerIP)
                    guard let cookie = issueDirectCookie(token: matchedToken, peerIP: peerIP, requestIsCampus: requestIsCampus)
                        else { return .error("Unable to create browser session.", status: 500) }
                    return HostResponse(
                        status: 302,
                        headers: [
                            "location": "/",
                            "cache-control": "no-store",
                            "referrer-policy": "no-referrer",
                            "set-cookie": cookie,
                            "x-frame-options": "DENY",
                            "x-content-type-options": "nosniff"
                        ]
                    )
                }
                recordAuthFailure(peerIP)
                return HostResponse(
                    status: 302,
                    headers: [
                        "location": "/",
                        "cache-control": "no-store",
                        "x-frame-options": "DENY",
                        "x-content-type-options": "nosniff"
                    ]
                )
            }
        }

        // One-click QR / link bootstrap: GET /?token=<secret> sets HttpOnly cookie and strips token from URL.
        if request.method == "GET" && !request.path.hasPrefix("/api/"),
           let queryToken = request.query["token"], !queryToken.isEmpty {
            if let retryAfter = rateLimitRetryAfter(peerIP) {
                return rateLimitedResponse(retryAfter: retryAfter)
            }
            let matchedToken = directConfig.token
            if DirectNetworkConfig.tokenMatches(queryToken, expected: matchedToken) {
                clearAuthFailures(peerIP)
                guard let cookie = issueDirectCookie(token: matchedToken, peerIP: peerIP, requestIsCampus: requestIsCampus)
                    else { return .error("Unable to create browser session.", status: 500) }
                let base = await response(to: request, local: false, direct: true, origin: origin, clientIP: peerIP, hostHeader: host, inlineStatus: true)
                return makeBootstrapResponse(base: base, path: request.path, cookie: cookie)
            }
            recordAuthFailure(peerIP)
        }

        // Handle POST /api/auth before checking cookie.
        if request.path == "/api/auth" && request.method == "POST" {
            guard originMatches(headers["origin"], expected: origin) else {
                return .error("Open this action from TailRemote.", status: 403)
            }
            return await handleDirectAuth(request, peerIP: peerIP)
        }

        var authenticated = false
        var clearStaleCookie = false
        if let cookieValue = extractDirectCookie(request) {
            if let retryAfter = rateLimitRetryAfter(peerIP) {
                return rateLimitedResponse(retryAfter: retryAfter)
            }
            let valid: Bool
            if campus != nil {
                let browser = campusLogins[cookieValue]
                valid = browser?.peer == peerIP && browser?.isCampus == requestIsCampus &&
                        (browser?.expires ?? .distantPast) > Date()
            } else {
                valid = !directConfig.token.isEmpty && DirectNetworkConfig.constantTimeEqual(cookieValue, directConfig.token)
            }
            if valid {
                authenticated = true
            } else {
                recordAuthFailure(peerIP)
                if let retryAfter = rateLimitRetryAfter(peerIP) {
                    return rateLimitedResponse(retryAfter: retryAfter, clearCookie: true)
                }
                clearStaleCookie = true
            }
        }
        if request.path.hasPrefix("/api/"), !authenticated {
            var extra: [String: String] = [:]
            if clearStaleCookie { extra["Set-Cookie"] = makeClearDirectCookie() }
            return .error("Authentication required.", status: 401, authRequired: true, extraHeaders: extra)
        }
        if request.path == "/api/peers" {
            return .error("Tailnet access required.", status: 403)
        }

        let resp = await response(to: request, local: false, direct: true, origin: origin, clientIP: peerIP, hostHeader: host, inlineStatus: authenticated)
        if clearStaleCookie {
            var respHeaders = resp.headers
            respHeaders["set-cookie"] = makeClearDirectCookie()
            return HostResponse(status: resp.status, headers: respHeaders, body: resp.body, file: resp.file)
        }
        return resp
    }

    private func makeBootstrapResponse(base: HostResponse, path: String, cookie: String) -> HostResponse {
        if base.status == 200, base.headers["content-type"]?.lowercased().hasPrefix("text/html") == true {
            var respHeaders = base.headers
            respHeaders["cache-control"] = "no-store"
            respHeaders["set-cookie"] = cookie
            respHeaders["referrer-policy"] = "no-referrer"
            return HostResponse(status: base.status, headers: respHeaders, body: base.body)
        }
        let rawPath = path.isEmpty ? "/" : path
        let safePath = (rawPath.hasPrefix("/") && !rawPath.hasPrefix("//") && !rawPath.contains("\r") && !rawPath.contains("\n")) ? rawPath : "/"
        let target = safePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "/"
        return HostResponse(
            status: 302,
            headers: [
                "location": target,
                "cache-control": "no-store",
                "set-cookie": cookie,
                "x-frame-options": "DENY",
                "x-content-type-options": "nosniff"
            ]
        )
    }

    private func rateLimitRetryAfter(_ peerIP: String) -> Int? {
        let now = Date()
        let recentPeer = (authFailures[peerIP] ?? []).filter { now.timeIntervalSince($0) < Self.authWindowSeconds }
        authFailures[peerIP] = recentPeer.isEmpty ? nil : recentPeer

        guard recentPeer.count >= Self.authMaxFailures, let oldest = recentPeer.first else {
            return nil
        }
        let remaining = Int(ceil(Self.authWindowSeconds - now.timeIntervalSince(oldest)))
        return max(1, min(Int(Self.authWindowSeconds), remaining))
    }

    private func rateLimitedResponse(retryAfter: Int, clearCookie: Bool = false) -> HostResponse {
        var extra = ["Retry-After": String(retryAfter)]
        if clearCookie { extra["Set-Cookie"] = makeClearDirectCookie() }
        return .error(
            "Too many failed attempts. Try again in a minute.",
            status: 429,
            authRequired: true,
            extraHeaders: extra
        )
    }

    private func recordAuthFailure(_ peerIP: String) {
        let now = Date()
        if authFailures[peerIP] == nil && authFailures.count >= Self.authMaxTrackedPeers {
            for (ip, stamps) in authFailures {
                let kept = stamps.filter { now.timeIntervalSince($0) < Self.authWindowSeconds }
                authFailures[ip] = kept.isEmpty ? nil : kept
            }
            if authFailures.count >= Self.authMaxTrackedPeers,
               let oldestIP = authFailures.min(by: { ($0.value.last ?? .distantPast) < ($1.value.last ?? .distantPast) })?.key {
                authFailures.removeValue(forKey: oldestIP)
            }
        }
        var recent = (authFailures[peerIP] ?? []).filter { now.timeIntervalSince($0) < Self.authWindowSeconds }
        recent.append(now)
        authFailures[peerIP] = recent
    }

    private func clearAuthFailures(_ peerIP: String) {
        authFailures[peerIP] = nil
    }

    func clearAllAuthFailures() {
        authFailures.removeAll()
    }

    private func handleDirectAuth(_ request: HTTPRequest, peerIP: String) async -> HostResponse {
        if let retryAfter = rateLimitRetryAfter(peerIP) {
            return rateLimitedResponse(retryAfter: retryAfter)
        }
        let currentConfig = directConfig
        let body: Data
        do {
            body = try await request.readBodyData(maxBytes: 4096)
        } catch HTTPBodyError.payloadTooLarge {
            return .error("Request body too large.", status: 413, authRequired: true)
        } catch {
            return .error("Enter the passcode to connect.", status: 400, authRequired: true)
        }
        guard directConfig == currentConfig else { return .error("直连设置已更改。", status: 401, authRequired: true) }
        return completeDirectAuth(body: body, peerIP: peerIP,
                                  requestIsCampus: request.headers["host"] == "\(directConfig.campusAddress):\(directConfig.campusPort)")
    }

    private func completeDirectAuth(body: Data, peerIP: String, requestIsCampus: Bool) -> HostResponse {
        guard directConfig.enabled else {
            return .error("Direct access has expired.", status: 401, authRequired: true)
        }
        guard let dict = try? JSONObject.decode(body), let token = dict["token"] as? String else {
            return .error("Enter the passcode to connect.", status: 400, authRequired: true)
        }
        if let retryAfter = rateLimitRetryAfter(peerIP) {
            return rateLimitedResponse(retryAfter: retryAfter)
        }
        let candidate = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DirectNetworkConfig.tokenMatches(candidate, expected: directConfig.token) else {
            recordAuthFailure(peerIP)
            return .error("Incorrect passcode.", status: 401, authRequired: true)
        }
        clearAuthFailures(peerIP)
        guard let cookie = issueDirectCookie(token: directConfig.token, peerIP: peerIP, requestIsCampus: requestIsCampus)
            else { return .error("Unable to create browser session.", status: 500) }
        do {
            return try .json(["ok": true], status: 200, extraHeaders: [
                "Set-Cookie": cookie
            ])
        } catch {
            return .error(error.localizedDescription, status: 500)
        }
    }

    private func extractDirectCookie(_ request: HTTPRequest) -> String? {
        guard let cookieHeader = request.headers["cookie"] else { return nil }
        for part in cookieHeader.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            if trimmed[..<eq] == directCookieName {
                return String(trimmed[trimmed.index(after: eq)...])
            }
        }
        return nil
    }

    private func issueDirectCookie(token: String, peerIP: String, requestIsCampus: Bool) -> String? {
        if let campus {
            // Both QR and typed-code logins issue a separate, expiring browser
            // credential. The initial HTTP URL itself remains sensitive.
            let id = LocalKeyStore.generateKey()
            guard !id.isEmpty else { return nil }
            let now = Date()
            campusLogins = campusLogins.filter { $0.value.expires > now }
            if campusLogins.count >= 32, let oldest = campusLogins.min(by: { $0.value.expires < $1.value.expires }) {
                campusLogins[oldest.key] = nil
            }
            campusLogins[id] = (peerIP, requestIsCampus, now.addingTimeInterval(43200))
            if requestIsCampus { campus.record(\.auth) }
            return "\(directCookieName)=\(id); HttpOnly; SameSite=Lax; Path=/; Max-Age=43200"
        }
        return "\(directCookieName)=\(token); HttpOnly; SameSite=Lax; Path=/; Max-Age=31536000"
    }

    private func makeClearDirectCookie() -> String {
        "\(directCookieName)=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0"
    }
}
