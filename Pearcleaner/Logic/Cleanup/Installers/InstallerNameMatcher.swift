//
//  InstallerNameMatcher.swift
//  AxoCleaner
//
//  Matches installer file names to installed apps, and compares versions.
//  Foundation-only: the Sentinel agent compiles this file too (see the
//  Cleanup group's membership exception in the Xcode project).
//

import Foundation

enum InstallerNameMatcher {
    /// Words that describe the download rather than the product.
    private static let noiseTokens: Set<String> = [
        "setup", "installer", "install", "mac", "macos", "osx", "darwin",
        "universal", "arm", "arm64", "aarch64", "x64", "x86", "amd64", "intel",
        "apple", "silicon", "applesilicon", "dmg", "pkg", "zip", "latest", "release",
        "stable", "full", "offline", "signed", "notarized", "app"
    ]

    /// Splits a name into lowercase word tokens: punctuation separates words,
    /// and camel case ("VisualStudioCode") and letter/digit boundaries split too.
    /// Dotted numbers ("1.2.3") stay together so they can be read as versions.
    static func tokens(_ raw: String) -> [String] {
        var result: [String] = []
        var current = ""
        var previous: Character?

        func flush() {
            let trimmed = current.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if !trimmed.isEmpty { result.append(trimmed.lowercased()) }
            current = ""
        }

        let characters = Array(raw)
        for (index, character) in characters.enumerated() {
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if character == "." {
                // Keep the dot only between two digits (a version number).
                if let previous, previous.isNumber, let next, next.isNumber {
                    current.append(character)
                } else {
                    flush()
                }
            } else if character.isLetter || character.isNumber {
                if let previous, !current.isEmpty {
                    let camelBreak = previous.isLowercase && character.isUppercase
                    let digitBreak = previous.isLetter != character.isLetter && previous != "."
                    // "v2" stays one token so it can be read as a version.
                    let versionPrefix = previous == "v" && current == "v" && character.isNumber
                    if (camelBreak || digitBreak) && !versionPrefix { flush() }
                }
                current.append(character)
            } else {
                flush()
            }
            previous = character
        }
        flush()
        return result
    }

    static func isVersionToken(_ token: String) -> Bool {
        token.range(of: #"^v?\d+(\.\d+)+$"#, options: .regularExpression) != nil
    }

    /// The product-name part of an installer's file name, plus the version it
    /// mentions. Reading stops at the first version number.
    static func parseInstallerName(_ fileName: String) -> (nameTokens: [String], version: String?) {
        var base = fileName
        // Drop the extension(s) we know, e.g. "Foo.app.zip" or "Foo.dmg".
        for _ in 0..<2 {
            let ext = (base as NSString).pathExtension.lowercased()
            guard ["dmg", "iso", "pkg", "mpkg", "xip", "zip", "app"].contains(ext) else { break }
            base = (base as NSString).deletingPathExtension
        }
        var nameTokens: [String] = []
        var version: String?
        for token in tokens(base) {
            if isVersionToken(token) {
                version = token.hasPrefix("v") ? String(token.dropFirst()) : token
                break
            }
            // A leading number belongs to the name ("1Password"); later bare
            // numbers are build numbers or years.
            if token.allSatisfy(\.isNumber) {
                if nameTokens.isEmpty { nameTokens.append(token) }
                continue
            }
            if noiseTokens.contains(token) { continue }
            nameTokens.append(token)
        }
        return (nameTokens, version)
    }

    /// An app name as one lowercase alphanumeric key ("Visual Studio Code" → "visualstudiocode").
    static func appKey(_ appName: String) -> String {
        String(appName.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// Whether an app's key equals the installer's first name words joined
    /// together, so matches always end on a word boundary ("Code" doesn't match
    /// "Codex", but "Visual Studio Code" matches "VisualStudioCode-1.2.dmg").
    static func nameMatches(appKey: String, installerTokens: [String]) -> Bool {
        guard appKey.count >= 3, !installerTokens.isEmpty else { return false }
        var joined = ""
        for token in installerTokens {
            joined += token
            if joined == appKey { return true }
            if joined.count >= appKey.count { return false }
        }
        return false
    }

    /// Numeric components of a version string ("1.2.3 (45)" → [1, 2, 3]).
    static func versionComponents(_ version: String) -> [Int]? {
        guard let range = version.range(of: #"\d+(\.\d+)*"#, options: .regularExpression) else { return nil }
        let parts = version[range].split(separator: ".").compactMap { Int($0) }
        return parts.isEmpty ? nil : parts
    }

    /// Compares two versions numerically, padding the shorter one with zeros.
    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let left = versionComponents(lhs), let right = versionComponents(rhs) else { return nil }
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// File extensions of installer downloads, for quick checks where
    /// UTType-based classification isn't available (the Sentinel agent).
    static let installerExtensions: Set<String> = ["dmg", "iso", "pkg", "mpkg", "xip", "zip"]

    /// Whether an installer file name (e.g. in Downloads) names the given app.
    static func installerName(_ fileName: String, matchesApp appName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard installerExtensions.contains(ext) else { return false }
        return nameMatches(appKey: appKey(appName), installerTokens: parseInstallerName(fileName).nameTokens)
    }
}
