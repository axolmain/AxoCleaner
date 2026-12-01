import Darwin
import XCTest
@testable import Pearcleaner

final class ScanDirectoryListingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        // Resolved, because the lister refuses a symlink and /var is one.
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ScanDirectoryListingTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) {
            for case let url as URL in walker { chmod(url.path, 0o755) }
        }
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeFolder(_ name: String) throws -> URL {
        let folder = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("file.txt"))
        return folder
    }

    private func sorted(_ entries: [ScanDirectoryEntry]) -> [ScanDirectoryEntry] {
        entries.sorted { $0.name < $1.name }
    }

    private let expected = [
        ScanDirectoryEntry(name: "file.txt", isDirectory: false),
        ScanDirectoryEntry(name: "sub", isDirectory: true),
    ]

    // MARK: - The lister the helper runs

    func testListsNamesAndKinds() throws {
        let folder = try makeFolder("plain")

        XCTAssertEqual(sorted(try ScanDirectoryListing.entries(atPath: folder.path)), expected)
    }

    func testASymlinkInsideIsNotReportedAsAFolder() throws {
        let folder = try makeFolder("links")
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("elsewhere"), withDestinationURL: URL(fileURLWithPath: "/Library"))

        let entries = try ScanDirectoryListing.entries(atPath: folder.path)

        XCTAssertEqual(entries.first { $0.name == "elsewhere" }, ScanDirectoryEntry(name: "elsewhere", isDirectory: false))
    }

    func testRefusesASymlinkToAFolder() throws {
        let folder = try makeFolder("target")
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)

        XCTAssertThrowsError(try ScanDirectoryListing.entries(atPath: link.path))
    }

    func testRefusesPathsThatAreNotPlainAbsolutePaths() throws {
        let folder = try makeFolder("plain")
        for path in ["relative/path", "", folder.path + "/../plain", folder.path + "/./sub", "/tmp\0/x"] {
            XCTAssertThrowsError(try ScanDirectoryListing.entries(atPath: path), path) { error in
                XCTAssertEqual(error as? ScanDirectoryListingError, .invalidPath, path)
            }
        }
    }

    func testRefusesAFileAndAMissingFolder() throws {
        let folder = try makeFolder("plain")

        XCTAssertThrowsError(try ScanDirectoryListing.entries(atPath: folder.appendingPathComponent("file.txt").path))
        XCTAssertThrowsError(try ScanDirectoryListing.entries(atPath: folder.appendingPathComponent("absent").path)) { error in
            XCTAssertEqual(error as? ScanDirectoryListingError, .system(ENOENT))
        }
    }

    func testRefusesAFolderOverTheLimit() throws {
        let folder = try makeFolder("plain")

        XCTAssertThrowsError(try ScanDirectoryListing.entries(atPath: folder.path, limit: 1)) { error in
            XCTAssertEqual(error as? ScanDirectoryListingError, .tooManyEntries)
        }
    }

    /// The two listers must agree wherever both can read, or a scan would
    /// see different files depending on which one answered.
    func testAgreesWithTheOrdinaryReader() throws {
        let folder = try makeFolder("plain")

        let ordinary = try ScanDirectoryReader.entries(atPath: folder.path, privilegedLister: { _ in nil })

        XCTAssertEqual(sorted(ordinary), sorted(try ScanDirectoryListing.entries(atPath: folder.path)))
    }

    // MARK: - Falling back to the helper

    func testAReadableFolderNeverGoesToTheHelper() throws {
        let folder = try makeFolder("plain")
        var asked: [String] = []

        let entries = try ScanDirectoryReader.entries(atPath: folder.path, privilegedLister: { asked.append($0); return nil })

        XCTAssertEqual(sorted(entries), expected)
        XCTAssertEqual(asked, [])
    }

    func testAFolderRefusedForPermissionIsListedByTheHelper() throws {
        try XCTSkipIf(getuid() == 0, "root can read every folder")
        let folder = try makeFolder("locked")
        XCTAssertEqual(chmod(folder.path, 0), 0)
        var asked: [String] = []

        let entries = try ScanDirectoryReader.entries(atPath: folder.path, privilegedLister: { path in
            asked.append(path)
            return self.expected
        })

        XCTAssertEqual(entries, expected)
        XCTAssertEqual(asked, [folder.path])
    }

    func testAFolderNobodyCanReadIsStillAnError() throws {
        try XCTSkipIf(getuid() == 0, "root can read every folder")
        let folder = try makeFolder("locked")
        XCTAssertEqual(chmod(folder.path, 0), 0)

        XCTAssertThrowsError(try ScanDirectoryReader.entries(atPath: folder.path, privilegedLister: { _ in nil })) { error in
            XCTAssertTrue(ScanDirectoryReader.isPermissionError(error))
        }
    }

    func testAMissingFolderNeverGoesToTheHelper() throws {
        var asked: [String] = []
        let missing = directory.appendingPathComponent("absent").path

        XCTAssertThrowsError(try ScanDirectoryReader.entries(atPath: missing, privilegedLister: { asked.append($0); return [] })) { error in
            XCTAssertTrue(DeletionSafetyPolicy.isMissingFileError(error))
        }
        XCTAssertEqual(asked, [])
    }
}
