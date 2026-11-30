//
//  InstallerZipInspector.swift
//  AxoCleaner
//
//  Decides whether a zip archive is an app or installer download by reading
//  its central directory (the table of contents at the end of a zip file).
//  It never decompresses anything and never reads more than a bounded amount.
//

import Foundation

enum InstallerZipInspector {
    /// How many entries to look at. App downloads put the bundle first.
    static let entryLimit = 64
    /// Upper bound on the bytes of central directory we'll read.
    static let maxDirectoryBytes = 1 << 20

    private static let endRecordSignature: UInt32 = 0x0605_4B50
    private static let directoryEntrySignature: UInt32 = 0x0201_4B50
    private static let endRecordSize = 22
    private static let maxCommentSize = 0xFFFF

    /// The first entry names in the archive, or nil when the file isn't a
    /// readable plain zip (corrupt, truncated, ZIP64 or unreadable).
    static func entryNames(at url: URL, limit: Int = entryLimit) -> [String]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize >= UInt64(endRecordSize) else { return nil }

        let tailLength = min(fileSize, UInt64(endRecordSize + maxCommentSize))
        guard (try? handle.seek(toOffset: fileSize - tailLength)) != nil,
              let tail = try? handle.read(upToCount: Int(tailLength)),
              tail.count == Int(tailLength) else { return nil }
        let tailStart = fileSize - tailLength

        guard let endOffset = findEndRecord(in: tail) else { return nil }
        let totalEntries = Int(tail.uint16(at: endOffset + 10))
        let directorySize = UInt64(tail.uint32(at: endOffset + 12))
        let directoryOffset = UInt64(tail.uint32(at: endOffset + 16))
        // ZIP64 archives keep the real values elsewhere; we don't follow them.
        if totalEntries == 0xFFFF || directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF { return nil }
        let endRecordPosition = tailStart + UInt64(endOffset)
        guard directoryOffset + directorySize <= endRecordPosition else { return nil }

        let readLength = Int(min(directorySize, UInt64(maxDirectoryBytes)))
        guard (try? handle.seek(toOffset: directoryOffset)) != nil,
              let directory = try? handle.read(upToCount: readLength),
              directory.count == readLength else { return nil }
        return parseDirectory(directory, totalEntries: totalEntries, limit: limit)
    }

    /// Whether a list of entry names describes an app or installer download.
    static func namesIndicateInstaller(_ names: [String]) -> Bool {
        names.contains { name in
            // Finder adds resource-fork copies under __MACOSX; ignore them.
            if name.hasPrefix("__MACOSX/") { return false }
            let components = name.split(separator: "/").map { $0.lowercased() }
            if components.contains(where: { $0.hasSuffix(".app") && $0.count > 4 }) { return true }
            guard let last = components.last else { return false }
            return [".pkg", ".mpkg", ".dmg", ".xip"].contains { last.hasSuffix($0) && last.count > $0.count }
        }
    }

    static func isInstallerArchive(at url: URL) -> Bool {
        guard let names = entryNames(at: url) else { return false }
        return namesIndicateInstaller(names)
    }

    // MARK: - Parsing

    /// Searches backwards for the end-of-central-directory record, checking
    /// that its comment length runs exactly to the end of the file.
    static func findEndRecord(in tail: Data) -> Int? {
        guard tail.count >= endRecordSize else { return nil }
        var offset = tail.count - endRecordSize
        while offset >= 0 {
            if tail.uint32(at: offset) == endRecordSignature {
                let commentLength = Int(tail.uint16(at: offset + 20))
                if offset + endRecordSize + commentLength == tail.count { return offset }
            }
            offset -= 1
        }
        return nil
    }

    static func parseDirectory(_ directory: Data, totalEntries: Int, limit: Int) -> [String]? {
        var names: [String] = []
        var offset = 0
        let wanted = min(totalEntries, limit)
        while names.count < wanted {
            guard offset + 46 <= directory.count,
                  directory.uint32(at: offset) == directoryEntrySignature else {
                // A truncated read of a huge directory is fine once we have some names.
                return names.isEmpty && wanted > 0 ? nil : names
            }
            let nameLength = Int(directory.uint16(at: offset + 28))
            let extraLength = Int(directory.uint16(at: offset + 30))
            let commentLength = Int(directory.uint16(at: offset + 32))
            let nameStart = offset + 46
            guard nameStart + nameLength <= directory.count else {
                return names.isEmpty ? nil : names
            }
            let nameData = directory.subdata(in: nameStart..<(nameStart + nameLength))
            names.append(String(decoding: nameData, as: UTF8.self))
            offset = nameStart + nameLength + extraLength + commentLength
        }
        return names
    }
}

private extension Data {
    func uint16(at offset: Int) -> UInt16 {
        let start = startIndex + offset
        return UInt16(self[start]) | UInt16(self[start + 1]) << 8
    }

    func uint32(at offset: Int) -> UInt32 {
        let start = startIndex + offset
        return UInt32(self[start]) | UInt32(self[start + 1]) << 8 | UInt32(self[start + 2]) << 16 | UInt32(self[start + 3]) << 24
    }
}
