//
//  AnisetteServersManager.swift
//  SideStore
//
//  Created by Magesh K on 28/07/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation

public struct AnisetteServerItem: Codable, Identifiable, Hashable {
    public var id: String { address }
    public var name: String
    public var address: String
    public var isHidden: Bool

    public init(name: String, address: String, isHidden: Bool = false) {
        self.name = name
        self.address = address
        self.isHidden = isHidden
    }
}

public actor AnisetteServersManager {
    public static let shared = AnisetteServersManager()
    public static let defaultSource = AppConstants.Anisette.Servers.defaultSource

    public static let builtInDefaultServers: [AnisetteServerItem] = [
        AnisetteServerItem(name: "SideStore (New)", address: "https://new.ani.sidestore.io", isHidden: false),
        AnisetteServerItem(name: "StikStore 3", address: "https://ani3.stikstore.app", isHidden: false),
        AnisetteServerItem(name: "StikStore 2", address: "https://ani2.stikstore.app", isHidden: false),
        AnisetteServerItem(name: "iLoader", address: "https://ani.iloader.app", isHidden: false),
        AnisetteServerItem(name: "iLoader 2", address: "https://ani2.iloader.app", isHidden: false),
        AnisetteServerItem(name: "SideStore", address: "https://ani.sidestore.io", isHidden: false),
        AnisetteServerItem(name: "SideStore (.app)", address: "https://ani.sidestore.app", isHidden: false),
        AnisetteServerItem(name: "SideStore (.zip)", address: "https://ani.sidestore.zip", isHidden: false),
        AnisetteServerItem(name: "SideStore (Windows ADI)", address: "https://win.ani.sidestore.io", isHidden: false),
    ]

    private var inMemoryServersCache: [AnisetteServerItem]?

    private let userFacingFileURL: URL = {
        let docs = FileManager.default.documentsDirectory
        return docs.appendingPathComponent("anisette-servers.json")
    }()

    private let privateBackupFileURL: URL = {
        let appSupport = FileManager.default.applicationSupportDirectory
        let dir = appSupport.appendingPathComponent("SideStore", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("anisette-servers-backup.json")
    }()

    private let customLocalListMigrationKey = "AnisetteServersManager.customLocalListMigratedV1"

    private init() {}

    // MARK: - Local Persistence & In-Memory Caching

    public func loadLocalServers() -> [AnisetteServerItem] {
        // One-time migration away from legacy remote servers.json catalog to the built-in curated list
        if !UserDefaults.standard.bool(forKey: customLocalListMigrationKey) {
            UserDefaults.standard.set(true, forKey: customLocalListMigrationKey)
            UserDefaults.standard.menuAnisetteURL = AppConstants.Anisette.Servers.defaultServerURL
            saveLocalServers(Self.builtInDefaultServers)
            return Self.builtInDefaultServers
        }

        if let cached = inMemoryServersCache, !cached.isEmpty {
            return cached
        }

        let fileManager = FileManager.default

        if !fileManager.fileExists(atPath: userFacingFileURL.path) && fileManager.fileExists(atPath: privateBackupFileURL.path) {
            try? fileManager.copyItem(at: privateBackupFileURL, to: userFacingFileURL)
        }

        let targetURL = fileManager.fileExists(atPath: userFacingFileURL.path) ? userFacingFileURL : privateBackupFileURL

        guard fileManager.fileExists(atPath: targetURL.path),
              let data = try? Data(contentsOf: targetURL) else {
            saveLocalServers(Self.builtInDefaultServers)
            return Self.builtInDefaultServers
        }

        let decoder = Foundation.JSONDecoder()
        var items: [AnisetteServerItem] = []

        if let decoded = try? decoder.decode([AnisetteServerItem].self, from: data) {
            items = decoded
        } else if let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for dict in json {
                if let name = dict["name"] as? String, let address = dict["address"] as? String {
                    let isHidden = dict["isHidden"] as? Bool ?? false
                    items.append(AnisetteServerItem(name: name, address: address, isHidden: isHidden))
                }
            }
        }

        if items.isEmpty {
            items = Self.builtInDefaultServers
            saveLocalServers(items)
            return items
        }

        inMemoryServersCache = items
        return items
    }

    public func saveLocalServers(_ items: [AnisetteServerItem]) {
        let finalItems = items.isEmpty ? Self.builtInDefaultServers : items
        inMemoryServersCache = finalItems

        let encoder = Foundation.JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        if let data = try? encoder.encode(finalItems) {
            try? data.write(to: userFacingFileURL, options: .atomic)
            try? data.write(to: privateBackupFileURL, options: .atomic)
        }

        let active = finalItems.filter { !$0.isHidden }.map(\.address)
        let currentURL = UserDefaults.standard.menuAnisetteURL
        if !active.contains(where: { $0.caseInsensitiveCompare(currentURL) == .orderedSame }), let first = active.first {
            UserDefaults.standard.menuAnisetteURL = first
            if first.caseInsensitiveCompare(currentURL) != .orderedSame {
                AnisetteConfigManager.shared.anisetteAdiBlob = nil
                debugLog("[AnisetteServersManager] Server changed automatically -> reset adi.pb & syncing client config")
                Task {
                    try? await AnisetteConfigManager.shared.syncFromServerAndApplyClientConfig(serverURLString: first)
                }
            }
        }
    }

    public func getActiveServerURLs() -> [String] {
        let servers = loadLocalServers()
        let active = servers.filter { !$0.isHidden }.map(\.address)
        return active.isEmpty ? Self.builtInDefaultServers.map(\.address) : active
    }

    // MARK: - Custom Server Management & Next Server Failover

    @discardableResult
    public func addCustomServer(name: String, address: String) -> [AnisetteServerItem] {
        var normalizedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedAddress.lowercased().hasPrefix("http://") && !normalizedAddress.lowercased().hasPrefix("https://") {
            normalizedAddress = "https://\(normalizedAddress)"
        }
        while normalizedAddress.hasSuffix("/") {
            normalizedAddress.removeLast()
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedName.isEmpty ? (URL(string: normalizedAddress)?.host ?? normalizedAddress) : trimmedName

        var items = loadLocalServers()
        if let existingIndex = items.firstIndex(where: { $0.address.caseInsensitiveCompare(normalizedAddress) == .orderedSame }) {
            items[existingIndex].name = displayName
            items[existingIndex].isHidden = false
        } else {
            items.append(AnisetteServerItem(name: displayName, address: normalizedAddress, isHidden: false))
        }
        saveLocalServers(items)
        return items
    }

    @discardableResult
    public func removeServer(address: String) -> [AnisetteServerItem] {
        var items = loadLocalServers()
        items.removeAll { $0.address.caseInsensitiveCompare(address) == .orderedSame }
        if items.isEmpty {
            items = Self.builtInDefaultServers
        }
        saveLocalServers(items)
        return items
    }

    public func peekNextServer() -> AnisetteServerItem? {
        let servers = loadLocalServers().filter { !$0.isHidden }
        let pool = servers.isEmpty ? Self.builtInDefaultServers : servers
        guard !pool.isEmpty else { return nil }

        let currentURL = UserDefaults.standard.menuAnisetteURL
        if let currentIndex = pool.firstIndex(where: { $0.address.caseInsensitiveCompare(currentURL) == .orderedSame }) {
            let nextIndex = (currentIndex + 1) % pool.count
            return pool[nextIndex]
        }
        return pool.first
    }

    @discardableResult
    public func switchToNextServer() -> AnisetteServerItem? {
        guard let next = peekNextServer() else { return nil }
        UserDefaults.standard.menuAnisetteURL = next.address
        UserDefaults.standard.useOnDeviceAnisette = false
        UserDefaults.standard.synchronize()
        AnisetteConfigManager.shared.anisetteAdiBlob = nil
        debugLog("[AnisetteServersManager] Switched to next server '\(next.name)' (\(next.address)) -> reset adi.pb")
        return next
    }

    // MARK: - Local Reset & Compatibility Stubs (Remote servers.json Removed)

    public var isOfflineMode: Bool {
        get { false }
        set { }
    }

    public var importedFileName: String? {
        get { nil }
        set { }
    }

    @discardableResult
    public func resetToOriginalState() async throws -> [AnisetteServerItem] {
        inMemoryServersCache = nil
        UserDefaults.standard.menuAnisetteURL = AppConstants.Anisette.Servers.defaultServerURL
        AnisetteConfigManager.shared.anisetteAdiBlob = nil
        saveLocalServers(Self.builtInDefaultServers)
        return Self.builtInDefaultServers
    }

    @discardableResult
    public func syncWithRemote(sourceURLString: String? = nil, forceRemote: Bool = false) async throws -> [AnisetteServerItem] {
        // Remote catalog fetching from servers.sidestore.io/servers.json is disabled by design.
        return loadLocalServers()
    }

    public func performDailySyncIfNeeded() async {
        // No-op: local curated server list is used instead of remote servers.json.
    }

    public func syncOnFailureIfNeeded() async {
        // No-op: local curated server list is used instead of remote servers.json.
    }
}
