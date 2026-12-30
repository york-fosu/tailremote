import AppKit
import Foundation
import XCTest
import Vision
@testable import TailRemote

final class L18CampusTests: XCTestCase {
    private func configuredDirect(enabled: Bool = false, port: UInt16 = 7444, token: String = "") -> DirectNetworkConfig {
        var config = DirectNetworkConfig(enabled: enabled, port: port, token: token)
        config.mapping = CampusMapping(campusAddress: "10.42.0.5", lanAddress: "192.168.50.20")
        return config
    }

    @MainActor
    func testNativeButtonsCopyPinKeepRotateAndRestartUsingIsolatedSettings() throws {
        _ = NSApplication.shared
        let lang = AppLanguage.shared
        let previous = lang.overrideCode
        lang.overrideCode = "zh-Hans"
        defer { lang.overrideCode = previous }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("L18-ui-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("settings.json")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let host = HostController(directSettingsURL: file)
        host.directConfig = configuredDirect(enabled: false, port: 7444, token: "7GM2J9")
        // Exercise AppKit actions and settings without binding any service or changing permissions.
        let fake = PlatformStatusCache.Snapshot(screenRecording: true, launchAtLogin: false, accessibility: true)
        let model = HubViewModel(host: host, initialStatus: fake, onSyncTailnet: { $0() },
                                 onOpenPeer: { _ in }, onPeersUpdated: { _ in }, readRecent: { [:] })
        let controller = HubViewController(model: model)
        let win = NSWindow(contentViewController: controller)
        win.isReleasedWhenClosed = false
        defer { win.close() }
        func preview(_ name: String) throws {
            guard let path = ProcessInfo.processInfo.environment["L18_PREVIEWS"] else { return }
            let v = controller.view
            win.appearance = NSAppearance(named: .aqua)
            let h = max(controller.naturalContentHeight(), HubTheme.minHeight)
            win.setContentSize(NSSize(width: HubTheme.windowWidth, height: h))
            v.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
            win.displayIfNeeded()
            let b = try XCTUnwrap(v.bitmapImageRepForCachingDisplay(in: v.bounds))
            v.cacheDisplay(in: v.bounds, to: b)
            try XCTUnwrap(b.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
        }
        try preview("campus-window-off")
        model.setDirectEnabled(true)
        model.refreshLocal(status: fake)
        try preview("campus-window-on")
        XCTAssertTrue(model.makeState().directListening)
        let card = controller.directCard
        card.onCopyLink = { model.copyDirectURL(to: board) }
        func descendants(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(descendants) }
        let nodes = descendants(card.view)
        let checkbox = try XCTUnwrap(nodes.compactMap { $0 as? NSButton }.first { $0.title == "固定" })
        let buttons = nodes.compactMap { $0 as? ModernButton }
        let rotate = try XCTUnwrap(buttons.first { $0.toolTip == lang.t("direct.rotateHelp") })
        let copy = try XCTUnwrap(buttons.first { btn in
            descendants(btn).contains { ($0 as? NSTextField)?.stringValue == "复制带码链接" }
        })
        XCTAssertTrue(copy.accessibilityPerformPress())
        XCTAssertEqual(board.string(forType: .string), "http://10.42.0.5:7444/t/7GM2J9")
        XCTAssertEqual(checkbox.state, .on)
        checkbox.performClick(nil)
        model.refreshLocal(status: fake)
        XCTAssertFalse(SettingsStore.loadDirectNetwork(from: file).codeFixed)
        XCTAssertEqual(host.directConfig.token, "7GM2J9")
        XCTAssertTrue(rotate.accessibilityPerformPress())
        model.refreshLocal(status: fake)
        let current = host.directConfig.token
        XCTAssertNotEqual(current, "7GM2J9")
        XCTAssertFalse(model.directCopied, "A copied indicator cannot describe a link with a previous code")
        XCTAssertEqual(model.directQRURL, "HTTP://10.42.0.5:7444/T/\(current)")
        checkbox.performClick(nil)
        XCTAssertTrue(SettingsStore.loadDirectNetwork(from: file).codeFixed)
        model.setDirectEnabled(false)
        XCTAssertNil(model.directShareURL)
        let relaunched = HostController(directSettingsURL: file)
        relaunched.updateDirect(enabled: true) { _ in }
        XCTAssertEqual(relaunched.directConfig.token, current)
        relaunched.updateDirect(codeFixed: false) { _ in }
        let dynamic = HostController(directSettingsURL: file)
        dynamic.updateDirect(enabled: true) { _ in }
        XCTAssertNotEqual(dynamic.directConfig.token, current)
    }

    @MainActor
    func testNativeCardLayoutQRAndPrivacyControl() throws {
        _ = NSApplication.shared
        let lang = AppLanguage.shared
        let oldLang = lang.overrideCode
        lang.overrideCode = "zh-Hans"
        defer { lang.overrideCode = oldLang }
        let host = HostController()
        host.directConfig = configuredDirect()
        let model = HubViewModel(host: host, onSyncTailnet: { $0() },
                                 onOpenPeer: { _ in }, onPeersUpdated: { _ in }, readRecent: { [:] })
        model.directEnabled = true
        model.directToken = "7GM2J9"  // fixture only, never read a live code
        model.directInterfaces = [.init(name: "en1", address: "192.168.50.20", label: "LAN")]
        model.selectedDirectAddress = "10.42.0.5"
        model.directError = nil
        let card = DirectShareCard()
        let width: CGFloat = HubTheme.windowWidth - 68
        let box = NSView(frame: NSRect(x: 0, y: 0, width: width + 32, height: 400))
        box.wantsLayer = true
        let win = NSWindow(contentRect: box.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView!.addSubview(box)
        box.addSubview(card.view)
        NSLayoutConstraint.activate([
            card.view.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            card.view.widthAnchor.constraint(equalToConstant: width),
            card.view.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -16)
        ])
        var state = model.makeState()
        state.directListening = true
        func contents(_ view: NSView) -> [NSView] {
            if view.isHidden { return [] }
            return [view] + view.subviews.flatMap(contents)
        }
        func render(_ file: String, dark: Bool = false) throws -> [NSView] {
            win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            box.layer?.backgroundColor = (dark ? NSColor(white: 0.15, alpha: 1) : .white).cgColor
            card.update(state: state, lang: lang)
            box.layoutSubtreeIfNeeded()
            box.setFrameSize(NSSize(width: width + 32, height: card.view.frame.height + 32))
            box.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.24))
            win.displayIfNeeded()
            let nodes = contents(card.view)
            XCTAssertLessThanOrEqual(card.view.frame.width, width + 1)
            for node in nodes where node is NSTextField {
                let r = node.superview!.convert(node.alignmentRect(forFrame: node.frame), to: card.view)
                XCTAssertGreaterThanOrEqual(r.minX, -1)
                XCTAssertLessThanOrEqual(r.maxX, width + 1)
            }
            XCTAssertEqual(card.view.frame.minY, 16, accuracy: 1)
            let region = box.bounds
            let bitmap = try XCTUnwrap(box.bitmapImageRepForCachingDisplay(in: region))
            box.cacheDisplay(in: region, to: bitmap)
            if file == "campus-card" || file == "campus-dynamic" {
                let read = VNDetectBarcodesRequest()
                read.symbologies = [.qr]
                try VNImageRequestHandler(cgImage: try XCTUnwrap(bitmap.cgImage)).perform([read])
                XCTAssertEqual(read.results?.first?.payloadStringValue, "HTTP://10.42.0.5:7444/T/7GM2J9")
            }
            if let dir = ProcessInfo.processInfo.environment["L18_PREVIEWS"] {
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent(file + ".png"))
            }
            return nodes
        }
        let shown = try render("campus-card")
        let eye = try XCTUnwrap(shown.compactMap { $0 as? ModernButton }.first { $0.toolTip == "隐藏校验码" })
        let qr = try XCTUnwrap(shown.first { $0.bounds.width > 70 && $0.bounds.width < 100 && $0.layer?.contents != nil && $0.bounds.height > 70 })
        XCTAssertTrue(eye.accessibilityPerformPress())
        let hidden = try render("campus-hidden")
        XCTAssertFalse(hidden.contains(qr))
        XCTAssertFalse(hidden.contains { ($0 as? NSTextField)?.stringValue == "7GM2J9" })
        XCTAssertTrue(eye.accessibilityPerformPress())
        state.codeFixed = false
        let dynamic = try render("campus-dynamic", dark: true)
        XCTAssertTrue(dynamic.contains { ($0 as? NSTextField)?.stringValue.contains("动态") == true })
        lang.overrideCode = "en"
        _ = try render("campus-en")
        win.close()
    }

    @MainActor
    func testSelectedEntryDrivesBothQRAndCopiedAddressIncludingTheSameCode() throws {
        _ = NSApplication.shared
        let host = HostController()
        host.directConfig = configuredDirect()
        host.directConfig.externalPort = 17444
        host.directConfig.lanAddress = "192.168.50.21"
        let model = HubViewModel(host: host, onSyncTailnet: { $0() },
                                 onOpenPeer: { _ in }, onPeersUpdated: { _ in }, readRecent: { [:] })
        model.directEnabled = true
        model.directToken = "7GM2J9"
        model.directInterfaces = [.init(name: "en0", address: "192.168.50.21", label: "LAN")]
        model.selectedDirectAddress = "10.42.0.5"
        XCTAssertEqual(model.directShareURL, "http://10.42.0.5:17444/t/7GM2J9")
        XCTAssertEqual(model.makeState().directQRURL, "HTTP://10.42.0.5:17444/T/7GM2J9")
        model.selectedDirectAddress = "192.168.50.21"
        XCTAssertEqual(model.directShareURL, "http://192.168.50.21:7444/t/7GM2J9")
        XCTAssertEqual(model.makeState().directQRURL, "HTTP://192.168.50.21:7444/T/7GM2J9")
        model.directEnabled = false
        XCTAssertNil(model.directShareURL)
        XCTAssertNil(model.makeState().directQRURL)
    }

    func testTranslatedPortDoesNotReplaceTheListeningPort() throws {
        var cfg = configuredDirect(enabled: true, port: 7444, token: "B4M7N9")
        cfg.lanAddress = "192.168.50.21"
        cfg.externalPort = 17444
        let stored = try XCTUnwrap(DirectNetworkConfig(dictionary: cfg.dictionary))
        XCTAssertEqual(stored.campusURL, "http://10.42.0.5:17444/")
        let route = try XCTUnwrap(stored.route(authority: "10.42.0.5:17444", local: []))
        XCTAssertEqual(route.udpPort, 7444)
        XCTAssertEqual(route.advertisedPort, 17444)
        XCTAssertNil(stored.route(authority: "10.42.0.5:7444", local: []))
    }

    func testPinningSurvivesARealSettingsRoundTripAndDynamicRotatesOnlyOnActivation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("L18-pins-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("settings.json")
        var cfg = SettingsStore.loadDirectNetwork(from: url, firstRunEnabled: false)
        XCTAssertFalse(cfg.enabled)
        XCTAssertFalse(cfg.mapping.isConfigured)
        XCTAssertTrue(cfg.codeFixed)
        cfg.enabled = true
        cfg.prepareCode(wasListening: false, rotate: false)
        let first = cfg.token
        XCTAssertTrue(DirectNetworkConfig.isShortToken(first))
        try SettingsStore.saveDirectNetwork(cfg, to: url)
        var restored = SettingsStore.loadDirectNetwork(from: url)
        restored.prepareCode(wasListening: false, rotate: false)
        XCTAssertEqual(restored.token, first)
        restored.prepareCode(wasListening: true, rotate: true)
        let second = restored.token
        XCTAssertNotEqual(second, first)
        XCTAssertTrue(restored.codeFixed)
        restored.codeFixed = false
        restored.prepareCode(wasListening: true, rotate: false)
        XCTAssertEqual(restored.token, second)
        try SettingsStore.saveDirectNetwork(restored, to: url)
        restored = SettingsStore.loadDirectNetwork(from: url)
        XCTAssertFalse(restored.codeFixed)
        restored.prepareCode(wasListening: false, rotate: false)
        XCTAssertNotEqual(restored.token, second)
        let pinned = restored.token
        restored.codeFixed = true
        restored.prepareCode(wasListening: false, rotate: false)
        XCTAssertEqual(restored.token, pinned)
    }

    @MainActor
    func testExplicitInterfaceIsEnforcedRatherThanSilentlyUsingDefaultRoute() async throws {
        let backend = TailRTCBackend(useSystemAudioCapture: false)
        let loopback = if_nametoindex("lo0")
        XCTAssertNotEqual(loopback, 0)
        let bound = try backend.makeSession(interfaceIndex: loopback)
        bound.close()
        XCTAssertThrowsError(try backend.makeSession(interfaceIndex: UInt32.max))
    }

    func testCampusHTTPUsesMappedAuthorityRejectsWrongOriginAndRevokesBrowserOnReset() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("L18-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("<html>fixture</html>".utf8).write(to: root.appendingPathComponent("index.html"))
        let metrics = CampusActivity()
        let server = HostHTTPServer(webRoot: root, port: 0, handler: { req in
            try .json(["direct": req.direct, "host": req.hostHeader ?? "", "local": req.local])
        }, createUpload: { _,_,_,_,_,_ in throw PlatformError("unused", status: 500) },
           downloadLookup: { _ in nil }, campus: metrics, directLoopbackOnly: true)
        let temp = TailHTTPServer(host: "127.0.0.1", port: 0)
        let task = Task { try await temp.run { _ in .error("", status: 400) } }
        try await temp.waitUntilListening()
        let bound = await temp.listeningPort
        let p = try XCTUnwrap(bound)
        await temp.stop()
        task.cancel()
        var cfg = configuredDirect(enabled: true, port: p, token: "7GM2J9")
        try await server.configureDirect(cfg)
        let target = "10.42.0.5:\(p)"
        func request(_ path: String, authority: String? = nil, origin: String? = nil,
                     cookie: String? = nil, pin: String? = nil) throws -> WireResponse {
            let body = pin.map { "{\"token\":\"\($0)\"}" } ?? ""
            var lines = ["\(pin == nil ? "GET" : "POST") \(path) HTTP/1.1",
                         "Host: \(authority ?? target)", "Connection: close", "Content-Length: \(body.utf8.count)"]
            if let origin { lines.append("Origin: \(origin)") }
            if let cookie { lines.append("Cookie: \(cookie)") }
            let client = try TCPClient(port: p)
            try client.write(lines.joined(separator: "\r\n") + "\r\n\r\n" + body)
            return try client.response()
        }
        do {
            XCTAssertEqual(try request("/").status, 200)
            XCTAssertNotNil(metrics.snapshot.tcp)
            XCTAssertNotNil(metrics.snapshot.page)
            XCTAssertEqual(try request("/", authority: "10.42.1.7:\(p)").status, 403)
            XCTAssertEqual(try request("/api/status").status, 401)
            // The second machine is served on the same router IP, another port.
            let other = try request("/", cookie: "tr_direct=other; tr_l18_17444=other")
            XCTAssertNil(other.headers["set-cookie"])
            for path in ["/t/7GM2J9", "/T/7GM2J9"] {
                let link = try request(path)
                XCTAssertEqual(link.status, 302)
                XCTAssertEqual(link.headers["location"], "/")
                XCTAssertEqual(link.headers["referrer-policy"], "no-referrer")
                let browser = try XCTUnwrap(link.headers["set-cookie"])
                XCTAssertFalse(browser.contains(cfg.token))
                let value = String(try XCTUnwrap(browser.split(separator: ";").first))
                XCTAssertEqual(try request("/api/status", cookie: value).status, 200)
            }
            XCTAssertNil(try request("/T/000000").headers["set-cookie"])
            XCTAssertEqual(try request("/api/auth", origin: "http://other", pin: cfg.token).status, 403)
            XCTAssertEqual(try request("/api/auth", origin: "http://\(target)", pin: "000000").status, 401)
            let login = try request("/api/auth", origin: "http://\(target)", pin: "7gm-2j9")
            XCTAssertEqual(login.status, 200)
            let setCookie = try XCTUnwrap(login.headers["set-cookie"])
            XCTAssertTrue(setCookie.hasPrefix("tr_l18_\(p)="))
            XCTAssertFalse(setCookie.contains(cfg.token))
            XCTAssertTrue(setCookie.contains("HttpOnly"))
            let cookie = String(try XCTUnwrap(setCookie.split(separator: ";").first))
            let status = try request("/api/status", cookie: cookie)
            XCTAssertEqual(status.status, 200)
            XCTAssertEqual(status.json["host"] as? String, target)
            XCTAssertEqual(status.json["local"] as? Bool, false)
            XCTAssertNotNil(metrics.snapshot.auth)
            cfg.codeFixed.toggle()
            try await server.configureDirect(cfg)
            XCTAssertEqual(try request("/api/status", cookie: "tr_direct=other; " + cookie).status, 200)
            XCTAssertEqual(try request("/api/status", authority: "\(cfg.lanAddress):\(p)", cookie: cookie).status, 401)
            cfg.token = "B4M7N9"
            try await server.configureDirect(cfg)
            XCTAssertEqual(try request("/api/status", cookie: cookie).status, 401)
            XCTAssertEqual(try request("/api/auth", origin: "http://\(target)", pin: "7GM2J9").status, 401)
            XCTAssertEqual(try request("/api/auth", origin: "http://\(target)", pin: cfg.token).status, 200)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
        XCTAssertThrowsError(try TCPClient(port: p))
    }

    @MainActor
    func testStartupConflictLeavesSwitchOffAndAllowsRetryWithoutLeakingOldLink() throws {
        _ = NSApplication.shared
        let host = HostController()
        host.directConfig = .init(enabled: true, port: 7444, token: "7GM2J9")
        host.onDirectConfigChanged = { _, done in done(POSIXError(.EADDRINUSE)) }
        let model = HubViewModel(host: host, onSyncTailnet: { $0() },
                                 onOpenPeer: { _ in }, onPeersUpdated: { _ in }, readRecent: { [:] })
        model.setDirectEnabled(true)
        let state = model.makeState()
        XCTAssertFalse(state.directEnabled)
        XCTAssertFalse(state.directListening)
        XCTAssertNil(state.directShareURL)
        XCTAssertNil(state.directQRURL)
        XCTAssertTrue(state.directError?.contains("7444") == true)
    }

    func testL18CanStartAnInertListenerOnSelectedLANInterface() async throws {
        // No authentication, page, API or media. Only verify that macOS accepts
        // the chosen interface and address combination on a free ephemeral port.
        guard let address = ProcessInfo.processInfo.environment["L18_TEST_LAN"] else {
            throw XCTSkip("Set L18_TEST_LAN to test the selected Mac interface.")
        }
        var config = configuredDirect()
        config.lanAddress = address
        let nic = try config.selectedLAN()
        let interface = try await CampusRoute.interface(named: nic.name)
        if #available(macOS 14, *) { XCTAssertEqual(interface?.name, nic.name) }
        let listener = TailHTTPServer(host: nic.address, port: 0, interface: interface)
        let task = Task { try await listener.run { _ in .error("", status: 403) } }
        do {
            try await listener.waitUntilListening()
            let port = await listener.listeningPort
            XCTAssertGreaterThan(port ?? 0, 0)
        } catch {
            await listener.stop()
            task.cancel()
            throw error
        }
        await listener.stop()
        task.cancel()
    }

    func testL18RejectsAnOccupiedWildcardListenerOnTheLocalInterface() async throws {
        guard let address = ProcessInfo.processInfo.environment["L18_TEST_LAN"] else {
            throw XCTSkip("Set L18_TEST_LAN to test an isolated temporary port collision.")
        }
        var config = configuredDirect()
        config.lanAddress = address
        let nic = try config.selectedLAN()
        let interface = try await CampusRoute.interface(named: nic.name)
        let old = TailHTTPServer(host: "0.0.0.0", port: 0, reuse: true)
        let first = Task { try await old.run { _ in .error("", status: 403) } }
        try await old.waitUntilListening()
        let bound = await old.listeningPort
        let selected = TailHTTPServer(host: nic.address, port: try XCTUnwrap(bound), interface: interface)
        let second = Task { try await selected.run { _ in .error("", status: 403) } }
        do {
            try await selected.waitUntilListening()
            XCTFail("The new listener must never take over a wildcard listener's port.")
        } catch {
            XCTAssertEqual((error as? POSIXError)?.code, .EADDRINUSE)
        }
        await selected.stop()
        await old.stop()
        first.cancel()
        second.cancel()
        let retry = TailHTTPServer(host: nic.address, port: try XCTUnwrap(bound), interface: interface)
        let third = Task { try await retry.run { _ in .error("", status: 403) } }
        try await retry.waitUntilListening()
        await retry.stop()
        third.cancel()
    }

    private func availableUDPPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &addr) { p in
            try p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.bind(fd, $0, length) == 0, getsockname(fd, $0, &length) == 0 else {
                    throw POSIXError(.EADDRINUSE)
                }
            }
        }
        let port = UInt16(bigEndian: addr.sin_port)
        close(fd)
        return port
    }

    private var videoOffer: String {
        let fp = Array(repeating: "A7", count: 32).joined(separator: ":")
        let offer = [
            "v=0", "o=- 5001 2 IN IP4 127.0.0.1", "s=-", "t=0 0", "a=group:BUNDLE 0",
            "m=video 9 UDP/TLS/RTP/SAVPF 104", "c=IN IP4 127.0.0.1", "a=ice-ufrag:demo",
            "a=ice-pwd:l18fixture0000000000000000", "a=fingerprint:sha-256 \(fp)",
            "a=setup:actpass", "a=mid:0", "a=recvonly", "a=rtcp-mux", "a=rtpmap:104 H264/90000",
            "a=fmtp:104 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640032", ""
        ].joined(separator: "\r\n")
        return offer
    }

    @MainActor
    func testMappedHostOfferRefreshConflictAndCodeRevocation() async throws {
        guard let address = ProcessInfo.processInfo.environment["L18_TEST_LAN"] else {
            throw XCTSkip("Set L18_TEST_LAN to verify a mapped offer against the chosen interface.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("L18-rtc-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = HostController(directSettingsURL: root.appendingPathComponent("settings.json"))
        let display = try XCTUnwrap(host.displays.list().first?["id"] as? String)
        let port = try availableUDPPort()
        var config = configuredDirect(enabled: true, port: port, token: "7GM2J9")
        config.lanAddress = address
        config.externalPort = 17444
        host.directConfig = config
        host.media.signalingOnlyForTesting = true
        host.media.onSessionCountChanged = nil
        host.media.onAllSessionsClosed = nil
        defer { host.media.endDirectViewers() }
        func offer(_ clientID: String, authority: String = "10.42.0.5:17444") async throws -> HostResponse {
            let data = try JSONSerialization.data(withJSONObject: [
                "clientId": clientID, "sdp": videoOffer, "fps": 30, "audio": false, "displayID": display
            ])
            return await host.handle(HostRequest(method: "POST", path: "/api/offer", body: data,
                local: false, direct: true, directToken: config.token, clientIP: "10.42.1.11", hostHeader: authority))
        }
        let invalid = try await offer("fixture-a", authority: "10.42.0.5:7444")
        XCTAssertEqual(invalid.status, 403)
        let first = try await offer("fixture-a")
        XCTAssertEqual(first.status, 200)
        let answer = try JSONObject.decode(first.body)
        XCTAssertTrue((answer["sdp"] as? String)?.contains(" 10.42.0.5 17444 typ host") == true)
        XCTAssertNotNil(host.campusActivity.snapshot.offer)
        let other = try await offer("fixture-b")
        XCTAssertEqual(other.status, 409)
        let reload = try await offer("fixture-a")
        XCTAssertEqual(reload.status, 200)
        XCTAssertEqual(host.media.sessionCount, 1)
        host.updateDirect(rotateToken: true) { _ in }
        XCTAssertEqual(host.media.sessionCount, 0)
        let previous = try await offer("fixture-a")
        XCTAssertEqual(previous.status, 401)
    }

    @MainActor
    func testSDPAdvertisesThePortThatTailRTCActuallyReservesAndReleases() async throws {
        let port = try availableUDPPort()
        let backend = TailRTCBackend(useSystemAudioCapture: false)
        let session = try backend.makeSession(udpPort: port)
        defer { session.close() }
        XCTAssertThrowsError(try backend.makeSession(udpPort: port))
        let offer = videoOffer
        let result = try await session.negotiateOffer(
            .init(sdp: offer, fps: 30, hostIPs: ["10.42.0.5"], direct: true), onNegotiated: nil)
        XCTAssertTrue(result.sdp.contains(" 10.42.0.5 \(port) typ host"))
        XCTAssertTrue(result.sdp.contains("m=video \(port) UDP"))
        session.close()
        let retry = try backend.makeSession(udpPort: port)
        retry.close()
        let mapped = try backend.makeSession(udpPort: port, advertisedPort: 17444,
                                             interfaceIndex: if_nametoindex("lo0"))
        defer { mapped.close() }
        let portTranslation = try await mapped.negotiateOffer(
            .init(sdp: offer, fps: 30, hostIPs: ["10.42.0.5"], direct: true), onNegotiated: nil)
        XCTAssertTrue(portTranslation.sdp.contains(" 10.42.0.5 17444 typ host"))
        XCTAssertTrue(portTranslation.sdp.contains("m=video 17444 UDP"))
        XCTAssertThrowsError(try backend.makeSession(udpPort: port, interfaceIndex: if_nametoindex("lo0")))
    }

    func testForwardedBrowserGetsRouterAndFixedPortWhileLANRemainsLocal() throws {
        let lan = DirectNetworkInterface(name: "en0", address: "192.168.50.20", label: "LAN")
        var config = configuredDirect(enabled: true, port: 7444, token: "7GM2J9")
        let campus = try XCTUnwrap(config.route(authority: "10.42.0.5:7444", local: [lan]))
        XCTAssertEqual(campus.address, "10.42.0.5")
        XCTAssertEqual(campus.udpPort, 7444)
        let home = try XCTUnwrap(config.route(authority: "192.168.50.20:7444", local: [lan]))
        XCTAssertEqual(home.address, "192.168.50.20")
        XCTAssertEqual(home.udpPort, 0)
        for invalid in ["10.42.0.5:8888", "10.42.0.5:7444.evil", "8.8.8.8:7444", "10.42.0.4:7444", ""] {
            XCTAssertNil(config.route(authority: invalid, local: [lan]))
        }
        config.campusAddress = "10.42.0.6"
        let roundTrip = try XCTUnwrap(DirectNetworkConfig(dictionary: config.dictionary))
        XCTAssertEqual(roundTrip.campusAddress, "10.42.0.6")
        XCTAssertEqual(roundTrip.campusURL, "http://10.42.0.6:7444/")
        XCTAssertNil(roundTrip.route(authority: "10.42.0.5:7444", local: [lan]))
        for bad in ["", "10.0.0.1:7444", "127.0.0.1", "::1", "192.168.00.2", "255.255.255.255",
                    "100.100.100.100", "10.3.4.260", "10.1.1.1\nbad", "8.8.8.8", "172.32.1.1"] {
            XCTAssertFalse(CampusRoute.isPrivateIPv4(bad))
        }
    }
    @MainActor
    func testDirectCardShowsFixedCodeTracksRotationAndClearsItWhenOff() throws {
        _ = NSApplication.shared
        let lang = AppLanguage.shared
        let previous = lang.overrideCode
        lang.overrideCode = "zh-Hans"
        defer { lang.overrideCode = previous }
        let model = HubViewModel(host: HostController(), onSyncTailnet: { $0() },
                                 onOpenPeer: { _ in }, onPeersUpdated: { _ in }, readRecent: { [:] })
        model.directEnabled = true
        model.directToken = "7GM2J9"
        model.directInterfaces = [.init(name: "en0", address: "192.168.50.20", label: "LAN")]
        let card = DirectShareCard()
        func renderedText(_ view: NSView) -> [String] {
            if let field = view as? NSTextField { return [field.stringValue] }
            return view.subviews.flatMap(renderedText)
        }
        func render() -> String {
            card.update(state: model.makeState(), lang: lang)
            return renderedText(card.view).joined(separator: " ")
        }
        let first = render()
        XCTAssertTrue(first.contains("校验码"))
        XCTAssertTrue(first.contains("固定"))
        XCTAssertTrue(first.contains("7GM2J9"))
        model.directToken = "B4M7N9"
        let rotated = render()
        XCTAssertFalse(rotated.contains("7GM2J9"))
        XCTAssertTrue(rotated.contains("B4M7N9"))
        model.directEnabled = false
        XCTAssertFalse(render().contains("B4M7N9"))
    }
}
