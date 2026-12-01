import XCTest
@testable import Pearcleaner

final class RecentAppScansTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func app(_ name: String, version: String = "1.0", build: String? = "1") -> AppInfo {
        AppInfo(id: UUID(), path: URL(fileURLWithPath: "/fixture/\(name).app"), bundleIdentifier: "com.example.\(name)",
                appName: name, appVersion: version, appBuildNumber: build, appIcon: nil,
                webApp: false, wrapped: false, system: false, arch: .arm, cask: nil,
                steam: false, hasSparkle: false, isAppStore: false, adamID: nil,
                autoUpdates: nil, bundleSize: 0, lipoSavings: nil,
                fileSize: [URL(fileURLWithPath: "/fixture/\(name).app"): 10], fileIcon: [:],
                creationDate: nil, contentChangeDate: nil, lastUsedDate: nil, dateAdded: nil,
                entitlements: nil, teamIdentifier: nil)
    }

    private func scan(_ app: AppInfo, _ sensitivity: SearchSensitivityLevel = .strict, at offset: TimeInterval = 0) -> RecentAppScan {
        RecentAppScan(appInfo: app, verifiedItems: [app.path], selectedItems: [app.path], unreadablePaths: [],
                      sensitivity: sensitivity, seenAt: start.addingTimeInterval(offset))
    }

    func testAScanIsShownAgainWithinAMinuteAndNotAfter() {
        let scans = RecentAppScans()
        let owner = app("Owner")
        scans.remember(scan(owner))

        XCTAssertEqual(scans.recent(for: owner, sensitivity: .strict, now: start.addingTimeInterval(59))?.selectedItems, [owner.path])
        XCTAssertNotNil(scans.recent(for: owner, sensitivity: .strict, now: start.addingTimeInterval(60)))
        XCTAssertNil(scans.recent(for: owner, sensitivity: .strict, now: start.addingTimeInterval(61)))
    }

    func testAScanAtAnotherSensitivityIsNotReused() {
        let scans = RecentAppScans()
        let owner = app("Owner")
        scans.remember(scan(owner, .strict))

        XCTAssertNil(scans.recent(for: owner, sensitivity: .deep, now: start))
    }

    func testAScanOfAnotherVersionOfTheAppIsNotReused() {
        let scans = RecentAppScans()
        scans.remember(scan(app("Owner", version: "1.0", build: "1")))

        XCTAssertNil(scans.recent(for: app("Owner", version: "2.0", build: "1"), sensitivity: .strict, now: start))
        XCTAssertNil(scans.recent(for: app("Owner", version: "1.0", build: "2"), sensitivity: .strict, now: start))
        XCTAssertNotNil(scans.recent(for: app("Owner", version: "1.0", build: "1"), sensitivity: .strict, now: start))
    }

    func testEachAppHasItsOwnScan() {
        let scans = RecentAppScans()
        scans.remember(scan(app("Owner")))

        XCTAssertNil(scans.recent(for: app("Other"), sensitivity: .strict, now: start))
    }

    func testForgettingOneOrAll() {
        let scans = RecentAppScans()
        let owner = app("Owner"), other = app("Other")
        scans.remember(scan(owner))
        scans.remember(scan(other))

        scans.forget(owner)
        XCTAssertNil(scans.recent(for: owner, sensitivity: .strict, now: start))
        XCTAssertNotNil(scans.recent(for: other, sensitivity: .strict, now: start))

        scans.forgetAll()
        XCTAssertNil(scans.recent(for: other, sensitivity: .strict, now: start))
    }

    /// A clock set backwards must not make an old scan look new.
    func testAScanDatedInTheFutureIsNotReused() {
        let scans = RecentAppScans()
        let owner = app("Owner")
        scans.remember(scan(owner, at: 300))

        XCTAssertNil(scans.recent(for: owner, sensitivity: .strict, now: start))
    }
}
