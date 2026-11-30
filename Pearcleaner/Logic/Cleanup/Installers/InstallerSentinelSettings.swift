//
//  InstallerSentinelSettings.swift
//  AxoCleaner
//
//  Sentinel runs while either of its watchers is switched on: apps moved to
//  the Trash, or leftover installers after an app is installed.
//

import Foundation

enum SentinelRegistration {
    static var watchesTrash: Bool {
        UserDefaults.standard.bool(forKey: AxoCleanerIdentity.sentinelTrashSettingKey)
    }

    static var watchesInstallers: Bool {
        UserDefaults.standard.bool(forKey: AxoCleanerIdentity.sentinelInstallersSettingKey)
    }

    /// Registers or unregisters the Sentinel agent to match the settings, and
    /// tells a running Sentinel to pick up the change.
    static func sync() {
        launchctl(load: watchesTrash || watchesInstallers)
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(AxoCleanerIdentity.sentinelReloadSettings), object: nil, userInfo: nil, deliverImmediately: true)
    }
}
