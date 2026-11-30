//
//  DiskImageInspector.swift
//  AxoCleaner
//
//  On request, mounts a disk image read-only and hidden to read the apps
//  inside it, so a name-based match can be confirmed by bundle identifier.
//

import Foundation

enum DiskImageInspector {
    static let attachTimeout: TimeInterval = 60

    enum InspectionError: LocalizedError {
        case attachFailed(String)
        case timedOut
        case noMountPoint

        var errorDescription: String? {
            switch self {
            case .attachFailed(let detail): return String(localized: "Couldn't open the disk image: \(detail)")
            case .timedOut: return String(localized: "Opening the disk image took too long")
            case .noMountPoint: return String(localized: "The disk image has no readable volume")
            }
        }
    }

    /// The apps at the top level of the image's volumes. Images that ask for
    /// a license agreement fail rather than wait, because stdin is empty.
    static func bundledApps(in image: URL) throws -> [InstalledApp] {
        let output = try run(
            "/usr/bin/hdiutil",
            ["attach", "-nobrowse", "-readonly", "-noverify", "-noautoopen", "-plist", image.path],
            timeout: attachTimeout
        )
        guard output.status == 0 else {
            throw InspectionError.attachFailed(output.error.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let mountPoints = parseMountPoints(output.data)
        defer {
            for mountPoint in mountPoints {
                _ = try? run("/usr/bin/hdiutil", ["detach", mountPoint, "-force", "-quiet"], timeout: 30)
            }
        }
        guard !mountPoints.isEmpty else { throw InspectionError.noMountPoint }

        var apps: [InstalledApp] = []
        for mountPoint in mountPoints {
            let volume = URL(fileURLWithPath: mountPoint, isDirectory: true)
            let contents = (try? FileManager.default.contentsOfDirectory(at: volume, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for url in contents where url.pathExtension.caseInsensitiveCompare("app") == .orderedSame && !CleanupFileSystem.isSymlink(url) {
                if let app = InstalledAppIndex.read(url) { apps.append(app) }
            }
        }
        return apps
    }

    static func parseMountPoints(_ data: Data) -> [String] {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else { return [] }
        return entities.compactMap { $0["mount-point"] as? String }
    }

    private struct ProcessOutput {
        let status: Int32
        let data: Data
        let error: String
    }

    private static func run(_ launchPath: String, _ arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()

        // Drain pipes while waiting so a chatty process can't block on a full pipe.
        var outputData = Data()
        var errorData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            outputData = output.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errorData = error.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = finished.wait(timeout: .now() + 5)
            throw InspectionError.timedOut
        }
        group.wait()
        return ProcessOutput(status: process.terminationStatus, data: outputData, error: String(decoding: errorData, as: UTF8.self))
    }
}
