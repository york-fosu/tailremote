import Foundation
import Network
import os

enum L18Build {
    static let identifier = "local.yiys.tailremote.l18"
    static var isApp: Bool { Bundle.main.bundleIdentifier == identifier }
}

struct CampusMapping: Equatable, Sendable {
    var campusAddress = ""
    var lanAddress = ""
    var externalPort: UInt16? = nil

    var isConfigured: Bool {
        CampusRoute.isPrivateIPv4(campusAddress) && CampusRoute.isPrivateIPv4(lanAddress) &&
            campusAddress != lanAddress
    }
}

/// One TCP + UDP mapping. Never treat an unrecognized Host as an ICE endpoint.
struct CampusRoute: Equatable, Sendable {
    let address: String
    let udpPort: UInt16   // 0 keeps TailRTC's per-session allocation on the LAN.
    let advertisedPort: UInt16

    static func isPrivateIPv4(_ text: String) -> Bool {
        let bytes = text.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == text else { return false }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
               (bytes[0] == 192 && bytes[1] == 168)
    }

    static func url(_ address: String, port: UInt16) -> String {
        "http://\(address):\(port)/"
    }

    static func interface(named name: String) async throws -> NWInterface? {
        // On macOS 13 the listener is still scoped to its explicit IPv4 address.
        guard #available(macOS 14, *) else { return nil }
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        for await path in monitor {
            if let nic = path.availableInterfaces.first(where: { $0.name == name }) { return nic }
            break
        }
        throw PlatformError("网卡 \(name) 不可用，请检查映射设置。", status: 409)
    }
}

extension DirectNetworkConfig {
    var campusURL: String { CampusRoute.url(campusAddress, port: campusPort) }
    var mapping: CampusMapping {
        get { CampusMapping(campusAddress: campusAddress, lanAddress: lanAddress, externalPort: externalPort) }
        set {
            campusAddress = newValue.campusAddress
            lanAddress = newValue.lanAddress
            externalPort = newValue.externalPort
        }
    }

    func route(authority: String?, local: [DirectNetworkInterface]) -> CampusRoute? {
        guard let authority, enabled, Self.isValidPort(port) else { return nil }
        if authority == "\(campusAddress):\(campusPort)", CampusRoute.isPrivateIPv4(campusAddress) {
            return CampusRoute(address: campusAddress, udpPort: port, advertisedPort: campusPort)
        }
        guard let nic = local.first(where: { $0.address == lanAddress && "\($0.address):\(port)" == authority }) else { return nil }
        return CampusRoute(address: nic.address, udpPort: 0, advertisedPort: 0)
    }

    func selectedLAN() throws -> DirectNetworkInterface {
        guard mapping.isConfigured, Self.isValidPort(port), Self.isValidPort(campusPort),
              let nic = DirectNetwork.interfaces().first(where: { $0.address == lanAddress }) else {
            throw PlatformError("请在映射设置中选择 Mac 当前的局域网地址，并核对路由器的转发目标。", status: 400)
        }
        return nic
    }
}

/// Local-only timestamps. No clients, paths, headers or credentials are retained.
final class CampusActivity: Sendable {
    struct Snapshot: Sendable, Equatable {
        var tcp: Date?
        var page: Date?
        var auth: Date?
        var offer: Date?
        var connected: Date?
    }
    private let events = OSAllocatedUnfairLock(initialState: Snapshot())
    var snapshot: Snapshot { events.withLock { $0 } }
    func reset() { events.withLock { $0 = Snapshot() } }
    func record(_ key: WritableKeyPath<Snapshot, Date?>) {
        events.withLock { $0[keyPath: key] = Date() }
    }
}
