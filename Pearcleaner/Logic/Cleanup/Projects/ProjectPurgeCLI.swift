import ArgumentParser
import Foundation

extension PearCLI {
    struct Purge: ParsableCommand {
        static var configuration = CommandConfiguration(
            commandName: "purge",
            abstract: "Find rebuildable build folders in your projects and move them to Trash",
            discussion: """
                Without --yes this only lists what it found. With --yes it moves every folder that is \
                safe, inactive for the activity window and not in cloud storage to the Trash. \
                Space is freed when the Trash is emptied.
                """
        )

        @Flag(name: .long, help: "Show what --yes would move without moving anything")
        var dryRun = false

        @Flag(name: .long, help: "Print results as JSON")
        var json = false

        @Flag(name: .long, help: "Move every safe, inactive build folder to the Trash without asking")
        var yes = false

        @Option(name: .long, help: "Folder to scan instead of the configured scan folders (repeatable)")
        var path: [String] = []

        func run() throws {
            var options = ProjectArtifactScanner.Options()
            if !path.isEmpty {
                options.scanFolders = path
                options.includeCloudStorage = false
            }
            let result = ProjectArtifactScanner.scan(options, progress: json ? nil : { standardError($0) })

            var trashed: [URL] = []
            var skipped: [(path: String, reason: String)] = []
            var trashGroup: URL?
            var failed = false

            let selected = result.items.filter(\.isPreselected)
            if yes && !dryRun && !selected.isEmpty {
                let check = ProjectArtifactScanner.recheck(selected, activityDays: options.activityDays)
                skipped += check.dropped.map { ($0.item.candidate.url.path, $0.reason) }
                let outcome = CleanupTrash.moveToTrash(
                    check.keep.compactMap { item in item.identity.map { (item.candidate.url, $0) } },
                    kind: .projectBuildFolder, groupName: "Projects", isCLI: true
                )
                trashed = outcome.moved
                trashGroup = outcome.trashGroup
                skipped += outcome.changed.map { ($0.path, "changed since the scan") }
                skipped += outcome.missing.map { ($0.path, "no longer exists") }
                skipped += outcome.failed.map { ($0.path, "couldn't be moved to the Trash") }
                skipped += outcome.protected.map { ($0.path, "refused: protected location") }
                failed = !outcome.failed.isEmpty || !outcome.protected.isEmpty
            }

            if json {
                printJSON(result: result, selected: selected, trashed: trashed, skipped: skipped, trashGroup: trashGroup)
            } else {
                printText(result: result, selected: selected, trashed: trashed, skipped: skipped, trashGroup: trashGroup)
            }
            Foundation.exit(!result.status.isComplete || failed ? 1 : 0)
        }

        private func standardOutput(_ text: String) {
            FileHandle.standardOutput.write(Data(text.utf8))
        }

        private func standardError(_ text: String) {
            FileHandle.standardError.write(Data(text.utf8))
        }

        private func printText(result: ProjectScanResult, selected: [ProjectArtifactItem], trashed: [URL],
                               skipped: [(path: String, reason: String)], trashGroup: URL?) {
            let formatter = ByteCountFormatter()
            for folder in result.skippedFolders {
                standardOutput("Skipped scan folder \(folder.path): \(folder.reason)\n")
            }
            if result.scanFolders.isEmpty {
                standardOutput("No scan folders exist. Add one with --path or in AxoCleaner's Developer page.\n")
            }
            for item in result.items {
                let size = item.inspection.size.map { formatter.string(fromByteCount: $0) } ?? "unknown"
                let state: String
                if let reason = item.verdict.reason {
                    state = "\(item.verdict.statusName): \(reason)"
                } else if item.isRecent != false {
                    state = item.isRecent == nil ? "deletable, activity unknown" : "deletable, changed recently"
                } else {
                    state = item.candidate.isCloud ? "deletable, in cloud storage" : "deletable"
                }
                standardOutput("\(item.isPreselected ? "*" : " ") \(size.padding(toLength: 10, withPad: " ", startingAt: 0)) \(item.candidate.url.path)  [\(item.candidate.rule.ecosystem); \(state)]\n")
            }
            let total = selected.compactMap { $0.inspection.size }.reduce(0, +)
            standardOutput("\nFound \(result.items.count) build folder(s); \(selected.count) marked * are safe and inactive (\(formatter.string(fromByteCount: total))).\n")
            for reason in result.status.reasons { standardOutput("Scan incomplete: \(reason)\n") }

            if yes && dryRun {
                standardOutput("Dry run: --yes would move the \(selected.count) marked folder(s) to the Trash.\n")
            } else if yes {
                standardOutput("Moved \(trashed.count) folder(s) to the Trash.")
                standardOutput(trashGroup.map { " Empty \($0.path) to free the space.\n" } ?? "\n")
                for item in skipped { standardOutput("Skipped \(item.path): \(item.reason)\n") }
            } else if !selected.isEmpty {
                standardOutput("Run again with --yes to move the marked folders to the Trash.\n")
            }
        }

        private func printJSON(result: ProjectScanResult, selected: [ProjectArtifactItem], trashed: [URL],
                               skipped: [(path: String, reason: String)], trashGroup: URL?) {
            let dates = ISO8601DateFormatter()
            let items: [[String: Any]] = result.items.map { item in
                [
                    "path": item.candidate.url.path,
                    "project": item.candidate.projectRoot.path,
                    "ecosystem": item.candidate.rule.ecosystem,
                    "size": item.inspection.size.map { $0 as Any } ?? NSNull(),
                    "last_activity": item.lastActivity.map { dates.string(from: $0) as Any } ?? NSNull(),
                    "recent": item.isRecent.map { $0 as Any } ?? NSNull(),
                    "cloud": item.candidate.isCloud,
                    "status": item.verdict.statusName,
                    "reason": item.verdict.reason.map { $0 as Any } ?? NSNull(),
                    "selected": item.isPreselected,
                ]
            }
            var output: [String: Any] = [
                "scan_status": result.status.jsonValue,
                "reasons": result.status.reasons,
                "scan_folders": result.scanFolders.map(\.path),
                "skipped_folders": result.skippedFolders.map { ["path": $0.path, "reason": $0.reason] },
                "items": items,
                "dry_run": dryRun,
            ]
            if yes && !dryRun {
                output["trashed"] = trashed.map(\.path)
                output["skipped"] = skipped.map { ["path": $0.path, "reason": $0.reason] }
                output["trash_group"] = trashGroup.map { $0.path as Any } ?? NSNull()
            }
            if let data = try? JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                standardOutput(String(decoding: data, as: UTF8.self) + "\n")
            }
        }
    }
}
