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

public enum ExpirationTimeFormatter {
    /// Formats remaining time until `expirationDate` without rounding up.
    /// Examples:
    /// - "Còn 6 ngày 5 giờ"
    /// - "Còn 5 giờ 30 phút"
    /// - "Còn 45 phút"
    /// - "Còn dưới 1 phút"
    /// - "Đã hết hạn"
    public static func formatRemainingTime(until expirationDate: Date, from now: Date = Date()) -> String {
        let remaining = expirationDate.timeIntervalSince(now)
        if remaining <= 0 {
            return "Đã hết hạn"
        }

        let totalSeconds = Int(floor(remaining))
        if totalSeconds < 60 {
            return "Còn dưới 1 phút"
        }

        let totalMinutes = totalSeconds / 60
        let totalHours = totalMinutes / 60
        let days = totalHours / 24
        let hours = totalHours % 24
        let minutes = totalMinutes % 60

        if days > 0 {
            return "Còn \(days) ngày \(hours) giờ"
        } else if totalHours > 0 {
            return "Còn \(totalHours) giờ \(minutes) phút"
        } else {
            return "Còn \(minutes) phút"
        }
    }
}

final class ScheduleExpirationWarningNotificationOperation: BaseStandaloneOperation<StandaloneOperationContext, Bool>, @unchecked Sendable {
    let installedApp: InstalledApp

    private static let maxRepeatsPerApp = 12

    init(installedApp: InstalledApp, context: StandaloneOperationContext) throws {
        self.installedApp = installedApp
        try super.init(context: context)
    }

    private static func sanitizedIdentifier(for bundleID: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        return bundleID.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined()
    }

    private static func identifierPrefix(for bundleID: String) -> String {
        return "\(AppManager.expirationWarningNotificationID).\(sanitizedIdentifier(for: bundleID))."
    }

    static func rescheduleAll(in context: NSManagedObjectContext) async {
        #if !os(tvOS)
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let expirationIDs = pending
            .map(\.identifier)
            .filter { $0.hasPrefix(AppManager.expirationWarningNotificationID) }

        if !expirationIDs.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: expirationIDs)
        }

        guard UserDefaults.standard.isExpirationNotificationsEnabled else {
            Self.debugLog("[ScheduleExpirationWarningNotificationOperation] Expiration notifications disabled; cleared all pending alerts.")
            return
        }

        struct AppSnapshot: Sendable {
            let name: String
            let bundleIdentifier: String
            let resignedBundleIdentifier: String
            let expirationDate: Date
        }

        let snapshots: [AppSnapshot] = await context.perform {
            let apps = InstalledApp.fetchActiveApps(in: context)
            return apps.map {
                AppSnapshot(
                    name: $0.name,
                    bundleIdentifier: $0.bundleIdentifier,
                    resignedBundleIdentifier: $0.resignedBundleIdentifier,
                    expirationDate: $0.expirationDate
                )
            }
        }

        let excluded = Set(UserDefaults.standard.expirationNotificationExcludedBundleIDs)
        let now = Date()

        for snapshot in snapshots {
            if excluded.contains(snapshot.resignedBundleIdentifier) || excluded.contains(snapshot.bundleIdentifier) {
                continue
            }
            await scheduleNotifications(
                appName: snapshot.name,
                bundleKey: snapshot.resignedBundleIdentifier,
                expirationDate: snapshot.expirationDate,
                now: now,
                center: center
            )
        }
        #else
        NotificationCenter.default.post(name: NSNotification.Name("TVTopShelfItemsDidChangeNotification"), object: nil)
        #endif
    }

    private static func scheduleNotifications(
        appName: String,
        bundleKey: String,
        expirationDate: Date,
        now: Date,
        center: UNUserNotificationCenter
    ) async {
        let leadDays = max(0, UserDefaults.standard.expirationNotificationLeadDays)
        let leadHours = max(0, UserDefaults.standard.expirationNotificationLeadHours)
        let repeatHours = max(0, UserDefaults.standard.expirationNotificationRepeatHours)

        let leadTime = TimeInterval(leadDays * 24 * 3600 + leadHours * 3600)
        let prefix = identifierPrefix(for: bundleKey)

        var scheduledEntries: [(id: String, fireDate: Date, title: String, body: String)] = []

        if leadTime > 0 {
            let firstWarningDate = expirationDate.addingTimeInterval(-leadTime)
            if repeatHours > 0 {
                let repeatInterval = TimeInterval(repeatHours * 3600)
                var currentFireDate = firstWarningDate
                var index = 0
                while currentFireDate < expirationDate && index < maxRepeatsPerApp {
                    if currentFireDate > now {
                        let remainingText = ExpirationTimeFormatter.formatRemainingTime(until: expirationDate, from: currentFireDate)
                        scheduledEntries.append((
                            id: "\(prefix)warn.\(index)",
                            fireDate: currentFireDate,
                            title: "\(appName) sắp hết hạn",
                            body: "\(appName) \(remainingText.lowercased()). Hãy mở SideStore để làm mới trước khi hết hạn."
                        ))
                    }
                    currentFireDate = currentFireDate.addingTimeInterval(repeatInterval)
                    index += 1
                }
            } else if firstWarningDate > now {
                let remainingText = ExpirationTimeFormatter.formatRemainingTime(until: expirationDate, from: firstWarningDate)
                scheduledEntries.append((
                    id: "\(prefix)warn.0",
                    fireDate: firstWarningDate,
                    title: "\(appName) sắp hết hạn",
                    body: "\(appName) \(remainingText.lowercased()). Hãy mở SideStore để làm mới trước khi hết hạn."
                ))
            }
        }

        if expirationDate > now {
            scheduledEntries.append((
                id: "\(prefix)expired",
                fireDate: expirationDate,
                title: "\(appName) đã hết hạn",
                body: "\(appName) đã hết hạn. Vui lòng làm mới hoặc cài đặt lại ứng dụng."
            ))
        }

        for entry in scheduledEntries {
            let triggerInterval = entry.fireDate.timeIntervalSince(now)
            guard triggerInterval > 0 else { continue }

            let content = UNMutableNotificationContent()
            content.title = entry.title
            content.body = entry.body
            content.sound = .default

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: triggerInterval, repeats: false)
            let request = UNNotificationRequest(identifier: entry.id, content: content, trigger: trigger)

            do {
                try await center.add(request)
            } catch {
                Self.debugLog("[ScheduleExpirationWarningNotificationOperation] Failed to schedule notification '\(entry.id)': \(error)")
            }
        }
    }

    override func execute(parentProgress: Progress?) async throws -> Bool {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[ScheduleExpirationWarningNotificationOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[ScheduleExpirationWarningNotificationOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        self.setProgress(10)

        let center = UNUserNotificationCenter.current()
        let now = Date()
        var appName = ""
        var bundleIdentifier = ""
        var resignedBundleIdentifier = ""
        var expirationDate = Date()

        self.setProgress(30)
        installedApp.managedObjectContext?.performAndWait {
            appName = installedApp.name
            bundleIdentifier = installedApp.bundleIdentifier
            resignedBundleIdentifier = installedApp.resignedBundleIdentifier
            expirationDate = installedApp.expirationDate
        }

        guard !resignedBundleIdentifier.isEmpty else {
            self.setProgress(100)
            return true
        }

        #if !os(tvOS)
        let prefix = Self.identifierPrefix(for: resignedBundleIdentifier)
        let legacyIDs = [
            "\(AppManager.expirationWarningNotificationID).24h",
            "\(AppManager.expirationWarningNotificationID).6h",
            "\(AppManager.expirationWarningNotificationID).0h"
        ]
        let pending = await center.pendingNotificationRequests()
        var toRemove = pending
            .map(\.identifier)
            .filter { $0.hasPrefix(prefix) }
        if bundleIdentifier == StoreApp.altstoreAppID {
            toRemove.append(contentsOf: legacyIDs)
        }
        if !toRemove.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: toRemove)
        }

        self.setProgress(50)

        guard UserDefaults.standard.isExpirationNotificationsEnabled else {
            self.setProgress(100)
            return true
        }

        let excluded = Set(UserDefaults.standard.expirationNotificationExcludedBundleIDs)
        guard !excluded.contains(resignedBundleIdentifier) && !excluded.contains(bundleIdentifier) else {
            self.setProgress(100)
            return true
        }

        await Self.scheduleNotifications(
            appName: appName,
            bundleKey: resignedBundleIdentifier,
            expirationDate: expirationDate,
            now: now,
            center: center
        )
        #else
        NotificationCenter.default.post(name: NSNotification.Name("TVTopShelfItemsDidChangeNotification"), object: nil)
        #endif

        self.setProgress(100)
        return true
    }
}
