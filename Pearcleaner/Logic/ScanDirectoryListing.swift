//
//  ScanDirectoryListing.swift
//  Pearcleaner
//
//  Shared by the app and the privileged helper. A scan sometimes meets a
//  folder only root may open. The helper lists it with the code below, which
//  can only report names: it takes a path, runs no command and changes
//  nothing on disk.
//

import Foundation

/// One entry of a folder listing.
struct ScanDirectoryEntry: Equatable {
    let name: String
    let isDirectory: Bool
}

enum ScanDirectoryListingError: Error, Equatable {
    /// Not an absolute, already-normalised path.
    case invalidPath
    /// The system refused; carries errno.
    case system(Int32)
    case tooManyEntries
}

enum ScanDirectoryListing {
    /// A folder with more entries than this is refused, so a reply stays a
    /// bounded size.
    static let maximumEntries = 200_000

    /// Names and kinds of the entries directly inside `path`.
    ///
    /// The path must be absolute and free of "." and ".." parts. A symlink in
    /// its last part is refused rather than followed, and a symlink inside the
    /// folder is reported as a non-folder, so a listing never leaves the
    /// folder that was asked for.
    static func entries(atPath path: String, limit: Int = maximumEntries) throws -> [ScanDirectoryEntry] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), !path.utf8.contains(0), !parts.contains("."), !parts.contains("..") else {
            throw ScanDirectoryListingError.invalidPath
        }
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ScanDirectoryListingError.system(errno) }
        guard let directory = fdopendir(descriptor) else {
            let code = errno
            close(descriptor)
            throw ScanDirectoryListingError.system(code)
        }
        defer { closedir(directory) }

        var entries: [ScanDirectoryEntry] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw ScanDirectoryListingError.system(errno) }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            if name == "." || name == ".." { continue }
            var isDirectory = entry.pointee.d_type == DT_DIR
            if entry.pointee.d_type == DT_UNKNOWN {
                var info = stat()
                if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
                }
            }
            entries.append(ScanDirectoryEntry(name: name, isDirectory: isDirectory))
            if entries.count > limit { throw ScanDirectoryListingError.tooManyEntries }
        }
        return entries
    }
}
