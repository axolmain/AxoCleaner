import XCTest
@testable import Pearcleaner

final class ProjectPurgeTests: XCTestCase {
    private var root: URL!
    private let old = Date().addingTimeInterval(-30 * 86_400)

    override func setUpWithError() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ProjectPurgeTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        root = try XCTUnwrap(ProjectArtifactScanner.canonicalDirectory(temp))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Helpers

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

    private func setDate(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    /// Sets every item's modification time, deepest first so parents keep the date.
    private func age(_ url: URL, to date: Date) throws {
        if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) {
            let items = enumerator.compactMap { $0 as? URL }.sorted { $0.path.count > $1.path.count }
            for item in items where !CleanupFileSystem.isSymlink(item) { try setDate(item, date) }
        }
        try setDate(url, date)
    }

    private func siblings(of url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
    }

    private func match(_ path: String) throws -> ProjectArtifactRule? {
        let url = root.appendingPathComponent(path)
        return ProjectArtifactRules.match(folder: url, siblings: try siblings(of: url))
    }

    private func scanOptions(_ folders: [URL], days: Int = 7) throws -> ProjectArtifactScanner.Options {
        var options = ProjectArtifactScanner.Options()
        options.scanFolders = folders.map(\.path)
        options.includeCloudStorage = false
        options.activityDays = days
        options.captureProcesses = false
        options.launchAgentsDirectory = try dir("NoAgents")
        return options
    }

    // MARK: Rules

    func testMarkersDecideTheEcosystem() throws {
        try file("rust/Cargo.toml"); try dir("rust/target")
        try file("java/pom.xml"); try dir("java/target")
        try file("cmake/CMakeLists.txt"); try dir("cmake/build")
        try dir("bare/node_modules")
        XCTAssertEqual(try match("rust/target")?.ecosystem, "Rust")
        XCTAssertEqual(try match("java/target")?.ecosystem, "Maven")
        XCTAssertNil(try match("cmake/build"), "no rule for CMake's build folder")
        XCTAssertNil(try match("bare/node_modules"), "node_modules needs package.json")
    }

    func testGlobMarkersAndSiblingContentCheck() throws {
        try file("app/App.csproj"); try dir("app/bin"); try dir("app/obj")
        XCTAssertNil(try match("app/bin"), "bin needs obj/project.assets.json")
        XCTAssertEqual(try match("app/obj")?.ecosystem, ".NET")
        try file("app/obj/project.assets.json")
        XCTAssertEqual(try match("app/bin")?.ecosystem, ".NET")
    }

    func testAllMarkerGroupsMustHold() throws {
        try file("php/composer.json"); try dir("php/vendor")
        XCTAssertNil(try match("php/vendor"), "Composer vendor needs composer.lock too")
        try file("php/composer.lock")
        XCTAssertEqual(try match("php/vendor")?.ecosystem, "Composer")
        try file("rails/Gemfile"); try dir("rails/vendor")
        XCTAssertNil(try match("rails/vendor"))
    }

    func testVirtualenvNeedsPyvenvCfgAndDependencySpec() throws {
        try file("py/requirements-dev.txt"); try dir("py/.venv")
        XCTAssertNil(try match("py/.venv"))
        try file("py/.venv/pyvenv.cfg")
        XCTAssertEqual(try match("py/.venv")?.ecosystem, "Python virtualenv")
    }

    func testPycacheMustHoldOnlyBytecode() throws {
        try file("p/__pycache__/a.cpython-312.pyc")
        XCTAssertNotNil(try match("p/__pycache__"))
        try file("p/__pycache__/notes.py")
        XCTAssertNil(try match("p/__pycache__"))
        try dir("q/__pycache__")
        XCTAssertNil(try match("q/__pycache__"), "empty folder proves nothing")
    }

    func testSwiftPMWithDependenciesIsSplit() throws {
        try file("pkg/Package.swift")
        try file("pkg/.build/checkouts/swift-argument-parser/README.md")
        try dir("pkg/.build/arm64-apple-macosx/debug")
        try dir("pkg/.build/repositories")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("pkg/.build/debug"),
                                                   withDestinationURL: root.appendingPathComponent("pkg/.build/arm64-apple-macosx/debug"))
        let scratch = root.appendingPathComponent("pkg/.build")
        let rule = try XCTUnwrap(try match("pkg/.build"))
        let candidates = ProjectArtifactScanner.makeCandidates(scratch, rule: rule, scanFolder: root)
        XCTAssertEqual(candidates.map(\.displayName), [".build/arm64-apple-macosx"])

        try file("lib/Package.swift"); try dir("lib/.build/arm64-apple-macosx")
        let whole = ProjectArtifactScanner.makeCandidates(root.appendingPathComponent("lib/.build"), rule: rule, scanFolder: root)
        XCTAssertEqual(whole.map(\.displayName), [".build"])
    }

    // MARK: node_modules

    private func nodeProject(_ name: String, lockfile: String?, record: String?) throws -> URL {
        try file("\(name)/package.json", "{}")
        if let lockfile { try file("\(name)/\(lockfile)") }
        try file("\(name)/node_modules/left-pad/index.js")
        let modules = root.appendingPathComponent("\(name)/node_modules")
        try age(modules, to: old)
        if let record {
            let url = try file("\(name)/node_modules/\(record)")
            try setDate(url, old.addingTimeInterval(10))
            try setDate(modules, old.addingTimeInterval(10))
        }
        return modules
    }

    private func nodeVerdict(_ modules: URL) -> NodeModulesVerdict {
        let inspection = ProjectArtifactInspection.inspect(modules, checkSecrets: false,
                                                           ignoredTopLevelNames: NodeModulesCheck.ignoredTopLevelNames,
                                                           deadline: CleanupDeadline(seconds: 10))
        return NodeModulesCheck.evaluate(nodeModules: modules, inspection: inspection)
    }

    func testEveryInstallRecordMakesNodeModulesReproducible() throws {
        let pairs = [("package-lock.json", ".package-lock.json"), ("pnpm-lock.yaml", ".modules.yaml"),
                     ("yarn.lock", ".yarn-integrity"), ("yarn.lock", ".yarn-state.yml"),
                     ("npm-shrinkwrap.json", ".package-lock.json")]
        for (index, pair) in pairs.enumerated() {
            let modules = try nodeProject("p\(index)", lockfile: pair.0, record: pair.1)
            XCTAssertEqual(nodeVerdict(modules), .reproducible, "\(pair)")
        }
    }

    func testEditedPackageMakesNodeModulesNotReproducible() throws {
        let modules = try nodeProject("web", lockfile: "package-lock.json", record: ".package-lock.json")
        try setDate(modules.appendingPathComponent("left-pad/index.js"), old.addingTimeInterval(500))
        guard case .notReproducible = nodeVerdict(modules) else { return XCTFail("expected notReproducible") }
    }

    func testCacheFolderInsideNodeModulesIsIgnored() throws {
        let modules = try nodeProject("web", lockfile: "package-lock.json", record: ".package-lock.json")
        try file("web/node_modules/.cache/babel/x.json")
        XCTAssertEqual(nodeVerdict(modules), .reproducible)
    }

    func testMissingLockfileOrRecordOrBunIsNotReproducible() throws {
        for (name, lockfile, record) in [("none", nil, nil), ("norecord", "package-lock.json", nil), ("bun", "bun.lockb", nil),
                                         ("mismatch", "pnpm-lock.yaml", ".package-lock.json")] as [(String, String?, String?)] {
            let modules = try nodeProject(name, lockfile: lockfile, record: record)
            guard case .notReproducible = nodeVerdict(modules) else { return XCTFail("\(name) should not be reproducible") }
        }
    }

    // MARK: Inspection

    func testInspectionFindsNestedRepositoriesAndKeys() throws {
        try file("sol/Cargo.toml")
        try file("sol/target/deploy/program-keypair.json")
        try file("sol/target/release/app")
        let inspection = ProjectArtifactInspection.inspect(root.appendingPathComponent("sol/target"), checkSecrets: true,
                                                           deadline: CleanupDeadline(seconds: 10))
        XCTAssertEqual(inspection.secretFiles, ["deploy/program-keypair.json"])
        XCTAssertTrue(inspection.isComplete)
        XCTAssertGreaterThan(inspection.size ?? 0, 0)

        try file("dep/Cargo.toml")
        try file("dep/target/vendored/.git/HEAD")
        let nested = ProjectArtifactInspection.inspect(root.appendingPathComponent("dep/target"), checkSecrets: true,
                                                       deadline: CleanupDeadline(seconds: 10))
        XCTAssertTrue(nested.hasNestedRepository)

        let dependencies = ProjectArtifactInspection.inspect(root.appendingPathComponent("sol/target"), checkSecrets: false,
                                                             deadline: CleanupDeadline(seconds: 10))
        XCTAssertEqual(dependencies.secretFiles, [], "dependency folders skip the key-file check")
    }

    // MARK: Git

    private func git(_ repository: URL, _ arguments: [String]) throws {
        let executable = try XCTUnwrap(ProjectGit.executable)
        let output = try ProjectGit.run(executable, ["-C", repository.path] + arguments, timeout: 20)
        XCTAssertEqual(output.status, 0, "git \(arguments)")
    }

    func testGitGateUsesIgnoreRulesAndTrackedFiles() throws {
        guard ProjectGit.executable != nil else { throw XCTSkip("no usable git on this Mac") }
        let repo = try dir("repo")
        try git(repo, ["init", "-q"])
        try file("repo/.gitignore", "dist\nBuild/\n")
        try file("repo/package.json", "{}")
        try file("repo/build.gradle")
        try dir("repo/dist")
        try file("repo/build/keep.txt")
        try dir("repo/.next")
        try git(repo, ["add", "-f", "build/keep.txt"])

        let dist = repo.appendingPathComponent("dist")
        let build = repo.appendingPathComponent("build")
        let next = repo.appendingPathComponent(".next")
        XCTAssertEqual(ProjectGit.repositoryRoot(containing: repo.appendingPathComponent("dist"), limit: root)?.path, repo.path)
        let verdicts = ProjectGit.evaluate(repository: repo, candidates: [dist, build, next])
        XCTAssertEqual(verdicts[dist], .ignoredUntracked)
        XCTAssertEqual(verdicts[build], .tracked)
        XCTAssertEqual(verdicts[next], .notIgnored)
    }

    func testGitWorktreeFileMarksRepositoryRoot() throws {
        try file("tree/.git", "gitdir: /elsewhere")
        try dir("tree/web/node_modules")
        XCTAssertEqual(ProjectGit.repositoryRoot(containing: root.appendingPathComponent("tree/web"), limit: root)?.path,
                       root.appendingPathComponent("tree").path)
        XCTAssertNil(ProjectGit.repositoryRoot(containing: root.appendingPathComponent("loose"), limit: root))
    }

    // MARK: Scan folders

    func testBuildFolderNamesAreRefusedAsScanFolders() throws {
        let modules = try dir("home/node_modules")
        let projects = try dir("Projects")
        let resolved = ProjectArtifactScanner.resolveScanFolders([modules.path, projects.path, root.appendingPathComponent("missing").path],
                                                                 includeCloudStorage: false)
        XCTAssertEqual(resolved.folders.map(\.path), [projects.path])
        XCTAssertEqual(resolved.skipped.map(\.path), [modules.path])
    }

    func testScanFoldersAreDedupedByOnDiskSpelling() throws {
        let code = try dir("Code")
        let lower = root.appendingPathComponent("code")
        guard FileManager.default.fileExists(atPath: lower.path) else { throw XCTSkip("case-sensitive volume") }
        try dir("Code/inner")
        let resolved = ProjectArtifactScanner.resolveScanFolders([lower.path, code.path, code.appendingPathComponent("inner").path],
                                                                 includeCloudStorage: false)
        XCTAssertEqual(resolved.folders.map(\.path), [code.path])
    }

    // MARK: LaunchAgents and processes

    func testLaunchAgentPathsAreCollectedAndRestricted() throws {
        let project = try dir("Projects/api")
        let agents = try dir("Agents")
        let plist: [String: Any] = [
            "Label": "dev.example.api",
            "ProgramArguments": ["/usr/bin/env", "node", "--root=\(project.path)/src"],
            "EnvironmentVariables": ["PATH": "/usr/bin:\(project.path)/node_modules/.bin"],
            "StandardOutPath": "/tmp/api.log",
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: agents.appendingPathComponent("dev.example.api.plist"))
        try Data("not a plist".utf8).write(to: agents.appendingPathComponent("broken.plist"))

        let index = LaunchAgentPathIndex.load(directory: agents)
        XCTAssertEqual(index.agents.map(\.label), ["dev.example.api"])
        let restricted = index.restricted(to: [root.appendingPathComponent("Projects")])
        let paths = try XCTUnwrap(restricted.agents.first?.paths)
        XCTAssertTrue(paths.contains("\(project.path)/src"))
        XCTAssertTrue(paths.contains("\(project.path)/node_modules/.bin"))
        XCTAssertFalse(paths.contains("/usr/bin"))
        XCTAssertEqual(restricted.agent(referencing: project.appendingPathComponent("node_modules"))?.label, "dev.example.api")
        XCTAssertEqual(restricted.agent(usingProject: project)?.label, "dev.example.api")
        XCTAssertNil(restricted.agent(referencing: root.appendingPathComponent("Projects/other")))
    }

    func testProcessSnapshotSeesWorkingDirectory() throws {
        let project = try dir("Projects/server")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        process.currentDirectoryURL = project
        try process.run()
        defer { process.terminate() }
        Thread.sleep(forTimeInterval: 0.2)
        let snapshot = ProcessPathSnapshot.capture()
        let user = try XCTUnwrap(snapshot.runningIn(project: project))
        XCTAssertEqual(user.pid, process.processIdentifier)
        XCTAssertEqual(snapshot.user(of: project)?.pid, process.processIdentifier)
        XCTAssertNil(snapshot.runningIn(project: root.appendingPathComponent("Projects/other")))
    }

    // MARK: Policy

    func testPolicyOutcomes() {
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts()), .deletable)
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts(git: .ignoredUntracked)), .deletable)
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts(markersSatisfied: false)), .protected("missing its project file"))
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts(git: .tracked)), .protected("tracked by git"))
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts(git: .notIgnored)), .protected("not ignored by git"))
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts(hasNestedRepository: true)), .protected("contains a git repository"))
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts(secretFiles: ["a.pem", "b.pem"])),
                       .protected("contains key files (a.pem and 1 more)"))
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts(inUseBy: "node (pid 1)")), .protected("in use by node (pid 1)"))
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts(launchAgent: "dev.api")), .protected("used by LaunchAgent dev.api"))
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts(nodeModules: .notReproducible("no lockfile"))),
                       .protected("can't be reinstalled exactly: no lockfile"))
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts(git: .unknown("git isn't available"))),
                       .unknown("unverified: git isn't available"))
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts(inspectionComplete: false)).statusName, "unknown")
        // Protection wins over uncertainty.
        XCTAssertEqual(ProjectArtifactPolicy.evaluate(ProjectArtifactFacts(git: .unknown("x"), inUseBy: "node")), .protected("in use by node"))
    }

    func testRecentAndPreselection() {
        let now = Date()
        XCTAssertEqual(ProjectArtifactPolicy.isRecent(lastActivity: now.addingTimeInterval(-86_400), now: now, activityDays: 7), true)
        XCTAssertEqual(ProjectArtifactPolicy.isRecent(lastActivity: now.addingTimeInterval(-8 * 86_400), now: now, activityDays: 7), false)
        XCTAssertNil(ProjectArtifactPolicy.isRecent(lastActivity: nil, now: now, activityDays: 7))
        XCTAssertTrue(ProjectArtifactPolicy.isPreselected(verdict: .deletable, isRecent: false, isCloud: false))
        XCTAssertFalse(ProjectArtifactPolicy.isPreselected(verdict: .deletable, isRecent: true, isCloud: false))
        XCTAssertFalse(ProjectArtifactPolicy.isPreselected(verdict: .deletable, isRecent: nil, isCloud: false))
        XCTAssertFalse(ProjectArtifactPolicy.isPreselected(verdict: .deletable, isRecent: false, isCloud: true))
        XCTAssertFalse(ProjectArtifactPolicy.isPreselected(verdict: .unknown("x"), isRecent: false, isCloud: false))
    }

    // MARK: End-to-end dry run

    func testScanFindsAndClassifiesBuildFolders() throws {
        let projects = try dir("Projects")
        // Old, reproducible node_modules outside git.
        _ = try nodeProject("Projects/web", lockfile: "package-lock.json", record: ".package-lock.json")
        // Old Rust output.
        try file("Projects/rusty/Cargo.toml")
        try file("Projects/rusty/target/debug/rusty")
        try age(root.appendingPathComponent("Projects/rusty/target"), to: old)
        // Recently built Rust output.
        try file("Projects/fresh/Cargo.toml")
        try file("Projects/fresh/target/debug/fresh")
        // Keys inside build output.
        try file("Projects/solana/Cargo.toml")
        try file("Projects/solana/target/deploy/app-keypair.json")
        try age(root.appendingPathComponent("Projects/solana/target"), to: old)
        // A stray node_modules must not be walked into.
        try file("Projects/node_modules/pkg/package.json")
        try dir("Projects/node_modules/pkg/dist")
        // A build folder without its project file is ignored.
        try dir("Projects/notes/build")
        // Too deep: depth 7.
        try file("Projects/a/b/c/d/e/deep/Cargo.toml")
        try dir("Projects/a/b/c/d/e/deep/target")
        // Hidden worktree folders are walked.
        try file("Projects/web/.claude/worktrees/feature/Cargo.toml")
        try dir("Projects/web/.claude/worktrees/feature/target")

        let result = ProjectArtifactScanner.scan(try scanOptions([projects]))
        XCTAssertEqual(result.status, .complete)
        let byPath = Dictionary(uniqueKeysWithValues: result.items.map { (String($0.id.dropFirst(projects.path.count + 1)), $0) })
        XCTAssertEqual(Set(byPath.keys), ["web/node_modules", "rusty/target", "fresh/target", "solana/target",
                                         "web/.claude/worktrees/feature/target"])

        let web = try XCTUnwrap(byPath["web/node_modules"])
        XCTAssertEqual(web.verdict, .deletable)
        XCTAssertTrue(web.isPreselected)
        XCTAssertGreaterThan(web.inspection.size ?? 0, 0)

        XCTAssertTrue(try XCTUnwrap(byPath["rusty/target"]).isPreselected)

        let fresh = try XCTUnwrap(byPath["fresh/target"])
        XCTAssertEqual(fresh.verdict, .deletable)
        XCTAssertEqual(fresh.isRecent, true)
        XCTAssertFalse(fresh.isPreselected)
        XCTAssertTrue(fresh.isSelectable)

        XCTAssertEqual(try XCTUnwrap(byPath["solana/target"]).verdict.statusName, "protected")

        // Re-check before trashing: new activity drops an item that was old at scan time.
        let selected = result.items.filter(\.isPreselected)
        XCTAssertEqual(ProjectArtifactScanner.recheck(selected, activityDays: 7, captureProcesses: false).keep.count, selected.count)
        try Data("y".utf8).write(to: root.appendingPathComponent("Projects/rusty/target/debug/rusty"))
        let check = ProjectArtifactScanner.recheck(selected, activityDays: 7, captureProcesses: false)
        XCTAssertEqual(check.dropped.map(\.item.id), [root.appendingPathComponent("Projects/rusty/target").path])
    }

    func testScanInsideGitRepositoryRequiresIgnoreRule() throws {
        guard ProjectGit.executable != nil else { throw XCTSkip("no usable git on this Mac") }
        let projects = try dir("Code")
        let repo = try dir("Code/app")
        try git(repo, ["init", "-q"])
        try file("Code/app/.gitignore", "dist/\n")
        try file("Code/app/package.json", "{}")
        try file("Code/app/dist/main.js")
        try file("Code/app/.next/cache.json")
        let result = ProjectArtifactScanner.scan(try scanOptions([projects]))
        let byName = Dictionary(uniqueKeysWithValues: result.items.map { ($0.candidate.displayName, $0) })
        XCTAssertEqual(byName["dist"]?.verdict, .deletable)
        XCTAssertEqual(byName["dist"]?.candidate.projectRoot.path, repo.path)
        XCTAssertEqual(byName[".next"]?.verdict, .protected("not ignored by git"))
    }
}
