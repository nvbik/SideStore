//
//  RefreshAllAppsIntent.swift
//  AltStore
//
//  Created by Riley Testut on 8/18/23.
//  Copyright © 2023 Riley Testut. All rights reserved.
//

import Foundation
import AppIntents
import SideSign
import UserNotifications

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
        CellularRefreshManager.shared.isShortcutCellularBypassActive = true
        defer {
            CellularRefreshManager.shared.isShortcutCellularBypassActive = false
        }

        do
        {
            // If refreshing on cellular data with Cellular Refresh enabled, bring SideStore to foreground
            // immediately so iOS allows opening the TurnOffData / TurnOnData shortcuts.
            if await CellularRefreshManager.shared.refreshNetworkAndCheckCellularToggleNeeded()
            {
                try await self.requestToContinueInForeground()
            }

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
            
            let summary = await InstalledAppsExpirationIntent.buildSummary()
            return .result(dialog: IntentDialog(stringLiteral: "Làm mới thành công:\n\(summary)"))
        }
        catch
        {
            await CellularRefreshManager.shared.turnOnDataIfNeeded()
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


@available(iOS 17.0, tvOS 17.0, *)
struct InstalledAppsExpirationIntent: AppIntent
{
    static var title: LocalizedStringResource = "Xem số ngày còn lại"
    static var description = IntentDescription("Hiển thị số ngày còn lại của các ứng dụng đã cài đặt trên SideStore.")
    static var openAppWhenRun = false

    static var parameterSummary: some ParameterSummary {
        Summary("Xem số ngày còn lại của các ứng dụng")
    }

    static func formatRemainingTime(until expirationDate: Date, from now: Date = Date()) -> String
    {
        let interval = expirationDate.timeIntervalSince(now)
        if interval <= 0
        {
            return "Đã hết hạn"
        }

        let totalSeconds = Int(interval)
        let days = totalSeconds / 86400
        let hours = (totalSeconds % 86400) / 3600
        let minutes = (totalSeconds % 3600) / 60

        if days > 0
        {
            if hours > 0
            {
                return "Còn \(days) ngày \(hours) giờ"
            }
            else if minutes > 0
            {
                return "Còn \(days) ngày \(minutes) phút"
            }
            else
            {
                return "Còn \(days) ngày"
            }
        }
        else if hours > 0
        {
            if minutes > 0
            {
                return "Còn \(hours) giờ \(minutes) phút"
            }
            else
            {
                return "Còn \(hours) giờ"
            }
        }
        else if minutes > 0
        {
            return "Còn \(minutes) phút"
        }
        else
        {
            return "Còn dưới 1 phút"
        }
    }

    static func buildSummary() async -> String
    {
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        let now = Date()
        let entries: [(name: String, expirationDate: Date)] = await context.perform {
            let activeApps = InstalledApp.fetchActiveApps(in: context)
            return activeApps
                .sorted { $0.expirationDate < $1.expirationDate }
                .map { ($0.name, $0.expirationDate) }
        }

        guard !entries.isEmpty else {
            return "Hiện chưa có ứng dụng nào được cài đặt."
        }

        return entries.map { entry in
            "• \(entry.name): \(formatRemainingTime(until: entry.expirationDate, from: now))"
        }.joined(separator: "\n")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog
    {
        do
        {
            try await DatabaseManager.shared.start()
            let summary = await Self.buildSummary()
            return .result(value: summary, dialog: IntentDialog(stringLiteral: summary))
        }
        catch
        {
            let intentError = IntentError(error)
            throw intentError
        }
    }
}


@available(iOS 17.0, tvOS 17.0, *)
struct PrepareCellularRefreshIntent: AppIntent, ProgressReportingIntent
{
    static var title: LocalizedStringResource = "4G Bước 1: Tải Profile làm mới"
    static var description = IntentDescription("Tải trước Provisioning Profile bằng 4G ở chế độ nền (không cần mở SideStore). Sau bước này, hãy tắt 4G rồi chạy Bước 2.")
    static var openAppWhenRun = false

    static var parameterSummary: some ParameterSummary {
        Summary("4G Bước 1: Tải Profile làm mới")
    }

    init()
    {
        self.progress.completedUnitCount = 0
        self.progress.totalUnitCount = 1
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog
    {
        CellularRefreshManager.shared.beginStagingSession()
        defer {
            CellularRefreshManager.shared.endStagingSession()
        }

        do
        {
            try await DatabaseManager.shared.start()

            let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            let installedApps = await context.perform { InstalledApp.fetchAppsForRefreshingAll(in: context) }

            guard !installedApps.isEmpty else {
                let msg = "Hiện chưa có ứng dụng nào để làm mới."
                return .result(value: msg, dialog: IntentDialog(stringLiteral: msg))
            }

            let intentProgress = self.progress
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let operation = try? AppManager.shared.backgroundRefresh(installedApps, presentsNotifications: false) { result in
                    do
                    {
                        let results = try result.get()
                        for (_, appResult) in results
                        {
                            guard case let .failure(error) = appResult else { continue }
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
                    continuation.resume(throwing: OperationError.unknownResult)
                    return
                }

                operation.ignoresServerNotFoundError = false
                intentProgress.addChild(operation.progress, withPendingUnitCount: 1)
            }

            let payload = try CellularRefreshManager.shared.commitStagedSession()
            let msg = "Đã tải xong profile cho \(payload.apps.count) ứng dụng. Tiếp tục tắt 4G và chạy Bước 2."
            return .result(value: msg, dialog: IntentDialog(stringLiteral: msg))
        }
        catch
        {
            let intentError = IntentError(error)
            throw intentError
        }
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct ApplyCellularRefreshIntent: AppIntent
{
    static var title: LocalizedStringResource = "4G Bước 2: Cài Profile làm mới"
    static var description = IntentDescription("Cài đặt các Profile đã tải ở Bước 1 khi đã tắt 4G (chạy nền, không cần mở SideStore). Luôn trả kết quả an toàn để Phím tắt tiếp tục bật lại 4G.")
    static var openAppWhenRun = false

    static var parameterSummary: some ParameterSummary {
        Summary("4G Bước 2: Cài Profile làm mới")
    }

    private func sendNotification(title: String, body: String)
    {
        #if !os(tvOS)
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(identifier: "sidestore.cellular.shortcut.\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
        #endif
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog
    {
        do
        {
            try await DatabaseManager.shared.start()

            guard let payload = CellularRefreshManager.shared.loadStagedPayload(), !payload.apps.isEmpty else {
                let msg = "Không tìm thấy profile chờ cài. Hãy chạy Bước 1 (Tải Profile) trước."
                self.sendNotification(title: "Làm mới 4G chưa hoàn tất", body: msg)
                return .result(value: msg, dialog: IntentDialog(stringLiteral: msg))
            }

            try await CellularRefreshManager.shared.ensureMinimuxerReadyForOfflineShortcut(timeout: 3.0)

            let dbContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            let now = Date()
            var refreshedEntries: [(name: String, expirationDate: Date)] = []
            var refreshedAltStoreApp: InstalledApp?

            for stagedApp in payload.apps
            {
                var parsedProfiles: [String: ALTProvisioningProfile] = [:]
                for entry in stagedApp.profiles
                {
                    try await installProvisioningProfiles(entry.profileData)
                    if let profile = try? ALTProvisioningProfile(data: entry.profileData)
                    {
                        parsedProfiles[entry.profileKey] = profile
                    }
                }

                let updatedEntry: (name: String, expirationDate: Date, isSideStore: Bool)? = try await dbContext.perform {
                    let predicate = NSPredicate(format: "%K == %@", #keyPath(InstalledApp.bundleIdentifier), stagedApp.bundleIdentifier)
                    guard let installedApp = InstalledApp.first(satisfying: predicate, in: dbContext),
                          let mainProfile = parsedProfiles.values.first else {
                        return nil
                    }

                    installedApp.update(provisioningProfile: mainProfile)
                    for ext in installedApp.appExtensions
                    {
                        if let extProfile = parsedProfiles[ext.bundleIdentifier]
                        {
                            ext.update(provisioningProfile: extProfile)
                        }
                    }

                    if dbContext.hasChanges
                    {
                        try dbContext.save()
                    }

                    return (installedApp.name, installedApp.expirationDate, installedApp.bundleIdentifier == StoreApp.altstoreAppID)
                }

                if let entry = updatedEntry
                {
                    refreshedEntries.append((name: entry.name, expirationDate: entry.expirationDate))
                    if entry.isSideStore
                    {
                        refreshedAltStoreApp = await dbContext.perform {
                            InstalledApp.fetchAltStore(in: dbContext)
                        }
                    }
                }
            }

            await MainActor.run {
                DatabaseManager.shared.viewContext.processPendingChanges()
            }
            await WidgetDataManager.publishCurrentInstalledApps(in: dbContext)

            if let altStoreApp = refreshedAltStoreApp
            {
                let ctx = StandaloneOperationContext(steps: .scheduleExpirationWarningNotification, dbBackgroundContext: dbContext)
                if let notifOp = try? ScheduleExpirationWarningNotificationOperation(installedApp: altStoreApp, context: ctx)
                {
                    try? await notifOp.execute()
                }
            }

            CellularRefreshManager.shared.clearStagedPayload()

            refreshedEntries.sort { $0.expirationDate < $1.expirationDate }
            let summary: String
            if refreshedEntries.isEmpty
            {
                summary = await InstalledAppsExpirationIntent.buildSummary()
            }
            else
            {
                summary = refreshedEntries.map { entry in
                    "• \(entry.name): \(InstalledAppsExpirationIntent.formatRemainingTime(until: entry.expirationDate, from: now))"
                }.joined(separator: "\n")
            }

            self.sendNotification(title: "Làm mới ứng dụng thành công", body: summary)
            return .result(value: summary, dialog: IntentDialog(stringLiteral: "Làm mới thành công:\n\(summary)"))
        }
        catch
        {
            // Không throw lỗi để Apple Shortcuts luôn tiếp tục chạy bước Bật lại 4G ở cuối.
            let errorMessage = "Lỗi khi cài profile: \(error.localizedDescription)"
            self.sendNotification(title: "Làm mới ứng dụng thất bại", body: errorMessage)
            return .result(value: errorMessage, dialog: IntentDialog(stringLiteral: errorMessage))
        }
    }
}
