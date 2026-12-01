import XCTest
@testable import Pearcleaner

final class ProjectScanFolderEditorTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ScanFolderEditorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // Real path, so it compares equal to what the file system reports (/var vs /private/var).
        home = try XCTUnwrap(ProjectArtifactScanner.canonicalDirectory(base))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func folder(_ relative: String) throws -> URL {
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testAddsExistingFolderInHomeRelativeForm() throws {
        let coding = try folder("Documents/Coding")
        let result = ProjectScanFolderEditor.add([coding.path], to: ["~/Projects"], home: home.path)
        XCTAssertEqual(result.folders, ["~/Projects", "~/Documents/Coding"])
        XCTAssertEqual(result.outcomes, [.added("~/Documents/Coding")])
    }

    func testStoresTheRealCapitalization() throws {
        _ = try folder("Documents/Life")
        let typed = home.appendingPathComponent("documents/life").path
        let result = ProjectScanFolderEditor.add([typed], to: [], home: home.path)
        XCTAssertEqual(result.folders, ["~/Documents/Life"])
    }

    func testAddingTwiceOrInAnotherCaseIsAlreadyPresent() throws {
        let coding = try folder("Coding")
        let first = ProjectScanFolderEditor.add([coding.path], to: [], home: home.path)
        let second = ProjectScanFolderEditor.add([home.appendingPathComponent("coding").path], to: first.folders, home: home.path)
        XCTAssertEqual(second.folders, first.folders)
        XCTAssertEqual(second.outcomes, [.alreadyPresent("~/Coding")])
    }

    func testRefusesMissingFoldersFilesHomeAndBuildFolderNames() throws {
        let file = home.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: file)
        let build = try folder("app/node_modules")
        let inputs = [home.appendingPathComponent("Nope").path, file.path, home.path, "/", build.path]
        let result = ProjectScanFolderEditor.add(inputs, to: ["~/Projects"], home: home.path)
        XCTAssertEqual(result.folders, ["~/Projects"])
        XCTAssertEqual(result.outcomes.count, inputs.count)
        XCTAssertTrue(result.outcomes.allSatisfy(\.isFailure))
    }

    func testRemoveMatchesTheSameFolderHoweverItIsWritten() throws {
        let coding = try folder("Coding")
        let added = ProjectScanFolderEditor.add([coding.path], to: ["~/Projects"], home: home.path)
        let removed = ProjectScanFolderEditor.remove([home.appendingPathComponent("CODING").path], from: added.folders, home: home.path)
        XCTAssertEqual(removed.folders, ["~/Projects"])
        XCTAssertEqual(removed.outcomes, [.removed("~/Coding")])
    }

    func testRemovingMissingEntriesByText() {
        let removed = ProjectScanFolderEditor.remove(["~/Nowhere"], from: ["~/Projects"], home: home.path)
        XCTAssertEqual(removed.folders, ["~/Projects"])
        XCTAssertTrue(removed.outcomes.allSatisfy(\.isFailure))

        XCTAssertEqual(ProjectScanFolderEditor.remove(["~/Gone"], from: ["~/Gone", "~/Projects"], home: home.path).folders, ["~/Projects"])
    }

    /// The temp folder is reported as /private/var/... but usually written /var/...; either spelling
    /// of home must still give the `~` form and still be refused as too broad.
    func testHomeSpelledWithoutPrivatePrefixStillMatches() throws {
        let coding = try folder("Coding")
        let plainHome = home.path.hasPrefix("/private/") ? String(home.path.dropFirst("/private".count)) : home.path
        let result = ProjectScanFolderEditor.add([coding.path, plainHome], to: [], home: plainHome)
        XCTAssertEqual(result.folders, ["~/Coding"])
        XCTAssertEqual(result.outcomes.first, .added("~/Coding"))
        XCTAssertEqual(result.outcomes.last?.isFailure, true)
    }

    func testFolderOutsideHomeIsStoredAsAbsolutePath() {
        XCTAssertEqual(ProjectScanFolderEditor.storedForm(URL(fileURLWithPath: "/Volumes/Work/src"), home: "/Users/example"), "/Volumes/Work/src")
        XCTAssertEqual(ProjectScanFolderEditor.storedForm(URL(fileURLWithPath: "/Users/example/src"), home: "/Users/example"), "~/src")
        XCTAssertEqual(ProjectScanFolderEditor.storedForm(URL(fileURLWithPath: "/Users/examples/src"), home: "/Users/example"), "/Users/examples/src")
    }
}
