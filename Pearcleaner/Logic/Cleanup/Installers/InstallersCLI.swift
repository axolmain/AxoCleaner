import ArgumentParser
import Foundation

extension PearCLI {
    struct Installers: ParsableCommand {
        static var configuration = CommandConfiguration(
            commandName: "installers",
            abstract: "Find installer files (disk images, packages, installer archives) and move them to Trash",
            discussion: """
            Without --yes, lists what was found. With --yes, moves the pre-selected installers \
            (apps already installed at the same or a newer version) to the Trash. \
            Exits with a non-zero status when the scan was incomplete or a file couldn't be moved.
            """
        )

        @Flag(name: .long, help: "Show what --yes would move, without moving anything.")
        var dryRun = false

        @Flag(name: .long, help: "Print results as JSON.")
        var json = false

        @Flag(name: .long, help: "Only list installers whose app is already installed at the same or a newer version.")
        var installedOnly = false

        @Flag(name: .long, help: "Move the pre-selected installers to the Trash without asking.")
        var yes = false

        func run() throws {
            let index = InstalledAppIndex.load()
            let result = InstallerSweeper.scan(index: index)
            let now = Date()

            var items = result.items
            if installedOnly {
                items = items.filter { $0.match?.relation == .installedSameOrNewer }
            }
            let chosen = items.filter { InstallerSweeper.isPreselected($0, scanStatus: result.status) }

            var outcome: CleanupTrashOutcome?
            if yes && !dryRun && !chosen.isEmpty {
                outcome = CleanupTrash.moveToTrash(
                    chosen.map { ($0.url, $0.identity) }, kind: .installerFile, groupName: InstallerSweeper.trashGroupName, isCLI: true)
            }

            if json {
                try printJSON(items: items, chosen: Set(chosen.map(\.id)), status: result.status, outcome: outcome, now: now)
            } else {
                printText(items: items, chosen: Set(chosen.map(\.id)), status: result.status, outcome: outcome, now: now)
            }

            let failed = (outcome?.failed.count ?? 0) + (outcome?.changed.count ?? 0) + (outcome?.protected.count ?? 0)
            if !result.status.isComplete || failed > 0 {
                throw ExitCode.failure
            }
            // Returning would continue into the GUI launch, so exit like the other subcommands.
            Foundation.exit(0)
        }

        private func printText(items: [InstallerItem], chosen: Set<String>, status: CleanupScanStatus, outcome: CleanupTrashOutcome?, now: Date) {
            for item in items {
                let mark = chosen.contains(item.id) ? "*" : " "
                var line = "\(mark) \(item.url.path)  \(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))  \(item.kind.displayName)"
                if let days = item.ageDays(now: now) { line += "  \(days)d" }
                if let match = item.match { line += "  [\(match.relation.rawValue): \(match.appName)]" }
                print(line)
            }
            let total = items.reduce(Int64(0)) { $0 + $1.size }
            print("\nFound \(items.count) installer file(s), \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)). \(chosen.count) pre-selected (marked *).")
            for reason in status.reasons {
                print("Incomplete scan: \(reason)")
            }
            if let outcome {
                print("Moved \(outcome.moved.count) to Trash.")
                for url in outcome.changed { print("Skipped (changed since scan): \(url.path)") }
                for url in outcome.missing { print("Skipped (no longer there): \(url.path)") }
                for url in outcome.failed { print("Failed: \(url.path)") }
                for url in outcome.protected { print("Refused (protected location): \(url.path)") }
            } else if yes && dryRun {
                print("Dry run: nothing was moved.")
            } else if !yes {
                print("Run with --yes to move the pre-selected files to the Trash.")
            }
        }

        private func printJSON(items: [InstallerItem], chosen: Set<String>, status: CleanupScanStatus, outcome: CleanupTrashOutcome?, now: Date) throws {
            struct Item: Encodable {
                let path: String
                let size: Int64
                let kind: String
                let source: String
                let downloaded_from: [String]
                let installed_match: Nullable<Match>
                let age_days: Nullable<Int>
                let preselected: Bool
            }
            struct Match: Encodable {
                let app: String
                let app_path: String
                let bundle_id: Nullable<String>
                let installed_version: Nullable<String>
                let installer_version: Nullable<String>
                let relation: String
                let verified: Bool
            }
            struct Moved: Encodable {
                let moved: [String]
                let changed: [String]
                let missing: [String]
                let failed: [String]
                let protected: [String]
            }
            struct Report: Encodable {
                let scan_status: String
                let reasons: [String]
                let dry_run: Bool
                let items: [Item]
                let result: Nullable<Moved>
            }
            let report = Report(
                scan_status: status.jsonValue,
                reasons: status.reasons,
                dry_run: dryRun,
                items: items.map { item in
                    Item(
                        path: item.url.path,
                        size: item.size,
                        kind: item.kind.rawValue,
                        source: item.source.label,
                        downloaded_from: item.downloadedFrom,
                        installed_match: Nullable(item.match.map {
                            Match(app: $0.appName, app_path: $0.appPath, bundle_id: Nullable($0.bundleIdentifier),
                                  installed_version: Nullable($0.installedVersion), installer_version: Nullable($0.installerVersion),
                                  relation: $0.relation.rawValue, verified: $0.verifiedByBundleID)
                        }),
                        age_days: Nullable(item.ageDays(now: now)),
                        preselected: chosen.contains(item.id)
                    )
                },
                result: Nullable(outcome.map {
                    Moved(moved: $0.moved.map(\.path), changed: $0.changed.map(\.path),
                          missing: $0.missing.map(\.path), failed: $0.failed.map(\.path), protected: $0.protected.map(\.path))
                })
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(report)
            print(String(decoding: data, as: UTF8.self))
        }
    }
}

/// Encodes a missing value as an explicit JSON `null`, so every key is always
/// present for scripts that read the output.
struct Nullable<Wrapped: Encodable>: Encodable {
    let value: Wrapped?

    init(_ value: Wrapped?) {
        self.value = value
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let value {
            try container.encode(value)
        } else {
            try container.encodeNil()
        }
    }
}
