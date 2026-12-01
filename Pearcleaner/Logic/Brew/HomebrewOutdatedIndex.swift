//
//  HomebrewOutdatedIndex.swift
//  Pearcleaner
//
//  Which installed Homebrew packages have an update waiting.
//
//  Homebrew lets a formula and a cask share a name ("docker" is both a
//  command-line tool and an app). They are different packages, so everything
//  here is keyed by name and kind together. Keyed by name alone, one being
//  out of date marked both, and building the table trapped on the duplicate.
//

import Foundation

/// A Homebrew package's identity: its name and whether it is a cask.
struct HomebrewPackageKey: Hashable {
    let name: String
    let isCask: Bool

    /// The name without a tap prefix: "homebrew/cask/docker" gives "docker".
    static func shortName(_ name: String) -> String {
        name.components(separatedBy: "/").last ?? name
    }
}

struct HomebrewOutdatedIndex: Equatable {
    private var versions: [HomebrewPackageKey: OutdatedVersionInfo] = [:]

    init() {}

    /// Builds the table from an outdated check. A package reported twice
    /// keeps its last entry; nothing here can trap.
    init(_ packages: [HomebrewController.HomebrewOutdatedPackage]) {
        for package in packages { set(package) }
    }

    var count: Int { versions.count }
    var isEmpty: Bool { versions.isEmpty }

    /// Installed and available versions for a package, or nil when it is up
    /// to date. A name with a tap prefix also matches its short form.
    func versions(forName name: String, isCask: Bool) -> OutdatedVersionInfo? {
        versions[HomebrewPackageKey(name: name, isCask: isCask)]
            ?? versions[HomebrewPackageKey(name: HomebrewPackageKey.shortName(name), isCask: isCask)]
    }

    func contains(name: String, isCask: Bool) -> Bool {
        versions(forName: name, isCask: isCask) != nil
    }

    mutating func set(_ package: HomebrewController.HomebrewOutdatedPackage) {
        // Casks drop the revision suffix (they update through the app);
        // formulae keep it, since a new revision is a real update.
        let installed = package.isCask ? package.installedVersion.stripBrewRevisionSuffix() : package.installedVersion
        let available = package.isCask ? package.availableVersion.stripBrewRevisionSuffix() : package.availableVersion
        versions[HomebrewPackageKey(name: package.name, isCask: package.isCask)] =
            OutdatedVersionInfo(installed: installed, available: available)
    }

    /// Forgets a package under its full and short names, leaving a package of
    /// the other kind with the same name alone.
    mutating func remove(name: String, isCask: Bool) {
        versions[HomebrewPackageKey(name: name, isCask: isCask)] = nil
        versions[HomebrewPackageKey(name: HomebrewPackageKey.shortName(name), isCask: isCask)] = nil
    }
}
