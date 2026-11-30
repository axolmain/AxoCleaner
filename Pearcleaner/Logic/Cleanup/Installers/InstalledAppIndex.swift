//
//  InstalledAppIndex.swift
//  AxoCleaner
//
//  A lightweight list of installed apps, read straight from Info.plists so
//  the CLI and Sentinel-triggered checks don't depend on the app list UI.
//

import Foundation

struct InstalledApp: Hashable, Sendable {
    let name: String
    let path: String
    let bundleIdentifier: String?
    let version: String?
    let key: String
}

struct InstalledAppIndex: Sendable {
    let apps: [InstalledApp]

    init(apps: [InstalledApp]) {
        self.apps = apps
    }

    static func defaultFolders() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var folders = ["/Applications", "/Applications/Utilities", "\(home)/Applications"]
        for path in FolderSettingsManager.shared.folderPaths where !folders.contains(path) {
            folders.append(path)
        }
        return folders
    }

    /// Reads every .app directly inside the given folders.
    static func load(folders: [String] = defaultFolders()) -> InstalledAppIndex {
        var seen = Set<String>()
        var apps: [InstalledApp] = []
        for folder in folders {
            let folderURL = URL(fileURLWithPath: folder, isDirectory: true)
            guard let contents = try? FileManager.default.contentsOfDirectory(
                at: folderURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            for url in contents where url.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                let resolved = url.resolvingSymlinksInPath().path
                guard seen.insert(resolved).inserted, let app = read(url) else { continue }
                apps.append(app)
            }
        }
        return InstalledAppIndex(apps: apps)
    }

    static func read(_ url: URL) -> InstalledApp? {
        let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        let fallbackName = url.deletingPathExtension().lastPathComponent
        let name = (info?["CFBundleName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
        let key = InstallerNameMatcher.appKey(fallbackName)
        guard !key.isEmpty else { return nil }
        return InstalledApp(
            name: fallbackName.isEmpty ? name : fallbackName,
            path: url.path,
            bundleIdentifier: info?["CFBundleIdentifier"] as? String,
            version: (info?["CFBundleShortVersionString"] as? String) ?? (info?["CFBundleVersion"] as? String),
            key: key
        )
    }

    /// The installed app an installer file name refers to, if any. When
    /// several apps match, the longest name wins ("Foo Pro" over "Foo").
    func match(installerFileName: String) -> InstallerMatch? {
        let parsed = InstallerNameMatcher.parseInstallerName(installerFileName)
        let candidates = apps.filter { InstallerNameMatcher.nameMatches(appKey: $0.key, installerTokens: parsed.nameTokens) }
        guard let app = candidates.max(by: { $0.key.count < $1.key.count }) else { return nil }
        return InstallerMatch(
            appName: app.name,
            appPath: app.path,
            bundleIdentifier: app.bundleIdentifier,
            installedVersion: app.version,
            installerVersion: parsed.version,
            relation: InstallerMatch.Relation.between(installedVersion: app.version, installerVersion: parsed.version),
            verifiedByBundleID: false
        )
    }

    /// Matches the apps found inside a mounted disk image by bundle identifier.
    func match(bundledApps: [InstalledApp]) -> InstallerMatch? {
        for bundled in bundledApps {
            guard let identifier = bundled.bundleIdentifier,
                  let app = apps.first(where: { $0.bundleIdentifier == identifier }) else { continue }
            return InstallerMatch(
                appName: app.name,
                appPath: app.path,
                bundleIdentifier: identifier,
                installedVersion: app.version,
                installerVersion: bundled.version,
                relation: InstallerMatch.Relation.between(installedVersion: app.version, installerVersion: bundled.version),
                verifiedByBundleID: true
            )
        }
        return nil
    }
}
