import Darwin
import XCTest
@testable import Pearcleaner

final class ScanListingCacheTests: XCTestCase {
    private var directory: URL!
    /// No settle time, so a folder made a moment ago can be remembered.
    private var cache: ScanListingCache!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ScanListingCacheTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cache = ScanListingCache(settleTime: 0)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func names(_ cache: ScanListingCache? = nil) throws -> [String] {
        try (cache ?? self.cache).items(atPath: directory.path, privilegedLister: { _ in nil }).map(\.name).sorted()
    }

    private func touch(_ name: String) throws {
        try Data("x".utf8).write(to: directory.appendingPathComponent(name))
    }

    /// Folder timestamps have nanosecond precision here, but give each change
    /// its own instant so a failure can only mean a real bug.
    private func tick() { usleep(20_000) }

    func testAnUnchangedFolderIsReadOnce() throws {
        try touch("a.txt")

        XCTAssertEqual(try names(), ["a.txt"])
        XCTAssertEqual(try names(), ["a.txt"])

        XCTAssertEqual(cache.misses, 1)
        XCTAssertEqual(cache.hits, 1)
    }

    func testAddingRemovingAndRenamingAreSeenAtOnce() throws {
        try touch("a.txt")
        XCTAssertEqual(try names(), ["a.txt"])

        tick(); try touch("b.txt")
        XCTAssertEqual(try names(), ["a.txt", "b.txt"])

        tick(); try FileManager.default.removeItem(at: directory.appendingPathComponent("a.txt"))
        XCTAssertEqual(try names(), ["b.txt"])

        tick(); try FileManager.default.moveItem(
            at: directory.appendingPathComponent("b.txt"), to: directory.appendingPathComponent("c.txt"))
        XCTAssertEqual(try names(), ["c.txt"])
    }

    func testAFileReplacedByAFolderOfTheSameNameIsSeen() throws {
        try touch("thing")
        XCTAssertEqual(try cache.items(atPath: directory.path, privilegedLister: { _ in nil }).map(\.isDirectory), [false])

        tick()
        try FileManager.default.removeItem(at: directory.appendingPathComponent("thing"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("thing"), withIntermediateDirectories: false)

        XCTAssertEqual(try cache.items(atPath: directory.path, privilegedLister: { _ in nil }).map(\.isDirectory), [true])
    }

    /// What a symlink points at can change without touching the folder that
    /// holds it, so a remembered listing must still check it every time.
    func testASymlinkIsResolvedOnEveryUse() throws {
        let outside = directory.deletingLastPathComponent().appendingPathComponent("target-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link"), withDestinationURL: outside)

        XCTAssertEqual(try names(), [], "a dangling link is not an entry")

        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let items = try cache.items(atPath: directory.path, privilegedLister: { _ in nil })
        XCTAssertEqual(items.map(\.name), ["link"])
        XCTAssertEqual(items.map(\.isDirectory), [true])

        try FileManager.default.removeItem(at: outside)
        XCTAssertEqual(try names(), [])
        XCTAssertEqual(cache.hits, 2, "the folder itself never changed, so it was read once")
    }

    /// Found on a real Mac: the bulk read refuses a folder that is itself a
    /// symlink, where the scan has always followed it.
    func testAFolderReachedThroughASymlinkIsListed() throws {
        try touch("a.txt")
        let link = directory.deletingLastPathComponent().appendingPathComponent("link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: link) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)

        for _ in 0..<2 {
            XCTAssertEqual(try cache.items(atPath: link.path, privilegedLister: { _ in nil }).map(\.name), ["a.txt"])
        }
    }

    func testAFolderChangedAMomentAgoIsNotRemembered() throws {
        let cautious = ScanListingCache(settleTime: 60)
        try touch("a.txt")

        XCTAssertEqual(try names(cautious), ["a.txt"])
        XCTAssertEqual(try names(cautious), ["a.txt"])

        XCTAssertEqual(cautious.hits, 0)
        XCTAssertEqual(cautious.count, 0)
    }

    func testAFolderThatCannotBeReadIsNotRememberedAsEmpty() throws {
        try XCTSkipIf(getuid() == 0, "root can read every folder")
        try touch("a.txt")
        XCTAssertEqual(chmod(directory.path, 0), 0)
        defer { chmod(directory.path, 0o755) }

        XCTAssertThrowsError(try names())
        XCTAssertThrowsError(try names())
        XCTAssertEqual(cache.count, 0)

        chmod(directory.path, 0o755)
        XCTAssertEqual(try names(), ["a.txt"])
    }

    func testAListingFromTheHelperIsRememberedToo() throws {
        try XCTSkipIf(getuid() == 0, "root can read every folder")
        try touch("a.txt")
        XCTAssertEqual(chmod(directory.path, 0), 0)
        defer { chmod(directory.path, 0o755) }
        var asked = 0
        let helper: ScanDirectoryReader.PrivilegedLister = { _ in
            asked += 1
            return [ScanDirectoryEntry(name: "a.txt", isDirectory: false)]
        }

        let first = try cache.items(atPath: directory.path, privilegedLister: helper)
        let second = try cache.items(atPath: directory.path, privilegedLister: helper)

        XCTAssertEqual(first, [ScanDirectoryReader.Item(name: "a.txt", isDirectory: false, normalizedName: "a")])
        XCTAssertEqual(second, first)
        XCTAssertEqual(asked, 1)
    }

    /// The remembered reader replaces the plain one in the scan, so on any
    /// folder it must report exactly the same entries, kinds and match names.
    func testMatchesThePlainReaderOnGeneratedFolders() throws {
        let pieces = ["App", "com.example.owner", "notes", "Data 2", "x", "é", "日本", "archive.tar", ".hidden", "v1.0"]
        let extensions = ["", "", ".plist", ".txt", ".app", ".savedState"]
        var generator = SeededGenerator(seed: 0xA40C1EA)
        for round in 0..<40 {
            let folder = directory.appendingPathComponent("round-\(round)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for index in 0..<Int.random(in: 0...12, using: &generator) {
                let name = "\(index)-" + pieces.randomElement(using: &generator)! + extensions.randomElement(using: &generator)!
                let url = folder.appendingPathComponent(name)
                switch Int.random(in: 0...4, using: &generator) {
                case 0: try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                case 1: try FileManager.default.createSymbolicLink(at: url, withDestinationURL: directory)
                case 2: try FileManager.default.createSymbolicLink(at: url, withDestinationURL: folder.appendingPathComponent("missing"))
                default: try Data("x".utf8).write(to: url)
                }
            }

            let plain = try ScanDirectoryReader.entries(atPath: folder.path, privilegedLister: { _ in nil })
                .map { entry in
                    ScanDirectoryReader.Item(
                        name: entry.name, isDirectory: entry.isDirectory,
                        normalizedName: ScanDirectoryReader.normalizedName(entry.name, isDirectory: entry.isDirectory, in: folder))
                }
                .sorted { $0.name < $1.name }
            for attempt in ["first read", "remembered"] {
                let remembered = try cache.items(atPath: folder.path, privilegedLister: { _ in nil }).sorted { $0.name < $1.name }
                XCTAssertEqual(remembered, plain, "round \(round), \(attempt)")
            }
        }
    }
}
