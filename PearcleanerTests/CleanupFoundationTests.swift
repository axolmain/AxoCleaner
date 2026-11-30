import XCTest
@testable import Pearcleaner

final class CleanupFoundationTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CleanupFoundationTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testIdentityMatchesUnchangedFile() throws {
        let file = directory.appendingPathComponent("a.dmg")
        try Data("one".utf8).write(to: file)
        let identity = try XCTUnwrap(FileIdentity.capture(file))
        XCTAssertEqual(identity.size, 3)
        XCTAssertTrue(identity.matches(file))
    }

    func testIdentityRejectsReplacedFile() throws {
        let file = directory.appendingPathComponent("a.dmg")
        try Data("one".utf8).write(to: file)
        let identity = try XCTUnwrap(FileIdentity.capture(file))
        try FileManager.default.removeItem(at: file)
        try Data("two!".utf8).write(to: file)
        XCTAssertFalse(identity.matches(file))
    }

    func testIdentityRejectsSymlinks() throws {
        let file = directory.appendingPathComponent("a.dmg")
        try Data("one".utf8).write(to: file)
        let link = directory.appendingPathComponent("link.dmg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertNil(FileIdentity.capture(link))
    }

    func testDirectoryIdentityHasNoSize() throws {
        let folder = directory.appendingPathComponent("node_modules")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let identity = try XCTUnwrap(FileIdentity.capture(folder))
        XCTAssertNil(identity.size)
        XCTAssertTrue(identity.matches(folder))
    }

    func testAllocatedSizeCountsHardLinksOnce() throws {
        let folder = directory.appendingPathComponent("build")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("big.bin")
        try Data(repeating: 7, count: 256 * 1024).write(to: file)
        let single = try XCTUnwrap(CleanupFileSystem.allocatedSize(of: folder))
        try FileManager.default.linkItem(at: file, to: folder.appendingPathComponent("link.bin"))
        let linked = try XCTUnwrap(CleanupFileSystem.allocatedSize(of: folder))
        XCTAssertGreaterThan(single, 0)
        XCTAssertEqual(single, linked)
    }

    func testAllocatedSizeGivesUpWhenDeadlineExpired() throws {
        let folder = directory.appendingPathComponent("many")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<600 {
            FileManager.default.createFile(atPath: folder.appendingPathComponent("\(index)").path, contents: Data([1]))
        }
        XCTAssertNil(CleanupFileSystem.allocatedSize(of: folder, deadline: CleanupDeadline(seconds: -1)))
    }

    func testScanStatus() {
        XCTAssertEqual(CleanupScanStatus.from(reasons: []), .complete)
        let partial = CleanupScanStatus.from(reasons: ["~/Downloads timed out"])
        XCTAssertFalse(partial.isComplete)
        XCTAssertEqual(partial.jsonValue, "partial")
        XCTAssertEqual(partial.reasons, ["~/Downloads timed out"])
    }

    func testTrashGroupRecognition() {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        XCTAssertTrue(CleanupTrash.isTrashGroup(trash.appendingPathComponent("Installers_2026-11-30_10-15-00")))
        XCTAssertFalse(CleanupTrash.isTrashGroup(trash))
        XCTAssertFalse(CleanupTrash.isTrashGroup(trash.appendingPathComponent("Some File.dmg")))
        XCTAssertFalse(CleanupTrash.isTrashGroup(trash.appendingPathComponent("a/Installers_2026-11-30_10-15-00")))
        XCTAssertFalse(CleanupTrash.isTrashGroup(directory.appendingPathComponent("Installers_2026-11-30_10-15-00")))
    }

    func testEmptyTrashGroupRefusesOutsideTrash() throws {
        let fake = directory.appendingPathComponent("Installers_2026-11-30_10-15-00")
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        XCTAssertFalse(CleanupTrash.emptyTrashGroup(fake))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fake.path))
    }
}
