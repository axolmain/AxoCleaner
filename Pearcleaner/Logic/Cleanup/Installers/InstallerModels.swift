//
//  InstallerModels.swift
//  AxoCleaner
//

import Foundation
import UniformTypeIdentifiers

/// The kinds of installer files the sweeper recognises.
enum InstallerKind: String, Codable, CaseIterable, Sendable {
    case diskImage = "disk_image"
    case discImage = "disc_image"
    case package
    case xip
    case zip

    var displayName: String {
        switch self {
        case .diskImage: return String(localized: "Disk Image")
        case .discImage: return String(localized: "Disc Image")
        case .package: return String(localized: "Installer Package")
        case .xip: return String(localized: "XIP Archive")
        case .zip: return String(localized: "Installer Archive")
        }
    }

    /// Classifies a file by the UTType its extension maps to. Only read-only
    /// distribution formats count: sparse images and sparse bundles are
    /// writable containers people keep their own data in, so they never match.
    static func classify(fileName: String) -> InstallerKind? {
        let ext = (fileName as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return nil }
        switch type.identifier {
        case "com.apple.disk-image-udif":
            return .diskImage
        case "public.iso-image":
            return .discImage
        case "com.apple.installer-package-archive":
            return .package
        case "com.apple.xip-archive":
            return .xip
        default:
            return type.conforms(to: .zip) ? .zip : nil
        }
    }
}

/// How an installer relates to an app that's already installed.
struct InstallerMatch: Equatable, Sendable {
    enum Relation: String, Codable, Sendable {
        /// The installed app is the same version as the installer, or newer.
        case installedSameOrNewer = "installed_same_or_newer"
        /// The installer holds a newer version than the installed app.
        case installerNewer = "installer_newer"
        /// The names match, but at least one version is unknown.
        case versionUnknown = "version_unknown"

        static func between(installedVersion: String?, installerVersion: String?) -> Relation {
            guard let installedVersion, let installerVersion,
                  let order = InstallerNameMatcher.compareVersions(installedVersion, installerVersion) else { return .versionUnknown }
            return order == .orderedAscending ? .installerNewer : .installedSameOrNewer
        }
    }

    let appName: String
    let appPath: String
    let bundleIdentifier: String?
    let installedVersion: String?
    let installerVersion: String?
    let relation: Relation
    /// True when a mounted disk image confirmed the bundle identifier, rather
    /// than the match resting on the file name alone.
    let verifiedByBundleID: Bool
}

/// The folder an installer was found in.
struct InstallerSource: Hashable, Sendable {
    let label: String
    let root: URL
    /// Files found here are never pre-selected (folders people keep things in on purpose).
    let neverPreselect: Bool
}

struct InstallerItem: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    let url: URL
    let kind: InstallerKind
    let size: Int64
    /// When the file arrived in its folder (falls back to its modification date).
    let addedDate: Date?
    let source: InstallerSource
    let downloadedFrom: [String]
    let identity: FileIdentity
    var match: InstallerMatch?

    var name: String { url.lastPathComponent }

    func ageDays(now: Date = Date()) -> Int? {
        guard let addedDate else { return nil }
        return max(0, Calendar.current.dateComponents([.day], from: addedDate, to: now).day ?? 0)
    }

    func isOld(now: Date = Date()) -> Bool {
        (ageDays(now: now) ?? 0) >= InstallerSweeper.oldAfterDays
    }

    var downloadedFromHost: String? {
        downloadedFrom.lazy.compactMap { URL(string: $0)?.host }.first
    }

    static func == (lhs: InstallerItem, rhs: InstallerItem) -> Bool {
        lhs.url == rhs.url && lhs.identity == rhs.identity && lhs.match == rhs.match
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(url)
    }
}

struct InstallerScanResult: Sendable {
    let items: [InstallerItem]
    let status: CleanupScanStatus
    let finishedAt: Date
}
