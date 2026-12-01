import XCTest
@testable import Pearcleaner

final class HomebrewOutdatedIndexTests: XCTestCase {
    private func outdated(_ name: String, cask: Bool, from installed: String = "1.0", to available: String = "2.0")
        -> HomebrewController.HomebrewOutdatedPackage {
        HomebrewController.HomebrewOutdatedPackage(
            name: name, installedVersion: installed, availableVersion: available, isPinned: false, isCask: cask)
    }

    /// The bug this pins: "docker" is both a formula and a cask. Building the
    /// table by name alone trapped, and one being outdated marked both.
    func testAFormulaAndACaskWithTheSameNameAreSeparatePackages() {
        let index = HomebrewOutdatedIndex([
            outdated("docker", cask: false, from: "27.0", to: "28.0"),
            outdated("docker", cask: true, from: "4.30", to: "4.40"),
        ])

        XCTAssertEqual(index.count, 2)
        XCTAssertEqual(index.versions(forName: "docker", isCask: false), OutdatedVersionInfo(installed: "27.0", available: "28.0"))
        XCTAssertEqual(index.versions(forName: "docker", isCask: true), OutdatedVersionInfo(installed: "4.30", available: "4.40"))
    }

    func testOnlyTheOutdatedKindIsReported() {
        let index = HomebrewOutdatedIndex([outdated("docker", cask: true)])

        XCTAssertTrue(index.contains(name: "docker", isCask: true))
        XCTAssertFalse(index.contains(name: "docker", isCask: false))
    }

    func testRemovingOneKindLeavesTheOther() {
        var index = HomebrewOutdatedIndex([outdated("docker", cask: false), outdated("docker", cask: true)])

        index.remove(name: "docker", isCask: true)

        XCTAssertFalse(index.contains(name: "docker", isCask: true))
        XCTAssertTrue(index.contains(name: "docker", isCask: false))
    }

    func testAPackageReportedTwiceKeepsItsLastEntry() {
        let index = HomebrewOutdatedIndex([
            outdated("ripgrep", cask: false, to: "2.0"),
            outdated("ripgrep", cask: false, to: "3.0"),
        ])

        XCTAssertEqual(index.count, 1)
        XCTAssertEqual(index.versions(forName: "ripgrep", isCask: false)?.available, "3.0")
    }

    func testANameWithATapPrefixMatchesItsShortForm() {
        var index = HomebrewOutdatedIndex([outdated("zen", cask: true)])

        XCTAssertTrue(index.contains(name: "homebrew/cask/zen", isCask: true))
        XCTAssertFalse(index.contains(name: "homebrew/cask/zen", isCask: false))

        index.remove(name: "homebrew/cask/zen", isCask: true)
        XCTAssertTrue(index.isEmpty)
    }

    func testCasksDropTheRevisionSuffixAndFormulaeKeepIt() {
        let index = HomebrewOutdatedIndex([
            outdated("zen", cask: true, from: "1.0,123", to: "2.0,456"),
            outdated("ripgrep", cask: false, from: "1.0_1", to: "1.0_2"),
        ])

        XCTAssertEqual(index.versions(forName: "zen", isCask: true),
                       OutdatedVersionInfo(installed: "1.0,123".stripBrewRevisionSuffix(), available: "2.0,456".stripBrewRevisionSuffix()))
        XCTAssertEqual(index.versions(forName: "ripgrep", isCask: false), OutdatedVersionInfo(installed: "1.0_1", available: "1.0_2"))
    }

    /// Whatever an outdated check reports, building the table never traps and
    /// every reported package can be found again under its own kind.
    func testEveryReportedPackageIsFoundUnderItsOwnKind() {
        let names = ["docker", "ripgrep", "zen", "homebrew/cask/zen", "tap/owner/tool", "a", ""]
        forAll("every reported package is found under its own kind", runs: 300, generate: { generator in
            (0..<Int.random(in: 0...8, using: &generator)).map { _ in
                (names.randomElement(using: &generator)!, Bool.random(using: &generator))
            }
        }, property: { reported in
            let index = HomebrewOutdatedIndex(reported.map { self.outdated($0.0, cask: $0.1) })
            return reported.allSatisfy { index.contains(name: $0.0, isCask: $0.1) }
                && index.count == Set(reported.map { "\($0.0)|\($0.1)" }).count
        })
    }
}
