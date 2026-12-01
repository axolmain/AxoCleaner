//
//  InstallerSweeper.swift
//  AxoCleaner
//
//  Finds installer files people have already used: disk images, installer
//  packages, XIP archives and zipped app downloads.
//

import Darwin
import Foundation

enum InstallerSweeper {
    static let oldAfterDays = 30
    static let scanTimeLimit: TimeInterval = 30
    static let maxDepth = 3
    static let trashGroupName = "Installers"

    // MARK: - Where to look

    static func defaultSources(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [InstallerSource] {
        func source(_ label: String, _ url: URL, neverPreselect: Bool = false) -> InstallerSource {
            InstallerSource(label: label, root: url, neverPreselect: neverPreselect)
        }
        return [
            source(String(localized: "Downloads"), home.appendingPathComponent("Downloads")),
            source(String(localized: "Desktop"), home.appendingPathComponent("Desktop")),
            source(String(localized: "Documents"), home.appendingPathComponent("Documents"), neverPreselect: true),
            source(String(localized: "Shared"), URL(fileURLWithPath: "/Users/Shared"), neverPreselect: true),
            source(String(localized: "iCloud Drive"), home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Downloads")),
            source(String(localized: "Mail"), home.appendingPathComponent("Library/Containers/com.apple.mail/Data/Library/Mail Downloads")),
        ]
    }

    // MARK: - Selection

    /// Pre-select only installers whose app is already installed at the same
    /// or a newer version, never from folders people keep things in on
    /// purpose, and never after an incomplete scan.
    static func isPreselected(_ item: InstallerItem, scanStatus: CleanupScanStatus) -> Bool {
        guard scanStatus.isComplete, !item.source.neverPreselect,
              let match = item.match else { return false }
        return match.relation == .installedSameOrNewer
    }

    // MARK: - Scanning

    static func scan(
        sources: [InstallerSource] = defaultSources(),
        index: InstalledAppIndex,
        timeLimit: TimeInterval = scanTimeLimit
    ) -> InstallerScanResult {
        let deadline = CleanupDeadline(seconds: timeLimit)
        var reasons: [String] = []
        var seen = Set<String>()
        var items: [InstallerItem] = []

        // Resolve roots so a symlinked root is followed; files reachable from
        // two roots are kept once (the `seen` set).
        let resolvedSources = sources.map { ($0, $0.root.resolvingSymlinksInPath().standardizedFileURL) }

        for (source, root) in resolvedSources {
            guard !deadline.isExpired else {
                reasons.append(String(localized: "Ran out of time before checking \(source.label)"))
                break
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            if CleanupFileSystem.isDataless(root) { continue }

            walk(root: root, source: source, deadline: deadline, reasons: &reasons) { url, values in
                let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard !seen.contains(resolvedPath) else { return }
                guard let item = makeItem(url: url, values: values, source: source, index: index, deadline: deadline) else { return }
                seen.insert(resolvedPath)
                items.append(item)
            }
        }

        items.sort { ($0.addedDate ?? .distantPast) > ($1.addedDate ?? .distantPast) }
        return InstallerScanResult(items: items, status: .from(reasons: reasons), finishedAt: Date())
    }

    private static let walkKeys: [URLResourceKey] = [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey,
        .addedToDirectoryDateKey, .contentModificationDateKey, .fileSizeKey,
    ]

    private static func walk(
        root: URL,
        source: InstallerSource,
        deadline: CleanupDeadline,
        reasons: inout [String],
        visit: (URL, URLResourceValues) -> Void
    ) {
        var walkErrors: [String] = []
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: walkKeys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { url, error in
                if !isPermissionError(error) {
                    walkErrors.append("\(url.path): \(error.localizedDescription)")
                }
                return true
            }
        ) else {
            reasons.append(String(localized: "Couldn't read \(source.label)"))
            return
        }

        var counter = 0
        for case let url as URL in enumerator {
            counter += 1
            if counter % 64 == 0, deadline.isExpired {
                reasons.append(String(localized: "Ran out of time while checking \(source.label)"))
                return
            }
            guard let values = try? url.resourceValues(forKeys: Set(walkKeys)) else { continue }
            if values.isSymbolicLink == true { continue }

            if values.isDirectory == true {
                // A directory can itself be an installer (a bundle-style .pkg);
                // otherwise descend while within the depth limit.
                if values.isPackage == true || InstallerKind.classify(fileName: url.lastPathComponent) != nil {
                    enumerator.skipDescendants()
                    if InstallerKind.classify(fileName: url.lastPathComponent) == .package {
                        visit(url, values)
                    }
                    continue
                }
                if enumerator.level >= maxDepth || CleanupFileSystem.isDataless(url) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true else { continue }
            visit(url, values)
        }
        reasons.append(contentsOf: walkErrors)
    }

    static func isPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileReadNoPermissionError { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain, [Int(EACCES), Int(EPERM)].contains(underlying.code) { return true }
        return nsError.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(nsError.code)
    }

    private static func makeItem(
        url: URL,
        values: URLResourceValues,
        source: InstallerSource,
        index: InstalledAppIndex,
        deadline: CleanupDeadline
    ) -> InstallerItem? {
        guard let kind = InstallerKind.classify(fileName: url.lastPathComponent) else { return nil }
        // Online-only files take no local space, and reading them would download them.
        if CleanupFileSystem.isDataless(url) { return nil }
        if kind == .zip, deadline.isExpired || !InstallerZipInspector.isInstallerArchive(at: url) { return nil }
        // Never offer what the deletion safety net would refuse.
        if CleanupSafety.isProtected(url, kind: .installerFile) { return nil }
        guard let identity = FileIdentity.capture(url) else { return nil }

        let size: Int64
        if values.isDirectory == true {
            size = CleanupFileSystem.allocatedSize(of: url, deadline: deadline) ?? 0
        } else {
            size = Int64(values.fileSize ?? 0)
        }
        // Nothing to reclaim: an empty file, or a package whose contents are online-only.
        guard size > 0 else { return nil }
        return InstallerItem(
            url: url,
            kind: kind,
            size: size,
            addedDate: values.addedToDirectoryDate ?? values.contentModificationDate,
            source: source,
            downloadedFrom: downloadedFrom(url),
            identity: identity,
            match: index.match(installerFileName: url.lastPathComponent)
        )
    }

    // MARK: - Download source

    /// The URLs a browser or mail client recorded when the file was saved.
    static func downloadedFrom(_ url: URL) -> [String] {
        let name = "com.apple.metadata:kMDItemWhereFroms"
        let length = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard length > 0, length < 64 * 1024 else { return [] }
        var buffer = [UInt8](repeating: 0, count: length)
        let read = getxattr(url.path, name, &buffer, length, 0, XATTR_NOFOLLOW)
        guard read > 0 else { return [] }
        let plist = try? PropertyListSerialization.propertyList(from: Data(buffer.prefix(read)), format: nil)
        return (plist as? [String] ?? []).filter { !$0.isEmpty }
    }
}
