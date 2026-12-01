//
//  ToolchainEnvironment.swift
//  AxoCleaner
//
//  Every place the toolchain scan reads, in one value, so a test can point
//  the whole scan at folders it built itself.
//

import Foundation

struct ToolchainEnvironment: Sendable {
    var home: URL
    /// PATH, in order.
    var pathEntries: [String]
    /// False when the entries are this process's PATH rather than the one the
    /// user's shell sets up. Nothing about reachability is concluded then.
    var pathIsFromUserShell = true
    var javaHome: String?

    var homebrewPrefixes: [URL] = [URL(fileURLWithPath: "/opt/homebrew"), URL(fileURLWithPath: "/usr/local")]
    /// Where Microsoft's installer puts .NET.
    var dotnetInstallerRoots: [URL] = [
        URL(fileURLWithPath: "/usr/local/share/dotnet"), URL(fileURLWithPath: "/usr/local/share/dotnet/x64"),
    ]
    var systemJavaFolder = URL(fileURLWithPath: "/Library/Java/JavaVirtualMachines")
    /// Where python.org's installer puts Python.
    var pythonFrameworkFolder = URL(fileURLWithPath: "/Library/Frameworks/Python.framework/Versions")
    /// Xcode and Command Line Tools developer folders, each with its own Python.
    var developerFolders: [URL] = [
        URL(fileURLWithPath: "/Library/Developer/CommandLineTools"),
        URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Developer"),
    ]
    /// The developer folder `xcode-select` points at.
    var selectedDeveloperFolder: URL? = ToolchainFiles.realPath("/var/db/xcode_select_link").map { URL(fileURLWithPath: $0) }
    /// Where macOS keeps its launchers (`python3`, `java`) that hand over to a real install.
    var systemBin = URL(fileURLWithPath: "/usr/bin")
    /// Where nodejs.org's installer puts Node.
    var usrLocal = URL(fileURLWithPath: "/usr/local")
    /// Files that add entries to every shell's PATH.
    var pathFiles: [URL] = ToolchainEnvironment.systemPathFiles()

    init(home: URL, pathEntries: [String]) {
        self.home = home
        self.pathEntries = pathEntries
    }

    /// A machine with nothing outside `root`: every system location is moved
    /// under it. For tests.
    static func confined(to root: URL, pathEntries: [String]) -> ToolchainEnvironment {
        var environment = ToolchainEnvironment(home: root.appendingPathComponent("home"), pathEntries: pathEntries)
        environment.javaHome = nil
        environment.homebrewPrefixes = [root.appendingPathComponent("homebrew")]
        environment.dotnetInstallerRoots = [root.appendingPathComponent("usr-local/share/dotnet")]
        environment.systemJavaFolder = root.appendingPathComponent("Library/Java/JavaVirtualMachines")
        environment.pythonFrameworkFolder = root.appendingPathComponent("Library/Frameworks/Python.framework/Versions")
        environment.developerFolders = [root.appendingPathComponent("CommandLineTools")]
        environment.selectedDeveloperFolder = root.appendingPathComponent("CommandLineTools")
        environment.systemBin = root.appendingPathComponent("usr-bin")
        environment.usrLocal = root.appendingPathComponent("usr-local")
        environment.pathFiles = []
        return environment
    }

    /// This Mac, with the PATH this process was started with. Right for the
    /// command line, which is started from the user's shell.
    static func fromProcess() -> ToolchainEnvironment {
        let variables = ProcessInfo.processInfo.environment
        var environment = ToolchainEnvironment(
            home: FileManager.default.homeDirectoryForCurrentUser,
            pathEntries: split(variables["PATH"] ?? "")
        )
        environment.javaHome = variables["JAVA_HOME"]
        if let selected = environment.selectedDeveloperFolder, !environment.developerFolders.contains(selected) {
            environment.developerFolders.append(selected)
        }
        return environment
    }

    /// This Mac, with the PATH the user's login shell sets up. An app started
    /// from the Dock has a bare PATH of its own, so the shell is asked.
    static func fromUserShell(timeout: TimeInterval = 8) -> ToolchainEnvironment {
        var environment = fromProcess()
        if let variables = shellVariables(timeout: timeout), let path = variables["PATH"], !path.isEmpty {
            environment.pathEntries = split(path)
            environment.javaHome = variables["JAVA_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        } else {
            environment.pathIsFromUserShell = false
        }
        return environment
    }

    static func split(_ path: String) -> [String] {
        path.split(separator: ":", omittingEmptySubsequences: true).map(String.init)
    }

    private static func systemPathFiles() -> [URL] {
        let folder = URL(fileURLWithPath: "/etc/paths.d")
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        return [URL(fileURLWithPath: "/etc/paths")] + names.map { folder.appendingPathComponent($0) }
    }

    private static let startMarker = "__AXOCLEANER_PATH__"
    private static let endMarker = "__AXOCLEANER_END__"

    /// PATH and JAVA_HOME as an interactive login shell sees them. The command
    /// text is fixed; nothing from the file system or the user goes into it.
    private static func shellVariables(timeout: TimeInterval) -> [String: String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.shellExecutablePath)
        process.arguments = ["-ilc", "printf '%s%s\\n%s%s' \(startMarker) \"$PATH\" \"$JAVA_HOME\" \(endMarker)"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }

        let finished = DispatchSemaphore(value: 0)
        let collected = CollectedOutput()
        DispatchQueue.global(qos: .userInitiated).async {
            collected.data = output.fileHandleForReading.readDataToEndOfFile()
            finished.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        process.waitUntilExit()
        let text = String(decoding: collected.data, as: UTF8.self)
        guard let start = text.range(of: startMarker, options: .backwards),
              let end = text.range(of: endMarker, options: .backwards), start.upperBound <= end.lowerBound else { return nil }
        let lines = text[start.upperBound..<end.lowerBound].split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard let path = lines.first else { return nil }
        return ["PATH": String(path), "JAVA_HOME": lines.count > 1 ? String(lines[1]) : ""]
    }
}

/// Written by the reading thread, read only after it signals.
private final class CollectedOutput: @unchecked Sendable {
    var data = Data()
}
