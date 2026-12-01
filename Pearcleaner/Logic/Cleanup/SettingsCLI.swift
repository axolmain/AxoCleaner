//
//  SettingsCLI.swift
//  AxoCleaner
//
//  `axoclean settings`: view and change settings from the command line.
//  Changes are written to the same preferences the app reads, and an open
//  app is told to reload them.
//

import ArgumentParser
import Foundation

enum SettingSwitch: String, ExpressibleByArgument, CaseIterable {
    case on, off
    var isOn: Bool { self == .on }
}

extension PearCLI {
    struct SettingsCommand: ParsableCommand {
        static var configuration = CommandConfiguration(
            commandName: "settings",
            abstract: "View and change AxoCleaner settings",
            subcommands: [Show.self, ScanFolders.self, ActivityDays.self, CloudStorage.self, InstallerWatcher.self],
            defaultSubcommand: Show.self
        )

        // MARK: show

        struct Show: ParsableCommand {
            static var configuration = CommandConfiguration(abstract: "Show the settings this command can change")

            @Flag(name: .long, help: "Print as JSON")
            var json = false

            func run() throws {
                let folders = ProjectPurgeSettings.scanFolders
                if json {
                    let output: [String: Any] = [
                        "project_build_folders": [
                            "scan_folders": folders.map { ["path": $0, "exists": ProjectScanFolderEditor.canonicalPath(of: $0) != nil] },
                            "activity_days": ProjectPurgeSettings.activityDays,
                            "cloud_storage": ProjectPurgeSettings.includeCloudStorage,
                        ],
                        "installer_watcher": SentinelRegistration.watchesInstallers,
                    ]
                    let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                    print(String(decoding: data, as: UTF8.self))
                } else {
                    print("Project Build Folders")
                    print("  Scan folders:")
                    printFolders(folders, indent: "    ")
                    print("  Leave folders changed in the last \(ProjectPurgeSettings.activityDays) day(s) unticked")
                    print("  Scan cloud storage folders: \(ProjectPurgeSettings.includeCloudStorage ? "on" : "off")")
                    print("Offer to clear installers after installing an app: \(SentinelRegistration.watchesInstallers ? "on" : "off")")
                }
                Foundation.exit(0)
            }
        }

        // MARK: scan-folders

        struct ScanFolders: ParsableCommand {
            static var configuration = CommandConfiguration(
                commandName: "scan-folders",
                abstract: "Folders that Project Build Folders searches for build output",
                subcommands: [List.self, Add.self, Remove.self, Reset.self],
                defaultSubcommand: List.self
            )

            struct List: ParsableCommand {
                static var configuration = CommandConfiguration(abstract: "List the scan folders")

                func run() throws {
                    printFolders(ProjectPurgeSettings.scanFolders)
                    Foundation.exit(0)
                }
            }

            struct Add: ParsableCommand {
                static var configuration = CommandConfiguration(abstract: "Add one or more existing folders")

                @Argument(help: "Folders to add", completion: .directory)
                var paths: [String]

                func run() throws {
                    let result = ProjectScanFolderEditor.add(paths, to: ProjectPurgeSettings.scanFolders)
                    save(result.folders, outcomes: result.outcomes)
                }
            }

            struct Remove: ParsableCommand {
                static var configuration = CommandConfiguration(abstract: "Remove one or more scan folders")

                @Argument(help: "Folders to remove")
                var paths: [String]

                func run() throws {
                    let result = ProjectScanFolderEditor.remove(paths, from: ProjectPurgeSettings.scanFolders)
                    save(result.folders, outcomes: result.outcomes)
                }
            }

            struct Reset: ParsableCommand {
                static var configuration = CommandConfiguration(abstract: "Go back to the default scan folders")

                func run() throws {
                    ProjectPurgeSettings.scanFolders = ProjectPurgeSettings.defaultScanFolders
                    ProjectPurgeSettings.announceChange()
                    print("Restored the default scan folders.")
                    Foundation.exit(0)
                }
            }

            private static func save(_ folders: [String], outcomes: [ProjectScanFolderEditor.Outcome]) -> Never {
                if folders != ProjectPurgeSettings.scanFolders {
                    ProjectPurgeSettings.scanFolders = folders
                    ProjectPurgeSettings.announceChange()
                }
                outcomes.forEach { print($0.message) }
                Foundation.exit(outcomes.contains(where: \.isFailure) ? 1 : 0)
            }
        }

        // MARK: activity-days

        struct ActivityDays: ParsableCommand {
            static var configuration = CommandConfiguration(
                commandName: "activity-days",
                abstract: "Leave build folders changed within this many days unticked"
            )

            @Argument(help: "Days (0-365)")
            var days: Int

            func validate() throws {
                guard (0...365).contains(days) else { throw ValidationError("Days must be between 0 and 365.") }
            }

            func run() throws {
                ProjectPurgeSettings.activityDays = days
                ProjectPurgeSettings.announceChange()
                print("Build folders changed in the last \(days) day(s) are left unticked.")
                Foundation.exit(0)
            }
        }

        // MARK: cloud-storage

        struct CloudStorage: ParsableCommand {
            static var configuration = CommandConfiguration(
                commandName: "cloud-storage",
                abstract: "Also scan ~/Library/CloudStorage for build folders"
            )

            @Argument(help: "on or off")
            var state: SettingSwitch

            func run() throws {
                ProjectPurgeSettings.includeCloudStorage = state.isOn
                ProjectPurgeSettings.announceChange()
                print("Scanning cloud storage folders: \(state.rawValue)")
                Foundation.exit(0)
            }
        }

        // MARK: installer-watcher

        struct InstallerWatcher: ParsableCommand {
            static var configuration = CommandConfiguration(
                commandName: "installer-watcher",
                abstract: "Offer to clear an app's installer after the app is installed (runs Sentinel)"
            )

            @Argument(help: "on or off")
            var state: SettingSwitch

            func run() throws {
                UserDefaults.standard.set(state.isOn, forKey: AxoCleanerIdentity.sentinelInstallersSettingKey)
                SentinelRegistration.sync()
                print("Offer to clear installers after installing an app: \(state.rawValue)")
                Foundation.exit(0)
            }
        }
    }
}

private func printFolders(_ folders: [String], indent: String = "") {
    if folders.isEmpty { print("\(indent)(none)") }
    for folder in folders {
        let missing = ProjectScanFolderEditor.canonicalPath(of: folder) == nil ? "  (not on this Mac)" : ""
        print("\(indent)\(folder)\(missing)")
    }
}
