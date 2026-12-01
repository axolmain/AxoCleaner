//
//  ScanDirectoryReader.swift
//  Pearcleaner
//
//  How a scan lists a folder. It reads the folder itself, and when macOS
//  refuses for lack of permission it asks the privileged helper for the
//  listing instead, so a root-owned folder does not leave the scan
//  incomplete.
//

import Foundation

enum ScanDirectoryReader {
    /// Lists a folder as root, or returns nil when that is not possible.
    typealias PrivilegedLister = (String) -> [ScanDirectoryEntry]?

    /// The lister scans use. The app points it at the helper; tests leave it
    /// alone and pass their own.
    static var privilegedLister: PrivilegedLister = { HelperToolManager.shared.listDirectory(atPath: $0) }

    /// The entries directly inside `path`.
    ///
    /// Throws the original error when the folder cannot be read and the
    /// helper cannot read it either, so the caller can report it.
    static func entries(
        atPath path: String,
        privilegedLister: PrivilegedLister = ScanDirectoryReader.privilegedLister
    ) throws -> [ScanDirectoryEntry] {
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: path)
            let folder = URL(fileURLWithPath: path)
            return names.compactMap { name in
                // directoryHint skips an extra stat per entry; fileExists is the directory test.
                let item = folder.appending(path: name, directoryHint: .notDirectory)
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory) else { return nil }
                return ScanDirectoryEntry(name: name, isDirectory: isDirectory.boolValue)
            }
        } catch {
            guard isPermissionError(error), let entries = privilegedLister(path) else { throw error }
            return entries
        }
    }

    /// Whether an error means "you may not read this", as opposed to the
    /// folder being missing or not a folder. Only these go to the helper.
    static func isPermissionError(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return [Int(EACCES), Int(EPERM)].contains(error.code) }
        if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoPermissionError { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isPermissionError(underlying) }
        return false
    }
}

// MARK: - Remembered listings

extension ScanDirectoryReader {
    /// One entry as a scan uses it: with its name already normalised for
    /// matching, which is the expensive part to repeat for every app.
    struct Item: Equatable {
        let name: String
        let isDirectory: Bool
        let normalizedName: String
    }

    /// The entries directly inside `path`, from the cache when the folder has
    /// not changed since it was last read.
    static func items(
        atPath path: String,
        cache: ScanListingCache = .shared,
        privilegedLister: PrivilegedLister = ScanDirectoryReader.privilegedLister
    ) throws -> [Item] {
        try cache.items(atPath: path, privilegedLister: privilegedLister)
    }

    /// The name a scan matches an entry by: a folder or an extensionless
    /// file keeps its whole name, any other file loses its extension.
    static func normalizedName(_ name: String, isDirectory: Bool, in folder: URL) -> String {
        let item = folder.appending(path: name, directoryHint: .notDirectory)
        if isDirectory || item.pathExtension.isEmpty { return name.pearFormat() }
        return (name as NSString).deletingPathExtension.pearFormat()
    }
}

/// Remembers folder listings between scans.
///
/// Every app scan walks the same folders; only the matching differs. A
/// listing is reused only while the folder's identity and modification times
/// are exactly what they were when it was read. Adding, removing or renaming
/// an entry changes the folder's modification time, so a reused listing is
/// never out of date. Symlinks are the exception, because what they point at
/// can change without touching the folder, so they are resolved on every use.
final class ScanListingCache: @unchecked Sendable {
    static let shared = ScanListingCache()

    /// A folder changed more recently than this is not remembered: on a file
    /// system with coarse timestamps a second change could go unseen.
    let settleTime: TimeInterval

    init(settleTime: TimeInterval = 2) {
        self.settleTime = settleTime
    }

    private enum Kind { case directory, symlink, other }

    private struct RawEntry {
        let name: String
        let kind: Kind
        /// Normalised name for a non-symlink, whose kind cannot change.
        let normalizedName: String?
    }

    private struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let modified: [Int]
        let changed: [Int]

        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
            changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }

        func isSettled(after settleTime: TimeInterval) -> Bool {
            Date().timeIntervalSince1970 - Double(max(modified[0], changed[0])) >= settleTime
        }
    }

    private struct Remembered {
        let stamp: Stamp
        let entries: [RawEntry]
        /// Ready-made result when the folder holds no symlinks.
        let items: [ScanDirectoryReader.Item]?
    }

    private let lock = NSLock()
    private var remembered: [String: Remembered] = [:]
    private(set) var hits = 0
    private(set) var misses = 0

    func removeAll() {
        lock.lock()
        remembered.removeAll()
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return remembered.count
    }

    func items(
        atPath path: String,
        privilegedLister: ScanDirectoryReader.PrivilegedLister
    ) throws -> [ScanDirectoryReader.Item] {
        let folder = URL(fileURLWithPath: path)
        let before = Stamp(path: path)

        lock.lock()
        let known = remembered[path]
        lock.unlock()
        if let known, let before, known.stamp == before {
            lock.lock()
            hits += 1
            lock.unlock()
            return known.items ?? resolve(known.entries, in: folder)
        }

        let entries: [RawEntry]
        do {
            entries = try read(folder)
        } catch {
            lock.lock()
            remembered[path] = nil
            lock.unlock()
            guard ScanDirectoryReader.isPermissionError(error), let listed = privilegedLister(path) else { throw error }
            // The helper never follows a symlink, so its answer has none to resolve.
            entries = listed.map { entry in
                RawEntry(
                    name: entry.name, kind: entry.isDirectory ? .directory : .other,
                    normalizedName: ScanDirectoryReader.normalizedName(entry.name, isDirectory: entry.isDirectory, in: folder))
            }
        }

        let hasSymlinks = entries.contains { $0.kind == .symlink }
        let items = resolve(entries, in: folder)
        lock.lock()
        misses += 1
        if let before, before.isSettled(after: settleTime), Stamp(path: path) == before {
            remembered[path] = Remembered(stamp: before, entries: entries, items: hasSymlinks ? nil : items)
        } else {
            remembered[path] = nil
        }
        lock.unlock()
        return items
    }

    private func read(_ folder: URL) throws -> [RawEntry] {
        // One bulk call returns each entry's kind with its name, in place of a
        // separate check per entry.
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        // The URL-based call refuses a folder that is itself a symlink, where
        // the path-based one a scan used before follows it. Follow it here.
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder.resolvingSymlinksInPath(), includingPropertiesForKeys: keys, options: [])
        return urls.map { url in
            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: Set(keys))
            // A symlink, or an entry macOS will not let this process examine
            // (the plain reader drops those), is checked again on every use.
            if values?.isSymbolicLink == true || values == nil || !FileManager.default.fileExists(atPath: url.path) {
                return RawEntry(name: name, kind: .symlink, normalizedName: nil)
            }
            let isDirectory = values?.isDirectory == true
            return RawEntry(
                name: name, kind: isDirectory ? .directory : .other,
                normalizedName: ScanDirectoryReader.normalizedName(name, isDirectory: isDirectory, in: folder))
        }
    }

    private func resolve(_ entries: [RawEntry], in folder: URL) -> [ScanDirectoryReader.Item] {
        entries.compactMap { entry in
            switch entry.kind {
            case .directory, .other:
                return ScanDirectoryReader.Item(
                    name: entry.name, isDirectory: entry.kind == .directory, normalizedName: entry.normalizedName ?? "")
            case .symlink:
                // Follow it, as an ordinary listing does. A dangling one is dropped.
                let item = folder.appending(path: entry.name, directoryHint: .notDirectory)
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory) else { return nil }
                return ScanDirectoryReader.Item(
                    name: entry.name, isDirectory: isDirectory.boolValue,
                    normalizedName: ScanDirectoryReader.normalizedName(entry.name, isDirectory: isDirectory.boolValue, in: folder))
            }
        }
    }

    /// Reads every folder an app scan visits, so the first scan after launch
    /// finds them remembered. `roots` are walked two levels deep, as a scan
    /// does, skipping the same top-level system folders.
    func prewarm(roots: [String], skipping skipped: Set<String>, privilegedLister: @escaping ScanDirectoryReader.PrivilegedLister) {
        DispatchQueue.global(qos: .utility).async {
            DispatchQueue.concurrentPerform(iterations: roots.count) { index in
                self.walk(roots[index], depth: 0, skipping: skipped, privilegedLister: privilegedLister)
            }
        }
    }

    private func walk(_ path: String, depth: Int, skipping skipped: Set<String>, privilegedLister: ScanDirectoryReader.PrivilegedLister) {
        guard let items = try? items(atPath: path, privilegedLister: privilegedLister), depth < 2 else { return }
        for item in items where item.isDirectory && !(depth == 0 && skipped.contains(item.name)) {
            walk(path + "/" + item.name, depth: depth + 1, skipping: skipped, privilegedLister: privilegedLister)
        }
    }
}
