# Installer sweeper for AxoCleaner: what Mole does and what we'll build

**Source:** behaviour observed in Mole (tw93/Mole) at commit `7e6c754`: the installer command, its shared file-deletion routine, its timeout defaults and its test names.

**License rule:** Mole is GPL-3.0. AxoCleaner (github.com/axolmain/AxoCleaner) is Apache 2.0 + Commons Clause, so the two can't be mixed. This file describes behaviour and ideas in our own words only. It doesn't reproduce Mole's code, scripts, wording, or its lists of paths, extensions or patterns. Our lists come from Apple's documentation (UTTypes, standard folders) and from checking real Macs.

## 1. What Mole does

### What counts as an installer
- A fixed set of installer file types, recognised by extension alone. Mole never looks inside disk images or packages.
- A zip counts only if one of its first few dozen entries is an app bundle or another installer. Mole reads the whole listing first, so a cut-off read can't cause a false match or a miss. If no zip-listing tool is available, no zip counts.
- Only regular files count. Symlinks are skipped, even when they point at a real installer.
- Results are de-duplicated by path, because some scan folders overlap.
- Homebrew cache files carry a hash prefix in their names, which Mole strips for display.

### Where it looks
- About a dozen fixed folders: the usual user download and staging places, iCloud Drive, a mail client's attachment folder, a messaging app's download folders, and the Homebrew download cache. Each folder is checked only if it exists.
- At most 2 levels deep by default. Hidden files are included, and ignore files are not honoured.
- A scan folder that is itself a symlink is followed. Symlinks inside it are not.
- Each result is labelled with the folder it came from.
- There's no whitelist and no minimum size.

### Safety and limits
- It refuses to run as root. Every target is in a folder the user can write to, so it never needs admin rights.
- One deadline (about 30 s) covers the whole scan, with smaller caps for each zip listing and each file check.
- **All-or-nothing:** if the scan fails, times out or is interrupted, the partial list is discarded. Mole reports what failed, selects nothing and exits non-zero.
- Nothing is selected by default. A final summary needs a second confirmation.
- **Identity lock:** when you confirm, Mole records each file's device, inode, modified time and size. It re-reads them just before deleting and skips anything that changed.
- Deletion is permanent by default and goes through Mole's general path checks. Each delete is logged, and a size it couldn't measure is logged as unknown, never as zero.
- A dry run goes through the whole flow without deleting.
- The failure summary gives a short reason for each failed file. A partial success exits non-zero.

### Edge cases it handles
| Case | Behaviour | Why it matters |
|---|---|---|
| Corrupt or unreadable zip | Treated as "not an installer" | One bad archive shouldn't hide every other result |
| Zip listing stalls (iCloud placeholder, huge archive) | That zip is skipped, while the overall deadline still applies | Reading a placeholder triggers a download |
| Many slow zips | They share one time budget | Prevents many stalls adding up |
| Folders it can't read (no Full Disk Access, `chmod 000`) | Ignored only for permission-type errors. Any other error fails the scan | `find` and `fd` report this differently, so Mole reads the error text |
| File replaced between scan and delete | Refused, because its identity no longer matches | Guards against a re-download replacing the file in between |
| File gone before confirmation | Recorded as missing | |
| Control characters in file names | Escaped for display, while the real path is used for deleting | Stops a file name injecting terminal codes |
| Interrupted partway through deleting | Stops and reports what was already removed | |
| Overlapping folders | De-duplicated | No double counting |
| Installer zip whose app appears deep in the listing | Missed, on purpose | Keeps each archive check cheap |

## 2. What AxoCleaner will do

1. **Find candidates with Spotlight.**
   - Query by UTType conformance (disk image, installer package, optical-disc image, Xcode archive), scoped to our own folder list. Spotlight is fast and has no depth limit.
   - Fall back to walking the folders when a volume isn't indexed.
   - Show where each file was downloaded from (`kMDItemWhereFroms`) and when it was last opened.
   - Spotlight doesn't index zip contents, so zips get our own bounded check of the archive's central directory, with no shelling out. `NativeArchiveExtractor.swift` may be reusable for this.
2. **Detect "already installed" files.**
   - By default, match the file name, version and bundle ID against the apps we already load.
   - When the user asks, mount a disk image read-only and hidden to read the app inside. For packages, read `PackageInfo`/`Distribution` and compare with `PKGManager` receipts (`Pearcleaner/Logic/PKG/PKGManager.swift`).
   - Cache results by file identity (device, inode, modified time).
3. **Move to Trash with undo** using `FileManagerUndo.deleteFilesWithResult` (`Pearcleaner/Logic/UndoManager.swift:120`). Files go into one named group in the Trash (for example "Installers_<timestamp>") and appear in `DeleteHistoryView`.
   - **No change needed to undo history.** `UndoHistoryRecord.appName` already stores any group name. File Search, Homebrew and PKG deletions use it the same way.
4. **A narrow exception in the deletion safety net.** The project rule is that every deletion goes through `Locations.isProtectedFromDeletion` and `DeletionSafetyPolicy`, and that check blocks everything inside the user-content folders, where installers live.
   - `Locations.isProtectedFromDeletion(_:cleanup:)` keeps protected roots and Apple data protected everywhere. Inside the user-content folders it lets through only an item confirmed from the file system to be the kind the feature handles: a regular installer file (zips only if they hold an installer), or a bundle-style `.pkg`. Symlinks never pass.
   - Both the scan (what's offered) and `CleanupTrash.moveToTrash` (what's moved) apply it.
   - Installers that can't be matched to an installed app still qualify: matching only decides what's ticked for you.
5. **Lock each file's identity before deleting (new shared helper).** At confirmation, record device, inode, modified time and size. Just before trashing, re-read them and skip anything that changed. Project purge needs the same check, so it belongs in shared code rather than in either feature.
6. **Sentinel watcher on `/Applications` (first version).**
   - Sentinel (`PearcleanerSentinel/`, LaunchAgent `com.axolmain.AxoCleaner.Sentinel`) currently watches only `~/.Trash` for app bundles.
   - Add a watcher that spots a new app in `/Applications` whose bundle ID matches an installer we found, then posts a notification offering to trash that installer.
7. **CLI:** `axoclean installers [--dry-run] [--json] [--installed-only] [--yes]`.
   - JSON fields: path, size, kind, source folder, downloaded-from URL, installed match, age, and scan status.
   - Report an incomplete scan as a status field instead of exiting 0 without saying so.
8. **Ideas we're keeping:** one time budget for the whole scan, discarding partial results, tolerating permission errors but not other errors, not following symlinks inside the scan folders, the identity lock, and a dry run.

## 3. Decisions (2026-11-30)

1. **Scan folders:** our own list. It includes `~/Documents` and `/Users/Shared`, but files found there are never pre-selected.
2. **"Already installed" detection:** match by file name, version and bundle ID by default. Read-only disk-image mounting runs only when the user asks for it.
3. **Homebrew cache:** excluded. The existing `brew cleanup` in `MaintenanceSection` handles it.
4. **Pre-selection:** only files verified as already installed.
5. **Sentinel watcher on `/Applications`:** included in the first version.
6. **Old installers:** flag anything older than **30 days**, even if it can't be matched to an installed app.

## 4. Implementation notes (first version)

Code: `Pearcleaner/Logic/Cleanup/Installers/`, `Pearcleaner/Views/Cleanup/`, tests in `PearcleanerTests/InstallerSweeperTests.swift`.

Where it differs from §2:
- **Filesystem walk, not Spotlight.** Each folder is walked up to 3 levels deep, and file types come from each file's extension via UTType. Spotlight would add a dependency on indexing and still needs a fallback, so it's left as a possible speed-up.
- **Only read-only distribution formats count.** Sparse images and sparse bundles are disk images too, but people keep their own data in them, so they're never offered.
- **Bundle-style `.pkg` folders** are offered as a single item.
- **Package contents aren't inspected yet.** A `.pkg` is matched by file name only. Reading `PackageInfo`/`Distribution` is follow-up work.
- **"Already installed" uses its own app index** (`InstalledAppIndex`), which reads Info.plists from the Applications folders and the folders set in Settings → Folders. This keeps the CLI and Sentinel independent of the app list UI.
- **Sentinel is opt-in** (Settings → General, off by default). It watches `/Applications` and `~/Applications`, waits 10 s for a copy to finish, checks Downloads and Desktop (top level only) for a matching installer, and only then opens `axocleaner://installers?app=<path>`. Each installer triggers at most once per Sentinel session. Sentinel now stays registered while either of its two watchers is on.
