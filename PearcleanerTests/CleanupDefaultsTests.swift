import XCTest
@testable import Pearcleaner

final class ProjectPurgeDefaultsTests: XCTestCase {
    func testDefaultScanFoldersIncludeJetBrainsProjectFolders() {
        let defaults = Set(ProjectPurgeSettings.defaultScanFolders)
        for folder in ["~/IdeaProjects", "~/PycharmProjects", "~/WebstormProjects", "~/RiderProjects", "~/AndroidStudioProjects"] {
            XCTAssertTrue(defaults.contains(folder), folder)
        }
    }

    func testDefaultScanFoldersHaveNoDuplicates() {
        XCTAssertEqual(ProjectPurgeSettings.defaultScanFolders.count, Set(ProjectPurgeSettings.defaultScanFolders).count)
    }
}

final class InstallerSweeperSizeTests: XCTestCase {
    func testInstallersThatFreeNothingAreNotOffered() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InstallerSweeperSizeTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("Empty.dmg"))
        try Data("x".utf8).write(to: directory.appendingPathComponent("Real.dmg"))

        let source = InstallerSource(label: "Downloads", root: directory, neverPreselect: false)
        let result = InstallerSweeper.scan(sources: [source], index: InstalledAppIndex(apps: []))
        XCTAssertEqual(result.items.map { $0.url.lastPathComponent }, ["Real.dmg"])
    }
}
