import CoreVideo
import Darwin
import Foundation
import XCTest
@testable import TailRemote

/// Test-only host for tests/l18-browser.cjs. No ScreenCaptureKit, desktop input,
/// live settings or public listener. Exercise the same HTTP, H.264 and RTC code.
@MainActor
private final class SyntheticHost {
    let config: DirectNetworkConfig
    var session: TailRTCSession?
    var connected = false
    var videoReady = false
    var dataChannels = Set<String>()

    init(_ config: DirectNetworkConfig) { self.config = config }

    func handle(_ request: HostRequest) async throws -> HostResponse {
        guard request.direct, !request.local, request.directToken == config.token,
              let route = config.route(authority: request.hostHeader, local: []), route.udpPort != 0 else {
            return .error("fixture authority rejected", status: 403)
        }
        if request.path == "/api/status" {
            return try .json([
                "name": "L18 test card", "platform": "macos", "screenRecording": true,
                "sameDevice": false, "virtualDisplays": false, "codecs": ["H264"],
                "displays": [["id": "fixture", "name": "Synthetic", "primary": true, "isVirtual": false,
                              "width": 640, "height": 360, "pixelWidth": 640, "pixelHeight": 360,
                              "refreshRate": 60, "cursorBaked": false]]
            ])
        }
        if request.path == "/api/offer" {
            let body = try JSONObject.decode(request.body)
            guard let sdp = body["sdp"] as? String else { return .error("offer required", status: 400) }
            // Isolate the fixture from any candidate addresses the browser discovered on other NICs.
            let offer = sdp.components(separatedBy: "\r\n").filter { !$0.hasPrefix("a=candidate:") }.joined(separator: "\r\n")
            session?.close()
            connected = false
            let lo = if_nametoindex("lo0")
            guard lo != 0 else { throw POSIXError(.ENODEV) }
            let active = try TailRTCBackend(useSystemAudioCapture: false)
                .makeSession(udpPort: route.udpPort, advertisedPort: route.advertisedPort, interfaceIndex: lo)
            session = active
            active.onConnected = { [weak self] in self?.connected = true }
            active.onDataChannelOpen = { [weak self] name in self?.dataChannels.insert(name) }
            active.onDataChannelMessage = { [weak self] data in
                if String(data: data, encoding: .utf8) == "video-ready" { self?.videoReady = true }
            }
            let result = try await active.negotiateOffer(.init(sdp: offer, fps: 24, codec: "H264",
                                                            hostIPs: [route.address], direct: true), onNegotiated: nil)
            return try .json(["sessionID": "synthetic-only", "sdp": result.sdp])
        }
        return try .json(["ok": true])
    }

    func pushPattern(_ index: Int) throws {
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        let code = CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                       attrs as CFDictionary, &buffer)
        guard code == kCVReturnSuccess, let buffer else { throw POSIXError(.ENOMEM) }
        CVPixelBufferLockBaseAddress(buffer, [])
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let pixels = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
        for y in 0..<360 {
            memset(pixels + stride * y, 36, 320)
            memset(pixels + stride * y + 320, 220, 320)
            if (150..<200).contains(y) { memset(pixels + stride * y + (index * 8) % 560, 120, 72) }
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * 180)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        session?.pushVideoFrame(buffer, timestampNs: Int64(DispatchTime.now().uptimeNanoseconds), forceKeyFrame: index % 24 == 0)
    }
}

final class L18BrowserFixture: XCTestCase {
    @MainActor
    func testChromeThroughLoopbackMapping() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["L18_E2E_DIR"], let web = env["L18_E2E_WEB"],
              let inner = UInt16(env["L18_E2E_IN"] ?? ""), let outer = UInt16(env["L18_E2E_OUT"] ?? "")
            else { throw XCTSkip("Run node tests/l18-browser.cjs to supply the isolated browser.") }
        let directory = URL(fileURLWithPath: path)
        var cfg = DirectNetworkConfig(enabled: true, port: inner, token: "7GM2J9")
        cfg.mapping = CampusMapping(campusAddress: "10.42.0.5", lanAddress: "192.168.50.20", externalPort: outer)
        let fixture = SyntheticHost(cfg)
        let history = CampusActivity()
        let server = HostHTTPServer(webRoot: URL(fileURLWithPath: web), port: 0,
            handler: { try await fixture.handle($0) },
            createUpload: { _,_,_,_,_,_ in throw PlatformError("disabled", status: 403) },
            downloadLookup: { _ in nil }, campus: history, directLoopbackOnly: true)
        try await server.configureDirect(cfg)
        do {
            try Data("ready".utf8).write(to: directory.appendingPathComponent("ready"))
            var index = 0
            for _ in 0..<800 {
                if FileManager.default.fileExists(atPath: directory.appendingPathComponent("done").path) { break }
                if fixture.connected {
                    try fixture.pushPattern(index)
                    index += 1
                }
                try await Task.sleep(nanoseconds: 40_000_000)
            }
            print("L18 synthetic frames submitted=\(index) video-ready=\(fixture.videoReady) input=\(fixture.dataChannels.contains("input")) mouse=\(fixture.dataChannels.contains("mouse"))")
            XCTAssertNotNil(history.snapshot.page)
            XCTAssertNotNil(history.snapshot.auth)
            XCTAssertTrue(fixture.connected)
            XCTAssertTrue(fixture.videoReady)
            XCTAssertTrue(fixture.dataChannels.isSuperset(of: ["input", "mouse"]))
        } catch {
            fixture.session?.close()
            await server.stop()
            throw error
        }
        fixture.session?.close()
        await server.stop()
    }
}
