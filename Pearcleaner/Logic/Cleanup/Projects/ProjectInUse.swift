//
//  ProjectInUse.swift
//  AxoCleaner
//
//  Finds build folders something still depends on: running processes (open
//  files, working directory, executable) and the user's LaunchAgents.
//

import Darwin
import Foundation

// MARK: - Running processes

struct ProcessPathSnapshot: Sendable {
    struct Entry: Sendable, Equatable {
        let pid: pid_t
        let name: String
        let workingDirectory: String?
        /// Executable plus every open file or directory.
        let paths: [String]
    }

    let entries: [Entry]

    /// One snapshot of the current user's processes, read natively through
    /// libproc. Processes we're not allowed to inspect are skipped quietly.
    static func capture() -> ProcessPathSnapshot {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return ProcessPathSnapshot(entries: []) }
        var pids = [pid_t](repeating: 0, count: Int(count) + 256)
        let actual = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard actual > 0 else { return ProcessPathSnapshot(entries: []) }
        let ownPid = getpid()
        var entries: [Entry] = []
        for pid in pids.prefix(Int(actual)) where pid > 0 && pid != ownPid {
            guard let entry = inspect(pid) else { continue }
            entries.append(entry)
        }
        return ProcessPathSnapshot(entries: entries)
    }

    private static func inspect(_ pid: pid_t) -> Entry? {
        var vnodeInfo = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnodeInfo, size) == size else { return nil }
        let cwd = withUnsafeBytes(of: &vnodeInfo.pvi_cdir.vip_path) { pathString($0) }

        var nameBuffer = [CChar](repeating: 0, count: 256)
        let nameLength = proc_name(pid, &nameBuffer, UInt32(nameBuffer.count))
        var name = nameLength > 0 ? String(cString: nameBuffer) : ""

        var paths: [String] = []
        var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0 {
            let executable = String(cString: pathBuffer)
            paths.append(executable)
            if name.isEmpty { name = (executable as NSString).lastPathComponent }
        }

        let bufferSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        if bufferSize > 0 {
            let fdCount = Int(bufferSize) / MemoryLayout<proc_fdinfo>.stride
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: fdCount + 16)
            let used = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
            let usedCount = max(0, Int(used) / MemoryLayout<proc_fdinfo>.stride)
            for fd in fds.prefix(usedCount) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var info = vnode_fdinfowithpath()
                let infoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, infoSize) == infoSize else { continue }
                if let path = withUnsafeBytes(of: &info.pvip.vip_path, { pathString($0) }) {
                    paths.append(path)
                }
            }
        }
        return Entry(pid: pid, name: name, workingDirectory: cwd, paths: paths)
    }

    private static func pathString(_ bytes: UnsafeRawBufferPointer) -> String? {
        guard let base = bytes.baseAddress, bytes.count > 0, bytes[0] != 0 else { return nil }
        let length = bytes.firstIndex(of: 0) ?? bytes.count
        let string = String(decoding: UnsafeRawBufferPointer(start: base, count: length), as: UTF8.self)
        return string.isEmpty ? nil : string
    }

    /// A process with a file open, its executable, or its working directory inside `folder`.
    func user(of folder: URL) -> Entry? {
        let prefix = folder.path
        return entries.first { entry in
            ([entry.workingDirectory].compactMap { $0 } + entry.paths).contains { ProjectPaths.isWithin($0, prefix) }
        }
    }

    /// A process whose working directory is inside `project`, so its runtime folders are in use.
    func runningIn(project: URL) -> Entry? {
        let prefix = project.path
        return entries.first { entry in
            guard let cwd = entry.workingDirectory else { return false }
            return ProjectPaths.isWithin(cwd, prefix)
        }
    }
}

// MARK: - LaunchAgents

struct LaunchAgentPathIndex: Sendable {
    struct Agent: Sendable, Equatable {
        let label: String
        let paths: [String]
    }

    let agents: [Agent]

    static func load(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents")) -> LaunchAgentPathIndex {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return LaunchAgentPathIndex(agents: [])
        }
        let agents = files.filter { $0.pathExtension == "plist" }.sorted { $0.path < $1.path }.compactMap(parse)
        return LaunchAgentPathIndex(agents: agents)
    }

    /// Every absolute path a LaunchAgent plist mentions. Malformed plists are skipped.
    static func parse(_ plist: URL) -> Agent? {
        guard let data = try? Data(contentsOf: plist),
              let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        let label = root["Label"] as? String ?? plist.deletingPathExtension().lastPathComponent
        var paths: [String] = []
        collect(root, into: &paths)
        return Agent(label: label, paths: paths)
    }

    private static func collect(_ value: Any, into paths: inout [String]) {
        switch value {
        case let string as String:
            for candidate in pathCandidates(in: string) { paths.append(candidate) }
        case let array as [Any]:
            for element in array { collect(element, into: &paths) }
        case let dictionary as [String: Any]:
            for key in dictionary.keys.sorted() { collect(dictionary[key]!, into: &paths) }
        default:
            break
        }
    }

    /// Paths inside a plist string: the whole string, the part after `=` in
    /// `--flag=/path`, and each `:`-separated entry of PATH-style values.
    static func pathCandidates(in string: String) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var pieces = [string]
        if let equals = string.firstIndex(of: "=") { pieces.append(String(string[string.index(after: equals)...])) }
        pieces += pieces.flatMap { $0.split(separator: ":").map(String.init) }
        return pieces.compactMap { piece in
            let trimmed = piece.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("~/") { return home + String(trimmed.dropFirst()) }
            guard trimmed.hasPrefix("/") else { return nil }
            return trimmed.count > 1 && trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        }.reduce(into: [String]()) { result, path in if !result.contains(path) { result.append(path) } }
    }

    /// Only paths inside the scanned folders matter; everything else (system
    /// tools, `/usr/bin`, the home folder) would match far too broadly.
    func restricted(to scanFolders: [URL]) -> LaunchAgentPathIndex {
        let roots = scanFolders.map { $0.path }
        return LaunchAgentPathIndex(agents: agents.compactMap { agent in
            let kept = agent.paths.filter { path in roots.contains { ProjectPaths.isWithin(path, $0) && path != $0 } }
            return kept.isEmpty ? nil : Agent(label: agent.label, paths: kept)
        })
    }

    /// An agent naming a path inside `folder`.
    func agent(referencing folder: URL) -> Agent? {
        let prefix = folder.path
        return agents.first { $0.paths.contains { ProjectPaths.isWithin($0, prefix) } }
    }

    /// An agent naming `project` or anything inside it, so the project's runtime folders are needed.
    func agent(usingProject project: URL) -> Agent? {
        agent(referencing: project)
    }
}

enum ProjectPaths {
    /// `path` equals `folder` or lies inside it.
    static func isWithin(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }
}
