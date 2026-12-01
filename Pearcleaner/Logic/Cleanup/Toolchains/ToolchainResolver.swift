//
//  ToolchainResolver.swift
//  AxoCleaner
//
//  Works out what each command on PATH actually runs: walks PATH in order,
//  follows symlinks, and matches the result to a known install.
//

import Darwin
import Foundation

/// Every runnable name on PATH, in PATH order.
struct ToolchainPathScan: Sendable {
    /// PATH entries without repeats, and whether each is a folder that exists.
    var entries: [(path: String, exists: Bool)] = []
    /// Command name to the places it was found, first match first.
    var found: [String: [String]] = [:]

    func has(_ command: String) -> Bool { found[command] != nil }

    static func walk(_ pathEntries: [String]) -> ToolchainPathScan {
        var scan = ToolchainPathScan()
        var seen = Set<String>()
        for entry in pathEntries where seen.insert(entry).inserted {
            let names = try? FileManager.default.contentsOfDirectory(atPath: entry)
            scan.entries.append((entry, names != nil))
            for name in (names ?? []).sorted() {
                let path = entry.hasSuffix("/") ? entry + name : entry + "/" + name
                var info = stat()
                // stat follows symlinks: a dangling one is not a command.
                guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 != 0 else { continue }
                scan.found[name, default: []].append(path)
            }
        }
        return scan
    }
}

enum ToolchainResolver {
    static func presentManagers(scan: ToolchainPathScan, home: URL) -> Set<ToolchainManager> {
        func exists(_ path: String) -> Bool { ToolchainFiles.exists(home.appendingPathComponent(path)) }
        var present = Set<ToolchainManager>()
        if scan.has("uv") { present.insert(.uv) }
        if scan.has("rustup") || exists(".cargo/bin/rustup") { present.insert(.rustup) }
        // nvm is a shell function, never a program on PATH.
        if exists(".nvm/nvm.sh") { present.insert(.nvm) }
        if scan.has("fnm") { present.insert(.fnm) }
        if scan.has("volta") || exists(".volta/bin/volta") { present.insert(.volta) }
        if scan.has("pyenv") || exists(".pyenv/bin/pyenv") { present.insert(.pyenv) }
        if exists(".sdkman/bin/sdkman-init.sh") { present.insert(.sdkman) }
        return present
    }

    /// Sets each install's reach and PATH names, and returns what every
    /// primary command resolves to.
    static func resolve(_ installs: inout [ToolchainInstall], scan: ToolchainPathScan,
                        managers: Set<ToolchainManager>, environment: ToolchainEnvironment) -> [ToolchainCommandResolution] {
        // The most specific claim wins when one install sits inside another's folder.
        let roots = Set(installs.map(\.claimRoot.path)).sorted { $0.count > $1.count }
        var idsByRoot: [String: [String]] = [:]
        for install in installs { idsByRoot[install.claimRoot.path, default: []].append(install.id) }
        func owners(of target: String) -> [String] {
            roots.first { ToolchainFiles.isWithin(target, $0) }.flatMap { idsByRoot[$0] } ?? []
        }

        var targets: [String: String] = [:]
        func target(of path: String) -> String {
            if let known = targets[path] { return known }
            let resolved = ToolchainFiles.realPath(path) ?? path
            targets[path] = resolved
            return resolved
        }

        // Names whose first match on PATH runs an install ("python3.14", "pip3").
        var namesByID: [String: [String]] = [:]
        for (name, paths) in scan.found {
            guard let first = paths.first else { continue }
            for id in owners(of: target(of: first)) { namesByID[id, default: []].append(name) }
        }

        let systemBins = Set([environment.systemBin.path, ToolchainFiles.canonical(environment.systemBin).path])
        let cargoBin = environment.home.appendingPathComponent(".cargo/bin").path
        let launcher = Launchers(installs: installs, environment: environment)

        var resolutions: [ToolchainCommandResolution] = []
        for language in ToolchainLanguage.allCases {
            for command in language.primaryCommands {
                let candidates = (scan.found[command] ?? []).map { path -> ToolchainCommandCandidate in
                    let resolved = target(of: path)
                    let folder = (path as NSString).deletingLastPathComponent
                    var ids = owners(of: resolved)
                    var note: String?
                    if ids.isEmpty, systemBins.contains(folder) {
                        ids = launcher.systemLauncher(for: language)
                        note = "macOS launcher"
                    } else if ids.isEmpty, language == .rust,
                              (resolved as NSString).lastPathComponent == "rustup" || folder == cargoBin {
                        ids = launcher.rustupDefault
                        note = "rustup proxy"
                    }
                    return ToolchainCommandCandidate(path: path, target: resolved, installIDs: ids, note: note)
                }
                let hasInstalls = installs.contains { $0.language == language }
                if !candidates.isEmpty || (hasInstalls && command == language.primaryCommands.first) {
                    resolutions.append(ToolchainCommandResolution(command: command, language: language, candidates: candidates))
                }
            }
        }

        let javaFolders = [environment.systemJavaFolder.path, environment.home.appendingPathComponent("Library/Java/JavaVirtualMachines").path]
            .map { ToolchainFiles.canonical(URL(fileURLWithPath: $0)).path }
        for index in installs.indices {
            let id = installs[index].id
            let mine = resolutions.filter { $0.language == installs[index].language }
            let active = mine.filter { $0.candidates.first?.installIDs.contains(id) == true }.map(\.command)
            let shadowed = mine.filter { $0.candidates.dropFirst().contains { $0.installIDs.contains(id) } }.map(\.command)
            // "python3.14" says more than "pip3.14": names built on the language's own command come first.
            let commands = installs[index].language.primaryCommands
            func isOwnName(_ name: String) -> Bool { commands.contains { name.hasPrefix($0) } }
            let names = (namesByID[id] ?? []).sorted { (isOwnName($0) ? 0 : 1, $0.count, $0) < (isOwnName($1) ? 0 : 1, $1.count, $1) }
            installs[index].pathNames = Array(names.prefix(8))

            if !active.isEmpty {
                installs[index].reach = .active(commands: active)
            } else if !shadowed.isEmpty {
                installs[index].reach = .shadowed(commands: shadowed)
            } else if let name = names.first {
                installs[index].reach = .available(via: name)
            } else if case .manager(let manager) = installs[index].source, managers.contains(manager) {
                installs[index].reach = .available(via: manager.title)
            } else if installs[index].language == .java, javaFolders.contains(where: { ToolchainFiles.isWithin(id, $0) }) {
                // macOS finds every JDK in these folders on request.
                installs[index].reach = .available(via: "java_home")
            } else {
                installs[index].reach = .offPath
            }
        }
        return resolutions
    }

    /// Which install a pass-through program hands over to.
    private struct Launchers {
        let installs: [ToolchainInstall]
        let environment: ToolchainEnvironment

        func systemLauncher(for language: ToolchainLanguage) -> [String] {
            switch language {
            case .python:
                // /usr/bin/python3 runs the Python of the selected developer folder.
                guard let selected = environment.selectedDeveloperFolder.map({ ToolchainFiles.canonical($0).path }) else { return [] }
                return installs.filter { install in
                    if case .system = install.source { return install.language == .python && ToolchainFiles.isWithin(install.id, selected) }
                    return false
                }.map(\.id)
            case .java:
                // /usr/bin/java runs JAVA_HOME when set, else the newest registered JDK.
                let jdks = installs.filter { $0.language == .java }
                if let javaHome = environment.javaHome.flatMap({ ToolchainFiles.realPath($0) }),
                   let chosen = jdks.first(where: { ToolchainFiles.isWithin(javaHome, $0.id) }) {
                    return [chosen.id]
                }
                let registered = [environment.systemJavaFolder, environment.home.appendingPathComponent("Library/Java/JavaVirtualMachines")]
                    .map { ToolchainFiles.canonical($0).path }
                let newest = jdks.filter { jdk in registered.contains { ToolchainFiles.isWithin(jdk.id, $0) } }
                    .max { ToolchainVersions.isOrdered($0.versionComponents, before: $1.versionComponents) }
                return newest.map { [$0.id] } ?? []
            default:
                return []
            }
        }

        var rustupDefault: [String] {
            guard let name = ToolchainDiscovery.rustupDefaultToolchain(home: environment.home) else { return [] }
            return installs.filter { install in
                install.source == .manager(.rustup) && install.location.lastPathComponent == name
            }.map(\.id)
        }
    }
}
