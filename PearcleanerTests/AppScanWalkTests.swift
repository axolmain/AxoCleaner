import XCTest
@testable import Pearcleaner

/// The folder walk of an app scan, run on a folder built for the test.
final class AppScanWalkTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("AppScanWalkTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func make(_ path: String, folder: Bool = true) throws {
        let url = root.appendingPathComponent(path)
        if folder {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } else {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
    }

    private func finder(_ level: SearchSensitivityLevel) -> AppPathFinder {
        let app = AppInfo(
            id: UUID(), path: URL(fileURLWithPath: "/fixture/Example Owner.app"), bundleIdentifier: "com.example.owner",
            appName: "Example Owner", appVersion: "1.0", appBuildNumber: nil, appIcon: nil,
            webApp: false, wrapped: false, system: false, arch: .arm, cask: nil,
            steam: false, hasSparkle: false, isAppStore: false, adamID: nil,
            autoUpdates: nil, bundleSize: 0, lipoSavings: nil, fileSize: [:], fileIcon: [:],
            creationDate: nil, contentChangeDate: nil, lastUsedDate: nil, dateAdded: nil,
            entitlements: ["group.example.shared"], teamIdentifier: nil)
        return AppPathFinder(appInfo: app, locations: Locations(), sensitivityOverride: level)
    }

    private func found(_ level: SearchSensitivityLevel) -> Set<String> {
        let prefix = root.path + "/"
        return Set(finder(level).matches(inFolders: [root.path]).map { String($0.path.dropFirst(prefix.count)) })
    }

    func testFindsTheAppsItemsDownToTwoLevelsAndNoFurther() throws {
        try make("com.example.owner")
        try make("com.example.owner.plist", folder: false)
        try make("Example Owner")
        try make("group.example.shared")
        try make("Saved State/com.example.owner.savedState")
        try make("Vendor/Product/com.example.owner")
        try make("Vendor/Product/Deeper/com.example.owner")
        try make("com.example.other")
        try make("Unrelated/notes.txt", folder: false)

        XCTAssertEqual(found(.strict), [
            "com.example.owner", "com.example.owner.plist", "Example Owner", "group.example.shared",
            "Saved State/com.example.owner.savedState", "Vendor/Product/com.example.owner",
        ])
    }

    func testSystemFoldersAtTheTopAreNotSearchedInside() throws {
        try make("Apple/com.example.owner")
        try make("Mobile Documents/com.example.owner")
        try make("Kept/com.example.owner")

        XCTAssertEqual(found(.strict), ["Kept/com.example.owner"])
    }

    func testStrictMatchesWholeNamesWhereEnhancedMatchesPartOfOne() throws {
        try make("Example Owner Helper")

        XCTAssertEqual(found(.strict), [])
        XCTAssertEqual(found(.enhanced), ["Example Owner Helper"])
    }
}
