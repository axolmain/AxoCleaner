//
//  ToolchainDiscovery.swift
//  AxoCleaner
//
//  Finds language installs by reading the folders their installers and
//  managers use. Nothing is executed: versions come from folder names and
//  the small description files each install carries.
//

import Foundation

// MARK: - Homebrew's own records

struct HomebrewKeg: Sendable {
    let formula: String
    /// The version folder's name, including any rebuild suffix.
    let version: String
    let url: URL
    /// The version `brew` currently points the formula at.
    let isCurrent: Bool
    let installedOnRequest: Bool?
    /// Formulae this one needs at run time, by short name.
    let dependencies: [String]
}

struct HomebrewKegIndex: Sendable {
    var kegs: [HomebrewKeg] = []
    /// What couldn't be read. While this isn't empty, the list of formulae
    /// that depend on another is incomplete.
    var unreadable: [String] = []

    func dependents(of formula: String) -> [String] {
        kegs.filter { $0.isCurrent && $0.dependencies.contains(formula) }.map(\.formula).sorted()
    }

    static func load(prefixes: [URL]) -> HomebrewKegIndex {
        var index = HomebrewKegIndex()
        for prefix in prefixes {
            let cellar = prefix.appendingPathComponent("Cellar")
            guard ToolchainFiles.isDirectory(cellar) else { continue }
            guard let formulae = ToolchainFiles.folders(in: cellar) else {
                index.unreadable.append("Couldn't read Homebrew's folder \(cellar.path)")
                continue
            }
            for formulaFolder in formulae {
                let formula = formulaFolder.lastPathComponent
                guard let versions = ToolchainFiles.folders(in: formulaFolder) else {
                    index.unreadable.append("Couldn't read Homebrew's folder for \(formula)")
                    continue
                }
                let current = ToolchainFiles.realPath(prefix.appendingPathComponent("opt/\(formula)").path)
                for versionFolder in versions {
                    let url = ToolchainFiles.canonical(versionFolder)
                    let receipt = Self.receipt(in: versionFolder)
                    // With no link to compare against, a lone version is the current one.
                    let isCurrent = current.map { $0 == url.path } ?? (versions.count == 1)
                    // Only the current version's needs count, so only its record can leave a gap.
                    if receipt == nil, isCurrent {
                        index.unreadable.append("Couldn't read Homebrew's record for \(formula) \(versionFolder.lastPathComponent)")
                    }
                    index.kegs.append(HomebrewKeg(
                        formula: formula,
                        version: versionFolder.lastPathComponent,
                        url: url,
                        isCurrent: isCurrent,
                        installedOnRequest: receipt?.onRequest,
                        dependencies: receipt?.dependencies ?? []
                    ))
                }
            }
        }
        return index
    }

    private static func receipt(in keg: URL) -> (onRequest: Bool?, dependencies: [String])? {
        let file = keg.appendingPathComponent("INSTALL_RECEIPT.json")
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let entries = object["runtime_dependencies"] as? [[String: Any]] ?? []
        // A tapped formula is recorded as "tap/name"; folders use the short name.
        let names = entries.compactMap { ($0["full_name"] as? String)?.split(separator: "/").last.map(String.init) }
        return (object["installed_on_request"] as? Bool, names)
    }
}

// MARK: - Discovery

enum ToolchainDiscovery {
    struct Result {
        var installs: [ToolchainInstall] = []
        var homebrew = HomebrewKegIndex()
        /// Install locations that exist but couldn't be listed.
        var unreadable: [String] = []
    }

    static func discover(in environment: ToolchainEnvironment) -> Result {
        var result = Result()
        result.homebrew = HomebrewKegIndex.load(prefixes: environment.homebrewPrefixes)
        var finder = Finder(environment: environment, kegs: result.homebrew.kegs)
        finder.dotnet()
        finder.python()
        finder.node()
        finder.rust()
        finder.java()

        // The same folder can be reached twice (a JDK linked into the system
        // folder from Homebrew): keep the first description of it.
        var seen = Set<String>()
        result.installs = finder.installs.filter { seen.insert($0.id).inserted }
        result.unreadable = finder.unreadable
        return result
    }

    /// The rustup toolchain a plain `rustc` runs, from rustup's settings.
    static func rustupDefaultToolchain(home: URL) -> String? {
        guard let text = ToolchainFiles.text(home.appendingPathComponent(".rustup/settings.toml")) else { return nil }
        return tomlString("default_toolchain", in: text)
    }

    /// The quoted value of a top-level `key = "value"` line.
    static func tomlString(_ key: String, in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, parts[0] == key else { continue }
            let value = parts[1].split(separator: "#", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
        return nil
    }

    /// The values of a JDK's `release` file, without their quotes.
    static func javaRelease(home: URL) -> [String: String] {
        guard let text = ToolchainFiles.text(home.appendingPathComponent("release")) else { return [:] }
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            values[String(parts[0])] = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        }
        return values
    }
}

private struct Finder {
    let environment: ToolchainEnvironment
    let kegs: [HomebrewKeg]
    var installs: [ToolchainInstall] = []
    var unreadable: [String] = []

    private var home: URL { environment.home }

    private mutating func folders(in url: URL) -> [URL] {
        guard let found = ToolchainFiles.folders(in: url) else {
            unreadable.append("Couldn't read \(ToolchainFiles.abbreviate(url.path))")
            return []
        }
        return found
    }

    private mutating func add(_ language: ToolchainLanguage, _ component: ToolchainComponent, version: String,
                              location: URL, claimRoot: URL? = nil, source: ToolchainSource, keg: HomebrewKeg? = nil) {
        let place = ToolchainFiles.canonical(location)
        var install = ToolchainInstall(
            language: language, component: component, version: version, location: place,
            claimRoot: claimRoot.map(ToolchainFiles.canonical) ?? place, source: source
        )
        install.installedOnRequest = keg?.installedOnRequest
        install.isCurrentKeg = keg?.isCurrent ?? true
        install.installedAt = ToolchainFiles.creationDate(place)
        installs.append(install)
    }

    private func brewKegs(named name: String) -> [HomebrewKeg] {
        kegs.filter { $0.formula == name || $0.formula.hasPrefix(name + "@") }
    }

    private static func startsWithDigit(_ name: String) -> Bool {
        name.first.map { $0.isASCII && $0.isNumber } ?? false
    }

    // MARK: .NET

    /// One `dotnet` serves every SDK and runtime under its root, so each
    /// version is its own install and they share the root as claim.
    private mutating func dotnetRoot(_ root: URL, claimRoot: URL? = nil, source: ToolchainSource, keg: HomebrewKeg? = nil) {
        let parts: [(String, ToolchainComponent)] = [
            ("sdk", .sdk), ("shared/Microsoft.NETCore.App", .runtime), ("shared/Microsoft.AspNetCore.App", .aspNetRuntime),
        ]
        for (path, component) in parts {
            for folder in folders(in: root.appendingPathComponent(path)) where Self.startsWithDigit(folder.lastPathComponent) {
                add(.dotnet, component, version: folder.lastPathComponent, location: folder,
                    claimRoot: claimRoot ?? root, source: source, keg: keg)
            }
        }
    }

    mutating func dotnet() {
        for root in environment.dotnetInstallerRoots {
            dotnetRoot(root, source: .installer("Microsoft installer"))
        }
        dotnetRoot(home.appendingPathComponent(".dotnet"), source: .script("dotnet-install script"))
        for keg in brewKegs(named: "dotnet") {
            dotnetRoot(keg.url.appendingPathComponent("libexec"), claimRoot: keg.url, source: .homebrew(formula: keg.formula), keg: keg)
        }
        // The VS Code C# extension downloads a private runtime per version,
        // each in a folder named "<version>~<architecture>[~aspnetcore]".
        let extensionRuntimes = home.appendingPathComponent(
            "Library/Application Support/Code/User/globalStorage/ms-dotnettools.vscode-dotnet-runtime/.dotnet")
        for folder in folders(in: extensionRuntimes) {
            let name = folder.lastPathComponent.split(separator: "~").map(String.init)
            // The extension leaves an empty folder behind for each version it has replaced.
            guard let version = name.first, Self.startsWithDigit(version),
                  ToolchainFiles.exists(folder.appendingPathComponent("dotnet")) else { continue }
            add(.dotnet, name.contains("aspnetcore") ? .aspNetRuntime : .runtime, version: version, location: folder,
                source: .editor("VS Code C# extension"))
        }
    }

    // MARK: Python

    mutating func python() {
        for keg in brewKegs(named: "python") {
            add(.python, .interpreter, version: ToolchainVersions.withoutRevision(keg.version), location: keg.url,
                source: .homebrew(formula: keg.formula), keg: keg)
        }
        // uv names each folder "<implementation>-<version>-<platform>".
        for folder in folders(in: home.appendingPathComponent(".local/share/uv/python")) {
            let name = folder.lastPathComponent.split(separator: "-").map(String.init)
            guard name.count >= 2, Self.startsWithDigit(name[1]) else { continue }
            add(.python, name[0] == "pypy" ? .pypy : .interpreter, version: name[1], location: folder, source: .manager(.uv))
        }
        for folder in folders(in: home.appendingPathComponent(".pyenv/versions")) where Self.startsWithDigit(folder.lastPathComponent) {
            add(.python, .interpreter, version: folder.lastPathComponent, location: folder, source: .manager(.pyenv))
        }
        for folder in folders(in: environment.pythonFrameworkFolder) where Self.startsWithDigit(folder.lastPathComponent) {
            add(.python, .interpreter, version: Self.frameworkVersion(folder), location: folder, source: .installer("python.org installer"))
        }
        for developer in environment.developerFolders {
            let owner = developer.path.contains(".app/") ? "Xcode" : "Command Line Tools"
            let versions = developer.appendingPathComponent("Library/Frameworks/Python3.framework/Versions")
            for folder in folders(in: versions) where Self.startsWithDigit(folder.lastPathComponent) {
                add(.python, .interpreter, version: Self.frameworkVersion(folder), location: folder, source: .system(owner))
            }
        }
    }

    /// A framework version folder is named for the minor version only; the
    /// full one is in its Info.plist.
    private static func frameworkVersion(_ folder: URL) -> String {
        let plist = folder.appendingPathComponent("Resources/Info.plist")
        if let data = try? Data(contentsOf: plist),
           let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let version = values["CFBundleShortVersionString"] as? String, startsWithDigit(version) {
            return version
        }
        return folder.lastPathComponent
    }

    // MARK: Node.js

    mutating func node() {
        for keg in brewKegs(named: "node") {
            add(.node, .runtime, version: ToolchainVersions.withoutRevision(keg.version), location: keg.url,
                source: .homebrew(formula: keg.formula), keg: keg)
        }
        let managed: [(String, ToolchainManager)] = [
            (".nvm/versions/node", .nvm), (".local/share/fnm/node-versions", .fnm),
            ("Library/Application Support/fnm/node-versions", .fnm), (".volta/tools/image/node", .volta),
        ]
        for (path, manager) in managed {
            for folder in folders(in: home.appendingPathComponent(path)) {
                let version = String(folder.lastPathComponent.drop { $0 == "v" })
                guard Self.startsWithDigit(version) else { continue }
                add(.node, .runtime, version: version, location: folder, source: .manager(manager))
            }
        }
        // nodejs.org's installer writes a single program into /usr/local/bin
        // and records the version in a header file.
        let program = environment.usrLocal.appendingPathComponent("bin/node")
        if ToolchainFiles.exists(program), !CleanupFileSystem.isSymlink(program), !ToolchainFiles.isDirectory(program),
           let header = ToolchainFiles.text(environment.usrLocal.appendingPathComponent("include/node/node_version.h"), limit: 1024 * 1024) {
            let parts = ["NODE_MAJOR_VERSION", "NODE_MINOR_VERSION", "NODE_PATCH_VERSION"].compactMap { Self.define($0, in: header) }
            if parts.count == 3 {
                add(.node, .runtime, version: parts.map(String.init).joined(separator: "."), location: program,
                    source: .installer("nodejs.org installer"))
            }
        }
    }

    private static func define(_ name: String, in header: String) -> Int? {
        for line in header.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ", omittingEmptySubsequences: true)
            if words.count >= 3, words[0] == "#define", words[1] == name { return Int(words[2]) }
        }
        return nil
    }

    // MARK: Rust

    mutating func rust() {
        for keg in kegs where keg.formula == "rust" {
            add(.rust, .toolchain, version: ToolchainVersions.withoutRevision(keg.version), location: keg.url,
                source: .homebrew(formula: keg.formula), keg: keg)
        }
        // rustup names a toolchain "<channel>-<host>": show the channel.
        for folder in folders(in: home.appendingPathComponent(".rustup/toolchains")) {
            var channel = folder.lastPathComponent
            for host in ["-aarch64-apple-darwin", "-x86_64-apple-darwin"] where channel.hasSuffix(host) {
                channel = String(channel.dropLast(host.count))
            }
            add(.rust, .toolchain, version: channel, location: folder, source: .manager(.rustup))
        }
    }

    // MARK: Java

    mutating func java() {
        let bundleFolders = [environment.systemJavaFolder, home.appendingPathComponent("Library/Java/JavaVirtualMachines")]
        for folder in bundleFolders {
            for bundle in self.folders(in: folder) {
                let javaHome = bundle.appendingPathComponent("Contents/Home")
                let release = ToolchainDiscovery.javaRelease(home: javaHome)
                guard let version = release["JAVA_VERSION"] else { continue }
                let vendor = release["IMPLEMENTOR"].flatMap { $0.isEmpty ? nil : $0 } ?? "JDK"
                add(.java, .jdk, version: version, location: bundle, source: .installer("\(vendor) installer"))
            }
        }
        for keg in brewKegs(named: "openjdk") {
            add(.java, .jdk, version: ToolchainVersions.withoutRevision(keg.version), location: keg.url,
                source: .homebrew(formula: keg.formula), keg: keg)
        }
        for folder in self.folders(in: home.appendingPathComponent(".sdkman/candidates/java")) {
            let release = ToolchainDiscovery.javaRelease(home: folder)
            add(.java, .jdk, version: release["JAVA_VERSION"] ?? folder.lastPathComponent, location: folder, source: .manager(.sdkman))
        }
    }
}
