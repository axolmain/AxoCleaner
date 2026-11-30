//
//  ProjectArtifactRules.swift
//  AxoCleaner
//
//  Our table of rebuildable build folders, compiled from each tool's own
//  documentation of where it writes generated output and dependencies.
//

import Darwin
import Foundation

/// Extra evidence, beyond the sibling markers, that a folder really is the
/// tool's generated output.
enum ProjectArtifactContentCheck: Sendable, Equatable {
    /// A file that the tool always writes inside the folder (e.g. a venv's pyvenv.cfg).
    case containsFile(String)
    /// A path next to the folder, relative to the folder's parent.
    case siblingPath(String)
    /// The folder holds only files with these extensions, one level deep, and at least one.
    case onlyFileExtensions(Set<String>)
}

/// Extra rules for folders whose safe removal needs more than a marker.
enum ProjectArtifactSpecialHandling: Sendable, Equatable {
    case none
    /// Must be reinstallable exactly from a lockfile (see `NodeModulesCheck`).
    case nodeModules
    /// SwiftPM scratch folder: never offered whole when it holds dependency sources.
    case swiftPMScratch
}

struct ProjectArtifactRule: Sendable, Equatable {
    let folderName: String
    let ecosystem: String
    /// Every group must be satisfied by at least one sibling (glob patterns allowed).
    let markerGroups: [[String]]
    let contentCheck: ProjectArtifactContentCheck?
    let special: ProjectArtifactSpecialHandling
    /// Dependencies or compiled output that a running project needs.
    let isRuntime: Bool
    /// Build output that can hold deployment keys or certificates written by the user's tooling.
    /// Dependency folders are excluded: packages routinely ship test certificates.
    let checksForSecrets: Bool

    init(_ folderName: String, _ ecosystem: String, markers: [[String]], content: ProjectArtifactContentCheck? = nil,
         special: ProjectArtifactSpecialHandling = .none, runtime: Bool = false, secrets: Bool = false) {
        self.folderName = folderName
        self.ecosystem = ecosystem
        self.markerGroups = markers
        self.contentCheck = content
        self.special = special
        self.isRuntime = runtime
        self.checksForSecrets = secrets
    }
}

enum ProjectArtifactRules {
    private static let pythonProjectFiles = [
        "pyproject.toml", "setup.py", "setup.cfg", "requirements*.txt", "Pipfile", "Pipfile.lock",
        "poetry.lock", "uv.lock", "tox.ini", "pytest.ini", "mypy.ini", "ruff.toml", ".ruff.toml"
    ]
    private static let pythonDependencySpecs = [
        "pyproject.toml", "setup.py", "setup.cfg", "requirements*.txt", "Pipfile.lock", "poetry.lock", "uv.lock"
    ]
    private static let gradleFiles = ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"]
    private static let dotnetProjects = ["*.csproj", "*.fsproj", "*.vbproj"]

    static let all: [ProjectArtifactRule] = [
        // JavaScript and TypeScript
        ProjectArtifactRule("node_modules", "Node.js", markers: [["package.json"]], special: .nodeModules, runtime: true),
        ProjectArtifactRule(".next", "Next.js", markers: [["package.json"]], runtime: true),
        ProjectArtifactRule(".nuxt", "Nuxt", markers: [["package.json"]], runtime: true),
        ProjectArtifactRule(".svelte-kit", "SvelteKit", markers: [["package.json"]], runtime: true),
        ProjectArtifactRule(".turbo", "Turborepo", markers: [["package.json"]]),
        ProjectArtifactRule(".parcel-cache", "Parcel", markers: [["package.json"]]),
        ProjectArtifactRule(".angular", "Angular", markers: [["angular.json"]]),
        ProjectArtifactRule("dist", "JavaScript build", markers: [["package.json"]], runtime: true, secrets: true),

        // Rust and JVM
        ProjectArtifactRule("target", "Rust", markers: [["Cargo.toml"]], runtime: true, secrets: true),
        ProjectArtifactRule("target", "Maven", markers: [["pom.xml"]], runtime: true, secrets: true),
        ProjectArtifactRule("build", "Gradle", markers: [gradleFiles], runtime: true, secrets: true),
        ProjectArtifactRule(".gradle", "Gradle", markers: [gradleFiles]),

        // Swift and Apple
        ProjectArtifactRule(".build", "Swift Package Manager", markers: [["Package.swift"]],
                            special: .swiftPMScratch, runtime: true, secrets: true),
        ProjectArtifactRule("Pods", "CocoaPods", markers: [["Podfile"], ["Podfile.lock"]]),

        // Python
        ProjectArtifactRule(".venv", "Python virtualenv", markers: [pythonDependencySpecs],
                            content: .containsFile("pyvenv.cfg"), runtime: true),
        ProjectArtifactRule("venv", "Python virtualenv", markers: [pythonDependencySpecs],
                            content: .containsFile("pyvenv.cfg"), runtime: true),
        ProjectArtifactRule("__pycache__", "Python bytecode", markers: [], content: .onlyFileExtensions(["pyc"])),
        ProjectArtifactRule(".pytest_cache", "pytest", markers: [pythonProjectFiles]),
        ProjectArtifactRule(".mypy_cache", "mypy", markers: [pythonProjectFiles]),
        ProjectArtifactRule(".ruff_cache", "Ruff", markers: [pythonProjectFiles]),
        ProjectArtifactRule(".tox", "tox", markers: [["tox.ini", "pyproject.toml", "setup.cfg"]]),
        ProjectArtifactRule(".nox", "Nox", markers: [["noxfile.py"]]),

        // Dart and Flutter
        ProjectArtifactRule(".dart_tool", "Dart", markers: [["pubspec.yaml"]], runtime: true),
        ProjectArtifactRule("build", "Flutter", markers: [["pubspec.yaml"]], secrets: true),

        // .NET
        ProjectArtifactRule("bin", ".NET", markers: [dotnetProjects], content: .siblingPath("obj/project.assets.json"),
                            runtime: true, secrets: true),
        ProjectArtifactRule("obj", ".NET", markers: [dotnetProjects], secrets: true),

        // PHP
        ProjectArtifactRule("vendor", "Composer", markers: [["composer.json"], ["composer.lock"]], runtime: true),

        // Zig
        ProjectArtifactRule(".zig-cache", "Zig", markers: [["build.zig"]]),
        ProjectArtifactRule("zig-out", "Zig", markers: [["build.zig"]], runtime: true, secrets: true),

        // Elixir
        ProjectArtifactRule("_build", "Elixir", markers: [["mix.exs"], ["mix.lock"]], runtime: true, secrets: true),
        ProjectArtifactRule("deps", "Elixir", markers: [["mix.exs"], ["mix.lock"]], runtime: true),

        // Haskell
        ProjectArtifactRule(".stack-work", "Haskell Stack", markers: [["stack.yaml"]], runtime: true),
        ProjectArtifactRule("dist-newstyle", "Cabal", markers: [["*.cabal", "cabal.project"]], runtime: true),
    ]

    /// Every folder name we treat as a build folder. Folders with these names
    /// are never walked into, and never accepted as scan folders.
    static let folderNames: Set<String> = Set(all.map(\.folderName))

    static func rules(named name: String) -> [ProjectArtifactRule] {
        all.filter { $0.folderName == name }
    }

    static func matches(pattern: String, name: String) -> Bool {
        if !pattern.contains("*") && !pattern.contains("?") && !pattern.contains("[") {
            return pattern == name
        }
        return fnmatch(pattern, name, 0) == 0
    }

    static func markersSatisfied(_ rule: ProjectArtifactRule, siblings: [String]) -> Bool {
        rule.markerGroups.allSatisfy { group in
            group.contains { pattern in siblings.contains { matches(pattern: pattern, name: $0) } }
        }
    }

    static func contentSatisfied(_ check: ProjectArtifactContentCheck?, folder: URL) -> Bool {
        guard let check else { return true }
        let manager = FileManager.default
        switch check {
        case .containsFile(let name):
            var isDirectory: ObjCBool = false
            return manager.fileExists(atPath: folder.appendingPathComponent(name).path, isDirectory: &isDirectory) && !isDirectory.boolValue
        case .siblingPath(let relative):
            return manager.fileExists(atPath: folder.deletingLastPathComponent().appendingPathComponent(relative).path)
        case .onlyFileExtensions(let extensions):
            guard let children = try? manager.contentsOfDirectory(atPath: folder.path) else { return false }
            let files = children.filter { $0 != ".DS_Store" }
            return !files.isEmpty && files.allSatisfy { extensions.contains(($0 as NSString).pathExtension.lowercased()) }
        }
    }

    /// The first rule for `folder` whose markers (among `siblings`) and content check hold.
    static func match(folder: URL, siblings: [String]) -> ProjectArtifactRule? {
        let name = folder.lastPathComponent
        guard folderNames.contains(name) else { return nil }
        return rules(named: name).first { rule in
            (!rule.markerGroups.isEmpty || rule.contentCheck != nil)
                && markersSatisfied(rule, siblings: siblings)
                && contentSatisfied(rule.contentCheck, folder: folder)
        }
    }

    /// SwiftPM keeps fetched dependency sources (git clones) in these children of its scratch folder.
    static let swiftPMDependencyChildren: Set<String> = ["checkouts", "repositories", "artifacts"]

    /// Whether a SwiftPM scratch folder holds dependency sources that would have to be fetched again.
    static func swiftPMHoldsDependencies(_ scratch: URL) -> Bool {
        swiftPMDependencyChildren.contains { child in
            let url = scratch.appendingPathComponent(child)
            guard let contents = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return false }
            return contents.contains { $0 != ".DS_Store" }
        }
    }

    /// The parts of a SwiftPM scratch folder that are safe to offer when it holds
    /// dependencies: every real child folder except the dependency sources.
    static func swiftPMRebuildableChildren(_ scratch: URL) -> [URL] {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: scratch, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
        ) else { return [] }
        return children.filter { child in
            guard !swiftPMDependencyChildren.contains(child.lastPathComponent),
                  let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Key or certificate files that build output must never silently take with it.
    static let secretFilePatterns = ["*-keypair.json", "*.pem", "*.p12", "*.pfx", "*.jks", "*.keystore", "id_rsa*", "id_ed25519*", "id_ecdsa*"]

    static func isSecretFile(_ name: String) -> Bool {
        secretFilePatterns.contains { matches(pattern: $0, name: name) }
    }
}
