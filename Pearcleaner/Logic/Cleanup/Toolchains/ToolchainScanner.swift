//
//  ToolchainScanner.swift
//  AxoCleaner
//
//  One pass over the machine's language installs: what is installed, who
//  installed it, what runs when a command is typed, what uses each install,
//  and what looks wrong. Read-only.
//

import Foundation

enum ToolchainScanner {
    struct Options {
        var environment: ToolchainEnvironment
        var scanFolders: [String] = ProjectPurgeSettings.scanFolders
        var measureSizes = true
        var sizeBudget: TimeInterval = 45
        var projectBudget: TimeInterval = 20
        var maxDepth = 5
    }

    /// Caches and package stores, relative to the home folder, with the
    /// command that fills them. No command means the tool can't be judged
    /// from PATH (build wrappers, tools bundled with their language).
    static let knownStores: [(language: ToolchainLanguage, name: String, path: String, commands: [String])] = [
        (.dotnet, "NuGet package cache", ".nuget/packages", []),
        (.python, "pip cache", "Library/Caches/pip", []),
        (.python, "uv cache", ".cache/uv", ["uv"]),
        (.python, "Poetry cache", "Library/Caches/pypoetry", ["poetry"]),
        (.node, "npm cache", ".npm", ["npm"]),
        (.node, "pnpm store", "Library/pnpm/store", ["pnpm"]),
        (.node, "Yarn cache", "Library/Caches/Yarn", ["yarn"]),
        (.node, "Bun cache", ".bun/install/cache", ["bun"]),
        (.node, "Playwright browsers", "Library/Caches/ms-playwright", []),
        (.rust, "Cargo registry", ".cargo/registry", ["cargo"]),
        (.rust, "Cargo git checkouts", ".cargo/git", ["cargo"]),
        (.java, "Gradle caches", ".gradle/caches", []),
        (.java, "Maven repository", ".m2/repository", []),
    ]

    static func scan(_ options: Options, progress: ((String) -> Void)? = nil) -> ToolchainReport {
        let environment = options.environment
        var report = ToolchainReport()
        var reasons: [String] = []
        var userReasons: [String] = []
        report.pathEntries = environment.pathEntries

        progress?("Looking for installed languages...\n")
        let discovery = ToolchainDiscovery.discover(in: environment)
        var installs = discovery.installs
        reasons += discovery.unreadable
        userReasons += discovery.homebrew.unreadable

        let pathScan = ToolchainPathScan.walk(environment.pathEntries)
        let managers = ToolchainResolver.presentManagers(scan: pathScan, home: environment.home)
        if environment.pathIsFromUserShell {
            report.resolutions = ToolchainResolver.resolve(&installs, scan: pathScan, managers: managers, environment: environment)
        } else {
            reasons.append("Your shell's PATH couldn't be read, so which install each command runs is not shown")
            for index in installs.indices { installs[index].reach = .unknown }
        }

        // Homebrew formulae that need an install.
        for index in installs.indices {
            guard case .homebrew(let formula) = installs[index].source, installs[index].isCurrentKeg else { continue }
            installs[index].users += discovery.homebrew.dependents(of: formula).map(ToolchainUser.formula)
        }

        // Projects and virtual environments.
        progress?("Looking through your project folders...\n")
        let projects = ToolchainProjectScanner.scan(
            folders: options.scanFolders, home: environment.home, maxDepth: options.maxDepth,
            deadline: CleanupDeadline(seconds: options.projectBudget)
        )
        report.scanFolders = projects.scanned
        report.skippedFolders = projects.skipped
        userReasons += projects.incomplete
        if projects.scanned.isEmpty { userReasons.append("No project folders were scanned") }

        let evaluations = projects.pins.map { ToolchainPins.evaluate($0, installs: installs) }
        let indexByID = Dictionary(uniqueKeysWithValues: installs.indices.map { (installs[$0].id, $0) })
        for evaluation in evaluations {
            guard let index = evaluation.selected.flatMap({ indexByID[$0] }) else { continue }
            installs[index].users.append(.project(pinFile: evaluation.pin.file))
        }
        for environmentFolder in projects.virtualenvs {
            guard let home = environmentFolder.pythonHome.flatMap({ ToolchainFiles.realPath($0) }) else { continue }
            // The most specific folder wins when installs nest.
            let owner = installs.indices
                .filter { installs[$0].language == .python && ToolchainFiles.isWithin(home, installs[$0].id) }
                .max { installs[$0].id.count < installs[$1].id.count }
            guard let owner else { continue }
            installs[owner].users.append(environmentFolder.tool.map { .tool(name: $0.name, kind: $0.kind) } ?? .virtualenv(environmentFolder.url))
        }

        // Stores that exist and hold something.
        var stores: [ToolchainStore] = knownStores.compactMap { known in
            let url = environment.home.appendingPathComponent(known.path)
            guard ToolchainFiles.isDirectory(url),
                  let contents = try? FileManager.default.contentsOfDirectory(atPath: url.path),
                  contents.contains(where: { $0 != ".DS_Store" }) else { return nil }
            var store = ToolchainStore(language: known.language, name: known.name, url: url, commands: known.commands)
            if environment.pathIsFromUserShell, !known.commands.isEmpty {
                store.toolFound = known.commands.contains(where: pathScan.has)
            }
            return store
        }

        if options.measureSizes {
            progress?("Measuring sizes...\n")
            let deadline = CleanupDeadline(seconds: options.sizeBudget)
            let urls = installs.map(\.location) + stores.map(\.url)
            let sizes = measure(urls, deadline: deadline)
            for index in installs.indices { installs[index].size = sizes[index] }
            for index in stores.indices { stores[index].size = sizes[installs.count + index] }
            if sizes.contains(where: { $0 == nil }) { reasons.append("Some sizes took too long to measure") }
        }

        report.usersStatus = .from(reasons: userReasons)
        report.status = .from(reasons: reasons)
        report.stores = stores
        report.installs = installs.sorted(by: displayOrder)
        report.findings = ToolchainFindings.all(ToolchainFindings.Input(
            installs: report.installs, resolutions: report.resolutions, stores: stores, pathScan: pathScan,
            managers: managers, pins: evaluations, virtualenvs: projects.virtualenvs, environment: environment,
            usersStatus: report.usersStatus
        ))
        return report
    }

    /// By language, then the active install's folder first, then newest first.
    private static func displayOrder(_ lhs: ToolchainInstall, _ rhs: ToolchainInstall) -> Bool {
        func rank(_ install: ToolchainInstall) -> Int {
            switch install.reach {
            case .active: return 0
            case .shadowed: return 1
            case .available: return 2
            case .offPath, .unknown: return 3
            }
        }
        let languages = ToolchainLanguage.allCases
        let left = (languages.firstIndex(of: lhs.language) ?? 0, rank(lhs), lhs.claimRoot.path, lhs.component.rawValue)
        let right = (languages.firstIndex(of: rhs.language) ?? 0, rank(rhs), rhs.claimRoot.path, rhs.component.rawValue)
        if left != right { return left < right }
        return ToolchainVersions.isOrdered(rhs.versionComponents, before: lhs.versionComponents)
    }

    /// Sizes on disk, measured side by side. Nil where the deadline ran out.
    private static func measure(_ urls: [URL], deadline: CleanupDeadline) -> [Int64?] {
        let results = SizeResults(count: urls.count)
        DispatchQueue.concurrentPerform(iterations: urls.count) { index in
            results.set(index, CleanupFileSystem.allocatedSize(of: urls[index], deadline: deadline))
        }
        return results.values
    }

    private final class SizeResults: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Int64?]

        init(count: Int) { storage = Array(repeating: nil, count: count) }

        func set(_ index: Int, _ value: Int64?) {
            lock.lock()
            storage[index] = value
            lock.unlock()
        }

        var values: [Int64?] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }
}
