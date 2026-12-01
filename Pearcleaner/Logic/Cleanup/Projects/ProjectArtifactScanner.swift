//
//  ProjectArtifactScanner.swift
//  AxoCleaner
//
//  Walks the user's code folders for rebuildable build folders and runs every
//  candidate through ProjectArtifactPolicy.
//

import Darwin
import Foundation

// MARK: - Settings

enum ProjectPurgeSettings {
    static let scanFoldersKey = "settings.projects.scanFolders"
    static let activityDaysKey = "settings.projects.activityDays"
    static let includeCloudStorageKey = "settings.projects.includeCloudStorage"

    static let defaultActivityDays = 7
    static let defaultScanFolders = [
        "~/Developer", "~/Projects", "~/Code", "~/src", "~/dev", "~/Repos", "~/Workspace", "~/Documents/GitHub",
    ] + jetBrainsProjectFolders

    /// Where each JetBrains IDE (and Android Studio) creates new projects by default.
    static let jetBrainsProjectFolders = [
        "~/IdeaProjects", "~/PycharmProjects", "~/WebstormProjects", "~/GolandProjects", "~/CLionProjects",
        "~/RiderProjects", "~/PhpstormProjects", "~/RubymineProjects", "~/RustroverProjects", "~/AndroidStudioProjects",
    ]

    static var scanFolders: [String] {
        get { UserDefaults.standard.stringArray(forKey: scanFoldersKey) ?? defaultScanFolders }
        set { UserDefaults.standard.set(newValue, forKey: scanFoldersKey) }
    }

    static var activityDays: Int {
        get { UserDefaults.standard.object(forKey: activityDaysKey) as? Int ?? defaultActivityDays }
        set { UserDefaults.standard.set(max(0, newValue), forKey: activityDaysKey) }
    }

    static var includeCloudStorage: Bool {
        get { UserDefaults.standard.bool(forKey: includeCloudStorageKey) }
        set { UserDefaults.standard.set(newValue, forKey: includeCloudStorageKey) }
    }

    static var cloudStorageFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/CloudStorage")
    }
}

// MARK: - Results

struct ProjectArtifactCandidate: Hashable, Sendable {
    let url: URL
    let rule: ProjectArtifactRule
    /// The folder holding the project's marker file.
    let projectFolder: URL
    /// The git repository (or the project folder outside git) used for grouping.
    let projectRoot: URL
    let repositoryRoot: URL?
    let scanFolder: URL
    /// The folder name, or `.build/<child>` for parts of a SwiftPM scratch folder.
    let displayName: String
    let isCloud: Bool

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.url == rhs.url }
    func hash(into hasher: inout Hasher) { hasher.combine(url) }
}

struct ProjectArtifactItem: Identifiable, Sendable {
    var id: String { candidate.url.path }
    let candidate: ProjectArtifactCandidate
    let inspection: ProjectArtifactInspection
    let verdict: ProjectArtifactVerdict
    let lastActivity: Date?
    let isRecent: Bool?
    let identity: FileIdentity?

    var isPreselected: Bool {
        identity != nil && ProjectArtifactPolicy.isPreselected(verdict: verdict, isRecent: isRecent, isCloud: candidate.isCloud)
    }

    /// Deletable items can still be picked by hand when recent or unverified-activity.
    var isSelectable: Bool { verdict.isDeletable && identity != nil }
}

struct ProjectScanResult: Sendable {
    let items: [ProjectArtifactItem]
    let status: CleanupScanStatus
    let scanFolders: [URL]
    /// Configured folders that weren't scanned, with the reason.
    let skippedFolders: [(path: String, reason: String)]
}

// MARK: - Scanner

enum ProjectArtifactScanner {
    struct Options {
        var scanFolders: [String] = ProjectPurgeSettings.scanFolders
        var includeCloudStorage = ProjectPurgeSettings.includeCloudStorage
        var activityDays = ProjectPurgeSettings.activityDays
        var now = Date()
        var folderBudget: TimeInterval = 20
        var candidateBudget: TimeInterval = 15
        var maxDepth = 6
        var launchAgentsDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        var captureProcesses = true
    }

    /// Never walked into: repository internals, the Trash, and app or library trees.
    static let skippedFolderNames: Set<String> = [".git", ".Trash", "Library", "Applications"]

    /// Interactive shells sit in project folders all day; only real work counts as "running".
    static let shellNames: Set<String> = ["zsh", "-zsh", "bash", "-bash", "fish", "sh", "tcsh", "csh", "login", "nu", "xonsh"]

    static func scan(_ options: Options = Options(), progress: ((String) -> Void)? = nil) -> ProjectScanResult {
        let resolved = resolveScanFolders(options.scanFolders, includeCloudStorage: options.includeCloudStorage)
        var reasons: [String] = []
        var candidates: [ProjectArtifactCandidate] = []

        for folder in resolved.folders {
            progress?("Scanning \(abbreviate(folder.path))...\n")
            let outcome = scanFolder(folder, options: options)
            candidates += outcome.candidates
            reasons += outcome.unfinished.map { "\(abbreviate($0)) took too long to scan" }
        }
        // Nested results (a folder inside another candidate) can't happen because
        // the walk never descends into candidates; duplicates can, via SwiftPM splits.
        var seen = Set<URL>()
        candidates = candidates.filter { seen.insert($0.url).inserted }

        progress?("Checking \(candidates.count) build folder\(candidates.count == 1 ? "" : "s")...\n")
        let items = evaluate(candidates, options: options, scanFolders: resolved.folders)
        return ProjectScanResult(
            items: items,
            status: .from(reasons: reasons),
            scanFolders: resolved.folders,
            skippedFolders: resolved.skipped
        )
    }

    // MARK: Scan folders

    static func resolveScanFolders(_ paths: [String], includeCloudStorage: Bool) -> (folders: [URL], skipped: [(path: String, reason: String)]) {
        var all = paths
        if includeCloudStorage { all.append(ProjectPurgeSettings.cloudStorageFolder.path) }
        var folders: [URL] = []
        var skipped: [(String, String)] = []
        var seen = Set<String>()
        for path in all {
            let expanded = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard let canonical = canonicalDirectory(expanded) else { continue }  // Missing folders are simply absent.
            if ProjectArtifactRules.folderNames.contains(canonical.lastPathComponent) {
                skipped.append((path, "named like a build folder, so it can't be a scan folder"))
                continue
            }
            if canonical.path == FileManager.default.homeDirectoryForCurrentUser.path || canonical.path == "/" {
                skipped.append((path, "too broad to scan; choose a code folder instead"))
                continue
            }
            if CleanupFileSystem.isDataless(canonical) {
                skipped.append((path, "stored only in the cloud"))
                continue
            }
            guard seen.insert(canonical.path.lowercased()).inserted else { continue }
            folders.append(canonical)
        }
        // A folder inside another scan folder is already covered.
        let kept = folders.filter { folder in
            !folders.contains { other in other != folder && ProjectPaths.isWithin(folder.path.lowercased(), other.path.lowercased()) }
        }
        return (kept, skipped)
    }

    /// The real on-disk path, with symlinks resolved and the stored capitalization,
    /// so `~/code` and `~/Code` are recognised as the same folder.
    static func canonicalDirectory(_ url: URL) -> URL? {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) != -1 else { return nil }
        return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
    }

    // MARK: Walking

    struct FolderOutcome {
        var candidates: [ProjectArtifactCandidate] = []
        /// Paths whose walk ran out of time.
        var unfinished: [String] = []
    }

    static func scanFolder(_ folder: URL, options: Options) -> FolderOutcome {
        var outcome = FolderOutcome()
        var first: [ProjectArtifactCandidate] = []
        if walk(from: folder, startDepth: 0, scanFolder: folder, options: options,
                deadline: CleanupDeadline(seconds: options.folderBudget), into: &first) {
            outcome.candidates = first
            return outcome
        }
        // One slow project shouldn't cost the whole folder: retry each child on its own budget.
        var rootLevel: [ProjectArtifactCandidate] = []
        let children = examine(folder, depth: 0, scanFolder: folder, options: options, into: &rootLevel)
        outcome.candidates += rootLevel
        for child in children {
            var found: [ProjectArtifactCandidate] = []
            let finished = walk(from: child, startDepth: 1, scanFolder: folder, options: options,
                                deadline: CleanupDeadline(seconds: options.folderBudget), into: &found)
            outcome.candidates += found
            if !finished { outcome.unfinished.append(child.path) }
        }
        return outcome
    }

    /// Depth-first walk. Returns false if the deadline ran out first.
    static func walk(from start: URL, startDepth: Int, scanFolder: URL, options: Options,
                     deadline: CleanupDeadline, into candidates: inout [ProjectArtifactCandidate]) -> Bool {
        var stack: [(URL, Int)] = [(start, startDepth)]
        while let (directory, depth) = stack.popLast() {
            if deadline.isExpired { return false }
            let next = examine(directory, depth: depth, scanFolder: scanFolder, options: options, into: &candidates)
            stack.append(contentsOf: next.map { ($0, depth + 1) })
        }
        return true
    }

    /// Lists one folder, records build folders among its children, and returns
    /// the children to walk into.
    static func examine(_ directory: URL, depth: Int, scanFolder: URL, options: Options,
                        into candidates: inout [ProjectArtifactCandidate]) -> [URL] {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
        ) else { return [] }  // Unreadable folders (no permission) are skipped.
        let siblings = children.map(\.lastPathComponent)
        var descend: [URL] = []
        for child in children {
            guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            let name = child.lastPathComponent
            if skippedFolderNames.contains(name) { continue }
            if ProjectArtifactRules.folderNames.contains(name) {
                if let rule = ProjectArtifactRules.match(folder: child, siblings: siblings) {
                    candidates += makeCandidates(child, rule: rule, scanFolder: scanFolder)
                }
                continue  // Never walk into build or dependency folders, matched or not.
            }
            if depth + 1 < options.maxDepth, !CleanupFileSystem.isDataless(child) {
                descend.append(child)
            }
        }
        return descend
    }

    static func makeCandidates(_ folder: URL, rule: ProjectArtifactRule, scanFolder: URL) -> [ProjectArtifactCandidate] {
        let projectFolder = folder.deletingLastPathComponent()
        let repository = ProjectGit.repositoryRoot(containing: projectFolder, limit: scanFolder.deletingLastPathComponent())
        let cloudRoots = ["Library/CloudStorage", "Library/Mobile Documents"].map {
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent($0).path
        }
        let isCloud = cloudRoots.contains { ProjectPaths.isWithin(folder.path, $0) }

        func candidate(_ url: URL, _ name: String) -> ProjectArtifactCandidate {
            ProjectArtifactCandidate(url: url, rule: rule, projectFolder: projectFolder,
                                     projectRoot: repository ?? projectFolder, repositoryRoot: repository,
                                     scanFolder: scanFolder, displayName: name, isCloud: isCloud)
        }

        if rule.special == .swiftPMScratch, ProjectArtifactRules.swiftPMHoldsDependencies(folder) {
            return ProjectArtifactRules.swiftPMRebuildableChildren(folder).map {
                candidate($0, "\(folder.lastPathComponent)/\($0.lastPathComponent)")
            }
        }
        return [candidate(folder, folder.lastPathComponent)]
    }

    // MARK: Evaluation

    static func evaluate(_ candidates: [ProjectArtifactCandidate], options: Options, scanFolders: [URL]) -> [ProjectArtifactItem] {
        guard !candidates.isEmpty else { return [] }
        let processes = options.captureProcesses ? ProcessPathSnapshot.capture() : ProcessPathSnapshot(entries: [])
        let agents = LaunchAgentPathIndex.load(directory: options.launchAgentsDirectory).restricted(to: scanFolders)

        var gitVerdicts: [URL: ProjectGitVerdict] = [:]
        let byRepository = Dictionary(grouping: candidates.filter { $0.repositoryRoot != nil }, by: { $0.repositoryRoot! })
        for (repository, members) in byRepository {
            gitVerdicts.merge(ProjectGit.evaluate(repository: repository, candidates: members.map(\.url))) { $1 }
        }

        var items = [ProjectArtifactItem?](repeating: nil, count: candidates.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: candidates.count) { index in
            let item = evaluate(candidates[index], git: gitVerdicts[candidates[index].url],
                                processes: processes, agents: agents, options: options)
            lock.lock(); items[index] = item; lock.unlock()
        }
        return items.compactMap { $0 }.sorted {
            ($0.candidate.projectRoot.path, -($0.inspection.size ?? 0), $0.candidate.url.path)
                < ($1.candidate.projectRoot.path, -($1.inspection.size ?? 0), $1.candidate.url.path)
        }
    }

    static func evaluate(_ candidate: ProjectArtifactCandidate, git: ProjectGitVerdict?, processes: ProcessPathSnapshot,
                         agents: LaunchAgentPathIndex, options: Options) -> ProjectArtifactItem {
        let rule = candidate.rule
        let isNodeModules = rule.special == .nodeModules
        let inspection = ProjectArtifactInspection.inspect(
            candidate.url, checkSecrets: rule.checksForSecrets,
            ignoredTopLevelNames: isNodeModules ? NodeModulesCheck.ignoredTopLevelNames : [],
            deadline: CleanupDeadline(seconds: options.candidateBudget)
        )

        var facts = ProjectArtifactFacts()
        facts.protectedLocation = CleanupSafety.isProtected(candidate.url, kind: .projectBuildFolder)
        facts.git = candidate.repositoryRoot == nil ? nil : (git ?? .unknown("git gave no answer"))
        facts.inspectionComplete = inspection.isComplete
        facts.hasNestedRepository = inspection.hasNestedRepository
        facts.secretFiles = inspection.secretFiles
        facts.inUseBy = inUse(candidate, processes: processes)
        facts.launchAgent = (agents.agent(referencing: candidate.url)
            ?? (rule.isRuntime ? agents.agent(usingProject: candidate.projectFolder) : nil))?.label
        if isNodeModules {
            facts.nodeModules = NodeModulesCheck.evaluate(nodeModules: candidate.url, inspection: inspection)
        }

        let verdict = ProjectArtifactPolicy.evaluate(facts)
        let lastActivity = inspection.isComplete ? inspection.newestModification : nil
        return ProjectArtifactItem(
            candidate: candidate,
            inspection: inspection,
            verdict: verdict,
            lastActivity: lastActivity,
            isRecent: ProjectArtifactPolicy.isRecent(lastActivity: lastActivity, now: options.now, activityDays: options.activityDays),
            identity: FileIdentity.capture(candidate.url)
        )
    }

    static func inUse(_ candidate: ProjectArtifactCandidate, processes: ProcessPathSnapshot) -> String? {
        if let user = processes.user(of: candidate.url) {
            return "\(user.name) (pid \(user.pid))"
        }
        guard candidate.rule.isRuntime else { return nil }
        let running = ProcessPathSnapshot(entries: processes.entries.filter { !shellNames.contains($0.name) })
        if let user = running.runningIn(project: candidate.projectFolder) {
            return "\(user.name) (pid \(user.pid)), running in the project"
        }
        return nil
    }

    // MARK: Re-check before trashing

    /// Fresh activity and in-use checks for items the user confirmed. Anything
    /// that became active, or can't be re-verified, is dropped with a reason.
    static func recheck(_ items: [ProjectArtifactItem], activityDays: Int, now: Date = Date(),
                        captureProcesses: Bool = true) -> (keep: [ProjectArtifactItem], dropped: [(item: ProjectArtifactItem, reason: String)]) {
        let processes = captureProcesses ? ProcessPathSnapshot.capture() : ProcessPathSnapshot(entries: [])
        var keep: [ProjectArtifactItem] = []
        var dropped: [(ProjectArtifactItem, String)] = []
        for item in items {
            guard let identity = item.identity, identity.matches(item.candidate.url) else {
                dropped.append((item, "changed since the scan")); continue
            }
            if let user = inUse(item.candidate, processes: processes) {
                dropped.append((item, "in use by \(user)")); continue
            }
            // Items the user ticked by hand despite recent activity stay; anything that
            // turned recent since an "old" result is dropped.
            if item.isRecent == false {
                let fresh = ProjectArtifactInspection.inspect(item.candidate.url, checkSecrets: false,
                                                              deadline: CleanupDeadline(seconds: 10))
                guard fresh.isComplete else { dropped.append((item, "couldn't re-check activity")); continue }
                if ProjectArtifactPolicy.isRecent(lastActivity: fresh.newestModification, now: now, activityDays: activityDays) != false {
                    dropped.append((item, "changed recently")); continue
                }
            }
            keep.append(item)
        }
        return (keep, dropped)
    }

    static func abbreviate(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ProjectPaths.isWithin(path, home) ? "~" + path.dropFirst(home.count) : path
    }
}
