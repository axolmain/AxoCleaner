//
//  ProjectArtifactInspection.swift
//  AxoCleaner
//
//  One bounded walk over a build-folder candidate that gathers everything the
//  safety policy needs: on-disk size, latest activity, nested repositories and
//  key files. Plus the node_modules reinstall check.
//

import Foundation

struct ProjectArtifactInspection: Equatable, Sendable {
    /// Allocated bytes, hard links counted once. Nil when the walk didn't finish.
    var size: Int64?
    /// Newest modification time of the folder or anything inside (ignoring .DS_Store).
    var newestModification: Date?
    /// Newest modification of the folder's contents only, ignoring the top-level
    /// names passed as `ignoredTopLevelNames` (the folder's own timestamp moves
    /// whenever an ignored entry is created, so it is left out too).
    var newestOutsideIgnored: Date?
    var hasNestedRepository = false
    var secretFiles: [String] = []
    /// False when the deadline ran out or a folder couldn't be read.
    var isComplete = true

    static func inspect(
        _ folder: URL,
        checkSecrets: Bool,
        ignoredTopLevelNames: Set<String> = [],
        deadline: CleanupDeadline
    ) -> ProjectArtifactInspection {
        var result = ProjectArtifactInspection()
        result.newestModification = CleanupFileSystem.modificationDate(folder)

        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey,
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .linkCountKey, .fileResourceIdentifierKey
        ]
        var readFailed = false
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: keys, options: [],
            errorHandler: { _, _ in readFailed = true; return true }
        ) else {
            result.isComplete = false
            result.size = nil
            return result
        }

        let rootComponents = folder.standardizedFileURL.pathComponents.count
        var size: Int64 = 0
        var seenLinked = Set<NSObject>()
        var counter = 0

        for case let item as URL in enumerator {
            counter += 1
            if counter % 256 == 0, deadline.isExpired {
                result.isComplete = false
                result.size = nil
                return result
            }
            let name = item.lastPathComponent
            guard let values = try? item.resourceValues(forKeys: Set(keys)) else { readFailed = true; continue }
            if values.isSymbolicLink == true { continue }

            if name == ".git" { result.hasNestedRepository = true }

            if values.isDirectory == true {
                if name == ".git" { enumerator.skipDescendants() }
                // Listing an online-only folder would download it.
                if CleanupFileSystem.isDataless(item) {
                    enumerator.skipDescendants()
                    readFailed = true
                    continue
                }
            }

            if name != ".DS_Store", let modified = values.contentModificationDate {
                if modified > (result.newestModification ?? .distantPast) { result.newestModification = modified }
                let components = item.standardizedFileURL.pathComponents
                let topLevel = components.count > rootComponents ? components[rootComponents] : name
                if !ignoredTopLevelNames.contains(topLevel),
                   modified > (result.newestOutsideIgnored ?? .distantPast) {
                    result.newestOutsideIgnored = modified
                }
            }

            guard values.isRegularFile == true else { continue }
            if checkSecrets, result.secretFiles.count < 5, ProjectArtifactRules.isSecretFile(name) {
                result.secretFiles.append(String(item.path.dropFirst(folder.path.count + 1)))
            }
            if (values.linkCount ?? 1) > 1, let identifier = values.fileResourceIdentifier as? NSObject {
                guard seenLinked.insert(identifier).inserted else { continue }
            }
            size += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }

        result.size = size
        if readFailed { result.isComplete = false }
        return result
    }
}

// MARK: - node_modules

enum NodeModulesVerdict: Equatable, Sendable {
    case reproducible
    case notReproducible(String)
    case unknown(String)
}

enum NodeModulesCheck {
    /// Lockfile beside package.json, and the record each package manager writes
    /// inside node_modules when an install finishes.
    static let installRecords: [(lockfiles: [String], records: [String])] = [
        (["package-lock.json", "npm-shrinkwrap.json"], [".package-lock.json"]),  // npm hidden lockfile
        (["pnpm-lock.yaml"], [".modules.yaml"]),                                  // pnpm
        (["yarn.lock"], [".yarn-integrity", ".yarn-state.yml"]),                  // Yarn classic / Yarn node-modules linker
    ]
    static let bunLockfiles = ["bun.lock", "bun.lockb"]

    /// Top-level names inside node_modules that change without the packages changing.
    static var ignoredTopLevelNames: Set<String> {
        Set([".cache"] + installRecords.flatMap(\.records))
    }

    /// Files written within this window after the record still count as part of the install.
    static let tolerance: TimeInterval = 2

    /// The install record to compare against, or why node_modules can't be reinstalled exactly.
    static func installRecord(for nodeModules: URL) -> Result<URL, NodeModulesFailure> {
        let project = nodeModules.deletingLastPathComponent()
        let manager = FileManager.default
        guard manager.fileExists(atPath: project.appendingPathComponent("package.json").path) else {
            return .failure(.init(reason: "no package.json next to it"))
        }
        var sawLockfile = false
        for pair in installRecords {
            guard pair.lockfiles.contains(where: { manager.fileExists(atPath: project.appendingPathComponent($0).path) }) else { continue }
            sawLockfile = true
            if let record = pair.records.map({ nodeModules.appendingPathComponent($0) })
                .first(where: { manager.fileExists(atPath: $0.path) }) {
                return .success(record)
            }
        }
        if sawLockfile {
            return .failure(.init(reason: "no install record matching its lockfile"))
        }
        if bunLockfiles.contains(where: { manager.fileExists(atPath: project.appendingPathComponent($0).path) }) {
            return .failure(.init(reason: "Bun installs leave no install record to verify"))
        }
        return .failure(.init(reason: "no lockfile, so a reinstall may differ"))
    }

    static func evaluate(nodeModules: URL, inspection: ProjectArtifactInspection) -> NodeModulesVerdict {
        let record: URL
        switch installRecord(for: nodeModules) {
        case .failure(let failure): return .notReproducible(failure.reason)
        case .success(let url): record = url
        }
        guard inspection.isComplete else { return .unknown("couldn't check every installed file") }
        guard let recordDate = CleanupFileSystem.modificationDate(record) else {
            return .unknown("couldn't read the install record")
        }
        if let newest = inspection.newestOutsideIgnored, newest > recordDate.addingTimeInterval(tolerance) {
            return .notReproducible("packages were edited after the last install")
        }
        return .reproducible
    }
}

struct NodeModulesFailure: Error, Equatable {
    let reason: String
}
