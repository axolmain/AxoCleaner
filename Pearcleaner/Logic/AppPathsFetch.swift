//
//  AppPathsFetch.swift
//  Pearcleaner
//
//  Created by Alin Lupascu on 2/6/25.
//

import Foundation
import AppKit
import SwiftUI
import AlinFoundation

extension String {
    /// Strips trailing version numbers and digits from app names
    /// "Bartender 6" → "Bartender"
    /// "Firefox 120.0" → "Firefox"
    func strippingTrailingDigits() -> String {
        return self.replacingOccurrences(
            of: #"\s+\d+(\.\d+)*\s*$"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespaces)
    }
}

class AppPathFinder {
    // Shared properties
    private var appInfo: AppInfo
    private var locations: Locations
    private var ownedFiles = Set<URL>()
    private let collectionAccessQueue = DispatchQueue(label: "com.axolmain.AxoCleaner.appPathFinder.collectionAccess")
    @AppStorage("settings.general.searchSensitivity") private var sensitivityLevel: SearchSensitivityLevel = .strict
    @AppStorage("settings.general.searchTextContent") private var searchTextContent: Bool = false

    // Optional override sensitivity level for per-app settings
    private var overrideSensitivityLevel: SearchSensitivityLevel?

    // GUI-specific properties (can be nil for CLI)
    private var appState: AppState?
    private var undo: Bool = false
    private var completion: (() -> Void)?
    private let scanID: UUID?
    private var unreadablePaths = Set<String>()
    private var stageTimer = ScanStageTimer()
    /// How long the last finished scan took, stage by stage. For the console and for timing checks.
    private(set) var lastScanTimings = ""

    private var shouldStop: Bool {
        guard let scanID, let appState else { return false }
        return !appState.appScanCoordinator.isCurrent(scanID)
    }

    private func publishProgress(_ stage: String, found: Int? = nil) {
        guard scanID != nil else { return }
        DispatchQueue.main.async {
            guard !self.shouldStop else { return }
            self.appState?.appScanStage = stage
            if let found { self.appState?.appScanFoundCount = found }
        }
    }

    private func recordReadFailure(_ error: Error, at path: String) {
        guard !DeletionSafetyPolicy.isMissingFileError(error) else { return }
        collectionAccessQueue.sync { _ = unreadablePaths.insert(path) }
    }

    // Use a Set for fast membership testing
    private var collectionSet: Set<URL> = []
    /// The paths in `collectionSet`, for the membership test in the scan's
    /// hot loop, where hashing a URL per entry was a measurable cost.
    private var collectedPaths = Set<String>()
    private let collectedPathsLock = NSLock()
    /// The sensitivity this scan runs at, read once. Reading the setting
    /// costs a preferences lookup, and matching asked for it per entry.
    private var scanSensitivity: SearchSensitivityLevel = .strict
    private var applicableConditions: [Condition] = []

    // Change from lazy var to regular property initialized in init
    private let cachedIdentifiers: (formattedBundleId: String, bundleLastTwoComponents: String, formattedAppName: String, formattedAppNameStripped: String?, appNameLettersOnly: String, pathComponentName: String, useBundleIdentifier: Bool, formattedCompanyName: String?, formattedEntitlements: [String], formattedTeamIdentifier: String?, formattedBaseBundleId: String?)

    // Exclusion list for app file search (computed property to always get current list)
    private var formattedAppExclusionList: [String] {
        return FolderSettingsManager.shared.fileFolderPathsApps.map { $0.pearFormat() }
    }

    // Computed property to get the effective sensitivity level
    private var effectiveSensitivityLevel: SearchSensitivityLevel {
        return overrideSensitivityLevel ?? sensitivityLevel
    }

    // Initializer for both CLI and GUI
    init(appInfo: AppInfo, locations: Locations, appState: AppState? = nil, undo: Bool = false, sensitivityOverride: SearchSensitivityLevel? = nil, scanID: UUID? = nil, completion: (() -> Void)? = nil) {
        self.appInfo = appInfo
        self.locations = locations
        self.appState = appState
        self.undo = undo
        self.overrideSensitivityLevel = sensitivityOverride
        self.completion = completion
        self.scanID = scanID

        // Initialize cachedIdentifiers eagerly and thread-safely
        let formattedBundleId = appInfo.bundleIdentifier.pearFormat()
        let bundleComponents = appInfo.bundleIdentifier
            .components(separatedBy: ".")
            .compactMap { $0 != "-" ? $0.lowercased() : nil }
        let bundleLastTwoComponents = bundleComponents.suffix(2).joined()
        let formattedAppName = appInfo.appName.pearFormat()
        let appNameLettersOnly = formattedAppName.filter { $0.isLetter }
        let pathComponentName = appInfo.path.lastPathComponent.replacingOccurrences(of: ".app", with: "")
        let useBundleIdentifier = AppPathFinder.isValidBundleIdentifier(appInfo.bundleIdentifier)

        // Extract company/dev name from 3-component bundle IDs (e.g., "com.knollsoft.Rectangle" -> "knollsoft")
        let formattedCompanyName: String?
        let rawComponents = appInfo.bundleIdentifier.components(separatedBy: ".")
        if rawComponents.count == 3 {
            formattedCompanyName = rawComponents[1].pearFormat()
        } else {
            formattedCompanyName = nil
        }

        // Pre-format entitlements once to avoid repeated formatting in the hot path
        let formattedEntitlements: [String] = appInfo.entitlements?.compactMap { entitlement in
            let formatted = entitlement.pearFormat()
            return formatted.isEmpty ? nil : formatted
        } ?? []

        // Pre-format team identifier once
        let formattedTeamIdentifier = appInfo.teamIdentifier?.pearFormat()

        // Create base bundle ID by stripping common suffixes (for matching launch daemons/agents)
        // e.g., "com.objective-see.blockblock.helper" -> "com.objective-see.blockblock"
        let formattedBaseBundleId: String?
        let commonSuffixes = ["helper", "agent", "daemon", "service", "xpc", "launcher", "updater", "installer", "uninstaller", "login", "extension", "plugin"]
        if rawComponents.count >= 4 {
            let lastComponent = rawComponents.last?.lowercased() ?? ""
            if commonSuffixes.contains(lastComponent) {
                // Remove last component and format
                let baseBundleId = rawComponents.dropLast().joined(separator: ".")
                formattedBaseBundleId = baseBundleId.pearFormat()
            } else {
                formattedBaseBundleId = nil
            }
        } else {
            formattedBaseBundleId = nil
        }

        // Strip trailing digits from app name for Enhanced/Deep mode matching
        // "Bartender 6" → "bartender6" (regular) + "bartender" (stripped)
        let appNameStripped = appInfo.appName.strippingTrailingDigits()
        let formattedAppNameStripped: String? = {
            let stripped = appNameStripped.pearFormat()
            // Only use if different from regular formatted name and not empty
            return (stripped != formattedAppName && !stripped.isEmpty) ? stripped : nil
        }()

        self.cachedIdentifiers = (formattedBundleId, bundleLastTwoComponents, formattedAppName, formattedAppNameStripped, appNameLettersOnly, pathComponentName, useBundleIdentifier, formattedCompanyName, formattedEntitlements, formattedTeamIdentifier, formattedBaseBundleId)
        self.scanSensitivity = effectiveSensitivityLevel
        // Which special-case rules apply depends only on the app, so work it
        // out once instead of once per scanned entry.
        self.applicableConditions = useBundleIdentifier
            ? conditions.filter { formattedBundleId.contains($0.bundle_id) }
            : []
    }

    /// Uses Launch Services to protect identifier-scoped data still used by another copy.
    private func verifiedUninstallFiles() -> Set<URL> {
        let bundle = appInfo.uninstallBundleURL.standardizedFileURL
        guard !DeletionSafetyPolicy.isSystemApp(bundle), DeletionSafetyPolicy.isUnaliased(bundle) else { return [] }
        let bundlePath = bundle.path
        let identifier = appInfo.bundleIdentifier
        var verified = Set<URL>()
        if !DeletionSafetyPolicy.isInTrash(bundle), fileSystemItemMayExist(at: bundle) {
            verified.insert(bundle)
        }
        guard !identifier.isEmpty, identifier != "-" else { return verified }

        let copies = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier)
        let hasOtherCopy = copies.contains { copy in
            let copyPath = copy.resolvingSymlinksInPath().standardizedFileURL.path
            return !DeletionSafetyPolicy.isInTrash(copy) && copyPath != bundlePath
                && !copyPath.hasPrefix(bundlePath + "/") && fileSystemItemMayExist(at: copy)
        }
        if !hasOtherCopy {
            verified.formUnion(DeletionSafetyPolicy.ownedLibraryFiles(
                bundleIdentifier: identifier,
                userLibrary: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"),
                localLibrary: URL(fileURLWithPath: "/Library"),
                appBundle: appInfo.path,
                onReadError: recordReadFailure
            ))
        }
        return verified
    }

    var unreadableUninstallPaths: [String] {
        collectionAccessQueue.sync { unreadablePaths.sorted() }
    }

    // Combined processing for directories and files
    private func processLocation(_ location: String) {
        processLocation(location, currentDepth: 0, maxDepth: 1, isLibraryRootSearch: false)
    }

    private func processLocation(_ location: String, currentDepth: Int, maxDepth: Int, isLibraryRootSearch: Bool = false) {
        guard !shouldStop else { return }
        do {
            let contents = try ScanDirectoryReader.items(atPath: location)
            var localResults: [URL] = []
            var subdirectoriesToSearch: [String] = []

            // This loop runs for every entry of every scanned folder, well over
            // a hundred thousand times per scan. It works on plain path strings
            // and builds a URL only for an entry that matched.
            let locationURL = URL(fileURLWithPath: location)
            let locationPath = locationURL.path
            for entry in contents {
                guard !shouldStop else { return }
                let itemPath = locationPath + "/" + entry.name
                // A folder or extensionless file keeps its whole name; any other file loses its extension.
                let normalizedItemName = entry.normalizedName
                if shouldSkipItem(normalizedItemName, itemPath: itemPath) { continue }

                if specificCondition(normalizedItemName: normalizedItemName, itemPath: itemPath, itemName: entry.name) {
                    // A matching child does not establish ownership of its parent.
                    localResults.append(locationURL.appending(path: entry.name, directoryHint: .notDirectory))
                }

                // If this is a directory and we haven't reached max depth, mark for recursive search.
                // For Library root searches at depth 0, skip the system folders excluded from deep search.
                if entry.isDirectory && currentDepth < maxDepth {
                    if !(isLibraryRootSearch && currentDepth == 0 && skipDeepSearch.contains(entry.name)) {
                        subdirectoriesToSearch.append(itemPath)
                    }
                }
            }

            if !localResults.isEmpty {
                let found = collectionAccessQueue.sync {
                    collectionSet.formUnion(localResults)
                    return collectionSet.count
                }
                collectedPathsLock.lock()
                collectedPaths.formUnion(localResults.map(\.path))
                collectedPathsLock.unlock()
                publishProgress(String(localized: "Searching app files…"), found: found)
            }

            // Recursively search subdirectories if we haven't reached max depth
            if currentDepth < maxDepth {
                for subdirectory in subdirectoriesToSearch {
                    processLocation(subdirectory, currentDepth: currentDepth + 1, maxDepth: maxDepth, isLibraryRootSearch: isLibraryRootSearch)
                }
            }
        } catch {
            recordReadFailure(error, at: location)
        }
    }

    /// Walks `roots` the way a scan walks its locations and returns what
    /// matched this app. Lets tests run the walk on folders of their own.
    func matches(inFolders roots: [String]) -> Set<URL> {
        for root in roots {
            processLocation(root, currentDepth: 0, maxDepth: 2, isLibraryRootSearch: true)
        }
        return collectionAccessQueue.sync { collectionSet }
    }

    // Asynchronous collection for GUI usage
    private func collectLocations() {
        let dispatchGroup = DispatchGroup()
        for location in self.locations.apps.paths {
            guard !shouldStop else { break }
            dispatchGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                // Use depth=2 for Library directories to find files in vendor subdirectories
                // Example: /Library/Objective-See/LuLu, ~/Library/Microsoft/Edge
                let isLibRoot = self.isLibraryDirectory(location)
                let maxDepth = isLibRoot ? 2 : 1
                self.processLocation(location, currentDepth: 0, maxDepth: maxDepth, isLibraryRootSearch: isLibRoot)
                dispatchGroup.leave()
            }
        }
        dispatchGroup.wait()
    }

    // Helper to determine if a location is a Library directory
    private func isLibraryDirectory(_ location: String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return location == "\(home)/Library" || location == "/Library"
    }

    // Skip items based on conditions and membership in collectionSet
    private func shouldSkipItem(_ normalizedItemName: String, itemPath: String) -> Bool {
        collectedPathsLock.lock()
        let containsItem = collectedPaths.contains(itemPath)
        collectedPathsLock.unlock()
        if containsItem {
            return true
        }
        for skipCondition in skipConditions {
            // Check path-based exclusions first
            for skipPath in skipCondition.skipPaths {
                if itemPath.hasPrefix(skipPath) {
                    return true
                }
            }

            // Check prefix-based exclusions
            if skipCondition.skipPrefix.contains(where: normalizedItemName.hasPrefix) {
                let isAllowed = skipCondition.allowPrefixes.contains(where: normalizedItemName.hasPrefix)
                if !isAllowed {
                    return true
                }
            }
        }
        return false
    }

    // Check if an item meets specific conditions using cached identifiers
    private func specificCondition(normalizedItemName: String, itemPath: String, itemName: String) -> Bool {
        let cached = self.cachedIdentifiers

        // Special handling for Steam games: also check Desktop for shortcuts
        if itemPath.contains("/Desktop/") && (itemName as NSString).pathExtension == "app" {
            let desktopAppName = (itemName as NSString).deletingPathExtension.pearFormat()
            if desktopAppName == cached.formattedAppName || desktopAppName == cached.appNameLettersOnly {
                return true
            }
        }

        // Special handling for Steam game main folder
        if self.appInfo.steam && itemPath.contains("/Library/Application Support/Steam/steamapps/common/") {
            let folderName = itemName.pearFormat()
            // Check if this folder matches the game name
            if folderName == cached.formattedAppName || folderName == cached.appNameLettersOnly {
                return true
            }
        }

        // Special handling for Steam game manifest files
        if self.appInfo.steam && itemPath.contains("/Library/Application Support/Steam/steamapps/") &&
           itemName.hasPrefix("appmanifest_") && (itemName as NSString).pathExtension == "acf" {

            // Extract the game ID from the filename (e.g., "appmanifest_1289310.acf" -> "1289310")
            let filename = itemName
            if let gameIdFromFile = extractGameId(from: filename) {
                // Get the game ID from the Steam launcher's run.sh file
                if let gameIdFromLauncher = getSteamGameId(from: self.appInfo.path) {
                    return gameIdFromFile == gameIdFromLauncher
                }
            }
        }

        // Check entitlements-based matching (using pre-formatted entitlements)
        // Strict: exact match only, Enhanced/Deep: contains match
        for entitlementFormatted in cached.formattedEntitlements {
            let isMatch = scanSensitivity == .strict
                ? normalizedItemName == entitlementFormatted
                : normalizedItemName.contains(entitlementFormatted)

            if isMatch {
                return true
            }
        }

        for condition in applicableConditions {
            if condition.exclude.contains(where: { normalizedItemName.contains($0) }) {
                return false
            }
            if condition.include.contains(where: { normalizedItemName.contains($0) }) {
                return true
            }
        }
        if self.appInfo.webApp {
            return normalizedItemName.contains(cached.formattedBundleId)
        }

        let fullBundleMatch = normalizedItemName.contains(cached.formattedBundleId)
        let sensitivity = scanSensitivity == .strict

        // Prevent false matches when cached values are empty strings
        let appNameMatch = !cached.formattedAppName.isEmpty && (sensitivity ? normalizedItemName == cached.formattedAppName : normalizedItemName.contains(cached.formattedAppName))
        let pathNameMatch = !cached.pathComponentName.isEmpty && (sensitivity ? normalizedItemName == cached.pathComponentName : normalizedItemName.contains(cached.pathComponentName))
        let appNameLettersMatch = !cached.appNameLettersOnly.isEmpty && (sensitivity ? normalizedItemName == cached.appNameLettersOnly : normalizedItemName.contains(cached.appNameLettersOnly))

        // Bundle ID component matching (Enhanced/Deep levels only)
        let twoComponentMatch: Bool
        if scanSensitivity != .strict {
            twoComponentMatch = normalizedItemName.contains(cached.bundleLastTwoComponents)
        } else {
            twoComponentMatch = false
        }

        // Company name matching (Deep level only)
        let companyMatch: Bool
        if scanSensitivity == .deep, let company = cached.formattedCompanyName, !company.isEmpty {
            companyMatch = normalizedItemName.contains(company)
        } else {
            companyMatch = false
        }

        // Team identifier matching (Deep level only)
        let teamIdMatch: Bool
        if scanSensitivity == .deep, let teamId = cached.formattedTeamIdentifier, !teamId.isEmpty {
            teamIdMatch = normalizedItemName.contains(teamId)
        } else {
            teamIdMatch = false
        }

        // Base bundle ID matching (for apps with .helper/.agent/etc. suffixes)
        // Matches launch daemons/agents that use base bundle ID without suffix
        let baseBundleIdMatch: Bool
        if let baseBundleId = cached.formattedBaseBundleId, !baseBundleId.isEmpty {
            baseBundleIdMatch = normalizedItemName.contains(baseBundleId)
        } else {
            baseBundleIdMatch = false
        }

        // Stripped app name matching (Enhanced/Deep only)
        // Matches files with version-stripped names: "Bartender 6" → also matches "bartender" files
        let strippedAppNameMatch: Bool
        if scanSensitivity != .strict, let stripped = cached.formattedAppNameStripped, !stripped.isEmpty {
            strippedAppNameMatch = normalizedItemName.contains(stripped)
        } else {
            strippedAppNameMatch = false
        }

        return (cached.useBundleIdentifier && fullBundleMatch) || (appNameMatch || pathNameMatch || appNameLettersMatch) || twoComponentMatch || companyMatch || teamIdMatch || baseBundleIdMatch || strippedAppNameMatch
    }
    
    // Helper function to extract game ID from manifest filename
    private func extractGameId(from filename: String) -> String? {
        // Extract from "appmanifest_1289310.acf" -> "1289310"
        let components = filename.components(separatedBy: "_")
        if components.count >= 2 {
            let gameIdWithExtension = components[1]
            return gameIdWithExtension.components(separatedBy: ".").first
        }
        return nil
    }
    
    // Helper function to get Steam game ID from the launcher's run.sh file
    private func getSteamGameId(from appPath: URL) -> String? {
        let runShPath = appPath.appendingPathComponent("Contents/MacOS/run.sh")
        
        guard FileManager.default.fileExists(atPath: runShPath.path) else {
            return nil
        }
        
        do {
            let content = try String(contentsOf: runShPath, encoding: .utf8)
            // Look for "steam://run/" pattern and extract the number after it
            if let range = content.range(of: "steam://run/") {
                let afterRun = String(content[range.upperBound...])
                // Extract the number (game ID) which should be at the beginning
                let gameId = afterRun.components(separatedBy: CharacterSet.decimalDigits.inverted).first
                return gameId?.isEmpty == false ? gameId : nil
            }
        } catch {
            printOS("Error reading run.sh file: \(error)")
        }
        
        return nil
    }

    // Check for associated zombie files
    private func fetchAssociatedZombieFiles() -> [URL] {
        let storedFiles = ZombieFileStorage.shared.getAssociatedFiles(for: self.appInfo.path)

        // Only return files that actually exist on disk
        // Keep associations in storage so they can be restored if file comes back
        return storedFiles.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    // Helper method to check bundle identifier validity - now static
    private static func isValidBundleIdentifier(_ bundleIdentifier: String) -> Bool {
        let components = bundleIdentifier.components(separatedBy: ".")
        if components.count == 1 {
            return bundleIdentifier.count >= 5
        }
        return true
    }

    // Check spotlight index for leftovers missed by manual search
    private func spotlightSupplementalPaths() -> [URL] {
        guard !shouldStop else { return [] }
        publishProgress(String(localized: "Checking Spotlight…"))
        // Spotlight enabled for all levels with sensitivity-appropriate matching
        // Strict: Exact matches only (via ==[cd] predicate and post-filter)
        // Enhanced/Deep: Contains matches (via CONTAINS[cd] predicate)
        updateOnMain {
            if !self.shouldStop { self.appState?.progressStep = 1 }
        }
        var results: [URL] = []
        let query = NSMetadataQuery()

        let appName = self.appInfo.appName
        let bundleID = self.appInfo.bundleIdentifier

        // Build predicate based on sensitivity level
        switch self.effectiveSensitivityLevel {
        case .strict:
            // Strict: Only exact filename matches
            query.predicate = NSPredicate(format:
                "kMDItemDisplayName ==[cd] %@ OR kMDItemDisplayName ==[cd] %@",
                appName, bundleID)

        case .enhanced:
            // Enhanced: Partial matching in name and path
            query.predicate = NSPredicate(format:
                "kMDItemDisplayName CONTAINS[cd] %@ OR kMDItemPath CONTAINS[cd] %@",
                appName, bundleID)

        case .deep:
            // Deep: Fuzzy search with metadata and AND logic for multi-word names
            var subpredicates: [NSPredicate] = [
                // DisplayName: appName OR bundleID
                NSCompoundPredicate(orPredicateWithSubpredicates: [
                    NSPredicate(format: "kMDItemDisplayName CONTAINS[cd] %@", appName),
                    NSPredicate(format: "kMDItemDisplayName CONTAINS[cd] %@", bundleID)
                ]),
                // Path: appName OR bundleID
                NSCompoundPredicate(orPredicateWithSubpredicates: [
                    NSPredicate(format: "kMDItemPath CONTAINS[cd] %@", appName),
                    NSPredicate(format: "kMDItemPath CONTAINS[cd] %@", bundleID)
                ]),
                // Comment: appName OR bundleID
                NSCompoundPredicate(orPredicateWithSubpredicates: [
                    NSPredicate(format: "kMDItemComment CONTAINS[cd] %@", appName),
                    NSPredicate(format: "kMDItemComment CONTAINS[cd] %@", bundleID)
                ]),
                // Creator: appName OR bundleID
                NSCompoundPredicate(orPredicateWithSubpredicates: [
                    NSPredicate(format: "kMDItemCreator ==[cd] %@", appName),
                    NSPredicate(format: "kMDItemCreator ==[cd] %@", bundleID)
                ]),
                // Copyright: appName OR bundleID (often contains developer/company info)
                NSCompoundPredicate(orPredicateWithSubpredicates: [
                    NSPredicate(format: "kMDItemCopyright CONTAINS[cd] %@", appName),
                    NSPredicate(format: "kMDItemCopyright CONTAINS[cd] %@", bundleID)
                ]),
                // EncodingApplications: appName only (array of apps that processed the file)
                NSPredicate(format: "kMDItemEncodingApplications CONTAINS[cd] %@", appName)
            ]

            // TextContent: appName OR bundleID (optional, controlled by user setting)
            if searchTextContent {
                subpredicates.append(
                    NSCompoundPredicate(orPredicateWithSubpredicates: [
                        NSPredicate(format: "kMDItemTextContent CONTAINS[cd] %@", appName),
                        NSPredicate(format: "kMDItemTextContent CONTAINS[cd] %@", bundleID)
                    ])
                )
            }

            // Add wildcard predicate: ALL name parts must be present (AND logic)
            let nameParts = appName.split(separator: " ")
            if nameParts.count > 1 {
                // For multi-word names: each part must appear in display name OR path
                let partPredicates = nameParts.map { part in
                    NSCompoundPredicate(orPredicateWithSubpredicates: [
                        NSPredicate(format: "kMDItemDisplayName LIKE[cd] %@", "*\(part)*"),
                        NSPredicate(format: "kMDItemPath LIKE[cd] %@", "*\(part)*")
                    ])
                }
                // All parts must be present (AND)
                let allPartsPresent = NSCompoundPredicate(andPredicateWithSubpredicates: partPredicates)
                subpredicates.append(allPartsPresent)
            } else {
                // Single word: just add LIKE for that word
                subpredicates.append(NSPredicate(format: "kMDItemDisplayName LIKE[cd] %@", "*\(appName)*"))
            }

            // Combine all conditions with OR (any match wins)
            query.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: subpredicates)
        }

        query.searchScopes = [NSMetadataQueryUserHomeScope]

        let currentRunLoop = CFRunLoopGetCurrent()

        let finishedNotification = NotificationCenter.default.addObserver(forName: NSNotification.Name.NSMetadataQueryDidFinishGathering, object: query, queue: nil) { _ in
            query.disableUpdates()
            query.stop()
            results = query.results.compactMap {
                ($0 as? NSMetadataItem)?.value(forAttribute: kMDItemPath as String)
            }.compactMap {
                URL(fileURLWithPath: $0 as! String)
            }

            // Post-filter: Only for Strict level
            if self.effectiveSensitivityLevel == .strict {
                let nameFormatted = appName.pearFormat()
                let bundleFormatted = bundleID.pearFormat()
                results = results.filter { url in
                    let pathFormatted = url.lastPathComponent.pearFormat()
                    return pathFormatted == nameFormatted || pathFormatted == bundleFormatted
                }
            }

            CFRunLoopStop(currentRunLoop)
        }

        query.start()
        let timeout = Timer(timeInterval: 5, repeats: false) { _ in
            CFRunLoopStop(currentRunLoop)
        }
        let cancellation = Timer(timeInterval: 0.1, repeats: true) { _ in
            if self.shouldStop { CFRunLoopStop(currentRunLoop) }
        }
        RunLoop.current.add(timeout, forMode: .default)
        RunLoop.current.add(cancellation, forMode: .default)
        CFRunLoopRun()
        timeout.invalidate()
        cancellation.invalidate()
        query.stop()

        // Limit results to prevent excessive post-processing delays
        if results.count > 500 {
            results = Array(results.prefix(500))
        }

        NotificationCenter.default.removeObserver(finishedNotification)
        return results
    }

    // Finalize the collection for GUI usage
    private func finalizeCollection() {
        DispatchQueue.global(qos: .userInitiated).async {
            guard !self.shouldStop else { return }
            var tempCollection: [URL] = []
            self.collectionAccessQueue.sync {
                tempCollection = Array(self.collectionSet)
            }

            Task { @MainActor in
                GlobalConsoleManager.shared.appendOutput("Found \(tempCollection.count) files from manual search\n", source: CurrentPage.applications.title)
            }

            tempCollection.append(contentsOf: self.ownedFiles)
            tempCollection.append(contentsOf: self.handleOutliers())

            // Insert spotlight results before sorting and filtering
            Task { @MainActor in
                GlobalConsoleManager.shared.appendOutput("Running Spotlight supplemental search...\n", source: CurrentPage.applications.title)
            }
            let spotlightResults = self.spotlightSupplementalPaths()
            self.stageTimer.mark("Spotlight")
            guard !self.shouldStop else { return }
            let spotlightOnly = spotlightResults.filter { !self.collectionSet.contains($0) }

            if spotlightOnly.count > 0 {
                Task { @MainActor in
                    GlobalConsoleManager.shared.appendOutput("Spotlight found \(spotlightOnly.count) additional files\n", source: CurrentPage.applications.title)
                }
            }

            tempCollection.append(contentsOf: spotlightOnly)

            tempCollection.append(contentsOf: self.fetchAssociatedZombieFiles())
            let filteredCollection = self.filterCollection(tempCollection)
            self.stageTimer.mark("filtering")

            Task { @MainActor in
                GlobalConsoleManager.shared.appendOutput("Calculating file sizes for \(filteredCollection.count) items...\n", source: CurrentPage.applications.title)
            }

            self.handlePostProcessing(sortedCollection: filteredCollection)
        }
    }

    private func filterCollection(_ candidates: [URL]) -> [URL] {
        let excludedPaths = handleOutliers(include: false).map { $0.standardizedFileURL.path }
        let userExclusions = formattedAppExclusionList
        let eligible = candidates.filter { url in
            let path = url.standardizedFileURL.path
            let formatted = path.pearFormat()
            return !excludedPaths.contains { path == $0 || path.hasPrefix($0 + "/") }
                && !userExclusions.contains(where: { formatted.contains($0) })
                && !locations.isProtectedFromDeletion(
                    url,
                    targetBundleIdentifier: appInfo.bundleIdentifier,
                    entitlementIdentifiers: appInfo.entitlements ?? []
                )
        }

        return DeletionSafetyPolicy.uninstallCandidates(
            eligible, appBundle: appInfo.uninstallBundleURL, ownedFiles: ownedFiles
        )
    }

    // Handle outlier paths based on conditions
    private func handleOutliers(include: Bool = true) -> [URL] {
        var outliers: [URL] = []
        let bundleIdentifier = self.appInfo.bundleIdentifier.pearFormat()
        let matchingConditions = conditions.filter { condition in
            bundleIdentifier.contains(condition.bundle_id)
        }
        for condition in matchingConditions {
            if include {
                if let forceIncludes = condition.includeForce {
                    for path in forceIncludes {
                        outliers.append(path)
                    }
                }
            } else {
                if let excludeForce = condition.excludeForce {
                    for path in excludeForce {
                        outliers.append(path)
                    }
                }
            }
        }
        return outliers
    }

    // Post-processing: publish the file list, then add up sizes.
    //
    // With a window to update, the list is published as soon as it is known
    // and the sizes follow, since adding up a large folder can take longer
    // than the whole search. Callers without a window get the sizes before
    // their completion runs, as before.
    private func handlePostProcessing(sortedCollection: [URL]) {
        guard !shouldStop else { return }
        let showListFirst = appState != nil
        publishProgress(String(localized: "Calculating file sizes…"), found: sortedCollection.count)

        var fileSize: [URL: Int64] = [:]
        var fileIcon: [URL: NSImage?] = [:]
        // One task per item: a single large folder no longer holds up the
        // others queued behind it in the same batch.
        let resultsLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: sortedCollection.count) { index in
            if self.shouldStop { return }
            let path = sortedCollection[index]
            let size = showListFirst ? 0 : spotlightSizeForURL(path)
            let icon = self.getSmartIcon(for: path)
            resultsLock.lock()
            fileSize[path] = size
            fileIcon[path] = icon
            resultsLock.unlock()
        }
        guard !shouldStop else { return }
        stageTimer.mark(showListFirst ? "icons" : "sizes")
        let timings = stageTimer.summary
        let arch = checkAppBundleArchitecture(at: self.appInfo.path.path)
        let ownedPaths = Set(ownedFiles.map(\.path))
        let verifiedItems = Set(fileSize.keys.filter { ownedPaths.contains($0.path) })
        let sizesToken = UUID()

        DispatchQueue.main.async {
            if let scanID = self.scanID {
                guard self.appState?.appScanCoordinator.finish(scanID) == true else { return }
                self.appState?.isScanningApp = false
                self.appState?.appScanUnreadablePaths = self.unreadableUninstallPaths
            }
            self.appInfo.fileSize = fileSize
            self.appInfo.fileIcon = fileIcon
            self.appInfo.arch = arch
            self.appState?.appInfo = self.appInfo
            self.appState?.verifiedUninstallItems = verifiedItems
            if !self.undo {
                self.appState?.selectedItems = verifiedItems
            }
            self.appState?.progressStep = 0
            if self.scanID == nil { self.appState?.showProgress = false }

            if showListFirst {
                self.appState?.appSizesToken = sizesToken
                self.appState?.appSizesPending = !fileSize.isEmpty
                GlobalConsoleManager.shared.appendOutput("✓ Found \(fileSize.count) items\n", source: CurrentPage.applications.title)
            } else {
                let totalSize = fileSize.values.reduce(0, +)
                let sizeString = ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file)
                GlobalConsoleManager.shared.appendOutput("✓ Found \(fileSize.count) items (\(sizeString))\n", source: CurrentPage.applications.title)
            }
            GlobalConsoleManager.shared.appendOutput("Scan took \(timings)\n", source: CurrentPage.applications.title)
            self.lastScanTimings = timings

            self.completion?()

            if showListFirst, !fileSize.isEmpty {
                self.addSizes(to: sortedCollection, token: sizesToken)
            }
        }
    }

    /// Adds up the size of each listed item in the background and publishes
    /// them together, unless another scan has started since.
    private func addSizes(to items: [URL], token: UUID) {
        let appState = self.appState
        DispatchQueue.global(qos: .userInitiated).async {
            let started = Date()
            var sizes: [URL: Int64] = [:]
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: items.count) { index in
                let size = spotlightSizeForURL(items[index])
                lock.lock()
                sizes[items[index]] = size
                lock.unlock()
            }
            DispatchQueue.main.async {
                guard let appState, appState.appSizesToken == token else { return }
                // Only items still listed: some may have been moved to the Trash meanwhile.
                var listed = appState.appInfo.fileSize
                for (url, size) in sizes where listed[url] != nil { listed[url] = size }
                appState.appInfo.fileSize = listed
                appState.appSizesPending = false
                appState.appSizesToken = nil
                appState.rememberCurrentAppScan()
                let total = ByteCountFormatter.string(fromByteCount: listed.values.reduce(0, +), countStyle: .file)
                GlobalConsoleManager.shared.appendOutput(
                    String(format: "Sizes added up in %.2fs (%@)\n", Date().timeIntervalSince(started), total),
                    source: CurrentPage.applications.title)
            }
        }
    }

    // Public method for GUI
    func findPaths() {
        Task(priority: .userInitiated) {
            guard !self.shouldStop else { return }
            self.publishProgress(String(localized: "Searching app files…"))
            await GlobalConsoleManager.shared.appendOutput("Searching for files related to \(self.appInfo.appName)...\n", source: CurrentPage.applications.title)

            self.stageTimer = ScanStageTimer()
            self.ownedFiles = self.verifiedUninstallFiles()
            self.stageTimer.mark("owned files")
            if !self.appInfo.webApp {
                await GlobalConsoleManager.shared.appendOutput("Scanning \(self.locations.apps.paths.count) system locations...\n", source: CurrentPage.applications.title)
                self.collectLocations()
                self.stageTimer.mark("folders")
            }
            self.finalizeCollection()
        }
    }

    // CLI preview and removal use the same verified paths and exclusions.
    func findPathsCLI() -> Set<URL> {
        ownedFiles = verifiedUninstallFiles()
        return Set(filterCollection(Array(ownedFiles)))
    }

    // Custom icon function that handles .app folders intelligently
    private func getSmartIcon(for path: URL) -> NSImage? {
        // For wrapped apps, check if this is the container path
        if self.appInfo.wrapped {
            // Get container path from inner app path
            let containerPath = self.appInfo.path
                .deletingLastPathComponent()  // Remove ActualApp.app
                .deletingLastPathComponent()  // Remove Wrapper -> get Container.app

            // If the current path matches the container, use the app's icon
            if path.absoluteString == containerPath.absoluteString {
                return self.appInfo.appIcon
            }
        }

        // Regular logic for all other files
        if path.pathExtension == "app" {
            let contentsPath = path.appendingPathComponent("Contents")
            var isDirectory: ObjCBool = false

            if FileManager.default.fileExists(atPath: contentsPath.path, isDirectory: &isDirectory) && isDirectory.boolValue {
                // It's a real app bundle, get the app icon
                return getIconForFileOrFolderNS(atPath: path)
            } else {
                // It's just a folder that ends with .app, get the folder icon
                return NSWorkspace.shared.icon(for: .folder)
            }
        } else {
            // For all other files/folders, use the standard function
            return getIconForFileOrFolderNS(atPath: path)
        }
    }
}

// Get size using Spotlight metadata, fallback to manual calculation if needed
private func spotlightSizeForURL(_ url: URL) -> Int64 {
    // Check if this is a directory (not a bundle like .app)
    var isDirectory: ObjCBool = false
    FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)

    // For plain directories, Spotlight metadata is unreliable (reports wrong size)
    // Skip to manual calculation for directories (Containers, regular folders, etc.)
    if isDirectory.boolValue {
        return totalSizeOnDisk(for: url)
    }

    // For files and bundles (.app, .framework), use Spotlight metadata
    let metadataItem = NSMetadataItem(url: url)
    if let logical = metadataItem?.value(forAttribute: "kMDItemLogicalSize") as? Int64 {
        return logical
    }

    // Fallback to manual calculation if Spotlight has no data
    return totalSizeOnDisk(for: url)
}

/// Times the stages of one scan so a slow one can be explained.
struct ScanStageTimer {
    private let start = Date()
    private var last = Date()
    private var stages: [(String, TimeInterval)] = []

    mutating func mark(_ stage: String) {
        let now = Date()
        stages.append((stage, now.timeIntervalSince(last)))
        last = now
    }

    var summary: String {
        let total = String(format: "%.2fs", last.timeIntervalSince(start))
        let parts = stages.map { String(format: "%@ %.2fs", $0.0, $0.1) }.joined(separator: ", ")
        return "\(total) (\(parts))"
    }
}
