//
//  CleanupFoundation.swift
//  AxoCleaner
//
//  Shared building blocks for scan-and-trash features (installer sweeper,
//  project build-folder purge): file identity locking, scan status and
//  deadlines, on-disk size measurement, and Trash-group handling.
//

import AlinFoundation
import Darwin
import Foundation

// MARK: - File identity

/// A snapshot of a file system item taken when the user confirms a deletion.
/// Re-checked just before the item is moved, so a file that was replaced or
/// changed in between (a re-download, a rebuild) is skipped instead of trashed.
struct FileIdentity: Equatable, Codable, Sendable {
    let device: Int64
    let inode: UInt64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    /// Byte size for regular files; nil for directories, whose st_size is meaningless.
    let size: Int64?

    static func capture(_ url: URL) -> FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        let type = info.st_mode & S_IFMT
        guard type == S_IFREG || type == S_IFDIR else { return nil }
        return FileIdentity(
            device: Int64(info.st_dev),
            inode: UInt64(info.st_ino),
            modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec),
            size: type == S_IFREG ? Int64(info.st_size) : nil
        )
    }

    func matches(_ url: URL) -> Bool {
        FileIdentity.capture(url) == self
    }
}

// MARK: - Scan status and deadlines

/// Whether a scan saw everything it was asked to look at. A partial scan's
/// results are still individually valid, but must be reported as partial and
/// never auto-selected in bulk.
enum CleanupScanStatus: Equatable, Sendable {
    case complete
    case partial(reasons: [String])

    var isComplete: Bool { self == .complete }

    var jsonValue: String { isComplete ? "complete" : "partial" }

    var reasons: [String] {
        if case .partial(let reasons) = self { return reasons }
        return []
    }

    static func from(reasons: [String]) -> CleanupScanStatus {
        reasons.isEmpty ? .complete : .partial(reasons: reasons)
    }
}

/// A single time budget shared by every step of one scan.
struct CleanupDeadline: Sendable {
    let end: Date

    init(seconds: TimeInterval) {
        end = Date().addingTimeInterval(seconds)
    }

    var isExpired: Bool { Date() >= end }
    var remaining: TimeInterval { max(0, end.timeIntervalSinceNow) }
}

// MARK: - File system helpers

enum CleanupFileSystem {
    /// Online-only (dataless) items. Reading their contents would trigger a
    /// download from the cloud provider, so scans must skip them.
    static func isDataless(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_flags & UInt32(SF_DATALESS) != 0
    }

    static func isSymlink(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFLNK
    }

    static func modificationDate(_ url: URL) -> Date? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        let spec = info.st_mtimespec
        return Date(timeIntervalSince1970: TimeInterval(spec.tv_sec) + TimeInterval(spec.tv_nsec) / 1_000_000_000)
    }

    /// Space actually used on disk: allocated sizes, with hard-linked files
    /// counted once. Returns nil when the deadline ran out before the walk finished.
    static func allocatedSize(of url: URL, deadline: CleanupDeadline? = nil) -> Int64? {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .linkCountKey, .fileResourceIdentifierKey]
        let rootValues = try? url.resourceValues(forKeys: Set(keys + [.isDirectoryKey]))
        if rootValues?.isDirectory != true {
            return Int64(rootValues?.totalFileAllocatedSize ?? rootValues?.fileAllocatedSize ?? 0)
        }
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else {
            return nil
        }
        var total: Int64 = 0
        var seenLinked = Set<NSObject>()
        var counter = 0
        for case let item as URL in enumerator {
            counter += 1
            if counter % 512 == 0, deadline?.isExpired == true { return nil }
            guard let values = try? item.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            if (values.linkCount ?? 1) > 1, let identifier = values.fileResourceIdentifier as? NSObject {
                guard seenLinked.insert(identifier).inserted else { continue }
            }
            total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        return total
    }
}

// MARK: - Trashing locked items

struct CleanupTrashOutcome {
    let moved: [URL]
    /// Items whose identity no longer matched the snapshot taken at confirmation.
    let changed: [URL]
    let missing: [URL]
    let failed: [URL]
    /// Items the deletion safety net refused (Locations.isProtectedFromDeletion / DeletionSafetyPolicy).
    var protected: [URL] = []
    /// The ~/.Trash folder holding this batch, for "empty these from Trash now".
    let trashGroup: URL?
}

/// The project-wide deletion safety net, applied to the cleanup features.
enum CleanupSafety {
    private static let locations = Locations()

    static func isProtected(_ url: URL, kind: CleanupDeletionKind) -> Bool {
        locations.isProtectedFromDeletion(url, cleanup: kind)
    }
}

enum CleanupTrash {
    /// Re-checks each item against the deletion safety net and its identity,
    /// then moves the unchanged ones to the Trash as one named group
    /// (recorded in undo history).
    static func moveToTrash(
        _ items: [(url: URL, identity: FileIdentity)], kind: CleanupDeletionKind, groupName: String, isCLI: Bool = false
    ) -> CleanupTrashOutcome {
        var changed: [URL] = []
        var missing: [URL] = []
        var protected: [URL] = []
        var eligible: [URL] = []
        for item in items {
            switch fileSystemItemStatus(at: item.url) {
            case .missing:
                missing.append(item.url)
            case .present, .unreadable:
                if CleanupSafety.isProtected(item.url, kind: kind) {
                    protected.append(item.url)
                } else if item.identity.matches(item.url) {
                    eligible.append(item.url)
                } else {
                    changed.append(item.url)
                }
            }
        }
        guard !eligible.isEmpty else {
            return CleanupTrashOutcome(moved: [], changed: changed, missing: missing, failed: [], protected: protected, trashGroup: nil)
        }
        let result = FileManagerUndo.shared.deleteFilesWithResult(at: eligible, isCLI: isCLI, bundleName: groupName)
        return CleanupTrashOutcome(
            moved: eligible.filter { result.moved.contains($0) },
            changed: changed,
            missing: missing,
            failed: eligible.filter { result.failed.contains($0) },
            protected: protected,
            trashGroup: result.trashGroup
        )
    }

    /// Whether `group` is one of our timestamped batch folders directly inside the user's Trash.
    static func isTrashGroup(_ group: URL) -> Bool {
        let trash = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".Trash").resolvingSymlinksInPath().standardizedFileURL
        let resolved = group.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.deletingLastPathComponent().path == trash.path,
              resolved.path != trash.path,
              !CleanupFileSystem.isSymlink(group) else { return false }
        // FileManagerUndo names batches "<name>_yyyy-MM-dd_HH-mm-ss".
        return resolved.lastPathComponent.range(of: #"_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }

    /// Permanently deletes one batch folder from the Trash and drops its undo-history record.
    @discardableResult
    static func emptyTrashGroup(_ group: URL) -> Bool {
        guard isTrashGroup(group) else {
            printOS("⚠️ Refused to empty \(group.path): not a cleanup batch in the Trash")
            return false
        }
        do {
            try FileManager.default.removeItem(at: group)
        } catch {
            printOS("Trash Error: could not empty \(group.lastPathComponent): \(error.localizedDescription)")
            return false
        }
        Task { @MainActor in
            UndoHistoryManager.shared.removeRecord(bundleFolderPath: group.path)
        }
        return true
    }
}
