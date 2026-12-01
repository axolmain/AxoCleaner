//
//  ToolchainsView.swift
//  AxoCleaner
//
//  The Toolchains page: every language install on this Mac, who installed it,
//  which one each command runs, what uses it, and what looks wrong.
//  Languages are listed down the side; the detail shows one language as a
//  grid of who installed which version, with a map of what uses each install.
//  This page only reads and explains; it removes nothing.
//

import AlinFoundation
import AppKit
import SwiftUI

@MainActor
final class ToolchainsModel: ObservableObject {
    static let shared = ToolchainsModel()

    @Published private(set) var report: ToolchainReport?
    @Published private(set) var isScanning = false
    @Published private(set) var lastScan: Date?

    func scan() {
        guard !isScanning else { return }
        isScanning = true
        let source = CurrentPage.toolchains.title
        GlobalConsoleManager.shared.appendOutput("Reading installed languages and runtimes...\n", source: source)
        Task.detached(priority: .userInitiated) {
            // An app started from the Dock doesn't have the shell's PATH, so the shell is asked for it.
            let options = ToolchainScanner.Options(environment: .fromUserShell())
            let scanned = ToolchainScanner.scan(options) { message in
                Task { @MainActor in GlobalConsoleManager.shared.appendOutput(message, source: source) }
            }
            await MainActor.run {
                self.report = scanned
                self.lastScan = Date()
                self.isScanning = false
                GlobalConsoleManager.shared.appendOutput(
                    "✓ Found \(scanned.installs.count) install(s) and \(scanned.findings.count) finding(s)\n", source: source)
            }
        }
    }
}

// MARK: - Page

struct ToolchainsView: View {
    static let refreshNotification = NSNotification.Name("ToolchainsViewShouldRefresh")
    private static let pathKey = "path"

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var model = ToolchainsModel.shared
    @ObservedObject private var consoleManager = GlobalConsoleManager.shared
    @State private var selection: String?
    @AppStorage("settings.interface.scrollIndicators") private var scrollIndicators: Bool = false

    private var colors: ThemeColors { ThemeColors.shared(for: colorScheme) }

    private func languages(_ report: ToolchainReport) -> [ToolchainLanguage] {
        ToolchainLanguage.allCases.filter { language in
            report.installs.contains { $0.language == language } || report.stores.contains { $0.language == language }
        }
    }

    /// The chosen entry, or the first language with a problem, or the first language.
    private func current(_ report: ToolchainReport) -> String {
        let available = languages(report)
        if let selection, selection == Self.pathKey || available.contains(where: { $0.rawValue == selection }) { return selection }
        let troubled = available.first { language in
            report.findings.contains { $0.language == language && $0.severity == .problem }
        }
        return (troubled ?? available.first)?.rawValue ?? Self.pathKey
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let report = model.report {
                statsHeader(report)
                notices(report)
                if report.installs.isEmpty && report.stores.isEmpty {
                    UtilityPageStatus(title: "No language installs found", systemImage: "wrench.and.screwdriver",
                                      detail: ".NET, Python, Node.js, Rust and Java installs show up here.")
                } else {
                    let chosen = current(report)
                    HStack(alignment: .top, spacing: 16) {
                        sidebar(report, chosen: chosen)
                            .frame(width: 210)
                        ScrollView {
                            Group {
                                if let language = ToolchainLanguage(rawValue: chosen) {
                                    ToolchainLanguageDetail(report: report, language: language)
                                        .id(chosen)
                                } else {
                                    ToolchainPathDetail(report: report)
                                }
                            }
                            .padding(.bottom, 12)
                        }
                        .scrollIndicators(scrollIndicators ? .automatic : .never)
                    }
                }
            } else {
                UtilityPageStatus(title: "Reading your toolchains...")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
        .onAppear {
            if model.report == nil { model.scan() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.refreshNotification)) { _ in
            model.scan()
        }
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar { toolbar }
    }

    // MARK: Sidebar

    private func sidebar(_ report: ToolchainReport, chosen: String) -> some View {
        ScrollView {
            VStack(spacing: 6) {
                ForEach(languages(report), id: \.self) { language in
                    let installs = report.installs(for: language)
                    let findings = report.findings.filter { $0.language == language }
                    let size = installs.compactMap(\.size).reduce(0, +)
                        + report.stores.filter { $0.language == language }.compactMap(\.size).reduce(0, +)
                    ToolchainSidebarItem(
                        title: language.title,
                        subtitle: ToolchainsView.runsSummary(installs),
                        footnote: "\(installs.count) install\(installs.count == 1 ? "" : "s") • \(formatByte(size: size).human)",
                        issueCount: findings.count,
                        hasProblem: findings.contains { $0.severity == .problem },
                        isSelected: chosen == language.rawValue,
                        action: { selection = language.rawValue }
                    )
                }
                let pathFindings = report.findings.filter { $0.language == nil }
                ToolchainSidebarItem(
                    title: String(localized: "Shell PATH"),
                    subtitle: String(localized: "\(Set(report.pathEntries).count) folders, in order"),
                    footnote: nil,
                    issueCount: pathFindings.count,
                    hasProblem: false,
                    isSelected: chosen == Self.pathKey,
                    action: { selection = Self.pathKey }
                )
            }
        }
        .scrollIndicators(.never)
    }

    /// "Runs 11.0.100", from the install a plain command reaches.
    static func runsSummary(_ installs: [ToolchainInstall]) -> String {
        let active = installs.filter { if case .active = $0.reach { return true } else { return false } }
        if let install = active.first(where: \.isSelectable) ?? active.first {
            return String(localized: "Runs \(install.version)")
        }
        if installs.contains(where: { $0.reach == .unknown }) { return String(localized: "PATH unknown") }
        return installs.isEmpty ? String(localized: "Caches only") : String(localized: "Nothing on PATH")
    }

    // MARK: Header

    private func statsHeader(_ report: ToolchainReport) -> some View {
        HStack {
            let installed = report.installs.compactMap(\.size).reduce(0, +)
            let cached = report.stores.compactMap(\.size).reduce(0, +)
            Text("\(report.installs.count) installs (\(formatByte(size: installed).human)) • caches \(formatByte(size: cached).human) • \(report.findings.count) finding\(report.findings.count == 1 ? "" : "s")")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(colors.secondaryText)
            if model.isScanning {
                ProgressView().controlSize(.small)
                Text("Scanning...").font(.caption).foregroundStyle(colors.secondaryText)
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
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func notices(_ report: ToolchainReport) -> some View {
        if !report.status.isComplete {
            notice(icon: "exclamationmark.triangle", tint: .orange,
                   title: String(localized: "Not everything could be read."), lines: report.status.reasons)
        }
        if !report.usersStatus.isComplete {
            notice(icon: "questionmark.circle", tint: colors.secondaryText,
                   title: String(localized: "What uses each install couldn't be fully checked, so an install with nothing shown using it may still be in use."),
                   lines: report.usersStatus.reasons)
        }
    }

    private func notice(icon: String, tint: Color, title: String, lines: [String]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(colors.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(lines.prefix(3), id: \.self) { line in
                    Text(line)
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
        .padding(.bottom, 10)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        TahoeToolbarItem(placement: .navigation) {
            VStack(alignment: .leading) {
                Text("Toolchains").foregroundStyle(colors.primaryText).font(.title2).fontWeight(.bold)
                Text("Languages and runtimes on this Mac, who installed them and what uses them")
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
                model.scan()
            } label: {
                Label("Refresh", systemImage: "arrow.counterclockwise")
            }
            .disabled(model.isScanning)
        }
    }
}

// MARK: - Shared pieces

private func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

private func reachTint(_ reach: ToolchainReach) -> Color {
    switch reach {
    case .active: return .green
    case .shadowed: return .orange
    case .available: return .blue
    case .offPath, .unknown: return .gray
    }
}

/// The short name on an install's chip: the kind matters for .NET, where one
/// version line holds an SDK and two runtimes.
private func chipLabel(_ install: ToolchainInstall) -> String {
    switch install.component {
    case .sdk: return "SDK \(install.version)"
    case .runtime where install.language == .dotnet: return "Runtime \(install.version)"
    case .aspNetRuntime: return "ASP.NET \(install.version)"
    case .pypy: return "PyPy \(install.version)"
    default: return install.version
    }
}

private struct ToolchainSidebarItem: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let subtitle: String
    let footnote: String?
    let issueCount: Int
    let hasProblem: Bool
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        let colors = ThemeColors.shared(for: colorScheme)
        Button(action: action) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).foregroundStyle(colors.primaryText)
                    Text(subtitle).font(.caption).foregroundStyle(colors.secondaryText).lineLimit(1)
                    if let footnote {
                        Text(footnote).font(.caption2).monospacedDigit().foregroundStyle(colors.secondaryText).lineLimit(1)
                    }
                }
                Spacer()
                if issueCount > 0 {
                    Text("\(issueCount)")
                        .font(.caption2.weight(.bold))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill((hasProblem ? Color.orange : colors.accent).opacity(0.2)))
                        .foregroundStyle(hasProblem ? Color.orange : colors.accent)
                        .accessibilityLabel("\(issueCount) findings")
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(isSelected ? colors.accent.opacity(0.18) : colors.secondaryBG))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(colors.accent, lineWidth: isSelected ? 1.5 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct ToolchainSectionTitle: View {
    @Environment(\.colorScheme) private var colorScheme
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(.caption.weight(.semibold))
            .foregroundStyle(ThemeColors.shared(for: colorScheme).secondaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
    }
}

private struct ToolchainChip: View {
    let install: ToolchainInstall
    let isOld: Bool
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        let tint = reachTint(install.reach)
        Button(action: action) {
            Text(chipLabel(install))
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(tint.opacity(isOld ? 0.08 : 0.2)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(tint, lineWidth: isSelected ? 2 : 0))
                .foregroundStyle(isOld ? Color.secondary : Color.primary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(install.title) • \(install.source.label) • \(install.reach.label)\(isOld ? " • older version" : "")")
        .accessibilityLabel("\(install.title), \(install.source.label), \(install.reach.label)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct ToolchainConnector: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

// MARK: - One language

private struct ToolchainLanguageDetail: View {
    @Environment(\.colorScheme) private var colorScheme
    let report: ToolchainReport
    let language: ToolchainLanguage
    @State private var selectedInstall: String?
    @State private var expandedFindings: Set<String> = []

    private var colors: ThemeColors { ThemeColors.shared(for: colorScheme) }
    private var installs: [ToolchainInstall] { report.installs(for: language) }
    private var stores: [ToolchainStore] { report.stores.filter { $0.language == language } }
    private var findings: [ToolchainFinding] { report.findings.filter { $0.language == language } }

    /// Installs a finding calls an older version.
    private var oldPaths: Set<String> {
        Set(findings.filter { $0.kind == .supersededVersion }.flatMap(\.paths))
    }

    private func isOld(_ install: ToolchainInstall) -> Bool {
        oldPaths.contains(install.location.path) || oldPaths.contains(install.claimRoot.path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            runsStrip
            if !findings.isEmpty {
                ToolchainSectionTitle(text: String(localized: "Findings"))
                VStack(spacing: 6) {
                    ForEach(findings) { finding in
                        ToolchainFindingRow(finding: finding, isExpanded: expandedFindings.contains(finding.id)) {
                            if expandedFindings.contains(finding.id) { expandedFindings.remove(finding.id) } else { expandedFindings.insert(finding.id) }
                        }
                    }
                }
            }
            if !installs.isEmpty {
                ToolchainSectionTitle(text: String(localized: "Who installed which version"))
                grid
                legend
                if let chosen = installs.first(where: { $0.id == selectedInstall }) {
                    ToolchainInspector(install: chosen, isOld: isOld(chosen), usersKnown: report.usersStatus.isComplete,
                                       findings: findings.filter { $0.paths.contains(chosen.location.path) || $0.paths.contains(chosen.claimRoot.path) },
                                       onClose: { selectedInstall = nil })
                }
                ToolchainSectionTitle(text: String(localized: "What uses what"))
                usesMap
            }
            if !stores.isEmpty {
                ToolchainSectionTitle(text: String(localized: "Caches"))
                VStack(spacing: 6) {
                    ForEach(stores) { ToolchainStoreRow(store: $0) }
                }
            }
        }
    }

    // MARK: Header and what runs

    private var header: some View {
        let installed = installs.compactMap(\.size).reduce(0, +)
        let cached = stores.compactMap(\.size).reduce(0, +)
        let total = max(installed + cached, 1)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(language.title).font(.title2.weight(.bold)).foregroundStyle(colors.primaryText)
                Spacer()
                Text(formatByte(size: installed + cached).human)
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(colors.primaryText)
            }
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 3).fill(colors.accent)
                        .frame(width: max(2, proxy.size.width * CGFloat(installed) / CGFloat(total)))
                    RoundedRectangle(cornerRadius: 3).fill(colors.accent.opacity(0.35))
                }
            }
            .frame(height: 6)
            .accessibilityHidden(true)
            HStack(spacing: 14) {
                Label("Installs \(formatByte(size: installed).human)", systemImage: "square.fill")
                    .foregroundStyle(colors.secondaryText)
                    .symbolRenderingMode(.palette)
                Label("Caches \(formatByte(size: cached).human)", systemImage: "square")
                    .foregroundStyle(colors.secondaryText)
            }
            .font(.caption)
            .monospacedDigit()
        }
    }

    private var runsStrip: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(report.resolutions.filter { $0.language == language }, id: \.command) { resolution in
                if let winner = resolution.candidates.first {
                    runsLine(command: resolution.command, verb: String(localized: "runs"), candidate: winner, tint: .green)
                    ForEach(resolution.candidates.dropFirst(), id: \.path) { other in
                        runsLine(command: nil, verb: String(localized: "never runs"), candidate: other, tint: .orange)
                    }
                } else {
                    Text("\(resolution.command) is not on PATH")
                        .font(.callout)
                        .foregroundStyle(colors.secondaryText)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(colors.secondaryBG.clipShape(RoundedRectangle(cornerRadius: 8)))
    }

    private func runsLine(command: String?, verb: String, candidate: ToolchainCommandCandidate, tint: Color) -> some View {
        // One `dotnet` serves several SDKs and runtimes: name it by an SDK.
        let owned = installs.filter { candidate.installIDs.contains($0.id) }
        let owner = owned.first(where: \.isSelectable) ?? owned.first
        let name = [candidate.note, owner.map { "\($0.source.label) \($0.version)" }].compactMap { $0 }.joined(separator: " → ")
        return HStack(spacing: 6) {
            Text(command ?? "")
                .font(.callout.monospaced().weight(.semibold))
                .foregroundStyle(colors.primaryText)
                .frame(width: 70, alignment: .leading)
            Text(verb).font(.caption.weight(.semibold)).foregroundStyle(tint)
            Text(name.isEmpty ? String(localized: "not a known install") : name)
                .font(.callout)
                .foregroundStyle(colors.primaryText)
            Text(ToolchainFiles.abbreviate(candidate.path))
                .font(.caption.monospaced())
                .foregroundStyle(colors.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    // MARK: Version grid

    /// The column an install belongs in: its major.minor, or just the major
    /// where a new major is the unit people install. A name such as "stable"
    /// gets a column of its own.
    private func line(_ install: ToolchainInstall) -> String {
        let numbers = install.versionComponents
        guard !numbers.isEmpty else { return install.version }
        let width = language == .node || language == .java ? 1 : 2
        return numbers.prefix(width).map(String.init).joined(separator: ".")
    }

    private var columns: [String] {
        Array(Set(installs.map(line))).sorted { left, right in
            let (a, b) = (ToolchainVersions.components(left), ToolchainVersions.components(right))
            if a.isEmpty != b.isEmpty { return !a.isEmpty }
            return a.isEmpty ? left < right : ToolchainVersions.isOrdered(a, before: b)
        }
    }

    /// One row per source, in the order the scan lists them: whatever runs comes first.
    private var rows: [(source: String, installs: [ToolchainInstall])] {
        var order: [String] = []
        var grouped: [String: [ToolchainInstall]] = [:]
        for install in installs {
            let key = install.source.label
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(install)
        }
        return order.map { ($0, grouped[$0] ?? []) }
    }

    private func rowState(_ installs: [ToolchainInstall]) -> (text: String, tint: Color) {
        if installs.contains(where: { if case .active = $0.reach { return true } else { return false } }) {
            return (String(localized: "Runs"), .green)
        }
        if installs.contains(where: { if case .shadowed = $0.reach { return true } else { return false } }) {
            return (String(localized: "Never runs"), .orange)
        }
        if installs.contains(where: { if case .available = $0.reach { return true } else { return false } }) {
            return (String(localized: "Reachable by name"), .blue)
        }
        if installs.contains(where: { $0.reach == .unknown }) { return (String(localized: "PATH unknown"), .gray) }
        return (String(localized: "Not on PATH"), .gray)
    }

    private var grid: some View {
        let columns = self.columns
        return ScrollView(.horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    Color.clear.frame(width: 140, height: 1)
                    ForEach(columns, id: \.self) { column in
                        Text(column)
                            .font(.callout.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(colors.primaryText)
                            .frame(minWidth: 96, alignment: .leading)
                            .padding(.horizontal, 6)
                    }
                }
                ForEach(rows, id: \.source) { row in
                    let state = rowState(row.installs)
                    GridRow {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.source)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(colors.primaryText)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(state.text).font(.caption.weight(.semibold)).foregroundStyle(state.tint)
                        }
                        .frame(width: 140, alignment: .leading)
                        .padding(.vertical, 6)

                        ForEach(columns, id: \.self) { column in
                            cell(row.installs.filter { line($0) == column })
                        }
                    }
                }
            }
            .padding(.bottom, 4)
        }
    }

    private func cell(_ installs: [ToolchainInstall]) -> some View {
        // Current versions first, older ones after them; an SDK above its runtimes.
        func rank(_ install: ToolchainInstall) -> Int {
            (isOld(install) ? 10 : 0) + (install.component == .sdk ? 0 : install.component == .aspNetRuntime ? 2 : 1)
        }
        let ordered = installs.sorted { rank($0) < rank($1) }
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(ordered) { install in
                ToolchainChip(install: install, isOld: isOld(install), isSelected: selectedInstall == install.id) {
                    selectedInstall = selectedInstall == install.id ? nil : install.id
                }
            }
        }
        .padding(6)
        .frame(minWidth: 96, maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 8).fill(colors.secondaryBG.opacity(installs.isEmpty ? 0.35 : 1)))
    }

    private var legend: some View {
        HStack(spacing: 14) {
            ForEach([(Color.green, String(localized: "Runs")), (.orange, String(localized: "Never runs")),
                     (.blue, String(localized: "Reachable by name or manager")), (.gray, String(localized: "Not on PATH"))], id: \.1) { item in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2).fill(item.0.opacity(0.6)).frame(width: 10, height: 10)
                    Text(item.1)
                }
            }
            Text("Faded: an older version").italic()
            Spacer()
            Text("Select a version for details")
        }
        .font(.caption2)
        .foregroundStyle(colors.secondaryText)
        .accessibilityHidden(true)
    }

    // MARK: Uses map

    private struct BrokenLink: Identifiable {
        let id: String
        let need: String
        let users: [String]
    }

    /// Things that need an install that isn't there: a version no install
    /// satisfies, or a virtual environment whose Python is gone.
    private var brokenLinks: [BrokenLink] {
        findings.compactMap { finding in
            switch finding.kind {
            case .unmetPin:
                let projects = finding.paths.map { ToolchainFiles.abbreviate(URL(fileURLWithPath: $0).deletingLastPathComponent().path) }
                return BrokenLink(id: finding.id, need: finding.title, users: projects)
            case .brokenVirtualenv:
                return BrokenLink(id: finding.id, need: String(localized: "A Python that no longer exists"),
                                  users: finding.paths.map(ToolchainFiles.abbreviate))
            default:
                return nil
            }
        }
    }

    /// Version files of projects whose SDK exists only where `dotnet` doesn't look.
    private var hiddenPinFiles: Set<String> {
        Set(findings.filter { $0.kind == .hiddenPin }.compactMap(\.paths.first))
    }

    private var usesMap: some View {
        let used = installs.filter { !$0.users.isEmpty }
        let unused = installs.filter { $0.users.isEmpty && $0.isSelectable }
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(used) { install in
                HStack(alignment: .top, spacing: 0) {
                    ToolchainChip(install: install, isOld: isOld(install), isSelected: selectedInstall == install.id) {
                        selectedInstall = selectedInstall == install.id ? nil : install.id
                    }
                    .frame(width: 150)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(install.users.enumerated()), id: \.offset) { _, user in
                            let hidden = user.path.map(hiddenPinFiles.contains) ?? false
                            link(tint: hidden ? .orange : reachTint(install.reach), dashed: hidden, label: user.label,
                                 note: hidden ? String(localized: "dotnet can't see this SDK") : nil)
                        }
                    }
                }
            }
            ForEach(brokenLinks) { broken in
                HStack(alignment: .top, spacing: 0) {
                    Text(broken.need)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(width: 150, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.red.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(broken.users, id: \.self) { user in
                            link(tint: .red, dashed: true, label: user, note: nil)
                        }
                    }
                }
            }
            if used.isEmpty && brokenLinks.isEmpty {
                Text(report.usersStatus.isComplete
                     ? "No project, virtual environment or Homebrew formula was found using these installs."
                     : "Nothing was found using these installs, but not everything could be checked.")
                    .font(.caption)
                    .foregroundStyle(colors.secondaryText)
            }
            if !unused.isEmpty && !(used.isEmpty && brokenLinks.isEmpty) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(report.usersStatus.isComplete
                         ? "Nothing found using these (in the scanned folders):"
                         : "Nothing found using these, but not everything could be checked:")
                        .font(.caption)
                        .foregroundStyle(colors.secondaryText)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
                        ForEach(unused) { install in
                            ToolchainChip(install: install, isOld: isOld(install), isSelected: selectedInstall == install.id) {
                                selectedInstall = selectedInstall == install.id ? nil : install.id
                            }
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(colors.secondaryBG.clipShape(RoundedRectangle(cornerRadius: 8)))
    }

    private func link(tint: Color, dashed: Bool, label: String, note: String?) -> some View {
        HStack(spacing: 6) {
            ToolchainConnector()
                .stroke(tint, style: StrokeStyle(lineWidth: 1.5, dash: dashed ? [4, 3] : []))
                .frame(width: 46, height: 22)
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(label)
                .font(.callout)
                .foregroundStyle(colors.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            if let note {
                Text(note).font(.caption.weight(.semibold)).foregroundStyle(tint)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Selected install

private struct ToolchainInspector: View {
    @Environment(\.colorScheme) private var colorScheme
    let install: ToolchainInstall
    let isOld: Bool
    let usersKnown: Bool
    let findings: [ToolchainFinding]
    let onClose: () -> Void

    var body: some View {
        let colors = ThemeColors.shared(for: colorScheme)
        let tint = reachTint(install.reach)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(install.language == .dotnet ? ".NET \(install.title)" : install.title)
                    .font(.headline)
                    .foregroundStyle(colors.primaryText)
                badge(install.source.label, colors.accent)
                badge(install.reach.label, tint)
                if isOld { badge(String(localized: "Older version"), .gray) }
                Spacer()
                Text(install.size.map { formatByte(size: $0).human } ?? String(localized: "Unknown size"))
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(colors.secondaryText)
                Button(action: onClose) { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(colors.secondaryText)
                    .help("Close details")
            }
            row(String(localized: "Location"), ToolchainFiles.abbreviate(install.location.path), colors)
            if let installed = install.installedAt {
                row(String(localized: "Installed"), installed.formatted(date: .abbreviated, time: .omitted), colors)
            }
            if install.installedOnRequest == false {
                row(String(localized: "Why"), String(localized: "Homebrew installed it as a dependency"), colors)
            }
            if !install.pathNames.isEmpty {
                row(String(localized: "Runs as"), install.pathNames.joined(separator: ", "), colors)
            }
            row(String(localized: "Used by"), install.users.isEmpty
                ? (usersKnown ? String(localized: "Nothing found in the scanned folders") : String(localized: "Unknown: not everything could be checked"))
                : install.users.map(\.label).joined(separator: ", "), colors)
            ForEach(findings) { finding in
                row(String(localized: "Finding"), finding.title, colors)
            }
            HStack {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([install.location]) }
                Button("Copy Path") { copyToPasteboard(install.location.path) }
                ForEach(findings.compactMap(\.command), id: \.self) { command in
                    Button("Copy \"\(command)\"") { copyToPasteboard(command) }
                        .help("Copy this command to run it yourself in Terminal")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.top, 2)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(colors.secondaryBG.clipShape(RoundedRectangle(cornerRadius: 8)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.6), lineWidth: 1))
    }

    private func badge(_ text: String, _ tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.15)))
            .foregroundStyle(tint)
            .lineLimit(1)
    }

    private func row(_ name: String, _ value: String, _ colors: ThemeColors) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(name)
                .foregroundStyle(colors.secondaryText)
                .frame(width: 70, alignment: .leading)
            Text(value)
                .foregroundStyle(colors.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
    }
}

// MARK: - Rows

private struct ToolchainFindingRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let finding: ToolchainFinding
    let isExpanded: Bool
    let onToggle: () -> Void

    private var icon: (name: String, tint: Color) {
        switch finding.severity {
        case .problem: return ("exclamationmark.triangle.fill", .orange)
        case .cleanup: return ("archivebox", ThemeColors.shared(for: colorScheme).accent)
        case .note: return ("info.circle", .secondary)
        }
    }

    /// The first affected item that is really on disk, to show in Finder.
    private var revealable: URL? {
        finding.paths.first { $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    var body: some View {
        let colors = ThemeColors.shared(for: colorScheme)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: icon.name)
                    .foregroundStyle(icon.tint)
                    .frame(width: 18)
                    .accessibilityLabel(finding.severity.rawValue)
                Text(finding.title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(colors.primaryText)
                    .lineLimit(isExpanded ? nil : 1)
                    .truncationMode(.middle)
                Spacer()
                if let size = finding.size {
                    Text(formatByte(size: size).human)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(colors.secondaryText)
                }
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption)
                    .foregroundStyle(colors.secondaryText)
                    .accessibilityHidden(true)
            }
            if isExpanded {
                Text(finding.detail)
                    .font(.caption)
                    .foregroundStyle(colors.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.leading, 26)
                HStack(spacing: 8) {
                    if let command = finding.command {
                        Text(command).font(.caption.monospaced()).foregroundStyle(colors.primaryText).textSelection(.enabled)
                        Button("Copy Command") { copyToPasteboard(command) }
                            .help("Copy this command to run it yourself in Terminal")
                    }
                    if let revealable {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([revealable]) }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.leading, 26)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(colors.secondaryBG.clipShape(RoundedRectangle(cornerRadius: 8)))
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(isExpanded ? "Hide details" : "Show details")
    }
}

private struct ToolchainStoreRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let store: ToolchainStore

    var body: some View {
        let colors = ThemeColors.shared(for: colorScheme)
        HStack(spacing: 8) {
            Image(systemName: "internaldrive")
                .foregroundStyle(colors.secondaryText)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(store.name).font(.callout.weight(.semibold)).foregroundStyle(colors.primaryText)
                    if store.toolFound == false, let tool = store.commands.first {
                        Text("No \(tool) found")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.orange.opacity(0.15)))
                            .foregroundStyle(.orange)
                    }
                }
                Text(ToolchainFiles.abbreviate(store.url.path))
                    .font(.caption)
                    .foregroundStyle(colors.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text(store.size.map { formatByte(size: $0).human } ?? String(localized: "Unknown size"))
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(colors.secondaryText)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([store.url])
            } label: {
                Image(systemName: "magnifyingglass.circle")
            }
            .buttonStyle(.plain)
            .foregroundStyle(colors.accent)
            .help("Show in Finder")
        }
        .padding(10)
        .background(colors.secondaryBG.clipShape(RoundedRectangle(cornerRadius: 8)))
    }
}

// MARK: - Shell PATH

/// PATH as a numbered list: the order folders are searched in, which of the
/// tracked commands each one supplies, and the entries that lead nowhere.
private struct ToolchainPathDetail: View {
    @Environment(\.colorScheme) private var colorScheme
    let report: ToolchainReport

    private var entries: [String] {
        var seen = Set<String>()
        return report.pathEntries.filter { seen.insert($0).inserted }
    }

    private func commands(in entry: String) -> [String] {
        report.resolutions.compactMap { resolution in
            guard let winner = resolution.candidates.first,
                  (winner.path as NSString).deletingLastPathComponent == entry else { return nil }
            return resolution.command
        }
    }

    var body: some View {
        let colors = ThemeColors.shared(for: colorScheme)
        let dead = Dictionary(report.findings.filter { $0.kind == .deadPathEntry }.compactMap { finding in
            finding.paths.first.map { ($0, finding) }
        }, uniquingKeysWith: { first, _ in first })
        VStack(alignment: .leading, spacing: 12) {
            Text("Shell PATH").font(.title2.weight(.bold)).foregroundStyle(colors.primaryText)
            Text(entries.isEmpty
                 ? "Your shell's PATH couldn't be read."
                 : "When you type a command, these folders are searched from the top. The first one that has it wins.")
                .font(.callout)
                .foregroundStyle(colors.secondaryText)
            VStack(spacing: 6) {
                ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                    let finding = dead[entry]
                    let supplied = commands(in: entry)
                    HStack(alignment: .top, spacing: 10) {
                        Text("\(index + 1)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(colors.secondaryText)
                            .frame(width: 22, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry)
                                .font(.callout.monospaced())
                                .foregroundStyle(finding == nil ? colors.primaryText : Color.orange)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let finding {
                                Text(finding.detail)
                                    .font(.caption)
                                    .foregroundStyle(colors.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        if !supplied.isEmpty {
                            Text("runs \(supplied.joined(separator: ", "))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                        }
                        if finding != nil {
                            Text("Leads nowhere").font(.caption.weight(.semibold)).foregroundStyle(.orange)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(colors.secondaryBG.clipShape(RoundedRectangle(cornerRadius: 8)))
                }
            }
        }
    }
}
