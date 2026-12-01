//
//  ToolchainModels.swift
//  AxoCleaner
//
//  What the Toolchains page knows about a language install: where it is,
//  who put it there, whether a command on PATH reaches it, and what uses it.
//  Every language reports into these same types.
//

import Foundation

enum ToolchainLanguage: String, CaseIterable, Sendable {
    case dotnet, python, node, rust, java

    var title: String {
        switch self {
        case .dotnet: return ".NET"
        case .python: return "Python"
        case .node: return "Node.js"
        case .rust: return "Rust"
        case .java: return "Java"
        }
    }

    /// The commands whose first match on PATH decides which install is the active one.
    var primaryCommands: [String] {
        switch self {
        case .dotnet: return ["dotnet"]
        case .python: return ["python3", "python"]
        case .node: return ["node"]
        case .rust: return ["rustc", "cargo"]
        case .java: return ["java"]
        }
    }
}

enum ToolchainComponent: String, Sendable {
    case sdk = "SDK"
    case runtime = "Runtime"
    case aspNetRuntime = "ASP.NET Core Runtime"
    case interpreter = "Interpreter"
    case pypy = "PyPy"
    case toolchain = "Toolchain"
    case jdk = "JDK"
}

enum ToolchainManager: String, CaseIterable, Sendable {
    case uv, rustup, nvm, fnm, volta, pyenv, sdkman

    var title: String {
        switch self {
        case .sdkman: return "SDKMAN"
        case .volta: return "Volta"
        default: return rawValue
        }
    }
}

/// Who created an install.
enum ToolchainSource: Hashable, Sendable {
    case homebrew(formula: String)
    /// A vendor's installer package, named for the vendor ("Microsoft installer").
    case installer(String)
    case manager(ToolchainManager)
    /// Shipped by Apple with Xcode or the Command Line Tools.
    case system(String)
    /// Downloaded by an editor extension for its own use.
    case editor(String)
    /// Placed in the home folder by an install script.
    case script(String)

    var label: String {
        switch self {
        case .homebrew(let formula): return "Homebrew (\(formula))"
        case .installer(let name), .system(let name), .editor(let name), .script(let name): return name
        case .manager(let manager): return manager.title
        }
    }

    var kind: String {
        switch self {
        case .homebrew: return "homebrew"
        case .installer: return "installer"
        case .manager: return "manager"
        case .system: return "system"
        case .editor: return "editor"
        case .script: return "script"
        }
    }
}

/// Whether typing a command reaches an install.
enum ToolchainReach: Equatable, Sendable {
    /// First on PATH for these commands.
    case active(commands: [String])
    /// On PATH for these commands, but another install comes first.
    case shadowed(commands: [String])
    /// Not what a plain command runs, but reachable another way: a versioned
    /// name such as `python3.14`, or through its manager.
    case available(via: String)
    case offPath
    /// The user's PATH couldn't be read, so nothing is claimed.
    case unknown

    var label: String {
        switch self {
        case .active: return "Active"
        case .shadowed: return "Shadowed"
        case .available(let via): return "Via \(via)"
        case .offPath: return "Not on PATH"
        case .unknown: return "PATH unknown"
        }
    }

    var kind: String {
        switch self {
        case .active: return "active"
        case .shadowed: return "shadowed"
        case .available: return "available"
        case .offPath: return "off_path"
        case .unknown: return "unknown"
        }
    }

    var commands: [String] {
        switch self {
        case .active(let commands), .shadowed(let commands): return commands
        case .available, .offPath, .unknown: return []
        }
    }
}

enum ToolchainUser: Hashable, Sendable {
    /// A Homebrew formula that depends on this one.
    case formula(String)
    /// A project whose version file selects this install.
    case project(pinFile: URL)
    case virtualenv(URL)
    /// A command-line tool installed into its own environment (uv tool, pipx).
    case tool(name: String, kind: String)

    var label: String {
        switch self {
        case .formula(let name): return "\(name) (Homebrew)"
        case .project(let file): return ToolchainFiles.abbreviate(file.deletingLastPathComponent().path)
        case .virtualenv(let url): return ToolchainFiles.abbreviate(url.path)
        case .tool(let name, let kind): return "\(name) (\(kind))"
        }
    }

    var kind: String {
        switch self {
        case .formula: return "formula"
        case .project: return "project"
        case .virtualenv: return "virtualenv"
        case .tool: return "tool"
        }
    }

    var path: String? {
        switch self {
        case .project(let file): return file.path
        case .virtualenv(let url): return url.path
        case .formula, .tool: return nil
        }
    }
}

struct ToolchainInstall: Identifiable, Sendable {
    var id: String { location.path }
    let language: ToolchainLanguage
    let component: ToolchainComponent
    let version: String
    /// The folder holding just this version: what its size is measured on.
    let location: URL
    /// A command that resolves to somewhere inside this folder belongs to this
    /// install. Several installs share one when a single `dotnet` serves many
    /// SDKs and runtimes.
    let claimRoot: URL
    let source: ToolchainSource
    /// Homebrew only: asked for by name, or pulled in as a dependency.
    var installedOnRequest: Bool?
    /// Homebrew only: false for an older version left beside the current one.
    var isCurrentKeg = true
    var installedAt: Date?
    var size: Int64?
    var reach: ToolchainReach = .offPath
    /// Command names on PATH that run this install.
    var pathNames: [String] = []
    var users: [ToolchainUser] = []

    var versionComponents: [Int] { ToolchainVersions.components(version) }

    /// What a project pins: an SDK, interpreter, toolchain or JDK. The shared
    /// .NET runtimes are not picked by name.
    var isSelectable: Bool { component != .aspNetRuntime && !(language == .dotnet && component == .runtime) }

    var title: String {
        switch component {
        case .interpreter, .toolchain, .jdk: return "\(language.title) \(version)"
        case .runtime where language == .node: return "\(language.title) \(version)"
        default: return "\(component.rawValue) \(version)"
        }
    }
}

/// One place a command name was found on PATH.
struct ToolchainCommandCandidate: Equatable, Sendable {
    let path: String
    /// Where the path leads once symlinks are followed.
    let target: String
    /// The installs this candidate runs. Empty when it isn't a known install.
    let installIDs: [String]
    /// "macOS launcher", "rustup proxy": why the target is not inside the install.
    let note: String?
}

struct ToolchainCommandResolution: Sendable {
    let command: String
    let language: ToolchainLanguage
    /// In PATH order: the first one is what runs.
    let candidates: [ToolchainCommandCandidate]
}

/// A cache or package store that belongs to a language's tools.
struct ToolchainStore: Identifiable, Sendable {
    var id: String { url.path }
    let language: ToolchainLanguage
    let name: String
    let url: URL
    /// Any one of these on PATH means the store has a tool to use it.
    /// Empty when the tool can't be judged from PATH.
    let commands: [String]
    /// Nil when it couldn't be judged.
    var toolFound: Bool?
    var size: Int64?
}

enum ToolchainFindingSeverity: String, Comparable, Sendable {
    case problem, cleanup, note

    private var rank: Int {
        switch self {
        case .problem: return 0
        case .cleanup: return 1
        case .note: return 2
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

enum ToolchainFindingKind: String, Sendable {
    case shadowedInstall = "shadowed_install"
    case orphanedToolchain = "orphaned_toolchain"
    case supersededVersion = "superseded_version"
    case brokenVirtualenv = "broken_virtualenv"
    case unmetPin = "unmet_pin"
    case hiddenPin = "hidden_pin"
    case deadPathEntry = "dead_path_entry"
    case orphanedStore = "orphaned_store"
    case duplicateVersion = "duplicate_version"
}

struct ToolchainFinding: Identifiable, Sendable {
    var id: String { "\(kind.rawValue):\(paths.first ?? title)" }
    let kind: ToolchainFindingKind
    let severity: ToolchainFindingSeverity
    let language: ToolchainLanguage?
    let title: String
    let detail: String
    let paths: [String]
    /// A command the user can run themselves. Never run by the app.
    var command: String?
    /// Space the affected items take, when measured.
    var size: Int64?
}

struct ToolchainReport: Sendable {
    var installs: [ToolchainInstall] = []
    var resolutions: [ToolchainCommandResolution] = []
    var stores: [ToolchainStore] = []
    var findings: [ToolchainFinding] = []
    /// Whether the installs, PATH and sizes were all read.
    var status: CleanupScanStatus = .complete
    /// Whether everything that could use an install was looked at. When this
    /// is partial, an install with no listed users has unknown users, not none.
    var usersStatus: CleanupScanStatus = .complete
    var pathEntries: [String] = []
    var scanFolders: [URL] = []
    var skippedFolders: [(path: String, reason: String)] = []

    func installs(for language: ToolchainLanguage) -> [ToolchainInstall] {
        installs.filter { $0.language == language }
    }
}

// MARK: - Versions

enum ToolchainVersions {
    /// The leading dotted numbers of a version: "v20.11.0" is [20, 11, 0],
    /// "26.13.1_4" is [26, 13, 1], "10.0.0-preview.2" is [10, 0, 0], "stable" is [].
    static func components(_ text: String) -> [Int] {
        var rest = Substring(text.trimmingCharacters(in: .whitespaces))
        if rest.first == "v" || rest.first == "V" { rest = rest.dropFirst() }
        var numbers: [Int] = []
        var digits = ""
        for character in rest {
            if character.isASCII, character.isNumber {
                digits.append(character)
            } else if character == ".", !digits.isEmpty {
                numbers.append(Int(digits) ?? 0)
                digits = ""
            } else {
                break
            }
        }
        if !digits.isEmpty { numbers.append(Int(digits) ?? 0) }
        return numbers
    }

    /// Orders by number, treating missing trailing parts as zero.
    static func isOrdered(_ lhs: [Int], before rhs: [Int]) -> Bool {
        for index in 0..<max(lhs.count, rhs.count) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    /// Whether `version` starts with every number in `prefix` ("3.12.4" has prefix "3.12").
    static func has(_ version: [Int], prefix: [Int]) -> Bool {
        !prefix.isEmpty && version.count >= prefix.count && Array(version.prefix(prefix.count)) == prefix
    }

    /// A Homebrew keg folder name without its rebuild suffix: "26.13.1_4" is "26.13.1".
    static func withoutRevision(_ version: String) -> String {
        guard let underscore = version.lastIndex(of: "_"),
              version[version.index(after: underscore)...].allSatisfy(\.isNumber) else { return version }
        return String(version[..<underscore])
    }
}

// MARK: - File helpers

enum ToolchainFiles {
    /// The path with every symlink followed, or nil when it doesn't lead anywhere.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func canonical(_ url: URL) -> URL {
        realPath(url.path).map { URL(fileURLWithPath: $0) } ?? url.standardizedFileURL
    }

    static func isWithin(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// The real folders directly inside `url`, by name. Symlinks are left out:
    /// managers use them as aliases for a folder that is listed anyway.
    /// Nil when the folder exists but can't be read.
    static func folders(in url: URL) -> [URL]? {
        guard isDirectory(url) else { return [] }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return nil }
        return names.sorted().map { url.appendingPathComponent($0) }.filter { child in
            !CleanupFileSystem.isSymlink(child) && isDirectory(child)
        }
    }

    static func creationDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
    }

    static func abbreviate(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return isWithin(path, home) ? "~" + path.dropFirst(home.count) : path
    }

    /// Small text files only: version files and configuration, never anything
    /// that would be downloaded from cloud storage to be read.
    static func text(_ url: URL, limit: Int = 256 * 1024) -> String? {
        guard !CleanupFileSystem.isDataless(url),
              let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= limit,
              let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
