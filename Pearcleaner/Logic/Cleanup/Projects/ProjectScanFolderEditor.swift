//
//  ProjectScanFolderEditor.swift
//  AxoCleaner
//
//  Adding and removing Project Build Folders scan folders, shared by the
//  Scan Folders popover and `axoclean settings scan-folders`.
//

import Foundation

enum ProjectScanFolderEditor {
    enum Outcome: Equatable {
        case added(String)
        case alreadyPresent(String)
        case removed(String)
        case notPresent(String)
        case refused(String, reason: String)

        var message: String {
            switch self {
            case .added(let path): return "Added \(path)"
            case .alreadyPresent(let path): return "Already a scan folder: \(path)"
            case .removed(let path): return "Removed \(path)"
            case .notPresent(let path): return "Not a scan folder: \(path)"
            case .refused(let path, let reason): return "Refused \(path): \(reason)"
            }
        }

        var isFailure: Bool {
            switch self {
            case .refused, .notPresent: return true
            default: return false
            }
        }
    }

    static var realHome: String { FileManager.default.homeDirectoryForCurrentUser.path }

    /// The home folder spelled the way the file system reports paths (`/private/var`, real capitals).
    static func canonicalHome(_ home: String) -> String {
        ProjectArtifactScanner.canonicalDirectory(URL(fileURLWithPath: home))?.path ?? home
    }

    /// An entry with a leading `~` replaced by `home`.
    static func expand(_ entry: String, home: String) -> String {
        if entry == "~" { return home }
        if entry.hasPrefix("~/") { return home + entry.dropFirst(1) }
        return entry
    }

    /// How a folder is stored: its real on-disk spelling, with the home folder written as `~`.
    /// `url` and `home` must be spelled the same way (both canonical), or the `~` is missed.
    static func storedForm(_ url: URL, home: String = realHome) -> String {
        let path = url.path
        return ProjectPaths.isWithin(path, home) && path != home ? "~" + path.dropFirst(home.count) : path
    }

    /// The canonical on-disk path a stored entry refers to, or nil if it doesn't exist.
    /// Used as the file system reports it: standardizing would turn `/private/var` back into `/var`.
    static func canonicalPath(of entry: String, home: String = realHome) -> String? {
        ProjectArtifactScanner.canonicalDirectory(URL(fileURLWithPath: expand(entry, home: home)))?.path
    }

    /// Two entries name the same folder: same real path (case-insensitive, as APFS is by default),
    /// or the same text when the folder doesn't exist.
    static func sameFolder(_ entry: String, _ other: String, home: String = realHome) -> Bool {
        if let a = canonicalPath(of: entry, home: home), let b = canonicalPath(of: other, home: home) {
            return a.lowercased() == b.lowercased()
        }
        let plain: (String) -> String = { (expand($0, home: home) as NSString).standardizingPath.lowercased() }
        return plain(entry) == plain(other)
    }

    static func add(_ inputs: [String], to current: [String],
                    home: String = realHome) -> (folders: [String], outcomes: [Outcome]) {
        var folders = current
        var outcomes: [Outcome] = []
        let home = canonicalHome(home)
        for input in inputs {
            let expanded = URL(fileURLWithPath: expand(input, home: home))
            guard let canonical = ProjectArtifactScanner.canonicalDirectory(expanded) else {
                outcomes.append(.refused(input, reason: "not an existing folder"))
                continue
            }
            let path = canonical.path
            if path == home || path == "/" {
                outcomes.append(.refused(input, reason: "too broad to scan; choose a code folder instead"))
                continue
            }
            if ProjectArtifactRules.folderNames.contains(canonical.lastPathComponent) {
                outcomes.append(.refused(input, reason: "named like a build folder, so it can't be a scan folder"))
                continue
            }
            let stored = storedForm(canonical, home: home)
            if folders.contains(where: { sameFolder($0, stored, home: home) }) {
                outcomes.append(.alreadyPresent(stored))
                continue
            }
            folders.append(stored)
            outcomes.append(.added(stored))
        }
        return (folders, outcomes)
    }

    static func remove(_ inputs: [String], from current: [String],
                       home: String = realHome) -> (folders: [String], outcomes: [Outcome]) {
        var folders = current
        var outcomes: [Outcome] = []
        let home = canonicalHome(home)
        for input in inputs {
            let matches = folders.filter { sameFolder($0, input, home: home) }
            if matches.isEmpty {
                outcomes.append(.notPresent(input))
            } else {
                folders.removeAll { sameFolder($0, input, home: home) }
                outcomes.append(contentsOf: matches.map { .removed($0) })
            }
        }
        return (folders, outcomes)
    }
}

extension ProjectPurgeSettings {
    /// Posted when settings change outside the app (for example from the command line),
    /// so an open Project Build Folders view reloads them.
    static let changedNotification = Notification.Name(AxoCleanerIdentity.bundleIdentifier + ".ProjectPurgeSettingsChanged")

    static func announceChange() {
        DistributedNotificationCenter.default().postNotificationName(
            changedNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }
}
