//
//  ScheduleExpirationWarningNotificationOperation.swift
//  SideStore
//
//  Created by Magesh K on 30/07/26.
//  Copyright © 2026 AltStore. All rights reserved.
//

import UserNotifications
import Foundation
import CoreData

private func logExpirationWarning(_ message: String) {
    debugLog(message)
}

final class ScheduleExpirationWarningNotificationOperation: BaseStandaloneOperation<StandaloneOperationContext, Bool>, @unchecked Sendable {
    let installedApp: InstalledApp

    init(installedApp: InstalledApp, context: StandaloneOperationContext) throws {
        self.installedApp = installedApp
        try super.init(context: context)
    }

    override func execute(parentProgress: Progress?) async throws -> Bool {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[ScheduleExpirationWarningNotificationOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[ScheduleExpirationWarningNotificationOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        self.setProgress(20)

        await Self.rescheduleAllActiveApps(in: self.context.dbBackgroundContext)

        self.setProgress(100)
        return true
    }

    public static func rescheduleAllActiveApps(in providedContext: NSManagedObjectContext? = nil) async {
        #if !os(tvOS)
        let center = UNUserNotificationCenter.current()
        let prefix = "\(AppManager.expirationWarningNotificationID)."

        // Xóa toàn bộ thông báo sắp hết hạn cũ trước khi lên lịch mới
        let pendingRequests = await center.pendingNotificationRequests()
        let oldIdentifiers = pendingRequests
            .map(\.identifier)
            .filter { $0.hasPrefix(prefix) || $0 == AppManager.expirationWarningNotificationID }
        if !oldIdentifiers.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: oldIdentifiers)
        }

        let ud = UserDefaults.standard
        guard ud.expirationNotificationsEnabled else {
            logExpirationWarning("[ScheduleExpirationWarningNotificationOperation] Expiration notifications disabled by user.")
            return
        }

        let dbContext = providedContext ?? DatabaseManager.shared.persistentContainer.newBackgroundContext()
        var appsInfo: [(bundleID: String, name: String, expirationDate: Date)] = []

        let excludedBundleIDs = Set(ud.expirationNotificationExcludedBundleIDs)
        dbContext.performAndWait {
            let activeApps = InstalledApp.fetchActiveApps(in: dbContext)
            appsInfo = activeApps
                .filter { !excludedBundleIDs.contains($0.bundleIdentifier) }
                .map { ($0.bundleIdentifier, $0.name, $0.expirationDate) }
        }

        guard !appsInfo.isEmpty else { return }

        let leadDays = max(0, ud.expirationWarningLeadDays)
        let leadHours = max(0, min(23, ud.expirationWarningLeadHours))
        let repeatHours = max(0, ud.expirationWarningRepeatHours)

        let leadSeconds = TimeInterval(leadDays * 86400 + leadHours * 3600)
        let repeatSeconds = TimeInterval(repeatHours * 3600)
        let now = Date()

        struct PendingCandidate {
            let identifier: String
            let targetDate: Date
            let title: String
            let body: String
        }

        var candidates: [PendingCandidate] = []

        for app in appsInfo {
            let safeBundleID = app.bundleID.replacingOccurrences(of: " ", with: "_")
            var offsets: [TimeInterval] = []

            if leadSeconds > 0 {
                offsets.append(leadSeconds)
                if repeatSeconds > 0 {
                    var nextOffset = leadSeconds - repeatSeconds
                    var safetyCounter = 0
                    while nextOffset > 0 && safetyCounter < 48 {
                        offsets.append(nextOffset)
                        nextOffset -= repeatSeconds
                        safetyCounter += 1
                    }
                }
            }

            // Luôn có mốc 0 giờ (đã hết hạn)
            offsets.append(0)

            for (idx, offset) in offsets.enumerated() {
                let targetDate = app.expirationDate.addingTimeInterval(-offset)
                guard targetDate.timeIntervalSince(now) > 1 else { continue }

                let identifier = "\(prefix)\(safeBundleID).\(idx).\(Int(offset))"
                let title: String
                let body: String

                if offset <= 0 {
                    title = "\(app.name) đã hết hạn"
                    body = "\(app.name) đã hết hạn. Hãy mở SideStore hoặc chạy Phím tắt để làm mới."
                } else {
                    let remainingLabel = Self.formatOffset(offset)
                    title = "\(app.name) sắp hết hạn"
                    body = "\(app.name) sẽ hết hạn sau \(remainingLabel). Mở SideStore hoặc chạy Phím tắt để làm mới."
                }

                candidates.append(PendingCandidate(
                    identifier: identifier,
                    targetDate: targetDate,
                    title: title,
                    body: body
                ))
            }
        }

        // iOS giới hạn tối đa 64 pending local notifications; ưu tiên 56 mốc gần nhất
        candidates.sort { $0.targetDate < $1.targetDate }
        let limitedCandidates = candidates.prefix(56)

        for item in limitedCandidates {
            let triggerInterval = item.targetDate.timeIntervalSince(now)
            guard triggerInterval > 1 else { continue }

            let content = UNMutableNotificationContent()
            content.title = item.title
            content.body = item.body
            content.sound = .default

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: triggerInterval, repeats: false)
            let request = UNNotificationRequest(identifier: item.identifier, content: content, trigger: trigger)

            do {
                try await center.add(request)
            } catch {
                logExpirationWarning("[ScheduleExpirationWarningNotificationOperation] Failed to schedule '\(item.identifier)': \(error)")
            }
        }

        logExpirationWarning("[ScheduleExpirationWarningNotificationOperation] Scheduled \(limitedCandidates.count) expiration notification(s) for \(appsInfo.count) app(s).")
        #else
        NotificationCenter.default.post(name: NSNotification.Name("TVTopShelfItemsDidChangeNotification"), object: nil)
        #endif
    }

    private static func formatOffset(_ seconds: TimeInterval) -> String {
        let totalSeconds = Int(seconds)
        let days = totalSeconds / 86400
        let hours = (totalSeconds % 86400) / 3600
        let minutes = (totalSeconds % 3600) / 60

        if days > 0 {
            if hours > 0 {
                return "\(days) ngày \(hours) giờ"
            }
            return "\(days) ngày"
        } else if hours > 0 {
            if minutes > 0 {
                return "\(hours) giờ \(minutes) phút"
            }
            return "\(hours) giờ"
        } else if minutes > 0 {
            return "\(minutes) phút"
        } else {
            return "dưới 1 phút"
        }
    }
}
