import Darwin
import XCTest
@testable import Pearcleaner

final class OrphanOwnerInventoryTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OrphanOwnerInventoryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // Folders made unreadable by a test must be readable again to delete.
        if let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) {
            for case let url as URL in walker { chmod(url.path, 0o755) }
        }
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Fixtures

    @discardableResult
    private func makeApp(_ name: String, in folder: URL, plist: [String: Any]?) throws -> URL {
        let app = folder.appendingPathComponent("\(name).app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let file = contents.appendingPathComponent("Info.plist")
        if let plist {
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: file)
        } else {
            try Data("this is not a property list".utf8).write(to: file)
        }
        return app
    }

    private func appFolder(_ name: String = "Applications") throws -> URL {
        let folder = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func load(_ folders: [URL]) -> OrphanOwnerInventory {
        OrphanOwnerInventoryLoader.load(appFolders: folders.map(\.path), homebrewPrefixes: [])
    }

    // MARK: - Loading the owner list

    func testReadableAppsMakeACompleteList() throws {
        let folder = try appFolder()
        try makeApp("Example Owner", in: folder, plist: [
            "CFBundleIdentifier": "com.example.owner", "CFBundleName": "Example Owner",
        ])

        let inventory = load([folder])

        XCTAssertEqual(inventory.unreadable, [])
        XCTAssertTrue(inventory.isComplete)
        XCTAssertEqual(inventory.apps.map(\.bundleIdentifier), ["com.example.owner"])
    }

    func testAnAppThatCannotBeReadMakesTheListIncomplete() throws {
        let folder = try appFolder()
        try makeApp("Example Owner", in: folder, plist: ["CFBundleIdentifier": "com.example.owner"])
        let broken = try makeApp("Broken", in: folder, plist: nil)

        let inventory = load([folder])

        XCTAssertFalse(inventory.isComplete)
        XCTAssertEqual(inventory.unreadable.map { URL(fileURLWithPath: $0).lastPathComponent }, [broken.lastPathComponent])
        XCTAssertTrue(inventory.incompleteReason.contains("Broken.app"))
    }

    func testAnAppWithNoIdentifierDoesNotMakeTheListIncomplete() throws {
        let folder = try appFolder()
        try makeApp("Example Owner", in: folder, plist: ["CFBundleIdentifier": "com.example.owner"])
        try makeApp("No Identity", in: folder, plist: ["CFBundleName": "No Identity"])

        XCTAssertTrue(load([folder]).isComplete)
    }

    func testAnAppFolderThatCannotBeListedMakesTheListIncomplete() throws {
        try XCTSkipIf(getuid() == 0, "root can read every folder")
        let folder = try appFolder()
        try makeApp("Example Owner", in: folder, plist: ["CFBundleIdentifier": "com.example.owner"])
        let locked = folder.appendingPathComponent("Locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try makeApp("Hidden", in: locked, plist: ["CFBundleIdentifier": "com.example.hidden"])
        XCTAssertEqual(chmod(locked.path, 0), 0)

        let inventory = load([folder])

        XCTAssertFalse(inventory.isComplete)
        XCTAssertEqual(inventory.unreadable.map { URL(fileURLWithPath: $0).lastPathComponent }, ["Locked"])
    }

    func testAMissingAppFolderIsNotAFailure() throws {
        let folder = try appFolder()
        try makeApp("Example Owner", in: folder, plist: ["CFBundleIdentifier": "com.example.owner"])

        let inventory = load([folder, directory.appendingPathComponent("Never Created")])

        XCTAssertTrue(inventory.isComplete)
    }

    func testAMissingFolderOnAnUnpluggedDriveIsAFailure() {
        XCTAssertTrue(OrphanOwnerInventoryLoader.isFailedRead(ofFolder: "/Volumes/axocleaner-no-such-drive/Applications"))
    }

    func testNoAppsAtAllIsNotACompleteList() throws {
        let inventory = load([try appFolder()])

        XCTAssertEqual(inventory.unreadable, [])
        XCTAssertFalse(inventory.isComplete)
    }

    // MARK: - Homebrew formulae

    func testFormulaNamesComeFromTheCellarWithoutVersionSuffixes() throws {
        let cellar = directory.appendingPathComponent("brew/Cellar")
        for name in ["python@3.14", "ripgrep", ".hidden"] {
            try FileManager.default.createDirectory(at: cellar.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let failures = ScanFailureLog()

        let names = OrphanOwnerInventoryLoader.installedFormulae(
            prefixes: [directory.appendingPathComponent("brew").path, directory.appendingPathComponent("absent").path],
            failures: failures)

        XCTAssertEqual(names, ["python", "ripgrep"])
        XCTAssertEqual(failures.all, [])
    }

    func testACellarThatCannotBeListedIsAFailure() throws {
        try XCTSkipIf(getuid() == 0, "root can read every folder")
        let cellar = directory.appendingPathComponent("brew/Cellar")
        try FileManager.default.createDirectory(at: cellar.appendingPathComponent("ripgrep"), withIntermediateDirectories: true)
        XCTAssertEqual(chmod(cellar.path, 0), 0)
        let failures = ScanFailureLog()

        let names = OrphanOwnerInventoryLoader.installedFormulae(
            prefixes: [directory.appendingPathComponent("brew").path], failures: failures)

        XCTAssertEqual(names, [])
        XCTAssertEqual(failures.all, [cellar.path])
    }

    // MARK: - Ownership

    private func app(_ id: String, name: String, entitlements: [String]? = nil) -> AppInfo {
        AppInfo(id: UUID(), path: URL(fileURLWithPath: "/fixture/\(name).app"), bundleIdentifier: id,
                appName: name, appVersion: "1.0", appBuildNumber: nil, appIcon: nil,
                webApp: false, wrapped: false, system: false, arch: .arm, cask: nil,
                steam: false, hasSparkle: false, isAppStore: false, adamID: nil,
                autoUpdates: nil, bundleSize: 0, lipoSavings: nil, fileSize: [:], fileIcon: [:],
                creationDate: nil, contentChangeDate: nil, lastUsedDate: nil, dateAdded: nil,
                entitlements: entitlements, teamIdentifier: nil)
    }

    private func item(_ name: String, under parent: String = "/Users/someone/Library/Application Support") -> URL {
        URL(fileURLWithPath: parent).appendingPathComponent(name)
    }

    func testAnInstalledAppOwnsItemsNamedAfterIt() {
        let ownership = OrphanOwnership(
            apps: [app("com.example.owner", name: "Example Owner", entitlements: ["group.example.shared"])],
            homebrewFormulae: [])

        XCTAssertTrue(ownership.isOwned(item("com.example.owner")))
        XCTAssertTrue(ownership.isOwned(item("com.example.owner.savedState")))
        XCTAssertTrue(ownership.isOwned(item("Example Owner")))
        XCTAssertTrue(ownership.isOwned(item("group.example.shared")))
        XCTAssertFalse(ownership.isOwned(item("com.example.gone")))
    }

    func testAnInstalledFormulaOwnsItemsNamedAfterIt() {
        let ownership = OrphanOwnership(apps: [], homebrewFormulae: ["ripgrep", "go"])

        XCTAssertTrue(ownership.isOwned(item("ripgrep")))
        XCTAssertFalse(ownership.isOwned(item("fzf")))
        // "go" is too short to claim anything, so it cannot claim "google".
        XCTAssertFalse(ownership.isOwned(item("google")))
    }

    /// The bug this pins: an app sharing a word with the folders above an
    /// item (a user called "steam") used to claim every item below them.
    func testFoldersAboveAnItemGiveNoOwnership() {
        let ownership = OrphanOwnership(apps: [app("com.valvesoftware.steam", name: "Steam")], homebrewFormulae: [])

        XCTAssertFalse(ownership.isOwned(item("com.example.gone", under: "/Users/steam/Library/Caches")))
        XCTAssertTrue(ownership.isOwned(item("com.valvesoftware.steam", under: "/Users/steam/Library/Caches")))
    }

    func testNoOwnersOwnNothing() {
        let ownership = OrphanOwnership(apps: [], homebrewFormulae: [])

        forAll("an empty owner list owns nothing", generate: Generate.nameLikeText) { name in
            !ownership.isOwned(self.item(name.replacingOccurrences(of: "/", with: "-") + "x"))
        }
    }

    /// However an identifier is written, the app owns a folder with that
    /// exact name, unless the identifier is too short to claim anything.
    func testAnAppAlwaysOwnsTheFolderNamedAfterItsIdentifier() {
        forAll("an app owns the folder named after its identifier", generate: Generate.nameLikeText) { text in
            let identifier = text.replacingOccurrences(of: "/", with: "-")
            guard !identifier.isEmpty, identifier != ".", identifier != ".." else { return true }
            let ownership = OrphanOwnership(apps: [self.app(identifier, name: "")], homebrewFormulae: [])
            let longEnough = identifier.pearFormat().count >= OrphanOwnership.minimumNameLength
            return ownership.isOwned(self.item(identifier)) == longEnough
        }
    }
}
