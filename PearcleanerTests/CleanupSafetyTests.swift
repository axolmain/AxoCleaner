import XCTest
@testable import Pearcleaner

/// The cleanup features' exception to the user-content protection. Files are
/// created only under the temp directory; real home paths used here never exist.
final class CleanupSafetyTests: XCTestCase {
    private var directory: URL!
    private let home = FileManager.default.homeDirectoryForCurrentUser

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CleanupSafetyTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - What counts as an exception

    func testInstallerFilesAreExceptions() throws {
        for name in ["App.dmg", "Tool.pkg", "Disc.iso", "Xcode.xip"] {
            let file = directory.appendingPathComponent(name)
            try Data("x".utf8).write(to: file)
            XCTAssertTrue(Locations.isCleanupException(file, kind: .installerFile), name)
        }
    }

    func testOrdinaryFilesAndFoldersAreNotInstallerExceptions() throws {
        let document = directory.appendingPathComponent("Report.pdf")
        try Data("x".utf8).write(to: document)
        XCTAssertFalse(Locations.isCleanupException(document, kind: .installerFile))

        let folder = directory.appendingPathComponent("Photos.dmg")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertFalse(Locations.isCleanupException(folder, kind: .installerFile), "a folder named like a disk image")
    }

    func testZipMustContainAnInstaller() throws {
        let zip = directory.appendingPathComponent("Holiday.zip")
        try Data("not a zip".utf8).write(to: zip)
        XCTAssertFalse(Locations.isCleanupException(zip, kind: .installerFile))
    }

    func testSymlinkIsNeverAnException() throws {
        let file = directory.appendingPathComponent("App.dmg")
        try Data("x".utf8).write(to: file)
        let link = directory.appendingPathComponent("Link.dmg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertFalse(Locations.isCleanupException(link, kind: .installerFile))
    }

    func testBuildFoldersAreExceptions() throws {
        for name in ["node_modules", "target", ".build", "__pycache__"] {
            let folder = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            XCTAssertTrue(Locations.isCleanupException(folder, kind: .projectBuildFolder), name)
        }
    }

    func testOtherFoldersAreNotBuildFolderExceptions() throws {
        let folder = directory.appendingPathComponent("Thesis")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertFalse(Locations.isCleanupException(folder, kind: .projectBuildFolder))

        let file = directory.appendingPathComponent("target")
        try Data("x".utf8).write(to: file)
        XCTAssertFalse(Locations.isCleanupException(file, kind: .projectBuildFolder), "a file named like a build folder")
    }

    func testSwiftPMScratchChildrenButNotCheckouts() throws {
        let scratch = directory.appendingPathComponent(".build")
        for name in ["arm64-apple-macosx", "checkouts", "repositories"] {
            try FileManager.default.createDirectory(at: scratch.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        XCTAssertTrue(Locations.isCleanupException(scratch.appendingPathComponent("arm64-apple-macosx"), kind: .projectBuildFolder))
        XCTAssertFalse(Locations.isCleanupException(scratch.appendingPathComponent("checkouts"), kind: .projectBuildFolder))
        XCTAssertFalse(Locations.isCleanupException(scratch.appendingPathComponent("repositories"), kind: .projectBuildFolder))
    }

    func testInstallerIsNotABuildFolderAndViceVersa() throws {
        let file = directory.appendingPathComponent("App.dmg")
        try Data("x".utf8).write(to: file)
        XCTAssertFalse(Locations.isCleanupException(file, kind: .projectBuildFolder))
        let folder = directory.appendingPathComponent("node_modules")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertFalse(Locations.isCleanupException(folder, kind: .installerFile))
    }

    // MARK: - The safety net itself

    func testUserContentRootsStayProtected() {
        let locations = Locations()
        for kind in [CleanupDeletionKind.installerFile, .projectBuildFolder] {
            XCTAssertTrue(locations.isProtectedFromDeletion(home, cleanup: kind))
            XCTAssertTrue(locations.isProtectedFromDeletion(home.appendingPathComponent("Downloads"), cleanup: kind))
            XCTAssertTrue(locations.isProtectedFromDeletion(home.appendingPathComponent("Documents"), cleanup: kind))
        }
    }

    func testUnverifiableItemsInUserContentStayProtected() {
        // These never exist, so nothing can confirm their kind: fail closed.
        let locations = Locations()
        let missing = "AxoCleanerTests-\(UUID().uuidString)"
        XCTAssertTrue(locations.isProtectedFromDeletion(
            home.appendingPathComponent("Downloads/\(missing).dmg"), cleanup: .installerFile))
        XCTAssertTrue(locations.isProtectedFromDeletion(
            home.appendingPathComponent("Documents/GitHub/\(missing)/node_modules"), cleanup: .projectBuildFolder))
    }

    func testAppleDataStaysProtected() {
        let locations = Locations()
        XCTAssertTrue(locations.isProtectedFromDeletion(
            home.appendingPathComponent("Library/Caches/com.apple.Safari"), cleanup: .projectBuildFolder))
    }

    func testOutsideUserContentFollowsTheGeneralRules() throws {
        let folder = directory.appendingPathComponent("node_modules")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertFalse(Locations().isProtectedFromDeletion(folder, cleanup: .projectBuildFolder))
    }

    func testTrashRefusesProtectedItemsBeforeMovingAnything() throws {
        // Apple-owned Library data is protected wherever it sits, so a copy of
        // that layout under the temp directory exercises the refusal safely.
        let appleCache = directory.appendingPathComponent("Library/Caches/com.apple.example/node_modules")
        try FileManager.default.createDirectory(at: appleCache, withIntermediateDirectories: true)
        let identity = try XCTUnwrap(FileIdentity.capture(appleCache))
        let outcome = CleanupTrash.moveToTrash([(appleCache, identity)], kind: .projectBuildFolder, groupName: "Test")
        XCTAssertEqual(outcome.protected, [appleCache])
        XCTAssertTrue(outcome.moved.isEmpty)
        XCTAssertNil(outcome.trashGroup)
        XCTAssertTrue(FileManager.default.fileExists(atPath: appleCache.path))
    }
}
