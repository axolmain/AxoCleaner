//
//  ToolchainProjects.swift
//  AxoCleaner
//
//  Finds what uses an install: projects whose version file asks for one, and
//  Python virtual environments built on one.
//

import Foundation

// MARK: - Version files

enum ToolchainPinRequirement: Equatable, Sendable {
    /// `global.json`: an SDK version and how far `dotnet` may roll forward from it.
    case dotnetSDK(version: String, rollForward: String)
    /// A version, or the start of one: "3.12" accepts any 3.12.x.
    case version(prefix: [Int], pypy: Bool)
    case rustChannel(String)
    /// A name that only its manager can turn into a version ("lts/*", "system").
    case unresolved(String)
}

struct ToolchainPin: Sendable {
    let file: URL
    let language: ToolchainLanguage
    let requirement: ToolchainPinRequirement

    var project: URL { file.deletingLastPathComponent() }

    /// What the project asks for, in words: ".NET SDK 9.0.100".
    var summary: String {
        switch requirement {
        case .dotnetSDK(let version, _): return ".NET SDK \(version)"
        case .version(let prefix, let pypy):
            return "\(pypy ? "PyPy" : language.title) \(prefix.map(String.init).joined(separator: "."))"
        case .rustChannel(let channel): return "Rust \(channel)"
        case .unresolved(let name): return "\(language.title) \(name)"
        }
    }
}

struct ToolchainVirtualenv: Sendable {
    let url: URL
    /// The folder holding the Python it was built on, from `pyvenv.cfg`.
    let pythonHome: String?
    let pythonHomeExists: Bool
    /// Set for a command-line tool installed into its own environment.
    let tool: (name: String, kind: String)?
}

enum ToolchainPinFiles {
    static let languages: [String: ToolchainLanguage] = [
        "global.json": .dotnet,
        ".python-version": .python,
        ".nvmrc": .node, ".node-version": .node,
        "rust-toolchain.toml": .rust, "rust-toolchain": .rust,
        ".java-version": .java,
    ]

    /// Nil when the file doesn't ask for a version at all.
    static func requirement(fileName: String, text: String) -> ToolchainPinRequirement? {
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") } ?? ""
        switch fileName {
        case "global.json":
            guard let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any],
                  let sdk = object["sdk"] as? [String: Any], let version = sdk["version"] as? String else { return nil }
            // With a version and no policy, `dotnet` uses "patch".
            return .dotnetSDK(version: version, rollForward: (sdk["rollForward"] as? String) ?? "patch")
        case ".python-version":
            guard !line.isEmpty else { return nil }
            let numbers = firstVersion(in: line)
            return numbers.isEmpty ? .unresolved(line) : .version(prefix: numbers, pypy: line.lowercased().contains("pypy"))
        case ".nvmrc", ".node-version":
            guard !line.isEmpty else { return nil }
            let numbers = ToolchainVersions.components(line)
            return numbers.isEmpty ? .unresolved(line) : .version(prefix: numbers, pypy: false)
        case "rust-toolchain.toml", "rust-toolchain":
            // The older file holds either the same table or just the channel.
            if let channel = ToolchainDiscovery.tomlString("channel", in: text) { return .rustChannel(channel) }
            guard fileName == "rust-toolchain", !line.isEmpty, !line.contains("="), !line.hasPrefix("[") else { return nil }
            return .rustChannel(line)
        case ".java-version":
            guard !line.isEmpty else { return nil }
            var numbers = firstVersion(in: line)
            // "1.8" is the old way of writing Java 8.
            if numbers.count >= 2, numbers[0] == 1 { numbers.removeFirst() }
            return numbers.isEmpty ? .unresolved(line) : .version(prefix: numbers, pypy: false)
        default:
            return nil
        }
    }

    /// The first dotted number in a line: "pypy3.10-7.3.16" gives [3, 10].
    private static func firstVersion(in line: String) -> [Int] {
        guard let start = line.firstIndex(where: { $0.isASCII && $0.isNumber }) else { return [] }
        return ToolchainVersions.components(String(line[start...]))
    }
}

// MARK: - Matching version files to installs

enum ToolchainPins {
    struct Evaluation: Sendable {
        let pin: ToolchainPin
        /// The install the project would get.
        let selected: String?
        /// .NET only: an SDK satisfies the project, but only in a copy of
        /// .NET that the `dotnet` on PATH doesn't look in.
        let hiddenFromActive: Bool
    }

    static func evaluate(_ pin: ToolchainPin, installs: [ToolchainInstall]) -> Evaluation {
        let pool = installs.filter { $0.language == pin.language && $0.isSelectable }
        func newest(_ matches: [ToolchainInstall]) -> String? {
            matches.max { ToolchainVersions.isOrdered($0.versionComponents, before: $1.versionComponents) }?.id
        }
        switch pin.requirement {
        case .unresolved:
            return Evaluation(pin: pin, selected: nil, hiddenFromActive: false)

        case .version(let prefix, let pypy):
            let matches = pool.filter { ($0.component == .pypy) == pypy && ToolchainVersions.has($0.versionComponents, prefix: prefix) }
            return Evaluation(pin: pin, selected: newest(matches), hiddenFromActive: false)

        case .rustChannel(let channel):
            let numbers = ToolchainVersions.components(channel)
            let managed = pool.filter { $0.source == .manager(.rustup) && ($0.version == channel || $0.version.hasPrefix(channel + "-")) }
            // Without rustup the file is ignored and whatever `rustc` is installed builds the project.
            let other = pool.filter { install in
                install.source != .manager(.rustup)
                    && (channel == "stable" || ToolchainVersions.has(install.versionComponents, prefix: numbers))
            }
            return Evaluation(pin: pin, selected: managed.first?.id ?? newest(other), hiddenFromActive: false)

        case .dotnetSDK(let version, let rollForward):
            // Each copy of .NET only sees the SDKs in its own folder.
            let sdks = pool.filter { $0.component == .sdk }
            let byRoot = Dictionary(grouping: sdks, by: \.claimRoot.path)
            func selection(in root: String) -> String? {
                let candidates = byRoot[root] ?? []
                return selectSDK(requested: version, rollForward: rollForward, from: candidates.map(\.version))
                    .flatMap { chosen in candidates.first { $0.version == chosen }?.id }
            }
            let activeRoot = sdks.first { if case .active = $0.reach { return true } else { return false } }?.claimRoot.path
            if let activeRoot, let chosen = selection(in: activeRoot) {
                return Evaluation(pin: pin, selected: chosen, hiddenFromActive: false)
            }
            let elsewhere = byRoot.keys.sorted().filter { $0 != activeRoot }.compactMap(selection).first
            return Evaluation(pin: pin, selected: elsewhere, hiddenFromActive: activeRoot != nil && elsewhere != nil)
        }
    }

    /// The SDK `dotnet` picks for a `global.json`, following its documented
    /// roll-forward policies. An SDK version reads major.minor.BPP: B is the
    /// feature band and PP the patch.
    static func selectSDK(requested: String, rollForward: String, from installed: [String]) -> String? {
        struct SDK { let key: [Int]; let patch: Int; let text: String }
        func parse(_ text: String) -> SDK? {
            let numbers = ToolchainVersions.components(text)
            guard numbers.count == 3 else { return nil }
            return SDK(key: [numbers[0], numbers[1], numbers[2] / 100], patch: numbers[2] % 100, text: text)
        }
        let policy = rollForward.lowercased()
        if policy == "disable" { return installed.first { $0 == requested } }
        guard let wanted = parse(requested) else { return nil }
        if policy == "patch", installed.contains(requested) { return requested }

        // How much of major.minor.band has to stay the same.
        let fixed: Int
        switch policy {
        case "feature", "latestfeature": fixed = 2
        case "minor", "latestminor": fixed = 1
        case "major", "latestmajor": fixed = 0
        default: fixed = 3
        }
        func isAtLeast(_ sdk: SDK) -> Bool {
            sdk.key == wanted.key ? sdk.patch >= wanted.patch : ToolchainVersions.isOrdered(wanted.key, before: sdk.key)
        }
        func isNewer(_ lhs: SDK, than rhs: SDK) -> Bool {
            lhs.key == rhs.key ? lhs.patch > rhs.patch : ToolchainVersions.isOrdered(rhs.key, before: lhs.key)
        }
        let eligible = installed.compactMap(parse).filter { Array($0.key.prefix(fixed)) == Array(wanted.key.prefix(fixed)) && isAtLeast($0) }
        guard !eligible.isEmpty else { return nil }
        if policy.hasPrefix("latest") {
            return eligible.max { isNewer($1, than: $0) }?.text
        }
        // The plain policies stay as close to the request as they can: the
        // lowest band that qualifies, and the newest patch within it.
        guard let closest = eligible.map(\.key).min(by: { ToolchainVersions.isOrdered($0, before: $1) }) else { return nil }
        return eligible.filter { $0.key == closest }.max { $0.patch < $1.patch }?.text
    }
}

// MARK: - Scanning project folders

struct ToolchainProjectScan: Sendable {
    var pins: [ToolchainPin] = []
    var virtualenvs: [ToolchainVirtualenv] = []
    var scanned: [URL] = []
    var skipped: [(path: String, reason: String)] = []
    /// Folders that couldn't be read or weren't finished in time.
    var incomplete: [String] = []
}

enum ToolchainProjectScanner {
    /// Never walked into: dependency and build output, and app or library trees.
    static let skippedFolderNames: Set<String> = [
        "node_modules", "bower_components", "target", "obj", "Pods", "DerivedData", "site-packages", "__pycache__",
        "Library", "Applications",
    ]

    /// Where tools keep one virtual environment per installed command.
    static let toolFolders: [(path: String, kind: String?)] = [
        (".local/share/uv/tools", "uv tool"), (".local/pipx/venvs", "pipx"), (".local/share/pipx/venvs", "pipx"),
        (".virtualenvs", nil),
    ]

    static func scan(folders: [String], home: URL, maxDepth: Int = 5, deadline: CleanupDeadline) -> ToolchainProjectScan {
        var result = ToolchainProjectScan()
        var seenFiles = Set<String>()

        for folder in folders {
            let expanded = folder == "~" ? home.path : folder.hasPrefix("~/") ? home.path + String(folder.dropFirst(1)) : folder
            let url = ToolchainFiles.canonical(URL(fileURLWithPath: expanded))
            guard ToolchainFiles.isDirectory(url) else {
                result.skipped.append((folder, "doesn't exist"))
                continue
            }
            result.scanned.append(url)
            var pending: [(url: URL, depth: Int)] = [(url, 0)]
            while let (current, depth) = pending.popLast() {
                if deadline.isExpired {
                    result.incomplete.append("\(ToolchainFiles.abbreviate(url.path)) took too long to scan")
                    break
                }
                let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
                guard let children = try? FileManager.default.contentsOfDirectory(at: current, includingPropertiesForKeys: keys) else {
                    result.incomplete.append("Couldn't read \(ToolchainFiles.abbreviate(current.path))")
                    continue
                }
                if children.contains(where: { $0.lastPathComponent == "pyvenv.cfg" }) {
                    result.virtualenvs.append(virtualenv(at: current, tool: nil))
                    continue
                }
                for child in children {
                    let name = child.lastPathComponent
                    let values = try? child.resourceValues(forKeys: Set(keys))
                    if values?.isDirectory != true {
                        if let language = ToolchainPinFiles.languages[name], seenFiles.insert(child.path).inserted,
                           let text = ToolchainFiles.text(child),
                           let requirement = ToolchainPinFiles.requirement(fileName: name, text: text) {
                            result.pins.append(ToolchainPin(file: child, language: language, requirement: requirement))
                        }
                        continue
                    }
                    guard values?.isSymbolicLink != true, !skippedFolderNames.contains(name) else { continue }
                    if name.hasPrefix(".") {
                        // Hidden folders are only looked at for a virtual environment (".venv").
                        if ToolchainFiles.exists(child.appendingPathComponent("pyvenv.cfg")) {
                            result.virtualenvs.append(virtualenv(at: child, tool: nil))
                        }
                    } else if depth < maxDepth {
                        pending.append((child, depth + 1))
                    }
                }
            }
        }

        for (path, kind) in toolFolders {
            let folder = home.appendingPathComponent(path)
            guard let environments = ToolchainFiles.folders(in: folder) else {
                result.incomplete.append("Couldn't read \(ToolchainFiles.abbreviate(folder.path))")
                continue
            }
            for environment in environments where ToolchainFiles.exists(environment.appendingPathComponent("pyvenv.cfg")) {
                result.virtualenvs.append(virtualenv(at: environment, tool: kind.map { (environment.lastPathComponent, $0) }))
            }
        }
        var seenEnvironments = Set<String>()
        result.virtualenvs = result.virtualenvs.filter { seenEnvironments.insert($0.url.path).inserted }
        result.pins.sort { $0.file.path < $1.file.path }
        return result
    }

    static func virtualenv(at url: URL, tool: (name: String, kind: String)?) -> ToolchainVirtualenv {
        var pythonHome: String?
        for line in (ToolchainFiles.text(url.appendingPathComponent("pyvenv.cfg")) ?? "").split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == "home", !parts[1].isEmpty { pythonHome = parts[1] }
        }
        return ToolchainVirtualenv(
            url: url, pythonHome: pythonHome,
            pythonHomeExists: pythonHome.map { ToolchainFiles.isDirectory(URL(fileURLWithPath: $0)) } ?? false,
            tool: tool
        )
    }
}
