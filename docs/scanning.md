# How scanning works

AxoCleaner has two scans. The **app scan** runs when an app is selected and finds that app's files. The **orphan scan** finds files in the Library that no installed app owns. This page describes what each one guarantees and how the pieces fit, for anyone changing them.

## The orphan scan only runs on a complete list of owners

The orphan scan reports every Library item no owner claims. That is only safe if the list of owners is complete: an owner the scan failed to see turns its live data into "orphans".

- `OrphanOwnerInventoryLoader` builds the list before every scan, in the window and on the command line. Owners are installed apps and installed Homebrew formulae (read from each prefix's `Cellar`), since command-line tools have no app bundle to claim their data.
- The scan refuses to run, and names what it could not read, when an app folder cannot be listed, an app bundle's identity cannot be read, or no apps are found at all.
- A configured app folder that does not exist is not a failure, unless it is under `/Volumes`: that is a drive that is not plugged in, and the apps on it still own their data.
- A bundle whose `Info.plist` parses but has no bundle identifier does not block the scan. It owns no identifier-named data.
- `OrphanOwnership` matches an item by its own name only, never by the folders above it, and names shorter than five characters claim nothing.

Known limits: an item whose name is shorter than the app's name is not matched (`jellyfin` against "Jellyfin Media Player"), and tools installed outside Homebrew have no owner the scan knows about.

## The app scan

Selecting an app walks about 160 locations, two levels deep, and matches every entry against the app's identifiers. On a typical Mac that is around 20,000 folders and 150,000 entries, none of which depends on the app. Four things keep that fast.

### Folder listings are remembered

`ScanListingCache` keeps each folder's listing and reuses it only while the folder's device, inode, modification time and change time are exactly what they were when it was read. Adding, removing or renaming an entry changes the folder's modification time, so a reused listing is never out of date.

- Symlinks are resolved on every use, because what they point at can change without touching the folder that holds them.
- Entries macOS will not let the app examine are also checked on every use. The plain reader drops them, and the remembered one must agree.
- A folder changed in the last two seconds is not remembered, in case the file system's timestamps are coarse.
- A folder that could not be read is never remembered as empty.
- The folders are read once in the background when the app opens (`prewarm`).

The remembered reader replaced a plain one. `ScanListingCacheTests.testMatchesThePlainReaderOnGeneratedFolders` holds them to the same answer.

### The per-entry loop does as little as possible

`AppPathFinder.processLocation` runs for every entry. It works on path strings and builds a `URL` only for a match. The sensitivity setting and the per-app special rules are worked out once per scan. Do not put a preferences read, a `URL` construction or anything per-app back inside that loop.

### The list is shown before the sizes

With a window to update, the file list is published as soon as it is known, and sizes are added up in the background and published together. `AppState.appSizesPending` is true in between: sizes read as zero, the screen shows a dash or "Calculating…", and a by-size sort keeps name order. Callers without a window (the command line, tests) still get sizes before their completion runs.

### A recent scan is shown again

`RecentAppScans` keeps the last scan of each app for 60 seconds after the user last saw it. `showAppInFiles(allowRecent: true)` uses it, and only the plain selections in the app list pass `true`; every refresh scans. A kept scan must be at the same sensitivity and of the same app version, and any move to the Trash or reload of the app list forgets them all.

A kept scan is display only. Moving files to the Trash scans again and stops if the list has changed.

Each finished scan writes its stage timings to the in-app console ("Scan took …"), so a slow one can be explained.

## Folders only root may read

Some scanned folders belong to root or a system account. When a listing is refused for lack of permission, `ScanDirectoryReader` asks the privileged helper for it and the scan carries on. A folder is reported as unreadable only when the helper is off or cannot read it either; in the first case the notice offers to turn the helper on.

The helper's `listDirectory` is deliberately narrow. It takes a path and replies with entry names and which of them are folders. It runs no command and writes nothing. It refuses relative paths, paths with `.` or `..` parts, a symlink as the folder itself and folders over 200,000 entries, and never reports a symlink inside as a folder. Keep it that way: do not reach for the helper's `runCommand` to read things.

Folders macOS seals even from root cannot be read by anyone and cannot hold an app's files.

## The helper accepts only this app

The helper checks every caller's code signature against a rule built in `AxoCleanerIdentity.helperClientRequirement`. The team identifier in that rule is quoted. Unquoted, an identifier that starts with a digit is read as a malformed number, macOS rejects the rule, and the helper aborts on its first connection, which showed up as "Authorization required" whatever Login Items said.

## Homebrew packages have a name and a kind

A formula and a cask can share a name (`docker` is both). `HomebrewOutdatedIndex` tracks outdated packages by name and kind, and results made from an installed package carry their own kind. Do not key Homebrew state by name alone.
