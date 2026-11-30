//
//  main.swift
//  PearcleanerSentinel
//
//  Created by Alin Lupascu on 11/9/23.
//


import AppKit
import OSLog

private let logger = Logger(
    subsystem: AxoCleanerIdentity.bundleIdentifier,
    category: "Sentinel"
)

var globalFileWatcher: FileWatcher?
var applicationsWatcher: FileWatcher?
/// Apps waiting for their copy to finish before we look for installers.
var pendingInstalledApps = Set<String>()
/// Installers we've already offered to clear during this session.
var offeredInstallers = Set<String>()
let installerCheckQueue = DispatchQueue(label: "Sentinel.installers")

struct SentinelSettings {
    let watchTrash: Bool
    let watchInstallers: Bool

    /// Reads the main app's settings. Sentinel only runs when at least one
    /// watcher is on; if neither key can be read, keep the original behaviour
    /// (watch the Trash).
    static func load() -> SentinelSettings {
        let defaults = UserDefaults(suiteName: AxoCleanerIdentity.bundleIdentifier)
        let installers = defaults?.object(forKey: AxoCleanerIdentity.sentinelInstallersSettingKey) as? Bool
        let trash = defaults?.object(forKey: AxoCleanerIdentity.sentinelTrashSettingKey) as? Bool
        return SentinelSettings(watchTrash: trash ?? (installers == nil), watchInstallers: installers ?? false)
    }
}

func startGlobalFileWatcher() {
    guard SentinelSettings.load().watchTrash else {
        logger.debug("Trash watcher is switched off")
        return
    }
    guard globalFileWatcher == nil else {
        logger.debug("Trash watcher is already running")
        return
    }

    let home = FileManager.default.homeDirectoryForCurrentUser.path
    globalFileWatcher = FileWatcher(["\(home)/.Trash"])
    globalFileWatcher?.queue = DispatchQueue.global()
    globalFileWatcher?.callback = { event in
        guard event.created || event.renamed else { return }
        checkApp(file: event.path)
    }
    globalFileWatcher?.start()
    logger.info("Started Trash watcher; Sentinel only observes trashed app bundles")
}

func stopGlobalFileWatcher() {
    guard globalFileWatcher != nil else {
        logger.debug("Trash watcher is already stopped")
        return
    }

    globalFileWatcher?.stop()
    globalFileWatcher = nil
    logger.info("Stopped Trash watcher")
}

func setupNotificationListener() {
    let notificationCenter = DistributedNotificationCenter.default()
    notificationCenter.addObserver(forName: Notification.Name(AxoCleanerIdentity.watcherStart), object: nil, queue: nil) { _ in
        logger.debug("Received start notification")
        startGlobalFileWatcher()
    }
    notificationCenter.addObserver(forName: Notification.Name(AxoCleanerIdentity.watcherStop), object: nil, queue: nil) { _ in
        logger.debug("Received stop notification")
        stopGlobalFileWatcher()
    }
    notificationCenter.addObserver(forName: Notification.Name(AxoCleanerIdentity.sentinelReloadSettings), object: nil, queue: nil) { _ in
        logger.debug("Received settings reload")
        applySettings()
    }
}

func applySettings() {
    let settings = SentinelSettings.load()
    if settings.watchTrash { startGlobalFileWatcher() } else { stopGlobalFileWatcher() }
    if settings.watchInstallers { startApplicationsWatcher() } else { stopApplicationsWatcher() }
}

func main() {
    logger.info("Sentinel launched")
    setupNotificationListener()
    applySettings()
    RunLoop.main.run()
}

// --- Installers left behind after installing an app ---

func applicationFolders() -> [String] {
    ["/Applications", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
}

func startApplicationsWatcher() {
    guard applicationsWatcher == nil else { return }
    let folders = applicationFolders().filter { FileManager.default.fileExists(atPath: $0) }
    applicationsWatcher = FileWatcher(folders)
    applicationsWatcher?.queue = installerCheckQueue
    applicationsWatcher?.callback = { event in
        guard event.created || event.renamed else { return }
        let url = URL(fileURLWithPath: event.path)
        // Only app bundles placed directly in an Applications folder, not the files inside them.
        guard url.pathExtension.caseInsensitiveCompare("app") == .orderedSame,
              applicationFolders().contains(url.deletingLastPathComponent().path) else { return }
        scheduleInstallerCheck(for: url)
    }
    applicationsWatcher?.start()
    logger.info("Started Applications watcher for leftover installers")
}

func stopApplicationsWatcher() {
    guard applicationsWatcher != nil else { return }
    applicationsWatcher?.stop()
    applicationsWatcher = nil
    logger.info("Stopped Applications watcher")
}

/// Waits for the copy to settle before reading the new app, and checks each app once.
func scheduleInstallerCheck(for app: URL) {
    guard pendingInstalledApps.insert(app.path).inserted else { return }
    installerCheckQueue.asyncAfter(deadline: .now() + 10) {
        pendingInstalledApps.remove(app.path)
        checkForLeftoverInstallers(app: app)
    }
}

func checkForLeftoverInstallers(app: URL) {
    guard FileManager.default.fileExists(atPath: app.path),
          !FileManager.default.isInTrash(app),
          Bundle(url: app)?.bundleIdentifier != AxoCleanerIdentity.bundleIdentifier else { return }
    let appName = app.deletingPathExtension().lastPathComponent
    let home = FileManager.default.homeDirectoryForCurrentUser
    let folders = [home.appendingPathComponent("Downloads"), home.appendingPathComponent("Desktop")]

    var matches: [String] = []
    for folder in folders {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        for file in contents where InstallerNameMatcher.installerName(file.lastPathComponent, matchesApp: appName) {
            if !offeredInstallers.contains(file.path) { matches.append(file.path) }
        }
    }
    guard !matches.isEmpty else { return }
    offeredInstallers.formUnion(matches)

    var components = URLComponents()
    components.scheme = AxoCleanerIdentity.urlScheme
    components.host = "installers"
    components.queryItems = [URLQueryItem(name: "app", value: app.path)]
    guard let deepLink = components.url else { return }
    if NSWorkspace.shared.open(deepLink) {
        logger.notice("Offered to clear installers for a newly installed app: \(app.path, privacy: .private(mask: .hash))")
    } else {
        logger.error("Failed to open the Installers page for: \(app.path, privacy: .private(mask: .hash))")
    }
}


func checkApp(file: String) {
    let app = URL(fileURLWithPath: file)
    guard app.pathExtension.caseInsensitiveCompare("app") == .orderedSame,
          FileManager.default.isInTrash(app) else {
        return
    }

    guard let appBundle = Bundle(url: app) else {
        logger.error("Unable to read bundle information for path: \(file, privacy: .private(mask: .hash))")
        return
    }

    guard appBundle.bundleIdentifier != AxoCleanerIdentity.bundleIdentifier else {
        logger.debug("Ignoring Pearcleaner's own app bundle")
        return
    }

    var components = URLComponents()
    components.scheme = AxoCleanerIdentity.urlScheme
    components.host = "openApp"
    components.queryItems = [URLQueryItem(name: "path", value: file)]

    guard let deepLink = components.url else {
        logger.error("Unable to create deep link for path: \(file, privacy: .private(mask: .hash))")
        return
    }

    if NSWorkspace.shared.open(deepLink) {
        logger.notice("Opened Pearcleaner for a trashed app bundle: \(file, privacy: .private(mask: .hash))")
    } else {
        logger.error("Failed to open Pearcleaner for path: \(file, privacy: .private(mask: .hash))")
    }
}



// --- Trash Relationship ---
extension FileManager {
    public func isInTrash(_ file: URL) -> Bool {
        var relationship: URLRelationship = .other
        do {
            try getRelationship(&relationship, of: .trashDirectory, in: .userDomainMask, toItemAt: file)
            return relationship == .contains
        } catch {
            return false
        }
    }
}

main()
