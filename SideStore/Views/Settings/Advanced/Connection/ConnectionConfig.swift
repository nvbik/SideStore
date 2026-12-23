//
//  ConnectionConfig.swift
//  SideStore
//
//  Created by Magesh K on 02/03/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI
import Combine
import Darwin
import Minimuxer

final class ConnectionConfig: ObservableObject {
    static let shared = ConnectionConfig()

    // yeah we dont use default coz we expect auto discovery to find it
    private static var defaultOverrideIP: String { "" }
    private static var defaultRemoteServerIP: String { AppConstants.Connection.defaultRemoteServerIP }
    private static var defaultWireGuardServerHost: String { AppConstants.Proxy.address }
    private static var defaultWireGuardServerPort: UInt16 { AppConstants.Proxy.defaultPort }

    @Published var tunnelIfaceIp: String?
    @Published var tunnelIfaceSubnetMask: String?
    @Published var tunnelPeerIp: String?
    @Published var tunnelPeerSubnetMask: String?
    @Published var tunnelPeerReachable: Bool = false
    @Published var overrideTunnelPeerIp: String = overrideIPStorage {
        didSet { Self.overrideIPStorage = overrideTunnelPeerIp }
    }
    @Published var overrideTunnelPeerReachable: Bool = false

    @Published var remoteServerIp: String = remoteServerIPStorage {
        didSet { Self.remoteServerIPStorage = remoteServerIp }
    }
    @Published var remotePeerIp: String?
    @Published var remoteReachable: Bool = false

    @Published var useLocalVPN: Bool = useLocalVPNStorage {
        didSet { Self.useLocalVPNStorage = useLocalVPN }
    }

    @Published var useDirectConnection: Bool = useDirectConnectionStorage {
        didSet { Self.useDirectConnectionStorage = useDirectConnection }
    }
    @Published var directConnectionIp: String?
    @Published var directConnectionReachable: Bool = false

    @Published var wireguardServerHost: String = wireguardServerHostStorage {
        didSet { Self.wireguardServerHostStorage = wireguardServerHost }
    }

    @Published var wireguardServerPort: UInt16 = wireguardServerPortStorage {
        didSet { Self.wireguardServerPortStorage = wireguardServerPort }
    }

    private let directObserverLock = NSLock()
    private var directNetworkObserverTask: Task<Void, Never>?

    private static var overrideIPStorage: String {
        get { UserDefaults.standard.tunnelOverridePeerIp ?? defaultOverrideIP }
        set { UserDefaults.standard.tunnelOverridePeerIp = newValue }
    }

    private static var remoteServerIPStorage: String {
        get { UserDefaults.standard.remoteServerIp ?? defaultRemoteServerIP }
        set { UserDefaults.standard.remoteServerIp = newValue }
    }

    private static var useLocalVPNStorage: Bool {
        get { UserDefaults.standard.useLocalVPN }
        set { UserDefaults.standard.useLocalVPN = newValue }
    }

    private static var useDirectConnectionStorage: Bool {
        get { UserDefaults.standard.useDirectConnection }
        set { UserDefaults.standard.useDirectConnection = newValue }
    }

    private static var wireguardServerHostStorage: String {
        get { UserDefaults.standard.wireGuardServerHost ?? defaultWireGuardServerHost }
        set { UserDefaults.standard.wireGuardServerHost = newValue }
    }

    private static var wireguardServerPortStorage: UInt16 {
        get { UserDefaults.standard.wireGuardServerPort ?? defaultWireGuardServerPort }
        set { UserDefaults.standard.wireGuardServerPort = newValue }
    }

    var tunnelPeerActive: ActiveState { tunnelPeerReachable ? .yes : .no }
    var overrideTunnelPeerActive: ActiveState { overrideTunnelPeerReachable ? .yes : .no }
    var remoteActive: ActiveState { remoteReachable ? .yes : .no }
    var directConnectionActive: ActiveState { directConnectionReachable ? .yes : .no }

    var effectiveRemoteServerIp: String {
        if UserDefaults.standard.useDirectConnection {
            return Self.discoverDirectConnectionIP() ?? directConnectionIp ?? ""
        }
        return remoteServerIp
    }

    var formattedTunnelIface: String? {
        guard let ip = tunnelIfaceIp, !ip.isEmpty else { return nil }
        if let mask = tunnelIfaceSubnetMask, let cidr = Self.cidrPrefix(from: mask) {
            return "\(ip)/\(cidr)"
        }
        return ip
    }

    var formattedTunnelPeer: String? {
        guard let ip = tunnelPeerIp, !ip.isEmpty else { return nil }
        if let mask = tunnelPeerSubnetMask, let cidr = Self.cidrPrefix(from: mask) {
            return "\(ip)/\(cidr)"
        }
        return ip
    }

    static func cidrPrefix(from subnetMask: String) -> Int? {
        let octets = subnetMask.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return nil }
        return octets.reduce(0) { $0 + $1.nonzeroBitCount }
    }

    // MARK: - Direct Connection (Personal Hotspot / Wi-Fi without VPN)

    private static func ipv4AddressesFromSystemInterfaces() -> [(name: String, ip: String)] {
        var results: [(name: String, ip: String)] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return results
        }
        defer { freeifaddrs(ifaddrPtr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && isRunning && !isLoopback,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let res = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if res == 0 {
                    let ip = String(cString: hostname)
                    if !ip.isEmpty && !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") {
                        results.append((name: name, ip: ip))
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return results
    }

    /// Discovers the best local direct IP for VPN-less connection:
    /// - Personal Hotspot (`bridge100` / `bridge*`, typically `172.20.10.1`)
    /// - Wi-Fi (`en0` / `.wifi`)
    /// Ignores cellular (`pdp_ip*`) and VPN (`utun*`) interfaces.
    static func discoverDirectConnectionIP() -> String? {
        var bridgeIPs: [String] = []
        var wifiIPs: [String] = []

        func addUnique(_ ip: String, to list: inout [String]) {
            guard !ip.isEmpty,
                  !ip.contains(":"),
                  !ip.hasPrefix("169.254."),
                  !ip.hasPrefix("127."),
                  !list.contains(ip) else { return }
            list.append(ip)
        }

        // 1. Inspect live kernel interfaces via getifaddrs (most reliable for bridge100)
        for entry in ipv4AddressesFromSystemInterfaces() {
            let lower = entry.name.lowercased()
            if lower == "bridge100" || lower.hasPrefix("bridge") {
                addUnique(entry.ip, to: &bridgeIPs)
            } else if lower == "en0" {
                addUnique(entry.ip, to: &wifiIPs)
            }
        }

        // 2. Supplement with Minimuxer's scanned active interfaces
        for iface in Minimuxer.shared.network.activeInterfaces {
            let lower = iface.name.lowercased()
            if lower == "bridge100" || lower.hasPrefix("bridge") {
                addUnique(iface.ip, to: &bridgeIPs)
            } else if iface.type == .wifi || lower == "en0" {
                addUnique(iface.ip, to: &wifiIPs)
            }
        }

        // Prefer Wi-Fi when actively connected to Wi-Fi; otherwise prefer Personal Hotspot bridge100
        let preferWifi = Minimuxer.shared.network.isWifiSatisfied
        let candidates = preferWifi ? (wifiIPs + bridgeIPs) : (bridgeIPs + wifiIPs)

        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 {
            return candidates[0]
        }

        for ip in candidates {
            if Minimuxer.shared.core.testDeviceConnection(ifaddr: ip, timeout: 250) {
                return ip
            }
        }
        return candidates[0]
    }

    func refreshDirectConnectionStatus() async {
        let (ip, reachable): (String?, Bool) = await Task.detached(priority: .userInitiated) {
            guard let discovered = ConnectionConfig.discoverDirectConnectionIP() else {
                return (nil, false)
            }
            let ok = Minimuxer.shared.core.testDeviceConnection(ifaddr: discovered, timeout: 500)
            return (discovered, ok)
        }.value

        await MainActor.run {
            self.directConnectionIp = ip
            self.directConnectionReachable = reachable
            if self.useDirectConnection {
                self.remoteReachable = reachable
            }
        }
    }

    func startObservingDirectConnectionNetworkChanges() {
        directObserverLock.lock()
        let alreadyStarted = (directNetworkObserverTask != nil)
        if !alreadyStarted {
            directNetworkObserverTask = Task.detached(priority: .utility) { [weak self] in
                for await _ in Minimuxer.shared.network.pathPublisher.values {
                    guard !Task.isCancelled else { break }
                    guard let self = self else { break }
                    if UserDefaults.standard.useDirectConnection {
                        await self.refreshDirectConnectionStatus()
                        await Minimuxer.shared.network.refreshEndpoint()
                    }
                }
            }
        }
        directObserverLock.unlock()
    }
}

extension UserDefaults {
    @objc var tunnelOverridePeerIp: String? {
        get { self.string(forKey: "TunnelOverridePeerIp") }
        set { self.set(newValue, forKey: "TunnelOverridePeerIp") }
    }

    @objc var remoteServerIp: String? {
        get { self.string(forKey: "RemoteServerIp") }
        set { self.set(newValue, forKey: "RemoteServerIp") }
    }

    @objc var wireGuardServerHost: String? {
        get { self.string(forKey: "WireGuardServerHost") }
        set { self.set(newValue, forKey: "WireGuardServerHost") }
    }

    var wireGuardServerPort: UInt16? {
        get {
            guard self.object(forKey: "WireGuardServerPort") != nil else { return nil }
            let val = self._wireGuardServerPort
            return (val > 0 && val <= 65535) ? UInt16(val) : nil
        }
        set {
            if let newValue {
                self._wireGuardServerPort = Int(newValue)
            } else {
                self.removeObject(forKey: "WireGuardServerPort")
            }
        }
    }

    @objc(wireGuardServerPort) private var _wireGuardServerPort: Int {
        get { self.integer(forKey: "WireGuardServerPort") }
        set { self.set(newValue, forKey: "WireGuardServerPort") }
    }
}
