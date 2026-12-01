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
