//
//  InstallersView.swift
//  AxoCleaner
//
//  Lists installer files (disk images, packages, installer archives) and
//  moves the chosen ones to the Trash.
//

import AlinFoundation
import SwiftUI

struct InstallersView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var model = InstallerSweepModel.shared
    @ObservedObject private var consoleManager = GlobalConsoleManager.shared
    @State private var searchText = ""
    @State private var collapsedGroups: Set<String> = []
    @AppStorage("settings.interface.scrollIndicators") private var scrollIndicators: Bool = false

    private enum InstallerGroup: String, CaseIterable {
        case installed, old, other

        var title: String {
            switch self {
            case .installed: return String(localized: "Already Installed")
            case .old: return String(localized: "Older Than \(InstallerSweeper.oldAfterDays) Days")
            case .other: return String(localized: "Other Installers")
            }
        }

        var icon: String {
            switch self {
            case .installed: return "checkmark.seal"
            case .old: return "clock"
            case .other: return "shippingbox"
            }
        }
    }

    private func group(of item: InstallerItem) -> InstallerGroup {
        if item.match?.relation == .installedSameOrNewer { return .installed }
        return item.isOld() ? .old : .other
    }

    private var filteredItems: [InstallerItem] {
        guard !searchText.isEmpty else { return model.items }
        return model.items.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || ($0.match?.appName.localizedCaseInsensitiveContains(searchText) ?? false)
                || ($0.downloadedFromHost?.localizedCaseInsensitiveContains(searchText) ?? false)
        }
    }

    private var colors: ThemeColors { ThemeColors.shared(for: colorScheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            UtilitySearchField(prompt: "Search Installers", text: $searchText)
                .padding(.top, 5)

            if !model.items.isEmpty {
                statsHeader
                if !model.status.isComplete { partialBanner.padding(.bottom, 10) }
                if model.lastTrashGroup != nil { trashBanner.padding(.bottom, 10) }

                if filteredItems.isEmpty {
                    UtilityPageStatus(title: "No matching installers", systemImage: "magnifyingglass",
                                      action: ("Clear Search", { searchText = "" }))
                } else {
                    list
                }
            } else if model.isScanning {
                UtilityPageStatus(title: "Looking for installers...")
            } else {
                VStack(spacing: 10) {
                    if !model.status.isComplete { partialBanner }
                    if model.lastTrashGroup != nil { trashBanner }
                    UtilityPageStatus(
                        title: "No installer files found",
                        systemImage: "shippingbox",
                        detail: "Disk images, installer packages and zipped app downloads in Downloads, Desktop, Documents, Shared, iCloud Drive Downloads and Mail show up here."
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
        .safeAreaInset(edge: .bottom) {
            if !model.selection.isEmpty { selectionBar }
        }
        .onAppear {
            if model.lastScan == nil { model.scan() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("InstallersViewShouldRefresh"))) { _ in
            model.scan()
        }
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar { toolbar }
    }

    // MARK: - Pieces

    private var statsHeader: some View {
        HStack {
            let total = filteredItems.reduce(Int64(0)) { $0 + $1.size }
            Text("\(filteredItems.count) file\(filteredItems.count == 1 ? "" : "s") • \(formatByte(size: total).human)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(colors.secondaryText)
            if model.isScanning || model.isVerifying {
                Text(model.isVerifying ? "Checking disk images..." : "Scanning...")
                    .font(.caption)
                    .foregroundStyle(colors.secondaryText)
            }
            Spacer()
            if let lastScan = model.lastScan {
                TimelineView(.periodic(from: lastScan, by: 1.0)) { _ in
                    Text("Updated \(formatRelativeTime(lastScan))")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(colors.secondaryText)
                }
            }
        }
        .padding(.vertical)
    }

    private var partialBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("The scan didn't finish, so nothing was selected for you.")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(colors.primaryText)
                ForEach(model.status.reasons.prefix(4), id: \.self) { reason in
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(colors.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer()
        }
        .padding(10)
        .background(colors.secondaryBG.clipShape(RoundedRectangle(cornerRadius: 8)))
    }

    private var trashBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "trash")
                .foregroundStyle(colors.accent)
            Text("The last batch is in the Trash. Its space is freed once it's deleted from there.")
                .font(.callout)
                .foregroundStyle(colors.primaryText)
            Spacer()
            Button("Empty from Trash Now") {
                showCustomAlert(
                    title: String(localized: "Delete permanently?"),
                    message: String(localized: "This permanently deletes the installers you just moved to the Trash. It can't be undone."),
                    style: .warning,
                    onOk: { model.emptyLastTrashGroup() }
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button {
                model.lastTrashGroup = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(colors.secondaryText)
            .help("Dismiss")
        }
        .padding(10)
        .background(colors.secondaryBG.clipShape(RoundedRectangle(cornerRadius: 8)))
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(InstallerGroup.allCases, id: \.self) { group in
                    let groupItems = filteredItems.filter { self.group(of: $0) == group }
                    if !groupItems.isEmpty {
                        let isCollapsed = collapsedGroups.contains(group.rawValue)
                        GroupBox {
                            if !isCollapsed {
                                ForEach(groupItems) { item in
                                    InstallerRowView(
                                        item: item,
                                        note: model.verificationNotes[item.id],
                                        isHighlighted: model.isHighlighted(item),
                                        isSelected: Binding(
                                            get: { model.selection.contains(item.id) },
                                            set: { selected in
                                                if selected { model.selection.insert(item.id) } else { model.selection.remove(item.id) }
                                            }
                                        )
                                    )
                                }
                            }
                        }
                        .groupBoxStyle(.collapsible(
                            icon: group.icon,
                            title: group.title,
                            count: groupItems.count,
                            isCollapsed: isCollapsed,
                            onToggle: {
                                if isCollapsed { collapsedGroups.remove(group.rawValue) } else { collapsedGroups.insert(group.rawValue) }
                            }
                        ))
                    }
                }
            }
        }
        .scrollIndicators(scrollIndicators ? .automatic : .never)
    }

    private var selectionBar: some View {
        HStack {
            Spacer()
            HStack(spacing: 10) {
                let visibleIDs = Set(filteredItems.map(\.id))
                let allSelected = !visibleIDs.isEmpty && visibleIDs.isSubset(of: model.selection)
                Button(allSelected ? "Deselect All" : "Select All") {
                    if allSelected {
                        model.selection.subtract(visibleIDs)
                    } else {
                        model.selection.formUnion(visibleIDs)
                    }
                }
                .buttonStyle(ControlGroupButtonStyle(
                    foregroundColor: colors.accent,
                    shape: Capsule(style: .continuous),
                    level: .primary,
                    skipControlGroup: true
                ))

                Divider().frame(height: 10)

                let selectedSize = model.items.filter { model.selection.contains($0.id) }.reduce(Int64(0)) { $0 + $1.size }
                Button("Move \(model.selection.count) to Trash (\(formatByte(size: selectedSize).human))") {
                    showCustomAlert(
                        title: String(localized: "Move to Trash?"),
                        message: String(localized: "\(model.selection.count) installer file(s) will be moved to the Trash. You can put them back from Delete History."),
                        style: .warning,
                        onOk: { model.moveSelectionToTrash() }
                    )
                }
                .buttonStyle(ControlGroupButtonStyle(
                    foregroundColor: colors.accent,
                    shape: Capsule(style: .continuous),
                    level: .primary,
                    skipControlGroup: true
                ))
            }
            .controlGroup(Capsule(style: .continuous), level: .primary)
            Spacer()
        }
        .padding([.horizontal, .bottom])
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        TahoeToolbarItem(placement: .navigation) {
            VStack(alignment: .leading) {
                Text("Installers").foregroundStyle(colors.primaryText).font(.title2).fontWeight(.bold)
                Text("Clear out disk images and installers you've already used")
                    .font(.callout).foregroundStyle(colors.secondaryText)
            }
        }

        ToolbarItem { Spacer() }

        TahoeToolbarItem(isGroup: true) {
            Button {
                withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                    consoleManager.showConsole.toggle()
                }
            } label: {
                Label("Console", systemImage: consoleManager.showConsole ? "terminal.fill" : "terminal")
            }
            .help("Toggle console output")

            Button {
                model.verifyDiskImages()
            } label: {
                Label("Verify Disk Images", systemImage: "checkmark.seal")
            }
            .labelStyle(.titleAndIcon)
            .disabled(model.isScanning || model.isVerifying || model.unverifiedDiskImages.isEmpty)
            .help("Open each disk image read-only to confirm which installed app it holds")

            Button {
                model.scan()
            } label: {
                Label("Refresh", systemImage: "arrow.counterclockwise")
            }
            .disabled(model.isScanning)
        }
    }
}

struct InstallerRowView: View {
    @Environment(\.colorScheme) private var colorScheme
    let item: InstallerItem
    let note: String?
    let isHighlighted: Bool
    @Binding var isSelected: Bool

    var body: some View {
        let colors = ThemeColors.shared(for: colorScheme)
        HStack(spacing: 15) {
            Button(action: { isSelected.toggle() }) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? .blue : colors.secondaryText)
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSelected ? "Deselect \(item.name)" : "Select \(item.name)")

            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path))
                    .resizable()
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name)
                        .font(.headline)
                        .foregroundStyle(colors.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        Text(details)
                            .font(.caption)
                            .foregroundStyle(colors.secondaryText)
                            .lineLimit(1)
                        ForEach(badges, id: \.self) { badge in
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(colors.accent.opacity(0.15)))
                                .foregroundStyle(colors.accent)
                        }
                    }
                }

                Spacer()

                Text(formatByte(size: item.size).human)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(colors.secondaryText)

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
                } label: {
                    Image(systemName: "magnifyingglass.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(colors.accent)
                .help("Show in Finder")
            }
            .padding(10)
            .background(colors.secondaryBG.clipShape(RoundedRectangle(cornerRadius: 8)))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(colors.accent, lineWidth: isHighlighted ? 2 : 0)
            )
        }
    }

    private var details: String {
        var parts = [item.kind.displayName, item.source.label]
        if let days = item.ageDays() {
            parts.append(days == 0 ? String(localized: "today") : String(localized: "\(days) days old"))
        }
        if let host = item.downloadedFromHost { parts.append(host) }
        if let note { parts.append(note) }
        return parts.joined(separator: " • ")
    }

    private var badges: [String] {
        guard let match = item.match else { return [] }
        var result: [String] = []
        switch match.relation {
        case .installedSameOrNewer:
            result.append(String(localized: "Installed: \(match.appName)"))
        case .installerNewer:
            result.append(String(localized: "Newer than installed \(match.appName)"))
        case .versionUnknown:
            result.append(String(localized: "Matches \(match.appName)"))
        }
        if match.verifiedByBundleID { result.append(String(localized: "Verified")) }
        return result
    }
}
