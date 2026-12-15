//
//  AppShortcuts.swift
//  AltStore
//
//  Created by Riley Testut on 8/23/22.
//  Copyright © 2022 Riley Testut. All rights reserved.
//

import AppIntents

@available(iOS 17, tvOS 17, *)
public struct ShortcutsProvider: AppShortcutsProvider
{
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RefreshAllAppsIntent(),
                    phrases: [
                        "Refresh \(.applicationName)",
                        "Refresh \(.applicationName) apps",
                        "Refresh my \(.applicationName) apps",
                        "Refresh apps with \(.applicationName)",
                    ],
                    shortTitle: "Refresh All Apps",
                    systemImageName: "arrow.triangle.2.circlepath")

        AppShortcut(intent: PrepareCellularRefreshIntent(),
                    phrases: [
                        "Prepare cellular refresh in \(.applicationName)",
                        "Download profiles in \(.applicationName)",
                    ],
                    shortTitle: "4G Bước 1: Tải Profile",
                    systemImageName: "icloud.and.arrow.down")

        AppShortcut(intent: ApplyCellularRefreshIntent(),
                    phrases: [
                        "Apply cellular refresh in \(.applicationName)",
                        "Install profiles in \(.applicationName)",
                    ],
                    shortTitle: "4G Bước 2: Cài Profile",
                    systemImageName: "checkmark.shield")

        AppShortcut(intent: InstalledAppsExpirationIntent(),
                    phrases: [
                        "Check remaining days in \(.applicationName)",
                        "App expiration in \(.applicationName)",
                    ],
                    shortTitle: "Số ngày còn lại",
                    systemImageName: "calendar.badge.clock")

        AppShortcut(intent: InstallIPAIntent(),
                    phrases: [
                        "Install IPA with \(.applicationName)",
                        "Install an IPA with \(.applicationName)",
                    ],
                    shortTitle: "Install IPA",
                    systemImageName: "square.and.arrow.down")
    }
    
    public static var shortcutTileColor: ShortcutTileColor {
        return .teal
    }
}
