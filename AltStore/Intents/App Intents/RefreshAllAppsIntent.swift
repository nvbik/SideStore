//
//  RefreshAllAppsIntent.swift
//  AltStore
//
//  Created by Riley Testut on 8/18/23.
//  Copyright © 2023 Riley Testut. All rights reserved.
//

import AppIntents
import CoreData
import Foundation
import SideSign
import UserNotifications
import Minimuxer

// Shouldn't conform types we don't own to protocols we don't own, so make custom
// NSError subclass that conforms to CustomLocalizedStringResourceConvertible instead.
//
// Would prefer to just conform ALTLocalizedError to CustomLocalizedStringResourceConvertible,
// but that can't be done without raising minimum version for ALTLocalizedError to iOS 16 :/
@available(iOS 16, tvOS 16, *)
class IntentError: NSError, CustomLocalizedStringResourceConvertible, @unchecked Sendable
{
    var localizedStringResource: LocalizedStringResource {
        return "\(self.localizedDescription)"
    }
    
    init(_ error: some Error)
    {
        let serializedError = (error as NSError).sanitizedForSerialization()
        super.init(domain: serializedError.domain, code: serializedError.code, userInfo: serializedError.userInfo)
    }
    
    required init?(coder: NSCoder)
    {
        super.init(coder: coder)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct InstallIPAIntent: AppIntent, ProgressReportingIntent
{
    static var title: LocalizedStringResource = "Install IPA"
    static var description = IntentDescription("Installs an IPA file with SideStore.")
    static var openAppWhenRun = false

    @Parameter(title: "IPA File")
    var ipaFile: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("Install \(\.$ipaFile)")
    }

    init()
    {
        self.progress.completedUnitCount = 0
        self.progress.totalUnitCount = 1
    }

    func perform() async throws -> some IntentResult
    {
        do
        {
            try await DatabaseManager.shared.start()

            let temporaryDirectory = FileManager.default.uniqueTemporaryURL()
            defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)

            let ipaURL = temporaryDirectory.appendingPathComponent("App.ipa")
            try self.ipaFile.data.write(to: ipaURL)

            let intentProgress = self.progress
            _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<InstalledApp, Error>) in
                let group = AppManager.shared.install(.url(ipaURL)) { result in
                    continuation.resume(with: result)
                }
                intentProgress.addChild(group.progress, withPendingUnitCount: 1)
            }

            return .result()
        }
        catch
        {
            let intentError = IntentError(error)
            throw intentError
        }
    }
}


@available(iOS 17.0, tvOS 17.0, *)
extension RefreshAllAppsIntent
{
    private actor OperationActor
    {
        private(set) var operation: BackgroundRefreshAppsOperation?
        
        func set(_ operation: BackgroundRefreshAppsOperation?)
        {
            self.operation = operation
        }
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct RefreshAllAppsIntent: AppIntent, CustomIntentMigratedAppIntent, PredictableIntent, ProgressReportingIntent, ForegroundContinuableIntent
{
    static let intentClassName = "RefreshAllIntent"
    
    static var title: LocalizedStringResource = "Refresh All Apps"
    static var description = IntentDescription("Refreshes your sideloaded apps to prevent them from expiring.")
    
    static var parameterSummary: some ParameterSummary {
        Summary("Refresh All Apps")
    }
    
    static var predictionConfiguration: some IntentPredictionConfiguration {
        IntentPrediction {
            DisplayRepresentation(
                title: "Refresh All Apps",
                subtitle: ""
            )
        }
    }
    
    let presentsNotifications: Bool
    
    private let operationActor = OperationActor()
    
    init(presentsNotifications: Bool)
    {
        self.presentsNotifications = presentsNotifications
        
        self.progress.completedUnitCount = 0
        self.progress.totalUnitCount = 1
    }
    
    init()
    {
        self.init(presentsNotifications: true)
    }
    
    func perform() async throws -> some IntentResult & ProvidesDialog
    {
        do
        {
            // Request foreground execution at ~27 seconds to gracefully handle timeout.
            let deadline: ContinuousClock.Instant = .now + .seconds(27)
            
            try await withThrowingTaskGroup(of: Void.self) { taskGroup in
                taskGroup.addTask {
                    try await self.refreshAllApps()
                }
                
                taskGroup.addTask {
                    try await Task.sleep(until: deadline)
                    throw OperationError.timedOut
                }
                
                do
                {
                    for try await _ in taskGroup.prefix(1)
                    {
                        // We only care about the first child task to complete.
                        taskGroup.cancelAll()
                        break
                    }
                }
                catch OperationError.timedOut
                {
                    // We took too long to finish and return the final result,
                    // so we'll now present a normal notification when finished.
                    let operation = await self.operationActor.operation
                    operation?.presentsFinishedNotification = true
                    
                    try await self.requestToContinueInForeground()
                }
            }
            
            return .result(dialog: "Làm mới ứng dụng thành công.")
        }
        catch
        {
            let intentError = IntentError(error)
            throw intentError
        }
    }
}

@available(iOS 17.0, tvOS 17.0, *)
private extension RefreshAllAppsIntent
{
    func refreshAllApps() async throws
    {
        try await DatabaseManager.shared.start()
        
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        let installedApps = await context.perform { InstalledApp.fetchAppsForRefreshingAll(in: context) }
        
        try await withCheckedThrowingContinuation { continuation in
            let operation = try? AppManager.shared.backgroundRefresh(installedApps, presentsNotifications: self.presentsNotifications) { (result) in
                do
                {
                    let results = try result.get()
                    
                    for (_, result) in results
                    {
                        guard case let .failure(error) = result else { continue }
                        throw error
                    }
                    
                    continuation.resume()
                }
                catch OperationError.noInstalledApps
                {
                    continuation.resume()
                }
                catch
                {
                    continuation.resume(throwing: error)
                }
            }
            
            guard let operation else {
                debugLog("[RefreshAllAppsIntent] backgroundRefresh instance is nil")
                return 
            }
            
            operation.ignoresServerNotFoundError = false
            
            self.progress.addChild(operation.progress, withPendingUnitCount: 1)
            
            Task {
                await self.operationActor.set(operation)
            }
        }
    }
}

// MARK: - Xem số ngày còn lại

@available(iOS 17.0, tvOS 17.0, *)
struct InstalledAppsExpirationIntent: AppIntent
{
    static var title: LocalizedStringResource = "Xem số ngày còn lại"
    static var description = IntentDescription("Hiển thị và trả về thời gian còn lại chi tiết của tất cả ứng dụng đang hoạt động trong SideStore.")
    static var openAppWhenRun: Bool = false

    static var parameterSummary: some ParameterSummary {
        Summary("Xem số ngày còn lại")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog
    {
        do
        {
            try await DatabaseManager.shared.start()
            let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            let now = Date()

            let lines: [String] = await context.perform {
                let activeApps = InstalledApp.fetchActiveApps(in: context)
                    .sorted { $0.expirationDate < $1.expirationDate }
                return activeApps.map { app in
                    let remaining = ExpirationTimeFormatter.formatRemainingTime(until: app.expirationDate, from: now)
                    return "• \(app.name): \(remaining)"
                }
            }

            let message = lines.isEmpty
                ? "Không có ứng dụng nào đang hoạt động."
                : lines.joined(separator: "\n")

            return .result(value: message, dialog: IntentDialog(stringLiteral: message))
        }
        catch
        {
            throw IntentError(error)
        }
    }
}

// MARK: - 4G Bước 1: Tải Profile làm mới (chạy nền hoàn toàn, không chạm minimuxer)

@available(iOS 17.0, tvOS 17.0, *)
struct PrepareCellularRefreshIntent: AppIntent
{
    static var title: LocalizedStringResource = "4G Bước 1: Tải Profile làm mới"
    static var description = IntentDescription("Tải trước toàn bộ .mobileprovision qua 4G/5G ở chế độ nền và lưu tạm xuống bộ nhớ đệm mà không chạm vào minimuxer.")
    static var openAppWhenRun: Bool = false

    static var parameterSummary: some ParameterSummary {
        Summary("4G Bước 1: Tải Profile làm mới")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog
    {
        do
        {
            try await DatabaseManager.shared.start()
            let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()

            struct AppTarget: Sendable {
                let name: String
                let bundleIdentifier: String
                let resignedBundleIdentifier: String
                let useMainProfile: Bool
                let extensionResignedIDs: [String]
            }

            let targets: [AppTarget] = await context.perform {
                let apps = InstalledApp.fetchAppsForRefreshingAll(in: context)
                return apps.map { app in
                    AppTarget(
                        name: app.name,
                        bundleIdentifier: app.bundleIdentifier,
                        resignedBundleIdentifier: app.resignedBundleIdentifier,
                        useMainProfile: app.useMainProfile,
                        extensionResignedIDs: app.appExtensions.map(\.resignedBundleIdentifier)
                    )
                }
            }

            guard !targets.isEmpty else {
                let msg = "Không có ứng dụng nào cần làm mới."
                return .result(value: msg, dialog: IntentDialog(stringLiteral: msg))
            }

            let team = try await AuthManager.shared.getAuthenticatedTeam()
            let allAppIDs = try await DeveloperPortalProxy.shared.fetchAppIDs(for: team)
            let appIDByBundle = Dictionary(allAppIDs.map { ($0.bundleIdentifier, $0) }, uniquingKeysWith: { first, _ in first })

            var entries: [(appName: String, bundleIdentifier: String, resignedBundleIdentifier: String, mainProfileData: Data, extensionProfiles: [String: Data])] = []
            var downloadedCount = 0

            for target in targets {
                guard let mainAppID = appIDByBundle[target.resignedBundleIdentifier] ?? appIDByBundle[target.bundleIdentifier] else {
                    debugLog("[PrepareCellularRefreshIntent] Skipping \(target.name): App ID not found for \(target.resignedBundleIdentifier)")
                    continue
                }

                let mainProfile = try await DeveloperPortalProxy.shared.downloadProvisioningProfile(
                    for: mainAppID,
                    deviceType: DeveloperPortalProxy.currentDeviceType,
                    team: team
                )
                downloadedCount += 1

                var extProfiles: [String: Data] = [:]
                if !target.useMainProfile {
                    for extResignedID in target.extensionResignedIDs {
                        if let extAppID = appIDByBundle[extResignedID] {
                            let extProfile = try await DeveloperPortalProxy.shared.downloadProvisioningProfile(
                                for: extAppID,
                                deviceType: DeveloperPortalProxy.currentDeviceType,
                                team: team
                            )
                            extProfiles[extResignedID] = extProfile.data
                            downloadedCount += 1
                        }
                    }
                }

                entries.append((
                    appName: target.name,
                    bundleIdentifier: target.bundleIdentifier,
                    resignedBundleIdentifier: target.resignedBundleIdentifier,
                    mainProfileData: mainProfile.data,
                    extensionProfiles: extProfiles
                ))
            }

            guard !entries.isEmpty else {
                throw NSError(
                    domain: "PrepareCellularRefreshIntent",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy App ID phù hợp trên tài khoản Apple để tải profile."]
                )
            }

            _ = try CellularRefreshManager.shared.saveCachedProfiles(entries: entries)
            let msg = "Đã tải sẵn \(downloadedCount) profile cho \(entries.count) ứng dụng. Sẵn sàng tắt 4G để cài đặt."
            return .result(value: msg, dialog: IntentDialog(stringLiteral: msg))
        }
        catch
        {
            throw IntentError(error)
        }
    }
}

// MARK: - 4G Bước 2: Cài Profile làm mới (chạy nền hoàn toàn, không throw lỗi)

@available(iOS 17.0, tvOS 17.0, *)
struct ApplyCellularRefreshIntent: AppIntent
{
    static var title: LocalizedStringResource = "4G Bước 2: Cài Profile làm mới"
    static var description = IntentDescription("Khởi động minimuxer ở nền sau khi tắt 4G, bơm toàn bộ profile đã tải, cập nhật Core Data và Widget, và luôn trả về an toàn để bật lại 4G.")
    static var openAppWhenRun: Bool = false

    static var parameterSummary: some ParameterSummary {
        Summary("4G Bước 2: Cài Profile làm mới")
    }

    private func postResultNotification(title: String, body: String) async {
        #if !os(tvOS)
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "sidestore.cellular.refresh.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
        #endif
    }

    private func ensureMinimuxerReadyInBackground() async throws {
        syncMinimuxerBackendFromUserDefaults()

        if case .success(true) = await minimuxer.core.isReady(withNetworkCheck: false) {
            return
        }

        guard let pairingFile = PairingFileManager.shared.fetchPairingFile(), !pairingFile.isEmpty else {
            throw NSError(
                domain: "ApplyCellularRefreshIntent",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy Pairing File để khởi động minimuxer."]
            )
        }

        try await AppBootManager.shared.startMinimuxer(pairingFile: pairingFile)

        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            await minimuxer.network.refreshEndpoint()
            if case .success(true) = await minimuxer.core.isReady(withNetworkCheck: false) {
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    func perform() async -> some IntentResult & ReturnsValue<String> & ProvidesDialog
    {
        do
        {
            guard let manifest = CellularRefreshManager.shared.loadCachedProfilesManifest(),
                  !manifest.apps.isEmpty else {
                let msg = "Không có profile nào trong bộ nhớ đệm. Hãy chạy Bước 1 trước."
                await postResultNotification(title: "Làm mới ứng dụng thất bại", body: msg)
                return .result(value: msg, dialog: IntentDialog(stringLiteral: msg))
            }

            try await DatabaseManager.shared.start()
            try await ensureMinimuxerReadyInBackground()

            let dbContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            var updatedSummaries: [(name: String, expirationDate: Date)] = []

            for cachedApp in manifest.apps {
                guard let mainData = CellularRefreshManager.shared.loadCachedProfileData(fileName: cachedApp.mainProfileFileName) else {
                    continue
                }

                try await installProvisioningProfiles(mainData)
                let mainProfile = try? ALTProvisioningProfile(data: mainData)

                var parsedExtProfiles: [String: ALTProvisioningProfile] = [:]
                for (extBundleID, extFileName) in cachedApp.extensionProfileFiles {
                    if let extData = CellularRefreshManager.shared.loadCachedProfileData(fileName: extFileName) {
                        try await installProvisioningProfiles(extData)
                        if let parsed = try? ALTProvisioningProfile(data: extData) {
                            parsedExtProfiles[extBundleID] = parsed
                        }
                    }
                }

                let updatedExpDate: Date? = try await dbContext.perform {
                    let predicate = NSPredicate(
                        format: "%K == %@ OR %K == %@",
                        #keyPath(InstalledApp.resignedBundleIdentifier), cachedApp.resignedBundleIdentifier,
                        #keyPath(InstalledApp.bundleIdentifier), cachedApp.bundleIdentifier
                    )
                    guard let installedApp = InstalledApp.first(satisfying: predicate, in: dbContext) else {
                        return mainProfile?.expirationDate
                    }

                    if let mainProfile {
                        installedApp.update(provisioningProfile: mainProfile)
                    }
                    for ext in installedApp.appExtensions {
                        if let extProfile = parsedExtProfiles[ext.resignedBundleIdentifier] ?? parsedExtProfiles[ext.bundleIdentifier] {
                            ext.update(provisioningProfile: extProfile)
                        } else if installedApp.useMainProfile, let mainProfile {
                            ext.update(provisioningProfile: mainProfile)
                        }
                    }
                    if dbContext.hasChanges {
                        try dbContext.save()
                    }
                    return installedApp.expirationDate
                }

                if let expDate = updatedExpDate {
                    updatedSummaries.append((name: cachedApp.appName, expirationDate: expDate))
                }
            }

            await WidgetDataManager.publishCurrentInstalledApps(in: dbContext)
            await ScheduleExpirationWarningNotificationOperation.rescheduleAll(in: dbContext)
            CellularRefreshManager.shared.clearCachedProfiles()

            let now = Date()
            updatedSummaries.sort { $0.expirationDate < $1.expirationDate }
            let detailLines = updatedSummaries.map { item in
                "• \(item.name): \(ExpirationTimeFormatter.formatRemainingTime(until: item.expirationDate, from: now))"
            }
            let body = detailLines.isEmpty
                ? "Tất cả ứng dụng đã được làm mới."
                : detailLines.joined(separator: "\n")

            await postResultNotification(title: "Làm mới ứng dụng thành công", body: body)
            return .result(value: body, dialog: IntentDialog(stringLiteral: "Làm mới ứng dụng thành công.\n\(body)"))
        }
        catch
        {
            let errMsg = "Lỗi khi cài profile 4G: \(error.localizedDescription)"
            debugLog("[ApplyCellularRefreshIntent] \(errMsg)")
            await postResultNotification(title: "Làm mới ứng dụng thất bại", body: errMsg)
            return .result(value: errMsg, dialog: IntentDialog(stringLiteral: errMsg))
        }
    }
}
