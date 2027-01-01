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

        AppShortcut(intent: InstallIPAIntent(),
                    phrases: [
                        "Install IPA with \(.applicationName)",
                        "Install an IPA with \(.applicationName)",
                    ],
                    shortTitle: "Install IPA",
                    systemImageName: "square.and.arrow.down")

        AppShortcut(intent: InstalledAppsExpirationIntent(),
                    phrases: [
                        "Xem số ngày còn lại trong \(.applicationName)",
                        "Kiểm tra hạn ứng dụng \(.applicationName)",
                    ],
                    shortTitle: "Xem số ngày còn lại",
                    systemImageName: "clock.badge.checkmark")

        AppShortcut(intent: PrepareCellularRefreshIntent(),
                    phrases: [
                        "Tải Profile làm mới 4G với \(.applicationName)",
                    ],
                    shortTitle: "4G Bước 1: Tải Profile",
                    systemImageName: "arrow.down.circle")

        AppShortcut(intent: ApplyCellularRefreshIntent(),
                    phrases: [
                        "Cài Profile làm mới 4G với \(.applicationName)",
                    ],
                    shortTitle: "4G Bước 2: Cài Profile",
                    systemImageName: "checkmark.shield")
    }
    
    public static var shortcutTileColor: ShortcutTileColor {
        return .teal
    }
}
