//
//  RecentAppScans.swift
//  Pearcleaner
//
//  Keeps the last scan of each app for a short while, so clicking away from
//  an app and back shows its files at once instead of scanning again.
//
//  A kept scan is only ever shown, never trusted for deletion: moving files
//  to the Trash scans again and stops if the list has changed.
//

import Foundation

/// The state of the Files screen for one app, as the user last saw it.
struct RecentAppScan {
    let appInfo: AppInfo
    let verifiedItems: Set<URL>
    let selectedItems: Set<URL>
    let unreadablePaths: [String]
    let sensitivity: SearchSensitivityLevel
    /// When the user last had this scan on screen.
    var seenAt: Date
}

/// Not thread-safe: used from the main thread, with the rest of the app state.
final class RecentAppScans {
    /// How long after the user last saw a scan it may be shown again.
    static let lifetime: TimeInterval = 60

    private var scans: [String: RecentAppScan] = [:]

    func remember(_ scan: RecentAppScan) {
        scans = scans.filter { isFresh($0.value, at: scan.seenAt) }
        scans[scan.appInfo.path.path] = scan
    }

    /// The kept scan for this app, if it is recent, was made at the same
    /// sensitivity and is of the same version of the app.
    func recent(for appInfo: AppInfo, sensitivity: SearchSensitivityLevel, now: Date = Date()) -> RecentAppScan? {
        guard let scan = scans[appInfo.path.path], isFresh(scan, at: now),
              scan.sensitivity == sensitivity,
              scan.appInfo.bundleIdentifier == appInfo.bundleIdentifier,
              scan.appInfo.appVersion == appInfo.appVersion,
              scan.appInfo.appBuildNumber == appInfo.appBuildNumber
        else { return nil }
        return scan
    }

    func forget(_ appInfo: AppInfo) {
        scans[appInfo.path.path] = nil
    }

    func forgetAll() {
        scans.removeAll()
    }

    private func isFresh(_ scan: RecentAppScan, at now: Date) -> Bool {
        let age = now.timeIntervalSince(scan.seenAt)
        return age >= 0 && age <= RecentAppScans.lifetime
    }
}
