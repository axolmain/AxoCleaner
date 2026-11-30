//
//  InstallerSweepModel.swift
//  AxoCleaner
//
//  Shared state for the Installers page: scan results survive page switches,
//  and the Sentinel deep link can ask for a fresh scan with an app highlighted.
//

import AlinFoundation
import Foundation
import SwiftUI

@MainActor
final class InstallerSweepModel: ObservableObject {
    static let shared = InstallerSweepModel()

    @Published private(set) var items: [InstallerItem] = []
    @Published private(set) var status: CleanupScanStatus = .complete
    @Published private(set) var lastScan: Date?
    @Published private(set) var isScanning = false
    @Published private(set) var isVerifying = false
    @Published var selection: Set<String> = []
    /// Notes from disk-image verification, by item path.
    @Published private(set) var verificationNotes: [String: String] = [:]
    /// Set by the Sentinel deep link: installers matching this app are highlighted.
    @Published var highlightedAppPath: String?
    /// The Trash batch from the most recent move, for "Empty from Trash Now".
    @Published var lastTrashGroup: URL?

    private var index = InstalledAppIndex(apps: [])
    private let source = CurrentPage.installers.title

    func scan() {
        guard !isScanning else { return }
        isScanning = true
        GlobalConsoleManager.shared.appendOutput("Scanning for installer files...\n", source: source)
        Task.detached(priority: .userInitiated) {
            let index = InstalledAppIndex.load()
            let result = InstallerSweeper.scan(index: index)
            await MainActor.run {
                self.apply(result, index: index)
            }
        }
    }

    private func apply(_ result: InstallerScanResult, index: InstalledAppIndex) {
        self.index = index
        items = result.items
        status = result.status
        lastScan = result.finishedAt
        verificationNotes = [:]
        isScanning = false
        selection = Set(result.items.filter { InstallerSweeper.isPreselected($0, scanStatus: result.status) }.map(\.id))
        let total = result.items.reduce(Int64(0)) { $0 + $1.size }
        GlobalConsoleManager.shared.appendOutput(
            "✓ Found \(result.items.count) installer file(s), \(formatByte(size: total).human)\n", source: source)
        for reason in result.status.reasons {
            GlobalConsoleManager.shared.appendOutput("⚠️ \(reason)\n", source: source)
        }
    }

    func isHighlighted(_ item: InstallerItem) -> Bool {
        guard let highlightedAppPath, let match = item.match else { return false }
        return match.appPath == highlightedAppPath
    }

    // MARK: - Disk image verification

    var unverifiedDiskImages: [InstallerItem] {
        items.filter { $0.kind == .diskImage && $0.match?.verifiedByBundleID != true && verificationNotes[$0.id] == nil }
    }

    func verifyDiskImages() {
        let targets = unverifiedDiskImages
        guard !targets.isEmpty, !isVerifying else { return }
        isVerifying = true
        let index = self.index
        GlobalConsoleManager.shared.appendOutput("Opening \(targets.count) disk image(s) read-only to check their apps...\n", source: source)
        Task.detached(priority: .userInitiated) {
            for item in targets {
                let outcome: (InstallerMatch?, String?)
                do {
                    let apps = try DiskImageInspector.bundledApps(in: item.url)
                    if let match = index.match(bundledApps: apps) {
                        outcome = (match, nil)
                    } else if apps.isEmpty {
                        outcome = (item.match, String(localized: "No app inside"))
                    } else {
                        outcome = (nil, String(localized: "Its app isn't installed"))
                    }
                } catch {
                    outcome = (item.match, error.localizedDescription)
                }
                await MainActor.run {
                    self.updateVerification(item, match: outcome.0, note: outcome.1)
                }
            }
            await MainActor.run {
                self.isVerifying = false
                GlobalConsoleManager.shared.appendOutput("✓ Finished checking disk images\n", source: self.source)
            }
        }
    }

    private func updateVerification(_ item: InstallerItem, match: InstallerMatch?, note: String?) {
        guard let position = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[position].match = match
        verificationNotes[item.id] = note ?? String(localized: "Checked")
        if InstallerSweeper.isPreselected(items[position], scanStatus: status) {
            selection.insert(item.id)
        } else if match?.relation != .installedSameOrNewer {
            selection.remove(item.id)
        }
    }

    // MARK: - Trash

    func moveSelectionToTrash() {
        let chosen = items.filter { selection.contains($0.id) }
        guard !chosen.isEmpty else { return }
        GlobalConsoleManager.shared.appendOutput("Moving \(chosen.count) installer file(s) to Trash...\n", source: source)
        Task.detached(priority: .userInitiated) {
            let outcome = CleanupTrash.moveToTrash(chosen.map { ($0.url, $0.identity) }, kind: .installerFile, groupName: InstallerSweeper.trashGroupName)
            await MainActor.run {
                self.report(outcome)
                self.lastTrashGroup = outcome.trashGroup ?? self.lastTrashGroup
                let gone = Set((outcome.moved + outcome.missing).map(\.path))
                self.items.removeAll { gone.contains($0.id) }
                self.selection.subtract(gone)
            }
        }
    }

    private func report(_ outcome: CleanupTrashOutcome) {
        let moved = outcome.moved.count
        GlobalConsoleManager.shared.appendOutput("✓ Moved \(moved) installer file(s) to Trash\n", source: source)
        for url in outcome.changed {
            GlobalConsoleManager.shared.appendOutput("Skipped \(url.lastPathComponent): changed since the scan\n", source: source)
        }
        for url in outcome.missing {
            GlobalConsoleManager.shared.appendOutput("Skipped \(url.lastPathComponent): no longer there\n", source: source)
        }
        for url in outcome.failed {
            GlobalConsoleManager.shared.appendOutput("⚠️ Couldn't move \(url.lastPathComponent) to Trash\n", source: source)
        }
        for url in outcome.protected {
            GlobalConsoleManager.shared.appendOutput("⚠️ Refused \(url.lastPathComponent): protected location\n", source: source)
        }
        if !outcome.changed.isEmpty || !outcome.failed.isEmpty {
            showCustomAlert(
                title: String(localized: "Some files were skipped"),
                message: String(localized: "\(outcome.changed.count) changed since the scan and \(outcome.failed.count) couldn't be moved. Scan again to see their current state."),
                style: .warning
            )
        }
    }

    func emptyLastTrashGroup() {
        guard let group = lastTrashGroup else { return }
        if CleanupTrash.emptyTrashGroup(group) {
            GlobalConsoleManager.shared.appendOutput("✓ Permanently deleted the last batch of installers from Trash\n", source: source)
            lastTrashGroup = nil
        } else {
            showCustomAlert(title: String(localized: "Couldn't empty from Trash"), message: String(localized: "The files may already be gone, or need to be removed in Finder."), style: .warning)
        }
    }
}
