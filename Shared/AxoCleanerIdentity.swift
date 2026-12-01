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

    /// The code-signing rule the helper applies to every caller: this app,
    /// signed by the given team. Returns nil for a team identifier that is
    /// not plain letters and digits, so nothing unexpected reaches the rule.
    ///
    /// The team identifier is quoted. Unquoted, one that starts with a digit
    /// is read as a malformed number, the rule is rejected, and the helper
    /// aborts on its first connection.
    static func helperClientRequirement(teamIdentifier: String) -> String? {
        let allowed = teamIdentifier.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0))
        }
        guard !teamIdentifier.isEmpty, allowed else { return nil }
        return "anchor apple generic and identifier \"\(bundleIdentifier)\""
            + " and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
    }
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
