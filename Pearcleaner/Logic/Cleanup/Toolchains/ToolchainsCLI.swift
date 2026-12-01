import ArgumentParser
import Foundation

extension PearCLI {
    struct Toolchains: ParsableCommand {
        static var configuration = CommandConfiguration(
            commandName: "toolchains",
            abstract: "List installed languages and runtimes, who installed them, what uses them and what looks wrong",
            discussion: """
                Covers .NET, Python, Node.js, Rust and Java. This command only reads: it never \
                changes or removes anything. Projects are looked for in the configured scan folders.

                --json prints everything the app's Toolchains page shows:
                  installs   one per version: path, language, component, version, source (who installed \
                it), size in bytes, reach (active, shadowed, available, off_path, unknown), the command \
                names that run it, and users (Homebrew formulae, projects, virtual environments, tools)
                  commands   for each command such as dotnet or python3, every match on PATH in order; \
                the first one is what runs
                  stores     caches and package stores with their sizes
                  findings   what looks wrong or left over, with severity (problem, cleanup, note), the \
                affected paths and, where there is one, a command to run yourself
                  path       PATH, in order
                  users_status   "partial" means an install with no users listed has unknown users, not none
                """
        )

        @Flag(name: .long, help: "Print results as JSON")
        var json = false

        @Flag(name: .long, help: "Skip measuring sizes on disk")
        var noSizes = false

        @Option(name: .long, help: "Project folder to look in instead of the configured scan folders (repeatable)")
        var path: [String] = []

        @Option(name: .long, help: "Only report this language: dotnet, python, node, rust or java (repeatable)")
        var language: [String] = []

        func validate() throws {
            for name in language where ToolchainLanguage(rawValue: name.lowercased()) == nil {
                throw ValidationError("Unknown language '\(name)'. Use dotnet, python, node, rust or java.")
            }
        }

        func run() throws {
            var options = ToolchainScanner.Options(environment: .fromProcess())
            if !path.isEmpty { options.scanFolders = path }
            options.measureSizes = !noSizes
            var report = ToolchainScanner.scan(options, progress: json ? nil : { write($0, to: .standardError) })
            let wanted = Set(language.compactMap { ToolchainLanguage(rawValue: $0.lowercased()) })
            if !wanted.isEmpty {
                // Findings about PATH itself belong to no language and are left out of a filtered report.
                report.installs.removeAll { !wanted.contains($0.language) }
                report.resolutions.removeAll { !wanted.contains($0.language) }
                report.stores.removeAll { !wanted.contains($0.language) }
                report.findings.removeAll { finding in finding.language.map { !wanted.contains($0) } ?? true }
            }
            write(json ? Self.jsonText(report) : Self.text(report), to: .standardOutput)
            // Returning would continue into the GUI launch, so exit like the other subcommands.
            Foundation.exit(0)
        }

        private func write(_ text: String, to handle: FileHandle) {
            handle.write(Data(text.utf8))
        }

        static func text(_ report: ToolchainReport) -> String {
            let formatter = ByteCountFormatter()
            func size(_ bytes: Int64?) -> String { bytes.map { formatter.string(fromByteCount: $0) } ?? "-" }
            func pad(_ text: String, _ width: Int) -> String { text.padding(toLength: max(width, text.count), withPad: " ", startingAt: 0) }
            var lines: [String] = []

            for language in ToolchainLanguage.allCases {
                let installs = report.installs(for: language)
                let stores = report.stores.filter { $0.language == language }
                guard !installs.isEmpty || !stores.isEmpty else { continue }
                lines.append(language.title)
                for resolution in report.resolutions where resolution.language == language {
                    guard let winner = resolution.candidates.first else {
                        lines.append("  \(resolution.command): not found on PATH")
                        continue
                    }
                    lines.append("  \(resolution.command) runs \(winner.path)\(winner.note.map { " (\($0))" } ?? "")")
                    for other in resolution.candidates.dropFirst() {
                        lines.append("      also on PATH, never runs: \(other.path)")
                    }
                }
                for install in installs {
                    let users: String
                    if !install.users.isEmpty {
                        users = "used by " + install.users.map(\.label).joined(separator: ", ")
                    } else {
                        users = report.usersStatus.isComplete ? "no known users in the scanned folders" : "users unknown"
                    }
                    lines.append("  \(pad(install.title, 30)) \(pad(install.source.label, 28)) \(pad(install.reach.label, 16)) \(pad(size(install.size), 10)) \(install.location.path)")
                    lines.append("      \(users)")
                }
                for store in stores {
                    lines.append("  \(pad(store.name, 30)) \(pad("cache", 28)) \(pad("", 16)) \(pad(size(store.size), 10)) \(store.url.path)")
                }
                lines.append("")
            }

            if report.findings.isEmpty {
                lines.append("No findings.")
            } else {
                lines.append("Findings")
                for finding in report.findings {
                    lines.append("  [\(finding.severity.rawValue)] \(finding.title)\(finding.size.map { " (\(size($0)))" } ?? "")")
                    lines.append("      \(finding.detail)")
                    if let command = finding.command { lines.append("      Suggested: \(command)") }
                }
            }
            lines.append("")
            for folder in report.skippedFolders { lines.append("Project folder not scanned: \(folder.path) (\(folder.reason))") }
            for reason in report.status.reasons { lines.append("Scan incomplete: \(reason)") }
            for reason in report.usersStatus.reasons { lines.append("Users incomplete: \(reason)") }
            return lines.joined(separator: "\n") + "\n"
        }

        static func jsonText(_ report: ToolchainReport) -> String {
            let dates = ISO8601DateFormatter()
            func optional(_ value: Any?) -> Any { value ?? NSNull() }
            let installs: [[String: Any]] = report.installs.map { install in
                [
                    "path": install.location.path,
                    "claim_root": install.claimRoot.path,
                    "language": install.language.rawValue,
                    "component": install.component.rawValue,
                    "version": install.version,
                    "source": install.source.kind,
                    "source_name": install.source.label,
                    "installed_on_request": optional(install.installedOnRequest),
                    "current": install.isCurrentKeg,
                    "installed": optional(install.installedAt.map(dates.string(from:))),
                    "size": optional(install.size),
                    "reach": install.reach.kind,
                    "reach_label": install.reach.label,
                    "commands": install.reach.commands,
                    "path_names": install.pathNames,
                    "users": install.users.map { ["kind": $0.kind, "name": $0.label, "path": optional($0.path)] },
                ]
            }
            let commands: [[String: Any]] = report.resolutions.map { resolution in
                [
                    "command": resolution.command,
                    "language": resolution.language.rawValue,
                    "candidates": resolution.candidates.map {
                        ["path": $0.path, "target": $0.target, "installs": $0.installIDs, "note": optional($0.note)]
                    },
                ]
            }
            let stores: [[String: Any]] = report.stores.map { store in
                [
                    "path": store.url.path, "language": store.language.rawValue, "name": store.name,
                    "size": optional(store.size), "tool_found": optional(store.toolFound),
                ]
            }
            let findings: [[String: Any]] = report.findings.map { finding in
                [
                    "kind": finding.kind.rawValue, "severity": finding.severity.rawValue,
                    "language": optional(finding.language?.rawValue), "title": finding.title, "detail": finding.detail,
                    "paths": finding.paths, "command": optional(finding.command), "size": optional(finding.size),
                ]
            }
            let output: [String: Any] = [
                "scan_status": report.status.jsonValue,
                "reasons": report.status.reasons,
                "users_status": report.usersStatus.jsonValue,
                "users_reasons": report.usersStatus.reasons,
                "path": report.pathEntries,
                "scan_folders": report.scanFolders.map(\.path),
                "skipped_folders": report.skippedFolders.map { ["path": $0.path, "reason": $0.reason] },
                "installs": installs,
                "commands": commands,
                "stores": stores,
                "findings": findings,
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
                return "{}\n"
            }
            return String(decoding: data, as: UTF8.self) + "\n"
        }
    }
}
