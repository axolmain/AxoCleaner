import Darwin
import XCTest
@testable import Pearcleaner

final class InstallerSweeperTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InstallerSweeperTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Kinds

    func testClassifiesDistributionFormatsOnly() {
        XCTAssertEqual(InstallerKind.classify(fileName: "Foo.dmg"), .diskImage)
        XCTAssertEqual(InstallerKind.classify(fileName: "Foo.iso"), .discImage)
        XCTAssertEqual(InstallerKind.classify(fileName: "Foo.pkg"), .package)
        XCTAssertEqual(InstallerKind.classify(fileName: "Foo.mpkg"), .package)
        XCTAssertEqual(InstallerKind.classify(fileName: "Xcode_16.xip"), .xip)
        XCTAssertEqual(InstallerKind.classify(fileName: "Foo.zip"), .zip)
        // Writable images hold people's own data.
        XCTAssertNil(InstallerKind.classify(fileName: "Vault.sparseimage"))
        XCTAssertNil(InstallerKind.classify(fileName: "Backup.sparsebundle"))
        XCTAssertNil(InstallerKind.classify(fileName: "notes.txt"))
        XCTAssertNil(InstallerKind.classify(fileName: "dmg"))
    }

    // MARK: - Names and versions

    func testTokenizer() {
        XCTAssertEqual(InstallerNameMatcher.tokens("VisualStudioCode-1.95.3-arm64"), ["visual", "studio", "code", "1.95.3", "arm", "64"])
        XCTAssertEqual(InstallerNameMatcher.tokens("Firefox 120.0.1"), ["firefox", "120.0.1"])
        XCTAssertEqual(InstallerNameMatcher.tokens("zoom.us"), ["zoom", "us"])
        XCTAssertEqual(InstallerNameMatcher.tokens("Slack_v4.41"), ["slack", "v4.41"])
    }

    func testParseInstallerName() {
        let vscode = InstallerNameMatcher.parseInstallerName("VSCode-darwin-universal.zip")
        XCTAssertEqual(vscode.nameTokens, ["vscode"])
        XCTAssertNil(vscode.version)

        let firefox = InstallerNameMatcher.parseInstallerName("Firefox Setup 120.0.1.dmg")
        XCTAssertEqual(firefox.nameTokens, ["firefox"])
        XCTAssertEqual(firefox.version, "120.0.1")

        let slack = InstallerNameMatcher.parseInstallerName("Slack_v4.41.105.dmg")
        XCTAssertEqual(slack.version, "4.41.105")

        let onePassword = InstallerNameMatcher.parseInstallerName("1Password-8.10.48.zip")
        XCTAssertEqual(onePassword.nameTokens, ["1", "password"])
        XCTAssertEqual(onePassword.version, "8.10.48")
    }

    func testNameMatchingRequiresWordBoundary() {
        func matches(_ app: String, _ file: String) -> Bool {
            InstallerNameMatcher.nameMatches(
                appKey: InstallerNameMatcher.appKey(app),
                installerTokens: InstallerNameMatcher.parseInstallerName(file).nameTokens
            )
        }
        XCTAssertTrue(matches("Visual Studio Code", "VisualStudioCode-1.95.dmg"))
        XCTAssertTrue(matches("Firefox", "Firefox Setup 120.0.dmg"))
        XCTAssertTrue(matches("1Password", "1Password-8.10.48.zip"))
        XCTAssertTrue(matches("Docker", "Docker.dmg"))
        XCTAssertFalse(matches("Code", "Codex-1.0.dmg"))
        XCTAssertFalse(matches("Docker", "Dock.dmg"))
        // Too short to trust.
        XCTAssertFalse(matches("Go", "Go-1.22.pkg"))
    }

    func testSentinelQuickMatch() {
        XCTAssertTrue(InstallerNameMatcher.installerName("Firefox 120.0.dmg", matchesApp: "Firefox"))
        XCTAssertTrue(InstallerNameMatcher.installerName("VisualStudioCode.zip", matchesApp: "Visual Studio Code"))
        XCTAssertFalse(InstallerNameMatcher.installerName("Firefox notes.txt", matchesApp: "Firefox"))
        XCTAssertFalse(InstallerNameMatcher.installerName("Codex.dmg", matchesApp: "Code"))
    }

    func testVersionComparison() {
        XCTAssertEqual(InstallerNameMatcher.compareVersions("1.2", "1.2.0"), .orderedSame)
        XCTAssertEqual(InstallerNameMatcher.compareVersions("1.10", "1.9"), .orderedDescending)
        XCTAssertEqual(InstallerNameMatcher.compareVersions("4.41.105 (Build 7)", "4.41.106"), .orderedAscending)
        XCTAssertNil(InstallerNameMatcher.compareVersions("beta", "1.0"))

        XCTAssertEqual(InstallerMatch.Relation.between(installedVersion: "121.0", installerVersion: "120.0.1"), .installedSameOrNewer)
        XCTAssertEqual(InstallerMatch.Relation.between(installedVersion: "120.0.1", installerVersion: "120.0.1"), .installedSameOrNewer)
        XCTAssertEqual(InstallerMatch.Relation.between(installedVersion: "119", installerVersion: "120.0.1"), .installerNewer)
        XCTAssertEqual(InstallerMatch.Relation.between(installedVersion: "121.0", installerVersion: nil), .versionUnknown)
    }

    func testIndexPrefersLongestNameAndComparesVersions() {
        let index = InstalledAppIndex(apps: [
            app("Foo", version: "2.0"),
            app("Foo Pro", version: "1.0"),
        ])
        let pro = index.match(installerFileName: "FooPro-1.5.dmg")
        XCTAssertEqual(pro?.appName, "Foo Pro")
        XCTAssertEqual(pro?.relation, .installerNewer)

        let foo = index.match(installerFileName: "Foo-1.9.dmg")
        XCTAssertEqual(foo?.appName, "Foo")
        XCTAssertEqual(foo?.relation, .installedSameOrNewer)

        XCTAssertNil(index.match(installerFileName: "Bar-1.0.dmg"))
    }

    func testBundleIdentifierMatch() {
        let index = InstalledAppIndex(apps: [app("Foo", version: "2.0", bundleID: "com.example.foo")])
        let bundled = [app("Foo Installer", version: "2.1", bundleID: "com.example.foo")]
        let match = index.match(bundledApps: bundled)
        XCTAssertEqual(match?.verifiedByBundleID, true)
        XCTAssertEqual(match?.relation, .installerNewer)
        XCTAssertNil(index.match(bundledApps: [app("Other", version: "1", bundleID: "com.example.other")]))
    }

    // MARK: - Pre-selection

    func testPreselectionRules() throws {
        let downloads = InstallerSource(label: "Downloads", root: directory, neverPreselect: false)
        let documents = InstallerSource(label: "Documents", root: directory, neverPreselect: true)
        let installed = InstallerMatch(appName: "Foo", appPath: "/Applications/Foo.app", bundleIdentifier: nil,
                                       installedVersion: "2", installerVersion: "1", relation: .installedSameOrNewer, verifiedByBundleID: false)
        let newer = InstallerMatch(appName: "Foo", appPath: "/Applications/Foo.app", bundleIdentifier: nil,
                                   installedVersion: "1", installerVersion: "2", relation: .installerNewer, verifiedByBundleID: false)
        let unknown = InstallerMatch(appName: "Foo", appPath: "/Applications/Foo.app", bundleIdentifier: nil,
                                     installedVersion: "1", installerVersion: nil, relation: .versionUnknown, verifiedByBundleID: false)

        XCTAssertTrue(InstallerSweeper.isPreselected(try item(source: downloads, match: installed), scanStatus: .complete))
        XCTAssertFalse(InstallerSweeper.isPreselected(try item(source: downloads, match: installed), scanStatus: .partial(reasons: ["x"])))
        XCTAssertFalse(InstallerSweeper.isPreselected(try item(source: documents, match: installed), scanStatus: .complete))
        XCTAssertFalse(InstallerSweeper.isPreselected(try item(source: downloads, match: newer), scanStatus: .complete))
        XCTAssertFalse(InstallerSweeper.isPreselected(try item(source: downloads, match: unknown), scanStatus: .complete))
        XCTAssertFalse(InstallerSweeper.isPreselected(try item(source: downloads, match: nil), scanStatus: .complete))
    }

    func testAgeFlag() throws {
        let source = InstallerSource(label: "Downloads", root: directory, neverPreselect: false)
        let now = Date()
        let old = try item(source: source, match: nil, added: now.addingTimeInterval(-31 * 86_400))
        let fresh = try item(source: source, match: nil, added: now.addingTimeInterval(-29 * 86_400))
        XCTAssertTrue(old.isOld(now: now))
        XCTAssertFalse(fresh.isOld(now: now))
    }

    // MARK: - Zip inspection

    func testZipWithAppBundleIsInstaller() throws {
        let url = directory.appendingPathComponent("Foo.zip")
        try makeZip(names: ["Foo.app/", "Foo.app/Contents/Info.plist", "__MACOSX/._Foo.app"]).write(to: url)
        XCTAssertEqual(InstallerZipInspector.entryNames(at: url)?.first, "Foo.app/")
        XCTAssertTrue(InstallerZipInspector.isInstallerArchive(at: url))
    }

    func testZipWithNestedInstallerAndComment() throws {
        let url = directory.appendingPathComponent("Bundle.zip")
        try makeZip(names: ["readme.txt", "Install Foo.pkg"], comment: "hello").write(to: url)
        XCTAssertTrue(InstallerZipInspector.isInstallerArchive(at: url))
    }

    func testZipOfDocumentsIsNotInstaller() throws {
        let url = directory.appendingPathComponent("Photos.zip")
        try makeZip(names: ["a.jpg", "b.jpg", "__MACOSX/Foo.app"]).write(to: url)
        XCTAssertFalse(InstallerZipInspector.isInstallerArchive(at: url))
    }

    func testCorruptAndTruncatedZipsAreNotInstallers() throws {
        let corrupt = directory.appendingPathComponent("corrupt.zip")
        try Data(repeating: 0x41, count: 4096).write(to: corrupt)
        XCTAssertNil(InstallerZipInspector.entryNames(at: corrupt))

        let full = try makeZip(names: ["Foo.app/"])
        let truncated = directory.appendingPathComponent("truncated.zip")
        try full.prefix(full.count - 10).write(to: truncated)
        XCTAssertFalse(InstallerZipInspector.isInstallerArchive(at: truncated))

        let empty = directory.appendingPathComponent("empty.zip")
        try Data().write(to: empty)
        XCTAssertNil(InstallerZipInspector.entryNames(at: empty))
    }

    func testZip64MarkerIsNotFollowed() throws {
        var data = try makeZip(names: ["Foo.app/"])
        // Mark the directory offset as "see ZIP64 record".
        let offsetPosition = data.count - 22 + 16
        data.replaceSubrange(offsetPosition..<(offsetPosition + 4), with: [0xFF, 0xFF, 0xFF, 0xFF])
        let url = directory.appendingPathComponent("zip64.zip")
        try data.write(to: url)
        XCTAssertNil(InstallerZipInspector.entryNames(at: url))
    }

    func testEntryLimit() throws {
        let names = (0..<100).map { "file\($0).txt" } + ["Late.app/"]
        let url = directory.appendingPathComponent("many.zip")
        try makeZip(names: names).write(to: url)
        XCTAssertEqual(InstallerZipInspector.entryNames(at: url)?.count, InstallerZipInspector.entryLimit)
        XCTAssertFalse(InstallerZipInspector.isInstallerArchive(at: url))
    }

    func testRealZipFromDitto() throws {
        let app = directory.appendingPathComponent("Real.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: app.appendingPathComponent("Info.plist"))
        let zip = directory.appendingPathComponent("Real.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--keepParent", directory.appendingPathComponent("Real.app").path, zip.path]
        try process.run()
        process.waitUntilExit()
        try XCTSkipUnless(process.terminationStatus == 0, "ditto unavailable")
        XCTAssertTrue(InstallerZipInspector.isInstallerArchive(at: zip))
    }

    // MARK: - Scanning

    func testScanFindsInstallersAndRespectsLimits() throws {
        let root = directory.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("Foo-2.0.dmg"))
        try Data("x".utf8).write(to: root.appendingPathComponent(".Hidden.dmg"))
        try Data("x".utf8).write(to: root.appendingPathComponent("Vault.sparseimage"))
        try makeZip(names: ["Bar.app/"]).write(to: root.appendingPathComponent("Bar.zip"))
        try makeZip(names: ["a.txt"]).write(to: root.appendingPathComponent("Docs.zip"))
        // Too deep: Downloads/a/b/c/d/Deep.pkg
        let deep = root.appendingPathComponent("a/b/c/d")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: deep.appendingPathComponent("Deep.pkg"))
        // Within depth: Downloads/a/Shallow.pkg
        try Data("x".utf8).write(to: root.appendingPathComponent("a/Shallow.pkg"))
        // Inside an app bundle: never looked at.
        let bundle = root.appendingPathComponent("Tool.app/Contents/Resources")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: bundle.appendingPathComponent("Inner.dmg"))
        // Symlink below the root: skipped.
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Link.dmg"),
                                                   withDestinationURL: root.appendingPathComponent("Foo-2.0.dmg"))

        let index = InstalledAppIndex(apps: [app("Foo", version: "2.1")])
        let source = InstallerSource(label: "Downloads", root: root, neverPreselect: false)
        // The same folder listed twice must not double-count.
        let result = InstallerSweeper.scan(sources: [source, source], index: index)

        XCTAssertTrue(result.status.isComplete)
        let names = Set(result.items.map(\.name))
        XCTAssertEqual(names, ["Foo-2.0.dmg", "Bar.zip", "Shallow.pkg"])
        let foo = try XCTUnwrap(result.items.first { $0.name == "Foo-2.0.dmg" })
        XCTAssertEqual(foo.match?.relation, .installedSameOrNewer)
        XCTAssertTrue(InstallerSweeper.isPreselected(foo, scanStatus: result.status))
    }

    func testScanReportsTimeoutAsPartial() throws {
        let root = directory.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = InstallerSource(label: "Downloads", root: root, neverPreselect: false)
        let result = InstallerSweeper.scan(sources: [source], index: InstalledAppIndex(apps: []), timeLimit: -1)
        XCTAssertFalse(result.status.isComplete)
    }

    func testMissingRootsAreIgnored() {
        let source = InstallerSource(label: "Nowhere", root: directory.appendingPathComponent("missing"), neverPreselect: false)
        let result = InstallerSweeper.scan(sources: [source], index: InstalledAppIndex(apps: []))
        XCTAssertTrue(result.status.isComplete)
        XCTAssertTrue(result.items.isEmpty)
    }

    func testDownloadedFromReadsQuarantineMetadata() throws {
        let file = directory.appendingPathComponent("Foo.dmg")
        try Data("x".utf8).write(to: file)
        let urls = ["https://example.com/Foo.dmg", "https://example.com/"]
        let data = try PropertyListSerialization.data(fromPropertyList: urls, format: .binary, options: 0)
        let status = data.withUnsafeBytes {
            setxattr(file.path, "com.apple.metadata:kMDItemWhereFroms", $0.baseAddress, data.count, 0, 0)
        }
        XCTAssertEqual(status, 0)
        XCTAssertEqual(InstallerSweeper.downloadedFrom(file), urls)
    }

    func testInstalledAppIndexReadsBundles() throws {
        let apps = directory.appendingPathComponent("Applications")
        let contents = apps.appendingPathComponent("Foo Bar.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "com.example.foobar", "CFBundleShortVersionString": "3.4"]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))

        let index = InstalledAppIndex.load(folders: [apps.path])
        XCTAssertEqual(index.apps.count, 1)
        XCTAssertEqual(index.apps.first?.bundleIdentifier, "com.example.foobar")
        XCTAssertEqual(index.match(installerFileName: "FooBar-3.3.dmg")?.relation, .installedSameOrNewer)
    }

    func testParseMountPoints() throws {
        let plist: [String: Any] = ["system-entities": [
            ["dev-entry": "/dev/disk9"],
            ["dev-entry": "/dev/disk9s1", "mount-point": "/Volumes/Foo"],
        ]]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        XCTAssertEqual(DiskImageInspector.parseMountPoints(data), ["/Volumes/Foo"])
        XCTAssertEqual(DiskImageInspector.parseMountPoints(Data("junk".utf8)), [])
    }

    func testDiskImageInspectionReadsBundledApp() throws {
        let staging = directory.appendingPathComponent("staging")
        let contents = staging.appendingPathComponent("Foo.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "com.example.foo", "CFBundleShortVersionString": "9.1"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let image = directory.appendingPathComponent("Foo.dmg")
        let create = Process()
        create.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        create.arguments = ["create", "-quiet", "-fs", "HFS+", "-format", "UDZO", "-srcfolder", staging.path, image.path]
        create.standardOutput = FileHandle.nullDevice
        create.standardError = FileHandle.nullDevice
        try create.run()
        create.waitUntilExit()
        try XCTSkipUnless(create.terminationStatus == 0, "hdiutil can't create images here")

        let apps: [InstalledApp]
        do {
            apps = try DiskImageInspector.bundledApps(in: image)
        } catch {
            throw XCTSkip("hdiutil can't attach images here: \(error.localizedDescription)")
        }
        XCTAssertEqual(apps.map(\.bundleIdentifier), ["com.example.foo"])
        XCTAssertEqual(apps.first?.version, "9.1")
    }

    // MARK: - Helpers

    private func app(_ name: String, version: String?, bundleID: String? = nil) -> InstalledApp {
        InstalledApp(name: name, path: "/Applications/\(name).app", bundleIdentifier: bundleID,
                     version: version, key: InstallerNameMatcher.appKey(name))
    }

    private func item(source: InstallerSource, match: InstallerMatch?, added: Date = Date()) throws -> InstallerItem {
        let file = directory.appendingPathComponent("\(UUID().uuidString).dmg")
        try Data("x".utf8).write(to: file)
        return InstallerItem(url: file, kind: .diskImage, size: 1, addedDate: added, source: source,
                             downloadedFrom: [], identity: try XCTUnwrap(FileIdentity.capture(file)), match: match)
    }

    /// A minimal stored (uncompressed, empty-entry) zip: local headers, central directory, end record.
    private func makeZip(names: [String], comment: String = "") throws -> Data {
        var local = Data()
        var central = Data()
        func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)] }
        func le32(_ value: Int) -> [UInt8] { le16(value & 0xFFFF) + le16((value >> 16) & 0xFFFF) }
        for name in names {
            let nameBytes = Array(name.utf8)
            let offset = local.count
            local.append(contentsOf: le32(0x0403_4B50) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0)
                         + le32(0) + le32(0) + le32(0) + le16(nameBytes.count) + le16(0))
            local.append(contentsOf: nameBytes)
            central.append(contentsOf: le32(0x0201_4B50) + le16(20) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0)
                           + le32(0) + le32(0) + le32(0) + le16(nameBytes.count) + le16(0) + le16(0)
                           + le16(0) + le16(0) + le32(0) + le32(offset))
            central.append(contentsOf: nameBytes)
        }
        let commentBytes = Array(comment.utf8)
        var data = local
        data.append(central)
        data.append(contentsOf: le32(0x0605_4B50) + le16(0) + le16(0) + le16(names.count) + le16(names.count)
                    + le32(central.count) + le32(local.count) + le16(commentBytes.count))
        data.append(contentsOf: commentBytes)
        return data
    }
}
