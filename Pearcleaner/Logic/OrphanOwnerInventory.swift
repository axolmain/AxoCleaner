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
    /// Names of the commands in the folders tools install themselves into.
    /// A tool installed by npm, cargo, dotnet or by hand is neither an app
    /// nor a formula, and its data is named after the command.
    let commands: [String]
    /// What the launch agents and daemons on this Mac still use.
    let launchJobs: LaunchJobClaims
    /// Names of the apps that come with macOS ("Music"). They are not in the
    /// user's app folders, and their data is named after them.
    let systemAppNames: [String]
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
        homebrewPrefixes: [String] = standardHomebrewPrefixes,
        commandFolders: [String] = standardCommandFolders,
        launchFolders: [String] = standardLaunchFolders,
        systemAppFolders: [String] = standardSystemAppFolders
    ) -> OrphanOwnerInventory {
        let work = {
            loadBlocking(appFolders: appFolders, homebrewPrefixes: homebrewPrefixes, commandFolders: commandFolders,
                         launchFolders: launchFolders, systemAppFolders: systemAppFolders)
        }
        guard Thread.isMainThread else { return work() }
        let lock = NSLock()
        var loaded: OrphanOwnerInventory?
        DispatchQueue.global(qos: .userInitiated).async {
            let inventory = work()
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

    private static func loadBlocking(
        appFolders: [String], homebrewPrefixes: [String], commandFolders: [String], launchFolders: [String],
        systemAppFolders: [String]
    ) -> OrphanOwnerInventory {
        let failures = ScanFailureLog()
        let apps = getSortedApps(paths: appFolders, useStreaming: false, failures: failures, announceLoaded: false)
        let formulae = installedFormulae(prefixes: homebrewPrefixes, failures: failures)
        let commands = installedCommands(folders: commandFolders, failures: failures)
        let launchJobs = launchJobClaims(folders: launchFolders, failures: failures)
        var systemAppNames = Set<String>()
        for folder in systemAppFolders {
            let entries = listing(of: folder, failures: failures) ?? []
            systemAppNames.formUnion(entries.filter { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) })
        }
        return OrphanOwnerInventory(
            apps: apps, homebrewFormulae: formulae, commands: commands, launchJobs: launchJobs,
            systemAppNames: systemAppNames.sorted(), unreadable: failures.all)
    }

    static let standardSystemAppFolders = ["/System/Applications", "/System/Applications/Utilities"]

    /// Where command-line tools put their commands: Homebrew, and the
    /// per-user folders of the common language tool installers.
    static var standardCommandFolders: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return standardHomebrewPrefixes.map { $0 + "/bin" }
            + [".local/bin", ".cargo/bin", ".dotnet/tools", "go/bin", ".bun/bin", ".deno/bin", ".npm-global/bin"]
                .map { home + "/" + $0 }
    }

    /// Where launchd reads the jobs it runs for this user and for the Mac.
    static var standardLaunchFolders: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/Library/LaunchAgents", "/Library/LaunchAgents", "/Library/LaunchDaemons"]
    }

    /// Names of the entries in each command folder. A folder that does not
    /// exist holds no commands; one that exists but cannot be listed is a
    /// failure.
    static func installedCommands(folders: [String], failures: ScanFailureLog) -> [String] {
        var names = Set<String>()
        for folder in folders {
            guard let entries = listing(of: folder, failures: failures) else { continue }
            names.formUnion(entries.filter { !$0.hasPrefix(".") })
        }
        return names.sorted()
    }

    /// Reads every job in the launch folders and keeps what the live ones
    /// use. A job is live when its program still exists. A job that cannot
    /// be read, or whose program is found through PATH, might be live, so it
    /// counts as live too.
    static func launchJobClaims(folders: [String], failures: ScanFailureLog) -> LaunchJobClaims {
        var liveJobFiles = Set<String>()
        var usedPaths = Set<String>()
        for folder in folders {
            guard let entries = listing(of: folder, failures: failures) else { continue }
            for entry in entries where entry.hasSuffix(".plist") {
                let file = URL(fileURLWithPath: folder).appendingPathComponent(entry)
                guard let data = try? Data(contentsOf: file),
                      let job = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else {
                    liveJobFiles.insert(LaunchJobClaims.comparable(file.path))
                    continue
                }
                let arguments = job["ProgramArguments"] as? [String] ?? []
                if let program = (job["Program"] as? String) ?? arguments.first, program.hasPrefix("/"),
                   !FileManager.default.fileExists(atPath: program) {
                    continue
                }
                liveJobFiles.insert(LaunchJobClaims.comparable(file.path))
                let named = arguments + ["Program", "StandardOutPath", "StandardErrorPath", "WorkingDirectory"]
                    .compactMap { job[$0] as? String }
                usedPaths.formUnion(named.filter { $0.hasPrefix("/") }.map(LaunchJobClaims.comparable))
            }
        }
        return LaunchJobClaims(liveJobFiles: liveJobFiles, usedPaths: usedPaths.sorted())
    }

    /// The names in a folder, or nil when there is nothing to read. Records
    /// a failure when the folder exists but cannot be listed.
    private static func listing(of folder: String, failures: ScanFailureLog) -> [String]? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        do {
            return try FileManager.default.contentsOfDirectory(atPath: folder)
        } catch {
            failures.record(folder)
            return nil
        }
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

/// What the launch agents and daemons that still work lay claim to.
struct LaunchJobClaims {
    static let none = LaunchJobClaims(liveJobFiles: [], usedPaths: [])

    /// Job files whose program still exists, or that could not be judged.
    let liveJobFiles: Set<String>
    /// Paths those jobs name: their program, its arguments, their log files
    /// and working folder.
    let usedPaths: [String]

    /// One spelling per path, so /var and /private/var compare equal.
    static func comparable(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// True for a live job's own file, and for an item a live job names or
    /// reaches into.
    func owns(_ item: URL) -> Bool {
        if liveJobFiles.isEmpty && usedPaths.isEmpty { return false }
        let path = LaunchJobClaims.comparable(item.path)
        if liveJobFiles.contains(path) { return true }
        let inside = path + "/"
        return usedPaths.contains { $0 == path || $0.hasPrefix(inside) }
    }
}

/// Decides whether a scanned Library item belongs to a known owner.
struct OrphanOwnership {
    /// Names shorter than this match too much by accident ("go" is inside
    /// "google"), so they claim nothing by being part of a longer name.
    /// They still claim an item whose whole name they are.
    static let minimumNameLength = 5
    /// A command claims an item when it is one of the words in the item's
    /// name ("playwright" in "ms-playwright"). Shorter words are too common.
    static let minimumWordLength = 3

    static let droppedExtensions: Set<String> = ["plist", "savedstate", "binarycookies", "log", "json"]

    /// Parts of a bundle identifier that say nothing about who made the app,
    /// and names too ordinary for one app to claim a folder by.
    static let ordinaryWords: Set<String> = [
        "com", "org", "net", "app", "apps", "dev", "www", "mac", "macos", "osx", "ios", "the", "inc", "llc",
        "ltd", "desktop", "client", "helper", "agent", "player", "browser", "launcher", "updater", "installer",
        "application", "software", "service", "services", "tools", "studio", "labs", "beta", "free", "lite",
        "team", "group", "project", "public", "user", "local", "main", "data", "cache", "caches", "logs",
        "config", "settings", "support", "store", "test", "temp", "default",
    ]

    struct AppIdentity {
        let bundleIdentifier: String
        let name: String
        let entitlements: [String]
    }

    private let apps: [AppIdentity]
    private let ownerNames: [String]
    /// App names and the telling parts of bundle identifiers. An item whose
    /// whole name is one of these belongs to that app: "Zen"
    /// (app.zen-browser.zen) keeps its profile in "zen", and "Creality Print"
    /// (com.creality.crealityprint) keeps its data in "Creality".
    private let appWords: Set<String>
    /// Formula and command names, as written and without a version on the
    /// end ("pip3" also answers to "pip").
    private let toolNames: Set<String>
    private let launchJobs: LaunchJobClaims

    init(inventory: OrphanOwnerInventory) {
        self.init(apps: inventory.apps, homebrewFormulae: inventory.homebrewFormulae, commands: inventory.commands,
                  launchJobs: inventory.launchJobs, systemAppNames: inventory.systemAppNames)
    }

    init(
        apps: [AppInfo], homebrewFormulae: [String], commands: [String] = [],
        launchJobs: LaunchJobClaims = .none, systemAppNames: [String] = []
    ) {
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

        var appWords = Set<String>()
        for words in apps.map({ [$0.appName] + $0.bundleIdentifier.split(separator: ".").map(String.init) })
            + [systemAppNames] {
            for word in words.map({ $0.pearFormat() }) where word.count >= OrphanOwnership.minimumWordLength
                && !OrphanOwnership.ordinaryWords.contains(word) {
                appWords.insert(word)
            }
        }
        self.appWords = appWords

        var toolNames = Set<String>()
        for tool in homebrewFormulae + commands {
            let name = tool.pearFormat()
            let unversioned = String(name.reversed().drop(while: \.isNumber).reversed())
            for spelling in [name, unversioned] where spelling.count >= 2 { toolNames.insert(spelling) }
        }
        self.toolNames = toolNames
        self.launchJobs = launchJobs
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
        if ownerNames.contains(where: { name.contains($0) }) { return true }

        // The whole name, with and without a file extension. Only known
        // extensions come off: in "maker.OtherApp" the last part is another
        // app's name, and dropping it would hand the item to anything else
        // from that maker.
        var wholeNames: Set<String> = [name]
        if OrphanOwnership.droppedExtensions.contains(item.pathExtension.lowercased()) {
            wholeNames.insert(item.deletingPathExtension().lastPathComponent.pearFormat())
        }
        if !wholeNames.isDisjoint(with: appWords) || !wholeNames.isDisjoint(with: toolNames) { return true }

        let words = item.lastPathComponent.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        if words.contains(where: { $0.count >= OrphanOwnership.minimumWordLength && toolNames.contains($0) }) {
            return true
        }
        return launchJobs.owns(item)
    }
}
