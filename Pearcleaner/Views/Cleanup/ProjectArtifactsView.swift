//
//  ProjectArtifactsView.swift
//  AxoCleaner
//
//  The "Project Build Folders" view of the Developer page: rebuildable build
//  and dependency folders found in the user's code folders.
//

import AlinFoundation
import AppKit
import SwiftUI

struct ProjectArtifactsView: View {
    static let environmentName = "Project Build Folders"
    static let refreshNotification = Notification.Name("ProjectArtifactsViewShouldRefresh")

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("settings.interface.scrollIndicators") private var scrollIndicators: Bool = false
    @AppStorage(ProjectPurgeSettings.activityDaysKey) private var activityDays: Int = ProjectPurgeSettings.defaultActivityDays
    @AppStorage(ProjectPurgeSettings.includeCloudStorageKey) private var includeCloudStorage: Bool = false

    @State private var scanFolders: [String] = ProjectPurgeSettings.scanFolders
    @State private var result: ProjectScanResult?
    @State private var isScanning = false
    @State private var isTrashing = false
    @State private var selected: Set<String> = []
    @State private var collapsed: Set<String> = []
    @State private var searchText = ""
    @State private var showSettings = false
    @State private var lastBatch: (group: URL, count: Int, size: Int64, skipped: [String])?

    private var colors: ThemeColors { ThemeColors.shared(for: colorScheme) }

    private var visibleItems: [ProjectArtifactItem] {
        guard let items = result?.items else { return [] }
        guard !searchText.isEmpty else { return items }
        return items.filter { $0.candidate.url.path.localizedCaseInsensitiveContains(searchText) || $0.candidate.rule.ecosystem.localizedCaseInsensitiveContains(searchText) }
    }

    private var groups: [(project: String, items: [ProjectArtifactItem])] {
        let grouped = Dictionary(grouping: visibleItems, by: { $0.candidate.projectRoot.path })
        return grouped.keys.sorted().map { ($0, grouped[$0]!) }
    }

    private var selectedItems: [ProjectArtifactItem] {
        (result?.items ?? []).filter { selected.contains($0.id) }
    }

    private var selectableVisible: [ProjectArtifactItem] { visibleItems.filter(\.isSelectable) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                UtilitySearchField(prompt: "Search Build Folders", text: $searchText)
                Button {
                    showSettings.toggle()
                } label: {
                    Label("Scan Folders…", systemImage: "folder.badge.gearshape")
                }
                .buttonStyle(.bordered)
                .popover(isPresented: $showSettings, arrowEdge: .bottom) {
                    ProjectScanSettingsView(scanFolders: $scanFolders, activityDays: $activityDays,
                                            includeCloudStorage: $includeCloudStorage)
                }
            }
            .padding(.top, 5)

            statusHeader

            if let lastBatch {
                trashedBanner(lastBatch)
            }

            if isScanning && result == nil {
                UtilityPageStatus(title: "Scanning your code folders…")
            } else if let result, result.scanFolders.isEmpty {
                UtilityPageStatus(title: "No scan folders found", systemImage: "folder.badge.questionmark",
                                  detail: "Add the folders where you keep your code.",
                                  action: ("Choose Scan Folders…", { showSettings = true }))
            } else if visibleItems.isEmpty && !searchText.isEmpty {
                UtilityPageStatus(title: "No matching build folders", systemImage: "magnifyingglass",
                                  action: ("Clear Search", { searchText = "" }))
            } else if visibleItems.isEmpty {
                UtilityPageStatus(title: "No build folders found", systemImage: "checkmark.circle")
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(groups, id: \.project) { group in
                            let isCollapsed = collapsed.contains(group.project)
                            GroupBox {
                                if !isCollapsed {
                                    ForEach(group.items) { item in
                                        ProjectArtifactRow(item: item, activityDays: activityDays, isSelected: Binding(
                                            get: { selected.contains(item.id) },
                                            set: { if $0 { selected.insert(item.id) } else { selected.remove(item.id) } }
                                        ))
                                    }
                                }
                            }
                            .groupBoxStyle(.collapsible(
                                title: ProjectArtifactScanner.abbreviate(group.project),
                                count: group.items.count,
                                isCollapsed: isCollapsed,
                                onToggle: {
                                    if isCollapsed { collapsed.remove(group.project) } else { collapsed.insert(group.project) }
                                }
                            ))
                        }
                    }
                    .padding(.bottom, 10)
                }
                .scrollIndicators(scrollIndicators ? .automatic : .never)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !selected.isEmpty {
                selectionBar
            }
        }
        .onAppear {
            if result == nil { scan() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.refreshNotification)) { _ in scan() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: ProjectPurgeSettings.changedNotification)) { _ in
            // Changed from the command line: reload, then rescan if the folders didn't change
            // (a folder change rescans through onChange below).
            let stored = ProjectPurgeSettings.scanFolders
            if stored != scanFolders { scanFolders = stored } else { scan() }
        }
        .onChange(of: scanFolders) { folders in
            ProjectPurgeSettings.scanFolders = folders
            scan()
        }
        .onChange(of: includeCloudStorage) { _ in scan() }
        .onChange(of: activityDays) { _ in scan() }
    }

    // MARK: Header and banners

    @ViewBuilder
    private var statusHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let result {
                    let selectable = result.items.filter(\.isSelectable)
                    let total = selectable.compactMap { $0.inspection.size }.reduce(0, +)
                    Text("\(result.items.count) build folders · \(selectable.count) removable · \(formatByte(size: total).human)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(colors.secondaryText)
                }
                if isScanning {
                    ProgressView().controlSize(.small)
                    Text("Scanning…").font(.caption).foregroundStyle(colors.secondaryText)
                }
                Spacer()
                Text("Inactive means unchanged for \(activityDays) day\(activityDays == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(colors.secondaryText)
            }

            if let result, !result.status.isComplete {
                Label {
                    Text("Scan incomplete: \(result.status.reasons.joined(separator: "; ")). Results from those folders may be missing.")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.caption)
                .foregroundStyle(colors.primaryText)
            }
            if let result {
                ForEach(result.skippedFolders, id: \.path) { folder in
                    Text("Not scanned: \(folder.path) (\(folder.reason))")
                        .font(.caption)
                        .foregroundStyle(colors.secondaryText)
                }
            }
        }
        .padding(.vertical, 10)
    }

    private func trashedBanner(_ batch: (group: URL, count: Int, size: Int64, skipped: [String])) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "trash").foregroundStyle(colors.accent)
                Text("Moved \(batch.count) folder\(batch.count == 1 ? "" : "s") (\(formatByte(size: batch.size).human)) to the Trash. The space is freed when the Trash is emptied.")
                    .font(.callout)
                    .foregroundStyle(colors.primaryText)
                Spacer()
                Button("Empty from Trash Now") { confirmEmpty(batch.group) }
                    .buttonStyle(.bordered)
                Button {
                    lastBatch = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
            ForEach(batch.skipped, id: \.self) { line in
                Text(line).font(.caption).foregroundStyle(colors.secondaryText)
            }
        }
        .padding(10)
        .background(colors.secondaryBG.clipShape(RoundedRectangle(cornerRadius: 8)))
        .padding(.bottom, 10)
    }

    private var selectionBar: some View {
        HStack {
            Spacer()
            HStack(spacing: 10) {
                let allSelected = selectableVisible.allSatisfy { selected.contains($0.id) }
                Button(allSelected ? "Deselect All" : "Select All") {
                    if allSelected {
                        selected.subtract(selectableVisible.map(\.id))
                    } else {
                        selected.formUnion(selectableVisible.map(\.id))
                    }
                }
                .buttonStyle(ControlGroupButtonStyle(foregroundColor: colors.accent, shape: Capsule(style: .continuous),
                                                     level: .primary, skipControlGroup: true))

                Divider().frame(height: 10)

                let size = selectedItems.compactMap { $0.inspection.size }.reduce(0, +)
                Button("Move \(selected.count) to Trash (\(formatByte(size: size).human))") { confirmTrash() }
                    .disabled(isTrashing)
                    .buttonStyle(ControlGroupButtonStyle(foregroundColor: colors.accent, shape: Capsule(style: .continuous),
                                                         level: .primary, skipControlGroup: true))
            }
            .controlGroup(Capsule(style: .continuous), level: .primary)
            Spacer()
        }
        .padding([.horizontal, .bottom])
    }

    // MARK: Actions

    private func scan() {
        guard !isScanning else { return }
        isScanning = true
        var options = ProjectArtifactScanner.Options()
        options.scanFolders = scanFolders
        options.includeCloudStorage = includeCloudStorage
        options.activityDays = activityDays
        let source = CurrentPage.development.title
        Task.detached(priority: .userInitiated) {
            let scanned = ProjectArtifactScanner.scan(options) { message in
                Task { @MainActor in GlobalConsoleManager.shared.appendOutput(message, source: source) }
            }
            await MainActor.run {
                result = scanned
                selected = Set(scanned.items.filter(\.isPreselected).map(\.id))
                isScanning = false
                GlobalConsoleManager.shared.appendOutput("✓ Found \(scanned.items.count) build folder(s)\n", source: source)
            }
        }
    }

    private func confirmTrash() {
        let items = selectedItems
        guard !items.isEmpty else { return }
        let recent = items.filter { $0.isRecent != false }.count
        var message = "Move \(items.count) build folder\(items.count == 1 ? "" : "s") to the Trash? They can be rebuilt or reinstalled by their tools."
        if recent > 0 {
            message += " \(recent) of them changed recently or couldn't be checked for activity."
        }
        showCustomAlert(title: "Move Build Folders to Trash", message: message, style: .warning, onOk: { trash(items) })
    }

    private func trash(_ items: [ProjectArtifactItem]) {
        isTrashing = true
        let days = activityDays
        let source = CurrentPage.development.title
        Task.detached(priority: .userInitiated) {
            let check = ProjectArtifactScanner.recheck(items, activityDays: days)
            let outcome = CleanupTrash.moveToTrash(
                check.keep.compactMap { item in item.identity.map { (item.candidate.url, $0) } },
                kind: .projectBuildFolder,
                groupName: "Projects"
            )
            let movedPaths = Set(outcome.moved.map(\.path))
            let size = items.filter { movedPaths.contains($0.candidate.url.path) }.compactMap { $0.inspection.size }.reduce(0, +)
            let skipped = check.dropped.map { "Skipped \(ProjectArtifactScanner.abbreviate($0.item.candidate.url.path)): \($0.reason)" }
                + outcome.changed.map { "Skipped \(ProjectArtifactScanner.abbreviate($0.path)): changed since the scan" }
                + outcome.failed.map { "Couldn't move \(ProjectArtifactScanner.abbreviate($0.path)) to the Trash" }
                + outcome.protected.map { "Refused \(ProjectArtifactScanner.abbreviate($0.path)): protected location" }
            await MainActor.run {
                isTrashing = false
                if let group = outcome.trashGroup {
                    lastBatch = (group, outcome.moved.count, size, skipped)
                } else if !skipped.isEmpty {
                    showCustomAlert(title: "Nothing Moved", message: skipped.joined(separator: "\n"), style: .informational)
                }
                GlobalConsoleManager.shared.appendOutput("✓ Moved \(outcome.moved.count) build folder(s) to the Trash\n", source: source)
                scan()
            }
        }
    }

    private func confirmEmpty(_ group: URL) {
        showCustomAlert(
            title: "Empty from Trash",
            message: "Permanently delete the build folders moved to the Trash in this batch? This can't be undone, but the folders can be rebuilt.",
            style: .warning,
            onOk: {
                Task.detached(priority: .userInitiated) {
                    let emptied = CleanupTrash.emptyTrashGroup(group)
                    await MainActor.run {
                        if emptied {
                            lastBatch = nil
                        } else {
                            showCustomAlert(title: "Couldn't Empty", message: "The batch couldn't be removed from the Trash. Empty it in Finder instead.", style: .warning)
                        }
                    }
                }
            }
        )
    }
}

// MARK: - Row

private struct ProjectArtifactRow: View {
    let item: ProjectArtifactItem
    let activityDays: Int
    @Binding var isSelected: Bool
    @Environment(\.colorScheme) private var colorScheme

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    var body: some View {
        let colors = ThemeColors.shared(for: colorScheme)
        HStack(spacing: 15) {
            Button { isSelected.toggle() } label: {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? .blue : colors.secondaryText)
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .disabled(!item.isSelectable)
            .opacity(item.isSelectable ? 1 : 0.35)
            .help(item.isSelectable ? "Select" : (item.verdict.reason ?? ""))

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([item.candidate.url])
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(colors.accent)
                    .help("Show in Finder")

                    Text(item.candidate.displayName)
                        .font(.headline)
                        .foregroundStyle(item.isSelectable ? colors.primaryText : colors.secondaryText)

                    Text(item.candidate.rule.ecosystem)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(colors.secondaryBG.opacity(0.8).clipShape(Capsule()))
                        .foregroundStyle(colors.secondaryText)

                    Spacer()

                    Text(item.inspection.size.map { formatByte(size: $0).human } ?? "Unknown size")
                        .monospacedDigit()
                        .foregroundStyle(colors.secondaryText)
                }

                HStack(spacing: 6) {
                    Text(relativePath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    statusLabel
                }
                .font(.caption)
                .foregroundStyle(colors.secondaryText)
            }
            .frame(maxWidth: .infinity)
            .padding()
            .background(colors.secondaryBG.clipShape(RoundedRectangle(cornerRadius: 8)))
        }
    }

    private var relativePath: String {
        let root = item.candidate.projectRoot.path
        let path = item.candidate.url.path
        return ProjectPaths.isWithin(path, root) && path != root ? String(path.dropFirst(root.count + 1)) : path
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch item.verdict {
        case .protected(let reason):
            Label("Protected: \(reason)", systemImage: "lock.fill")
        case .unknown(let reason):
            Label(reason.prefix(1).uppercased() + reason.dropFirst(), systemImage: "questionmark.circle")
        case .deletable:
            if item.candidate.isCloud {
                Label("In cloud storage", systemImage: "icloud")
            } else if item.isRecent == true, let last = item.lastActivity {
                Label("Changed \(Self.relative.localizedString(for: last, relativeTo: Date()))", systemImage: "clock")
                    .foregroundStyle(.orange)
            } else if item.isRecent == nil {
                Label("Activity unknown", systemImage: "questionmark.circle")
            } else if let last = item.lastActivity {
                Text("Last changed \(Self.relative.localizedString(for: last, relativeTo: Date()))")
            }
        }
    }
}

// MARK: - Settings popover

private struct ProjectScanSettingsView: View {
    @Binding var scanFolders: [String]
    @Binding var activityDays: Int
    @Binding var includeCloudStorage: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Scan Folders").font(.headline)
            Text("AxoCleaner looks for build folders up to six levels inside these folders. Missing folders are skipped.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(scanFolders, id: \.self) { folder in
                    HStack {
                        Image(systemName: FileManager.default.fileExists(atPath: (folder as NSString).expandingTildeInPath) ? "folder" : "folder.badge.questionmark")
                            .foregroundStyle(.secondary)
                        Text(folder).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button {
                            scanFolders.removeAll { $0 == folder }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain)
                        .help("Remove")
                    }
                }
            }

            HStack {
                Button("Add Folder…", action: addFolder)
                Button("Restore Defaults") { scanFolders = ProjectPurgeSettings.defaultScanFolders }
            }

            Divider()

            Stepper(value: $activityDays, in: 1...90) {
                Text("Leave folders changed in the last \(activityDays) day\(activityDays == 1 ? "" : "s") unticked")
            }
            Toggle("Also scan cloud storage folders (~/Library/CloudStorage)", isOn: $includeCloudStorage)
            Text("Online-only files are never downloaded, and cloud folders are never ticked automatically.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .frame(width: 380)
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        let result = ProjectScanFolderEditor.add(panel.urls.map(\.path), to: scanFolders)
        scanFolders = result.folders
        let refused = result.outcomes.filter(\.isFailure).map(\.message)
        if !refused.isEmpty {
            showCustomAlert(title: "Some Folders Weren't Added", message: refused.joined(separator: "\n"), style: .informational)
        }
    }
}
