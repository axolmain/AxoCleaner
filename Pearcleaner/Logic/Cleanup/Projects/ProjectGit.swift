//
//  ProjectGit.swift
//  AxoCleaner
//
//  Asks git whether build-folder candidates are ignored and untracked.
//  Inside a repository that is the main proof a folder is generated output.
//

import Foundation

enum ProjectGitVerdict: Equatable, Sendable {
    /// Ignored by the repository's rules and nothing below it is tracked.
    case ignoredUntracked
    /// Git tracks files inside it, so it holds committed content.
    case tracked
    /// The repository doesn't ignore it.
    case notIgnored
    case unknown(String)
}

enum ProjectGit {
    // MARK: Locating git

    /// A git that can run without side effects. Apple's /usr/bin/git is only a
    /// shim that opens the Command Line Tools installer when the tools are missing,
    /// so it's used only after `xcode-select -p` confirms a developer directory.
    static let executable: URL? = {
        let manager = FileManager.default
        for candidate in ["/opt/homebrew/bin/git", "/usr/local/bin/git"] where manager.isExecutableFile(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }
        guard manager.isExecutableFile(atPath: "/usr/bin/git"),
              let output = try? run(URL(fileURLWithPath: "/usr/bin/xcode-select"), ["-p"], timeout: 5),
              output.status == 0 else { return nil }
        let developerDirectory = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        var isDirectory: ObjCBool = false
        guard !developerDirectory.isEmpty,
              manager.fileExists(atPath: developerDirectory, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: "/usr/bin/git")
    }()

    // MARK: Repository discovery

    /// Nearest folder at or above `start` holding a `.git` directory or file
    /// (worktrees and submodules use a file). Never looks above `limit`.
    static func repositoryRoot(containing start: URL, limit: URL?) -> URL? {
        var current = start
        let limitPath = limit?.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        while true {
            if FileManager.default.fileExists(atPath: current.appendingPathComponent(".git").path) {
                return current
            }
            if current.path == limitPath || current.path == home || current.path == "/" { return nil }
            current = current.deletingLastPathComponent()
        }
    }

    // MARK: Evaluation

    static func evaluate(repository: URL, candidates: [URL], timeout: TimeInterval = 20) -> [URL: ProjectGitVerdict] {
        guard !candidates.isEmpty else { return [:] }
        guard let git = executable else {
            return Dictionary(uniqueKeysWithValues: candidates.map { ($0, .unknown("git isn't available")) })
        }
        let root = repository.path
        var relative: [URL: String] = [:]
        for candidate in candidates {
            let path = candidate.path
            guard path.hasPrefix(root + "/") else { continue }
            relative[candidate] = String(path.dropFirst(root.count + 1))
        }
        var verdicts: [URL: ProjectGitVerdict] = [:]
        for candidate in candidates where relative[candidate] == nil {
            verdicts[candidate] = .unknown("not inside its repository")
        }
        let ordered = candidates.filter { relative[$0] != nil }
        guard !ordered.isEmpty else { return verdicts }

        let base = ["-C", root, "-c", "core.fsmonitor=false", "-c", "core.quotepath=off"]

        // Which candidates the repository ignores. Exit 1 just means "none".
        let input = Data(ordered.map { relative[$0]! + "\0" }.joined().utf8)
        guard let ignoredRun = try? run(git, base + ["check-ignore", "--stdin", "-z"], stdin: input, timeout: timeout),
              ignoredRun.status == 0 || ignoredRun.status == 1 else {
            for candidate in ordered { verdicts[candidate] = .unknown("git couldn't read the ignore rules") }
            return verdicts
        }
        let ignored = Set(splitNul(ignoredRun.stdout))

        // Anything tracked under each candidate. Paths are matched literally and
        // case-insensitively: the index can keep an older spelling after a
        // case-only rename on a case-insensitive volume.
        let pathspecs = ordered.map { ":(literal,icase)" + relative[$0]! }
        guard let trackedRun = try? run(git, base + ["ls-files", "-z", "--cached", "--"] + pathspecs, timeout: timeout),
              trackedRun.status == 0 else {
            for candidate in ordered { verdicts[candidate] = .unknown("git couldn't list tracked files") }
            return verdicts
        }
        let tracked = splitNul(trackedRun.stdout).map { $0.lowercased() }

        for candidate in ordered {
            let path = relative[candidate]!
            let lowered = path.lowercased()
            if tracked.contains(where: { $0 == lowered || $0.hasPrefix(lowered + "/") }) {
                verdicts[candidate] = .tracked
            } else if ignored.contains(path) {
                verdicts[candidate] = .ignoredUntracked
            } else {
                verdicts[candidate] = .notIgnored
            }
        }
        return verdicts
    }

    private static func splitNul(_ data: Data) -> [String] {
        data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: Process runner

    struct Output {
        let status: Int32
        let stdout: Data
    }

    enum RunError: Error { case timedOut, launchFailed }

    /// Runs a fixed executable with a minimal environment, so user git config
    /// hooks, pagers and environment overrides can't change the answer.
    static func run(_ executable: URL, _ arguments: [String], stdin: Data? = nil, timeout: TimeInterval) throws -> Output {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        process.environment = [
            "HOME": home,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_TERMINAL_PROMPT": "0",
            "LC_ALL": "C",
        ]
        let outputFile = FileManager.default.temporaryDirectory.appendingPathComponent("axo-git-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: outputFile.path, contents: nil, attributes: [.posixPermissions: 0o600])
        defer { try? FileManager.default.removeItem(at: outputFile) }
        let outputHandle = try FileHandle(forWritingTo: outputFile)
        defer { try? outputHandle.close() }
        process.standardOutput = outputHandle
        process.standardError = FileHandle.nullDevice
        let inputPipe = Pipe()
        process.standardInput = stdin == nil ? FileHandle.nullDevice : inputPipe

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { throw RunError.launchFailed }
        if let stdin {
            DispatchQueue.global(qos: .utility).async {
                try? inputPipe.fileHandleForWriting.write(contentsOf: stdin)
                try? inputPipe.fileHandleForWriting.close()
            }
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = finished.wait(timeout: .now() + 2)
            throw RunError.timedOut
        }
        let data = (try? Data(contentsOf: outputFile)) ?? Data()
        return Output(status: process.terminationStatus, stdout: data)
    }
}
