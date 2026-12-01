import XCTest
@testable import Pearcleaner

/// The toolchain scan, run against a machine built under the temp directory:
/// every system location it reads is moved there, so nothing depends on what
/// this Mac has installed.
final class ToolchainScanTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ToolchainScanTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        root = try XCTUnwrap(ProjectArtifactScanner.canonicalDirectory(temp))
        try dir("home")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Building the machine

    @discardableResult
    private func dir(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func file(_ path: String, _ contents: String = "x") throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    @discardableResult
    private func program(_ path: String) throws -> URL {
        let url = try file(path, "#!/bin/sh\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func link(_ path: String, to target: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: root.appendingPathComponent(target))
    }

    /// A Homebrew version folder with its install record, and the link that makes it the current one.
    private func keg(_ formula: String, _ version: String, needs: [String] = [], current: Bool = true, record: Bool = true) throws {
        try dir("homebrew/Cellar/\(formula)/\(version)")
        if record {
            let dependencies = needs.map { "{\"full_name\": \"\($0)\"}" }.joined(separator: ", ")
            try file("homebrew/Cellar/\(formula)/\(version)/INSTALL_RECEIPT.json",
                     "{\"installed_on_request\": true, \"runtime_dependencies\": [\(dependencies)]}")
        }
        if current { try link("homebrew/opt/\(formula)", to: "homebrew/Cellar/\(formula)/\(version)") }
    }

    /// Homebrew's .NET with one SDK, and `dotnet` linked into Homebrew's bin folder.
    private func homebrewDotnet(sdk: String) throws {
        try keg("dotnet", sdk)
        try dir("homebrew/Cellar/dotnet/\(sdk)/libexec/sdk/\(sdk)")
        try program("homebrew/Cellar/dotnet/\(sdk)/bin/dotnet")
        try link("homebrew/bin/dotnet", to: "homebrew/Cellar/dotnet/\(sdk)/bin/dotnet")
    }

    /// Microsoft's installer layout: the program sits in the root, which is itself on PATH.
    private func installerDotnet(sdks: [String] = [], runtimes: [String] = []) throws {
        try program("usr-local/share/dotnet/dotnet")
        for sdk in sdks { try dir("usr-local/share/dotnet/sdk/\(sdk)") }
        for runtime in runtimes { try dir("usr-local/share/dotnet/shared/Microsoft.NETCore.App/\(runtime)") }
    }

    private func uvPython(_ version: String) throws -> String {
        let name = "cpython-\(version)-macos-aarch64-none"
        try program("home/.local/share/uv/python/\(name)/bin/python3")
        return "home/.local/share/uv/python/\(name)"
    }

    private func virtualenv(_ path: String, on pythonHome: String) throws {
        try file("\(path)/pyvenv.cfg", "home = \(root.appendingPathComponent(pythonHome).path)\nversion_info = 3.12.0\n")
    }

    private func path(_ entries: String...) -> [String] {
        entries.map { root.appendingPathComponent($0).path }
    }

    private func scan(path entries: [String], projects: [String] = ["projects"], fromUserShell: Bool = true) throws -> ToolchainReport {
        var environment = ToolchainEnvironment.confined(to: root, pathEntries: entries)
        environment.pathIsFromUserShell = fromUserShell
        var options = ToolchainScanner.Options(environment: environment)
        options.scanFolders = projects.map { root.appendingPathComponent($0).path }
        if projects == ["projects"] { try dir("projects") }
        return ToolchainScanner.scan(options)
    }

    private func install(_ report: ToolchainReport, _ language: ToolchainLanguage, _ version: String,
                         _ component: ToolchainComponent? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> ToolchainInstall {
        try XCTUnwrap(report.installs.first { $0.language == language && $0.version == version && (component == nil || $0.component == component) },
                      "\(language.title) \(version) wasn't listed", file: file, line: line)
    }

    private func findings(_ report: ToolchainReport, _ kind: ToolchainFindingKind) -> [ToolchainFinding] {
        report.findings.filter { $0.kind == kind }
    }

    // MARK: Which install a command runs

    func testFirstDotnetOnPathIsActiveAndTheOtherIsShadowed() throws {
        try homebrewDotnet(sdk: "11.0.100")
        try installerDotnet(sdks: ["9.0.321"])
        let report = try scan(path: path("homebrew/bin", "usr-local/share/dotnet"))

        XCTAssertEqual(try install(report, .dotnet, "11.0.100").reach, .active(commands: ["dotnet"]))
        XCTAssertEqual(try install(report, .dotnet, "9.0.321").reach, .shadowed(commands: ["dotnet"]))
        XCTAssertEqual(try install(report, .dotnet, "11.0.100").source, .homebrew(formula: "dotnet"))
        XCTAssertEqual(try install(report, .dotnet, "9.0.321").source, .installer("Microsoft installer"))
    }

    func testSDKsInAShadowedDotnetAreReportedAsAProblem() throws {
        try homebrewDotnet(sdk: "11.0.100")
        try installerDotnet(sdks: ["9.0.321"])
        let report = try scan(path: path("homebrew/bin", "usr-local/share/dotnet"))

        let finding = try XCTUnwrap(findings(report, .shadowedInstall).first)
        XCTAssertEqual(finding.severity, .problem)
        XCTAssertTrue(finding.detail.contains("9.0.321"), finding.detail)
    }

    func testOneDotnetOnPathIsNotAFinding() throws {
        try installerDotnet(sdks: ["9.0.321"])
        let report = try scan(path: path("usr-local/share/dotnet"))
        XCTAssertEqual(try install(report, .dotnet, "9.0.321").reach, .active(commands: ["dotnet"]))
        XCTAssertTrue(findings(report, .shadowedInstall).isEmpty)
    }

    func testApplePythonBehindHomebrewIsShadowedButNotAFinding() throws {
        try keg("python@3.13", "3.13.2")
        try program("homebrew/Cellar/python@3.13/3.13.2/bin/python3")
        try link("homebrew/bin/python3", to: "homebrew/Cellar/python@3.13/3.13.2/bin/python3")
        try dir("CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9")
        try program("usr-bin/python3")
        let report = try scan(path: path("homebrew/bin", "usr-bin"))

        XCTAssertEqual(try install(report, .python, "3.13.2").reach, .active(commands: ["python3"]))
        let apple = try install(report, .python, "3.9")
        XCTAssertEqual(apple.source, .system("Command Line Tools"))
        XCTAssertEqual(apple.reach, .shadowed(commands: ["python3"]))
        XCTAssertTrue(findings(report, .shadowedInstall).isEmpty)
    }

    func testVersionedCommandNameMakesAnInstallAvailable() throws {
        try keg("python@3.12", "3.12.4")
        try program("homebrew/Cellar/python@3.12/3.12.4/bin/python3.12")
        try link("homebrew/bin/python3.12", to: "homebrew/Cellar/python@3.12/3.12.4/bin/python3.12")
        let report = try scan(path: path("homebrew/bin"))
        XCTAssertEqual(try install(report, .python, "3.12.4").reach, .available(via: "python3.12"))
    }

    func testJavaLauncherRunsTheNewestRegisteredJDK() throws {
        for (name, version) in [("temurin-21.jdk", "21.0.4"), ("temurin-25.jdk", "25.0.1")] {
            try file("Library/Java/JavaVirtualMachines/\(name)/Contents/Home/release",
                     "IMPLEMENTOR=\"Eclipse Adoptium\"\nJAVA_VERSION=\"\(version)\"\n")
        }
        try program("usr-bin/java")
        let report = try scan(path: path("usr-bin"))

        XCTAssertEqual(try install(report, .java, "25.0.1").reach, .active(commands: ["java"]))
        XCTAssertEqual(try install(report, .java, "21.0.4").reach, .available(via: "java_home"))
        XCTAssertEqual(try install(report, .java, "25.0.1").source, .installer("Eclipse Adoptium installer"))
    }

    func testNothingIsClaimedAboutReachWithoutTheUsersPath() throws {
        try homebrewDotnet(sdk: "11.0.100")
        try installerDotnet(sdks: ["9.0.321"])
        try dir("home/.rustup/toolchains/stable-aarch64-apple-darwin")
        let report = try scan(path: path("homebrew/bin", "usr-local/share/dotnet", "missing"), fromUserShell: false)

        XCTAssertEqual(try install(report, .dotnet, "9.0.321").reach, .unknown)
        XCTAssertFalse(report.status.isComplete)
        for kind in [ToolchainFindingKind.shadowedInstall, .orphanedToolchain, .deadPathEntry, .orphanedStore] {
            XCTAssertTrue(findings(report, kind).isEmpty, "\(kind.rawValue) was claimed without knowing PATH")
        }
    }

    // MARK: What uses an install

    func testHomebrewFormulaThatNeedsAnInstallIsItsUser() throws {
        try keg("openjdk", "27.0.1")
        try keg("gradle", "9.9.3", needs: ["brotli", "openjdk"])
        let report = try scan(path: [])
        XCTAssertEqual(try install(report, .java, "27.0.1").users, [.formula("gradle")])
        XCTAssertTrue(report.usersStatus.isComplete, "\(report.usersStatus.reasons)")
    }

    func testVirtualenvAndToolAreUsersOfThePythonTheyWereBuiltOn() throws {
        let python = try uvPython("3.12.14")
        // uv points environments at a minor-version alias of the real folder.
        try link("home/.local/share/uv/python/cpython-3.12-macos-aarch64-none", to: python)
        try virtualenv("projects/api/.venv", on: "home/.local/share/uv/python/cpython-3.12-macos-aarch64-none/bin")
        try virtualenv("home/.local/share/uv/tools/httpie", on: "\(python)/bin")
        let report = try scan(path: [])

        let users = try install(report, .python, "3.12.14").users
        XCTAssertEqual(Set(users), [.virtualenv(root.appendingPathComponent("projects/api/.venv")), .tool(name: "httpie", kind: "uv tool")])
        XCTAssertTrue(findings(report, .brokenVirtualenv).isEmpty)
    }

    func testVirtualenvWhosePythonIsGoneIsReported() throws {
        try virtualenv("projects/api/.venv", on: "homebrew/Cellar/python@3.11/3.11.2/bin")
        let report = try scan(path: [])
        let finding = try XCTUnwrap(findings(report, .brokenVirtualenv).first)
        XCTAssertEqual(finding.paths, [root.appendingPathComponent("projects/api/.venv").path])
    }

    func testProjectVersionFileMakesTheProjectAUser() throws {
        try dir("home/.nvm/versions/node/v20.11.0")
        try dir("home/.nvm/versions/node/v22.3.0")
        let pin = try file("projects/web/.nvmrc", "v20\n")
        let report = try scan(path: [])
        XCTAssertEqual(try install(report, .node, "20.11.0").users, [.project(pinFile: pin)])
        XCTAssertEqual(try install(report, .node, "22.3.0").users, [])
    }

    func testProjectNeedingAnSDKOnlyInTheShadowedDotnetIsReported() throws {
        try homebrewDotnet(sdk: "11.0.100")
        try installerDotnet(sdks: ["9.0.321"])
        let pin = try file("projects/service/global.json",
                           "{\n  // pinned for the build server\n  \"sdk\": { \"version\": \"9.0.300\", \"rollForward\": \"latestFeature\" }\n}\n")
        let report = try scan(path: path("homebrew/bin", "usr-local/share/dotnet"))

        let finding = try XCTUnwrap(findings(report, .hiddenPin).first)
        XCTAssertEqual(finding.paths.first, pin.path)
        XCTAssertEqual(try install(report, .dotnet, "9.0.321").users, [.project(pinFile: pin)])
        XCTAssertTrue(findings(report, .unmetPin).isEmpty)
    }

    func testProjectsAskingForAMissingVersionAreReportedTogether() throws {
        try keg("node", "26.1.0")
        let first = try file("projects/a/.nvmrc", "18\n")
        let second = try file("projects/b/.node-version", "18\n")
        try file("projects/c/.nvmrc", "lts/*\n")
        let report = try scan(path: [])

        let found = findings(report, .unmetPin)
        XCTAssertEqual(found.count, 1, "\(found.map(\.title))")
        XCTAssertEqual(Set(found.first?.paths ?? []), [first.path, second.path])
    }

    func testUsersAreUnknownWhenNoProjectFolderWasScanned() throws {
        try keg("node", "26.1.0")
        let report = try scan(path: [], projects: ["no-such-folder"])
        XCTAssertFalse(report.usersStatus.isComplete)
        XCTAssertEqual(report.skippedFolders.count, 1)
    }

    func testUsersAreUnknownWhenACurrentHomebrewRecordIsUnreadable() throws {
        try keg("openjdk", "27.0.1")
        try keg("gradle", "9.9.3", record: false)
        let report = try scan(path: [])
        XCTAssertFalse(report.usersStatus.isComplete)
    }

    // MARK: Leftovers

    func testRustupToolchainWithoutRustupIsReportedAsLeftBehind() throws {
        try program("home/.rustup/toolchains/stable-aarch64-apple-darwin/bin/rustc")
        let report = try scan(path: path("homebrew/bin"))

        let toolchain = try install(report, .rust, "stable")
        XCTAssertEqual(toolchain.reach, .offPath)
        XCTAssertEqual(findings(report, .orphanedToolchain).map(\.paths), [[toolchain.location.path]])
    }

    func testRustupToolchainWithRustupIsNotLeftBehind() throws {
        try program("home/.rustup/toolchains/stable-aarch64-apple-darwin/bin/rustc")
        try file("home/.rustup/settings.toml", "default_toolchain = \"stable-aarch64-apple-darwin\"\n")
        try program("home/.cargo/bin/rustup")
        try link("home/.cargo/bin/rustc", to: "home/.cargo/bin/rustup")
        let report = try scan(path: path("home/.cargo/bin"))

        XCTAssertEqual(try install(report, .rust, "stable").reach, .active(commands: ["rustc"]))
        XCTAssertTrue(findings(report, .orphanedToolchain).isEmpty)
    }

    func testOlderPatchRuntimesInOneDotnetAreReportedOnce() throws {
        try installerDotnet(sdks: ["9.0.321", "10.0.101"], runtimes: ["9.0.20", "9.0.21", "9.0.23", "10.0.1"])
        let report = try scan(path: path("usr-local/share/dotnet"))

        let found = findings(report, .supersededVersion)
        XCTAssertEqual(found.count, 1, "\(found.map(\.title))")
        let folder = root.appendingPathComponent("usr-local/share/dotnet/shared/Microsoft.NETCore.App").path
        XCTAssertEqual(found.first?.paths, ["\(folder)/9.0.20", "\(folder)/9.0.21"])
    }

    func testOlderVersionSomethingWasBuiltOnIsNotCalledSuperseded() throws {
        let older = try uvPython("3.12.1")
        _ = try uvPython("3.12.9")
        try virtualenv("projects/api/.venv", on: "\(older)/bin")
        let report = try scan(path: [])
        XCTAssertTrue(findings(report, .supersededVersion).isEmpty)
    }

    func testOlderVersionNothingUsesIsCalledSuperseded() throws {
        let older = try uvPython("3.12.1")
        _ = try uvPython("3.12.9")
        _ = try uvPython("3.13.0")
        let report = try scan(path: [])
        XCTAssertEqual(findings(report, .supersededVersion).map(\.paths), [[root.appendingPathComponent(older).path]])
    }

    func testVersionHomebrewNoLongerPointsAtIsReportedWithItsCleanupCommand() throws {
        try keg("python@3.14", "3.14.7", current: false)
        try keg("python@3.14", "3.14.10")
        let report = try scan(path: [])

        let finding = try XCTUnwrap(findings(report, .supersededVersion).first)
        XCTAssertEqual(finding.paths, [root.appendingPathComponent("homebrew/Cellar/python@3.14/3.14.7").path])
        XCTAssertEqual(finding.command, "brew cleanup python@3.14")
    }

    func testSameVersionLineFromTwoSourcesIsNoted() throws {
        try file("Library/Java/JavaVirtualMachines/temurin-25.jdk/Contents/Home/release", "JAVA_VERSION=\"25.0.5\"\n")
        try keg("openjdk@25", "25.0.5")
        try keg("openjdk", "27.0.1")
        let report = try scan(path: [])
        XCTAssertEqual(findings(report, .duplicateVersion).map(\.title), ["Java 25 is installed twice"])
    }

    func testStoreWhoseToolIsMissingIsReported() throws {
        try file("home/Library/pnpm/store/v3/files/00/abc")
        try file("home/.npm/_cacache/index")
        try program("homebrew/bin/npm")
        let report = try scan(path: path("homebrew/bin"))

        XCTAssertEqual(Set(report.stores.map(\.name)), ["pnpm store", "npm cache"])
        XCTAssertEqual(findings(report, .orphanedStore).map(\.paths), [[root.appendingPathComponent("home/Library/pnpm/store").path]])
    }

    func testPathEntryThatLeadsNowhereIsReported() throws {
        try dir("homebrew/bin")
        let report = try scan(path: path("homebrew/bin") + ["~/.dotnet/tools", root.appendingPathComponent("gone/bin").path])
        XCTAssertEqual(findings(report, .deadPathEntry).map(\.paths), [["~/.dotnet/tools"], [root.appendingPathComponent("gone/bin").path]])
    }

    func testSizeOfAnInstallIsMeasured() throws {
        try file("home/.nvm/versions/node/v20.11.0/bin/node", String(repeating: "x", count: 100_000))
        let report = try scan(path: [])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(try install(report, .node, "20.11.0").size), 100_000)
    }

    // MARK: Version files

    func testVersionFilesAreRead() {
        let cases: [(String, String, ToolchainPinRequirement?)] = [
            (".nvmrc", "v20.11.0\n", .version(prefix: [20, 11, 0], pypy: false)),
            (".nvmrc", "lts/iron\n", .unresolved("lts/iron")),
            (".node-version", "\n", nil),
            (".python-version", "# local\n3.12\n", .version(prefix: [3, 12], pypy: false)),
            (".python-version", "pypy3.10-7.3.16\n", .version(prefix: [3, 10], pypy: true)),
            (".java-version", "1.8\n", .version(prefix: [8], pypy: false)),
            (".java-version", "temurin-21.0.2\n", .version(prefix: [21, 0, 2], pypy: false)),
            ("rust-toolchain.toml", "[toolchain]\nchannel = \"1.75.0\" # pinned\ncomponents = [\"clippy\"]\n", .rustChannel("1.75.0")),
            ("rust-toolchain", "nightly-2024-05-01\n", .rustChannel("nightly-2024-05-01")),
            ("global.json", "{\"sdk\": {\"version\": \"9.0.100\"}}", .dotnetSDK(version: "9.0.100", rollForward: "patch")),
            ("global.json", "{\"msbuild-sdks\": {}}", nil),
            ("global.json", "not json", nil),
        ]
        for (name, text, expected) in cases {
            XCTAssertEqual(ToolchainPinFiles.requirement(fileName: name, text: text), expected, "\(name): \(text)")
        }
    }

    /// Expected picks worked out by hand from Microsoft's description of each
    /// policy (an SDK version is major.minor.BPP: band B, patch PP).
    func testGlobalJsonPicksTheSDKDotnetWould() {
        let cases: [(String, String, [String], String?)] = [
            ("9.0.100", "patch", ["9.0.100", "9.0.105"], "9.0.100"),
            ("9.0.100", "patch", ["9.0.105", "9.0.201"], "9.0.105"),
            ("9.0.105", "patch", ["9.0.100", "9.0.201"], nil),
            ("9.0.100", "latestPatch", ["9.0.100", "9.0.105", "9.0.201"], "9.0.105"),
            ("9.0.100", "feature", ["9.0.203", "9.0.210", "9.0.301", "10.0.100"], "9.0.210"),
            ("9.0.100", "latestFeature", ["9.0.203", "9.0.301", "10.0.100"], "9.0.301"),
            ("9.0.100", "minor", ["10.0.100"], nil),
            ("9.0.100", "major", ["10.0.100", "11.0.100"], "10.0.100"),
            ("9.0.100", "latestMajor", ["8.0.400", "10.0.100", "11.0.100"], "11.0.100"),
            ("9.0.100", "disable", ["9.0.101"], nil),
            ("9.0.100", "disable", ["9.0.100"], "9.0.100"),
        ]
        for (requested, policy, installed, expected) in cases {
            XCTAssertEqual(ToolchainPins.selectSDK(requested: requested, rollForward: policy, from: installed), expected,
                           "\(requested) with \(policy) from \(installed)")
        }
    }

    func testVersionNumbersRoundTrip() {
        forAll("a dotted version reads back as its numbers", generate: { generator -> [Int] in
            (0..<Int.random(in: 1...4, using: &generator)).map { _ in Int.random(in: 0...999, using: &generator) }
        }) { numbers in
            ToolchainVersions.components("v" + numbers.map(String.init).joined(separator: ".") + "_3") == numbers
        }
    }

    func testVersionOrderNeverRunsBothWays() {
        forAll("version order is one-way", generate: { generator -> ([Int], [Int]) in
            func version() -> [Int] { (0..<Int.random(in: 0...4, using: &generator)).map { _ in Int.random(in: 0...3, using: &generator) } }
            return (version(), version())
        }) { left, right in
            !(ToolchainVersions.isOrdered(left, before: right) && ToolchainVersions.isOrdered(right, before: left))
        }
    }
}
