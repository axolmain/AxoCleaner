//
//  OrphanOwnerInventory.swift
//  Pearcleaner
//
//  The orphan scan reports every Library item that no owner claims. That is
//  only safe when the list of owners is complete: an owner the scan failed to
//  see turns its live data into "orphans". This file builds that list and
//  records everything it could not read, so the scan can refuse to run on a
//  list it cannot trust.
//

import Foundation

/// Thread-safe record of locations a scan could not read.
final class ScanFailureLog: @unchecked Sendable {
    private let lock = NSLock()
    private var paths = Set<String>()

    func record(_ path: String) {
        lock.lock()
        paths.insert(path)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths.sorted()
    }
}

/// Everything that may own files in the Library, plus what could not be read
/// while finding it.
struct OrphanOwnerInventory {
    let apps: [AppInfo]
    /// Installed Homebrew formula names. Command-line tools have no app
    /// bundle, so without these their data always looks orphaned.
    let homebrewFormulae: [String]
    /// App folders, app bundles and package folders that could not be read.
    let unreadable: [String]

    /// True only when every place owners live was read in full and at least
    /// one app was found. A Mac with no apps at all is far less likely than a
    /// scan that silently found nothing.
    var isComplete: Bool { unreadable.isEmpty && !apps.isEmpty }

    /// Why the orphan scan must not run, in words for the user.
    var incompleteReason: String {
        if !unreadable.isEmpty {
            return "Could not read every installed app, so their files cannot be told apart from orphans:\n"
                + unreadable.map { "  \($0)" }.joined(separator: "\n")
        }
        return "No installed apps were found, so every file would look orphaned."
    }
}

enum OrphanOwnerInventoryLoader {
    static let standardHomebrewPrefixes = ["/opt/homebrew", "/usr/local"]

    /// Loads the full owner list and returns when it is done.
    ///
    /// Reading an app's icon hops to the main thread, so the work can never
    /// run there. Called from the main thread (the command line, tests), it
    /// runs in the background while this keeps the main run loop turning.
    static func load(
        appFolders: [String],
        homebrewPrefixes: [String] = standardHomebrewPrefixes
    ) -> OrphanOwnerInventory {
        guard Thread.isMainThread else {
            return loadBlocking(appFolders: appFolders, homebrewPrefixes: homebrewPrefixes)
        }
        let lock = NSLock()
        var loaded: OrphanOwnerInventory?
        DispatchQueue.global(qos: .userInitiated).async {
            let inventory = loadBlocking(appFolders: appFolders, homebrewPrefixes: homebrewPrefixes)
            lock.lock()
            loaded = inventory
            lock.unlock()
        }
        while true {
            lock.lock()
            let inventory = loaded
            lock.unlock()
            if let inventory { return inventory }
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
    }

    private static func loadBlocking(appFolders: [String], homebrewPrefixes: [String]) -> OrphanOwnerInventory {
        let failures = ScanFailureLog()
        let apps = getSortedApps(paths: appFolders, useStreaming: false, failures: failures, announceLoaded: false)
        let formulae = installedFormulae(prefixes: homebrewPrefixes, failures: failures)
        return OrphanOwnerInventory(apps: apps, homebrewFormulae: formulae, unreadable: failures.all)
    }

    /// Formula names from each prefix's Cellar. A Cellar that does not exist
    /// means Homebrew is not installed there; one that exists but cannot be
    /// listed is a failure.
    static func installedFormulae(prefixes: [String], failures: ScanFailureLog) -> [String] {
        var names = Set<String>()
        for prefix in prefixes {
            let cellar = prefix + "/Cellar"
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cellar, isDirectory: &isDirectory), isDirectory.boolValue else {
                continue
            }
            do {
                for entry in try FileManager.default.contentsOfDirectory(atPath: cellar) where !entry.hasPrefix(".") {
                    // "python@3.14" and "python" keep their data under the same name.
                    names.insert(String(entry.split(separator: "@", maxSplits: 1).first ?? Substring(entry)))
                }
            } catch {
                failures.record(cellar)
            }
        }
        return names.sorted()
    }

    /// Whether a folder that could not be listed counts as a failed read.
    /// A folder that does not exist holds no apps, so it does not, with one
    /// exception: a missing folder under /Volumes is a drive that is not
    /// plugged in, and the apps on it still own their data.
    static func isFailedRead(ofFolder path: String) -> Bool {
        if FileManager.default.fileExists(atPath: path) { return true }
        return URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix("/Volumes/")
    }

    /// Whether an app bundle that produced no AppInfo should count as a
    /// failed read. It does not when its Info.plist parses and simply has no
    /// bundle identifier: such a bundle owns no identifier-named data, so
    /// leaving it out cannot create an orphan. Anything else might have an
    /// identity we failed to read.
    static func isUnreadableOwner(_ appURL: URL) -> Bool {
        let candidates = infoPlistCandidates(for: appURL)
        for plist in candidates {
            guard let data = try? Data(contentsOf: plist),
                  let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { continue }
            let identifier = (parsed["CFBundleIdentifier"] as? String) ?? ""
            return !identifier.isEmpty
        }
        return true
    }

    private static func infoPlistCandidates(for appURL: URL) -> [URL] {
        var candidates = [
            appURL.appendingPathComponent("Contents/Info.plist"),
            appURL.appendingPathComponent("Info.plist"),
        ]
        // iOS apps on Apple Silicon keep the real bundle under Wrapper/.
        let wrapper = appURL.appendingPathComponent("Wrapper")
        if let wrapped = try? FileManager.default.contentsOfDirectory(at: wrapper, includingPropertiesForKeys: nil) {
            candidates += wrapped.filter { $0.pathExtension == "app" }.map { $0.appendingPathComponent("Info.plist") }
        }
        return candidates.filter { FileManager.default.fileExists(atPath: $0.path) }
    }
}

/// Decides whether a scanned Library item belongs to a known owner.
struct OrphanOwnership {
    /// Names shorter than this match too much by accident ("go" is inside
    /// "google"), so they claim nothing.
    static let minimumNameLength = 5

    struct AppIdentity {
        let bundleIdentifier: String
        let name: String
        let entitlements: [String]
    }

    private let apps: [AppIdentity]
    private let ownerNames: [String]

    init(apps: [AppInfo], homebrewFormulae: [String]) {
        self.apps = apps.map { app in
            AppIdentity(
                bundleIdentifier: app.bundleIdentifier.pearFormat(),
                name: app.appName.pearFormat(),
                entitlements: app.entitlements?.map { $0.pearFormat() }.filter { !$0.isEmpty } ?? []
            )
        }
        self.ownerNames = homebrewFormulae
            .map { $0.pearFormat() }
            .filter { $0.count >= OrphanOwnership.minimumNameLength }
    }

    /// Bundle identifiers of installed apps, normalised, for callers that
    /// need to ask "is this app installed?".
    var bundleIdentifiers: [String] { apps.map(\.bundleIdentifier) }

    /// - Parameter item: an entry directly inside one of the scanned Library
    ///   folders. Only its own name is matched. The folders above it are the
    ///   same for every item, so matching them would let an app that shares
    ///   a word with the path (a user called "steam", say) claim everything.
    func isOwned(_ item: URL) -> Bool {
        let name = item.lastPathComponent.pearFormat()
        let minimum = OrphanOwnership.minimumNameLength
        let containerName = item.path.contains("/Containers/") ? item.containerNameByUUID().pearFormat() : nil

        for app in apps {
            if app.bundleIdentifier.count >= minimum && name.contains(app.bundleIdentifier) { return true }
            if app.name.count >= minimum && name.contains(app.name) { return true }
            if app.entitlements.contains(where: { $0.count >= minimum && name.contains($0) }) { return true }
            if let containerName, app.bundleIdentifier.count >= minimum, containerName.contains(app.bundleIdentifier) {
                return true
            }
        }
        return ownerNames.contains { name.contains($0) }
    }
}
