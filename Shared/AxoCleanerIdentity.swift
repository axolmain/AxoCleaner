import Foundation

/// Debug builds must never claim the installed release's privacy identity.
enum AxoCleanerIdentity {
    #if DEBUG
    static let bundleIdentifier = "com.axolmain.AxoCleaner.Debug"
    static let urlScheme = "axocleaner-debug"
    static let isDebug = true
    static let watcherNotificationPrefix = bundleIdentifier
    static let supportDirectoryName = "Pearcleaner-Debug"
    static let cliName = "axoclean-debug"
    static let temporaryDirectoryPrefix = "axocleaner-debug"
    #else
    static let bundleIdentifier = "com.axolmain.AxoCleaner"
    static let urlScheme = "axocleaner"
    static let isDebug = false
    // Retain the existing release notification and storage names.
    static let watcherNotificationPrefix = "Pearcleaner"
    static let supportDirectoryName = "Pearcleaner"
    static let cliName = "axoclean"
    static let temporaryDirectoryPrefix = "pearcleaner"
    #endif

    static let helperIdentifier = bundleIdentifier + ".Helper"
    static let sentinelIdentifier = bundleIdentifier + ".Sentinel"
    static let finderIdentifier = bundleIdentifier + ".FinderOpen"
    static let passwordRequest = bundleIdentifier + ".passwordRequest"
    static let passwordResponse = bundleIdentifier + ".passwordResponse"
    static let watcherStart = watcherNotificationPrefix + ".StartFileWatcher"
    static let watcherStop = watcherNotificationPrefix + ".StopFileWatcher"
    /// Asks a running Sentinel to re-read which watchers are switched on.
    static let sentinelReloadSettings = watcherNotificationPrefix + ".ReloadSentinelSettings"
    /// App setting: Sentinel watches for apps moved to the Trash.
    static let sentinelTrashSettingKey = "settings.sentinel.enable"
    /// App setting: Sentinel offers to clear installers after an app is installed.
    static let sentinelInstallersSettingKey = "settings.sentinel.installers"
}
