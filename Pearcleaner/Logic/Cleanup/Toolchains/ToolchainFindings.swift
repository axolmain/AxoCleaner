//
//  ToolchainFindings.swift
//  AxoCleaner
//
//  Turns the scan into plain statements about what is wrong or left over.
//  A finding states what was seen. Nothing here deletes anything, and a
//  finding that depends on PATH is not made when PATH couldn't be read.
//

import Foundation

enum ToolchainFindings {
    struct Input {
        let installs: [ToolchainInstall]
        let resolutions: [ToolchainCommandResolution]
        let stores: [ToolchainStore]
        let pathScan: ToolchainPathScan
        let managers: Set<ToolchainManager>
        let pins: [ToolchainPins.Evaluation]
        let virtualenvs: [ToolchainVirtualenv]
        let environment: ToolchainEnvironment
        let usersStatus: CleanupScanStatus
    }

    static func all(_ input: Input) -> [ToolchainFinding] {
        var findings = brokenVirtualenvs(input) + superseded(input) + duplicates(input)
        if input.environment.pathIsFromUserShell {
            findings += shadowed(input) + pins(input) + orphanedToolchains(input) + orphanedStores(input) + deadPathEntries(input)
        }
        // Problems first; within a severity, keep the order they were found in.
        return findings.enumerated().sorted { ($0.element.severity, $0.offset) < ($1.element.severity, $1.offset) }.map(\.element)
    }

    private static func short(_ path: String) -> String { ToolchainFiles.abbreviate(path) }

    private static func list(_ items: [String], limit: Int = 4) -> String {
        let shown = items.prefix(limit).joined(separator: ", ")
        return items.count > limit ? "\(shown) and \(items.count - limit) more" : shown
    }

    private static func totalSize(_ installs: [ToolchainInstall]) -> Int64? {
        let sizes = installs.compactMap(\.size)
        return sizes.count == installs.count && !sizes.isEmpty ? sizes.reduce(0, +) : nil
    }

    /// What is known about an install's users, for a finding that suggests it could go.
    private static func usersNote(_ installs: [ToolchainInstall], _ input: Input) -> String {
        let users = installs.flatMap(\.users)
        if !users.isEmpty { return " Used by \(list(users.map(\.label)))." }
        if !input.usersStatus.isComplete {
            return " What uses it couldn't be fully checked (\(input.usersStatus.reasons.first ?? "scan incomplete"))."
        }
        return " Nothing in the scanned folders uses it."
    }

    /// A command name is safe to show in a suggested command.
    private static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "@._+-".contains($0)) }
    }

    // MARK: Two installs answer to one command

    private static func shadowed(_ input: Input) -> [ToolchainFinding] {
        let byID = Dictionary(uniqueKeysWithValues: input.installs.map { ($0.id, $0) })
        var findings: [ToolchainFinding] = []
        var reported = Set<String>()
        for resolution in input.resolutions {
            guard let winner = resolution.candidates.first else { continue }
            for loser in resolution.candidates.dropFirst() {
                let hidden = loser.installIDs.compactMap { byID[$0] }
                guard let example = hidden.first, Set(loser.installIDs).isDisjoint(with: winner.installIDs) else { continue }
                // macOS's own copy sitting behind another install is how every Mac looks.
                if case .system = example.source { continue }
                guard reported.insert("\(resolution.language.rawValue):\(example.claimRoot.path)").inserted else { continue }

                let winnerName = winner.installIDs.compactMap { byID[$0] }.first.map { $0.source.label } ?? "a program that isn't a known install"
                var detail = "`\(resolution.command)` runs \(short(winner.path)) (\(winnerName)). The copy at \(short(loser.path)) (\(example.source.label)) is also on PATH but never runs."
                var severity = ToolchainFindingSeverity.note
                let hiddenSDKs = hidden.filter { $0.component == .sdk }.map(\.version)
                if resolution.language == .dotnet, !hiddenSDKs.isEmpty {
                    detail += " Each copy of .NET only sees its own SDKs, so \(list(hiddenSDKs)) can't be used unless that copy is called by its full path."
                    severity = .problem
                }
                findings.append(ToolchainFinding(
                    kind: .shadowedInstall, severity: severity, language: resolution.language,
                    title: "Two \(resolution.language.title) installs answer to `\(resolution.command)`",
                    detail: detail, paths: [loser.path, winner.path]
                ))
            }
        }
        return findings
    }

    // MARK: Projects

    private static func pins(_ input: Input) -> [ToolchainFinding] {
        var findings: [ToolchainFinding] = []
        let byID = Dictionary(uniqueKeysWithValues: input.installs.map { ($0.id, $0) })

        for evaluation in input.pins where evaluation.hiddenFromActive {
            guard let selected = evaluation.selected.flatMap({ byID[$0] }) else { continue }
            findings.append(ToolchainFinding(
                kind: .hiddenPin, severity: .problem, language: evaluation.pin.language,
                title: "\(short(evaluation.pin.project.path)) needs an SDK that `dotnet` can't see",
                detail: "\(evaluation.pin.file.lastPathComponent) asks for \(evaluation.pin.summary). SDK \(selected.version) would satisfy it, but it is in \(short(selected.claimRoot.path)), which is not the copy of .NET that `dotnet` runs.",
                paths: [evaluation.pin.file.path, selected.location.path]
            ))
        }

        // One finding per missing version, however many projects ask for it.
        var missing: [String: [ToolchainPins.Evaluation]] = [:]
        var order: [String] = []
        for evaluation in input.pins where evaluation.selected == nil {
            if case .unresolved = evaluation.pin.requirement { continue }
            let key = "\(evaluation.pin.language.rawValue):\(evaluation.pin.summary)"
            if missing[key] == nil { order.append(key) }
            missing[key, default: []].append(evaluation)
        }
        for key in order {
            guard let group = missing[key], let first = group.first else { continue }
            let projects = group.map { short($0.pin.project.path) }
            findings.append(ToolchainFinding(
                kind: .unmetPin,
                // A .NET build stops; the others usually have a manager that fetches the version.
                severity: first.pin.language == .dotnet ? .problem : .note,
                language: first.pin.language,
                title: "\(first.pin.summary) is asked for but not installed",
                detail: "\(group.count == 1 ? "A project asks" : "\(group.count) projects ask") for it in \(first.pin.file.lastPathComponent): \(list(projects)).",
                paths: group.map(\.pin.file.path)
            ))
        }
        return findings
    }

    private static func brokenVirtualenvs(_ input: Input) -> [ToolchainFinding] {
        input.virtualenvs.compactMap { environment in
            guard let home = environment.pythonHome, !environment.pythonHomeExists else { return nil }
            let name = environment.tool.map { "The \($0.kind) \($0.name)" } ?? "The virtual environment \(short(environment.url.path))"
            return ToolchainFinding(
                kind: .brokenVirtualenv, severity: .problem, language: .python,
                title: "A virtual environment points at a Python that is gone",
                detail: "\(name) was built on \(short(home)), which no longer exists. It needs to be recreated.",
                paths: [environment.url.path]
            )
        }
    }

    // MARK: Leftovers

    private static func orphanedToolchains(_ input: Input) -> [ToolchainFinding] {
        input.installs.compactMap { install in
            guard case .manager(let manager) = install.source, !input.managers.contains(manager), install.reach == .offPath else { return nil }
            return ToolchainFinding(
                kind: .orphanedToolchain, severity: .cleanup, language: install.language,
                title: "\(install.title) was left behind by \(manager.title)",
                detail: "\(manager.title) installed it, but \(manager.title) itself wasn't found, and no command on PATH runs it."
                    + usersNote([install], input),
                paths: [install.location.path], size: install.size
            )
        }
    }

    private static func orphanedStores(_ input: Input) -> [ToolchainFinding] {
        input.stores.compactMap { store in
            guard store.toolFound == false, let tool = store.commands.first else { return nil }
            return ToolchainFinding(
                kind: .orphanedStore, severity: .cleanup, language: store.language,
                title: "The \(store.name) has no \(tool) to use it",
                detail: "\(short(store.url.path)) is kept by \(tool), and no `\(tool)` command was found on PATH.",
                paths: [store.url.path], size: store.size
            )
        }
    }

    /// Older patch versions sitting beside a newer one of the same line, in the same place.
    private static func superseded(_ input: Input) -> [ToolchainFinding] {
        var findings: [ToolchainFinding] = []

        // Homebrew keeps the previous version's folder until `brew cleanup`.
        let staleKegs = Dictionary(grouping: input.installs.filter { !$0.isCurrentKeg }, by: \.claimRoot.path)
        for root in staleKegs.keys.sorted() {
            guard let group = staleKegs[root], let first = group.first, case .homebrew(let formula) = first.source else { continue }
            let version = URL(fileURLWithPath: root).lastPathComponent
            var finding = ToolchainFinding(
                kind: .supersededVersion, severity: .cleanup, language: first.language,
                title: "Homebrew kept an older \(formula) (\(version))",
                detail: "\(short(root)) is a previous version that Homebrew no longer points \(formula) at." + usersNote(group, input),
                paths: [root], size: first.location.path == root ? first.size : nil
            )
            if isPlainName(formula) { finding.command = "brew cleanup \(formula)" }
            findings.append(finding)
        }

        // The same line more than once in one place: .NET patches in one root,
        // an editor's private runtimes, two 3.12.x from one manager.
        let grouped = Dictionary(grouping: input.installs.filter(\.isCurrentKeg)) { install -> String in
            let numbers = install.versionComponents
            let line: [Int]
            switch (install.language, install.component) {
            case (.dotnet, .sdk): line = numbers.count == 3 ? [numbers[0], numbers[1], numbers[2] / 100] : numbers
            case (.dotnet, _), (.python, _): line = Array(numbers.prefix(2))
            default: line = Array(numbers.prefix(1))
            }
            let place = install.claimRoot == install.location ? install.location.deletingLastPathComponent().path : install.claimRoot.path
            return [place, install.language.rawValue, install.component.rawValue, install.source.label, line.map(String.init).joined(separator: ".")]
                .joined(separator: "\u{1F}")
        }
        for key in grouped.keys.sorted() {
            guard let group = grouped[key], group.count > 1, let first = group.first, !first.versionComponents.isEmpty else { continue }
            // Homebrew versions are handled above; Rust toolchains are each chosen by name.
            if case .homebrew = first.source { continue }
            if first.language == .rust { continue }
            let ordered = group.sorted { ToolchainVersions.isOrdered($0.versionComponents, before: $1.versionComponents) }
            guard let newest = ordered.last else { continue }
            // An older version something was built on is in use, not left over.
            let older = ordered.dropLast().filter(\.users.isEmpty)
            guard !older.isEmpty else { continue }
            let what: String
            switch (first.language, first.component) {
            case (.dotnet, .aspNetRuntime): what = first.component.rawValue
            case (.dotnet, _): what = ".NET \(first.component.rawValue)"
            default: what = first.language.title
            }
            let place = key.components(separatedBy: "\u{1F}")[0]
            var detail = "\(short(place)) (\(first.source.label)) also holds \(newest.version), the newest of the same line."
            if first.language == .dotnet, first.component != .sdk {
                detail += " Apps move to the newest patch on their own."
            }
            if case .editor(let owner) = first.source {
                detail += " The \(owner) manages this folder itself."
            } else {
                detail += usersNote(Array(older), input)
            }
            findings.append(ToolchainFinding(
                kind: .supersededVersion, severity: .cleanup, language: first.language,
                title: "\(older.count) older \(what) version\(older.count == 1 ? "" : "s"): \(list(older.map(\.version)))",
                detail: detail, paths: older.map(\.location.path), size: totalSize(Array(older))
            ))
        }
        return findings
    }

    /// The same version line installed by two different sources.
    private static func duplicates(_ input: Input) -> [ToolchainFinding] {
        let candidates = input.installs.filter { install in
            guard install.isSelectable, install.isCurrentKeg, install.language != .dotnet, install.language != .rust else { return false }
            switch install.source {
            case .system, .editor: return false
            default: return !install.versionComponents.isEmpty
            }
        }
        let grouped = Dictionary(grouping: candidates) { install -> String in
            let line = install.versionComponents.prefix(install.language == .python ? 2 : 1).map(String.init).joined(separator: ".")
            return "\(install.language.rawValue)\u{1F}\(install.component.rawValue)\u{1F}\(line)"
        }
        var findings: [ToolchainFinding] = []
        for key in grouped.keys.sorted() {
            guard let group = grouped[key], let first = group.first, Set(group.map(\.source)).count > 1 else { continue }
            let line = key.components(separatedBy: "\u{1F}")[2]
            let copies = group.map { install -> String in
                let users = install.users.isEmpty ? "" : ", used by \(list(install.users.map(\.label), limit: 2))"
                return "\(install.version) from \(install.source.label)\(users)"
            }
            findings.append(ToolchainFinding(
                kind: .duplicateVersion, severity: .note, language: first.language,
                title: "\(first.language.title) \(line) is installed \(group.count == 2 ? "twice" : "\(group.count) times")",
                detail: copies.joined(separator: "; ") + ".",
                paths: group.map(\.location.path)
            ))
        }
        return findings
    }

    // MARK: PATH

    private static func deadPathEntries(_ input: Input) -> [ToolchainFinding] {
        // Apple adds entries that only exist while a system component is mounted.
        let applePrefixes = ["/var/run/com.apple.", "/System/", "/Library/Apple/"]
        return input.pathScan.entries.compactMap { entry in
            guard !entry.exists, !applePrefixes.contains(where: entry.path.hasPrefix),
                  !FileManager.default.fileExists(atPath: entry.path) else { return nil }
            var detail = entry.path.hasPrefix("~")
                ? "The entry starts with ~, which is only turned into your home folder when a shell reads it from its own configuration. As written it matches nothing."
                : "The folder doesn't exist, so the entry does nothing."
            if let file = input.environment.pathFiles.first(where: { file in
                (ToolchainFiles.text(file) ?? "").split(whereSeparator: \.isNewline).contains { $0.trimmingCharacters(in: .whitespaces) == entry.path }
            }) {
                detail += " It is added by \(file.path)."
            }
            return ToolchainFinding(
                kind: .deadPathEntry, severity: .note, language: nil,
                title: "PATH has an entry that leads nowhere: \(entry.path)", detail: detail, paths: [entry.path]
            )
        }
    }
}
