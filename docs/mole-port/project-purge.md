# Project build-folder purge for AxoCleaner: what Mole does and what we'll build

**Source:** behaviour observed in Mole (tw93/Mole) at commit `7e6c754`: its purge command, the shared purge and scan-folder helpers, the purge parts of its project cleaner, and its file-deletion routine.

**License rule:** Mole is GPL-3.0. AxoCleaner (github.com/axolmain/AxoCleaner) is Apache 2.0 + Commons Clause, so the two can't be mixed. This file describes behaviour and ideas in our own words only. It doesn't reproduce Mole's code, scripts, wording, or its lists of folder names, marker files, scan folders or patterns. We'll build our own list of build folders for each ecosystem from that tool's documentation (npm/pnpm/Yarn, Cargo, SwiftPM, Gradle, Maven, Python, .NET, Composer and so on).

## 1. What Mole does

### Deciding what's a build folder
- **It matches on folder name alone** while walking. About three dozen names, across most major ecosystems, are offered without a marker file. Marker files are used only to decide which extra checks apply, to group results by project, and to allow a scan folder that is itself a project.
- **Ambiguous names get extra conditions.** `vendor` counts only for PHP Composer projects. `bin` counts only for .NET build output. `node_modules` must pass the reinstall check below. Generic names such as `build`, `dist` and `coverage` have no extra condition.
- **Cache-directory tags:** a folder carrying the standard `CACHEDIR.TAG` file counts only if its name is already known, or the tag says a known build tool wrote it. The tag alone isn't trusted, because backup tools use it too (see edge cases).
- **Grouping:** each result is assigned to the nearest folder above it that holds a monorepo or git marker, falling back to the nearest project marker. The search never goes above `$HOME`.

### Where it looks and how it walks
- **Scan folders:** a fixed set of common code folders under `$HOME`, a cloud-storage folder, and the hidden folders where AI coding agents keep worktrees. The hidden ones have to be listed explicitly, because discovery skips hidden folders.
- **Custom folders:** a plain-text config file replaces the defaults. An empty file falls back to the defaults. A file it can't read stops the run instead of silently using the defaults.
- **First-run discovery:** looks for project markers just below each folder in `$HOME`, skipping the obvious media and system folders. The result is saved only if discovery finished.
- **Depth:** up to 6 levels below each scan folder. A build folder that sits directly inside a scan folder counts only if that scan folder is itself a project.
- **Walk:** uses `fd` when it's installed and falls back to the system's own `find` otherwise. It excludes `.git`, Library, Trash and Applications, doesn't descend into a match, and skips online-only (dataless) folders. Cloud-synced folders always use the method that can skip dataless items.
- **Nesting:** a result inside another result is dropped. Containment is checked on resolved real paths, so a symlink can't stretch a scan folder to cover somewhere else.
- **Time limits:** each scan folder has its own time limit. When one times out, Mole retries with one scan for each item inside it, so one slow project skips only itself. A partial result never becomes a deletion list.

### Safety rules
- **Recent activity:** a folder is "recent" if it, or any file inside it, changed in the last 7 days. `.DS_Store` is ignored. A timeout or read error means "uncertain". Only a confirmed "old" result is pre-selected, and Mole checks again just before deleting.
- **Not actually a build folder:** it's protected if it contains a nested git repository, contains deployment key files, or holds anything git tracks. Mole runs git with a clean environment, matches the path literally, and ignores case.
- **In use:** it's protected if any process has files open in it, has its working directory or a loaded binary there, or names it on its command line. A process running inside a project protects that project's runtime folders (dependencies, virtualenvs, compiled output).
- **LaunchAgents:** it's protected if a user LaunchAgent names it, or names its project together with a runtime folder. Very common paths are ignored so they don't match everything, and broken plists are skipped.
- **`node_modules` must be reinstallable exactly:** it needs a `package.json`, a lockfile, and the package manager's install record inside `node_modules`. Nothing inside may be newer than that record, since a newer file means a hand-edited package. The project also mustn't be running. With no lockfile, it's protected.
- **Unknown means protected:** every check returns protected, not protected or unknown. Unknown is treated as protected and shown as unverified.
- **SwiftPM:** a `.build` folder that holds dependency checkouts is never offered whole. Only its compiler output and index folders are offered.
- **Last checks:** just before deleting, Mole confirms the path is still inside a scan folder and isn't the scan folder itself, `/` or `$HOME`. Cloud-synced results are skipped in unattended runs. Empty results are hidden. Sizes come from `du` with a time limit, and a timeout shows as "unknown". Deletion is permanent, it refuses to run as root, and without a terminal it needs an explicit `--yes` or `--dry-run`.

### Edge cases it handles
1. **A stray `node_modules` in the home folder becomes a scan folder.** Every package inside has its own marker file, so their `dist`/`build` folders get offered, leaving a half-installed tree that npm still reports as fine. A folder named like a build folder must never be a scan folder. (Mole #1459)
2. **Case-insensitive APFS:** `~/code` and `~/Code` are the same folder. Use its real on-disk capitalization or the project appears twice. (#1416)
3. **Online-only cloud folders** get downloaded when listed, which used up the whole scan time. Skip dataless folders. (#1679)
4. **One slow project used up a scan folder's whole time limit.** Retry per item after a timeout. (#1666)
5. **Partial scans** must never become deletion lists or saved settings.
6. **`fd` exits successfully after skipping unreadable folders**, so its error output has to count as an incomplete scan.
7. **A GNU `find` from Homebrew earlier on `PATH`** doesn't support the dataless flag, which silently disables the skip.
8. **Apple's placeholder `git`** opens the Command Line Tools installer when the tools are missing. Find the real git first, and prompt at most once.
9. **Git's index can keep an old capitalization** after a case-only rename, and folder names can contain glob characters. Match case-insensitively and literally.
10. **`lsof` escapes non-ASCII paths**, so a direct comparison never matches folders with names like `项目`.
11. **Generic folder names aren't proof:** committed sources can live in `build/` or `coverage/`, and a Solana `target/deploy` holds keys.
12. **`vendor` and `bin` are ambiguous:** Go and Rails vendor folders hold committed code, and `bin` is often a scripts folder.
13. **The global Xcode `DerivedData`** isn't a project folder.
14. **Backup tools also use `CACHEDIR.TAG`** to mark any folder to skip, even ones that can't be rebuilt.
15. **A folder can become active** between the scan and the user confirming. Check again before deleting.
16. **A LaunchAgent can depend on a project's virtualenv or `node_modules`** even when nothing is running during the scan.
17. **Hand-patched `node_modules`** would be lost on reinstall.
18. **Browsing in Finder** creates `.DS_Store` files and changes timestamps. Ignore them when checking activity.
19. **Agent worktrees live in hidden folders**, so those folders have to be listed as scan folders explicitly.

## 2. What AxoCleaner will do

- **Use git as the gate inside a repository.** Offer a folder only if `git check-ignore` says it's ignored **and** `git ls-files` finds nothing tracked under it. Outside git, require the ecosystem's marker file next to it. Run git with a clean environment and fsmonitor off, avoid Apple's placeholder git, and match paths literally and case-insensitively.
- **Our own ecosystem table** of build folders, marker files and reinstall conditions, kept as data (like `updater-rules.json`) so it can be updated without code changes.
- **Measure real disk usage** by summing `totalFileAllocatedSizeKey`, or later `getattrlistbulk`, and counting hard links once. `calculateDirectorySize` (`Pearcleaner/Views/DevelopmentView.swift:861`) can become the shared helper.
- **Move to Trash with undo** using `FileManagerUndo.deleteFiles(at:bundleName:)` (`Pearcleaner/Logic/UndoManager.swift:99`), as `DevelopmentView` already does. Trashing on the same volume is a rename, so it's fast. Add an "empty these from Trash now" action that permanently deletes only that group's folder in the Trash.
- **Deletion safety net:** every candidate goes through `Locations.isProtectedFromDeletion(_:cleanup: .projectBuildFolder)` and `DeletionSafetyPolicy`, at scan time and again just before moving. Inside the user-content folders (for example `~/Documents/GitHub`) only a real folder named in our ecosystem table, or a rebuildable child of a SwiftPM scratch folder, can pass; anything refused is shown as "protected location".
- **A separate `ProjectArtifactPolicy`** next to `DeletionSafetyPolicy`, holding the rules above as pure, testable functions with a three-way result (protected, not protected, unknown). Tests go in `PearcleanerTests/`.
- **A "Projects" tab in `EnvironmentCleanerView`**, wired in through the sub-view switch in `DevelopmentView.swift` the same way `WorkspaceStorageCleanerView` is. Rows are grouped by project. Recent and unknown rows start unticked, and protected rows are greyed out with the reason.
- **In-use checks with native APIs instead of `lsof`:** `proc_listpids`, `proc_pidinfo(PROC_PIDVNODEPATHINFO)` for each process's working directory, and `proc_pidfdinfo` for open files.
- **LaunchAgents:** reuse the launch-item parsing behind `DaemonView` (`Pearcleaner/Views/DaemonView.swift`).
- **Online-only folders:** check `SF_DATALESS` in `st_flags` ourselves rather than relying on a particular `find`.
- **Scan folders:** a settings list like `Views/Settings/Folders.swift`, with our own defaults. Include `.claude/worktrees` folders.
- **CLI:** `axoclean purge [--dry-run] [--json] [--yes] [--path <dir>...]`. JSON reports each result's path, project, size, activity and protection reason. `--yes` selects only rows that are old, verified and not in cloud storage.
- **Shared with the installer sweeper:** the identity lock before deleting, and reporting scan status.

## 3. Decisions (2026-11-30)

1. **Deletion:** move to Trash with undo, plus an "empty these from Trash now" action.
2. **Which folders qualify:** inside a git repo, only what git ignores and doesn't track. Outside git, a marker file is required.
3. **`~/Library/CloudStorage`:** off by default, opt-in only.
4. **Scan folders:** a fixed default list plus folders the user adds. No auto-discovery. The defaults include each JetBrains IDE's default project folder (`~/IdeaProjects`, `~/PycharmProjects`, `~/WebstormProjects`, `~/GolandProjects`, `~/CLionProjects`, `~/RiderProjects`, `~/PhpstormProjects`, `~/RubymineProjects`, `~/RustroverProjects`) and `~/AndroidStudioProjects`.
5. **Activity window:** 7 days by default, configurable in settings.
6. **In-use checks:** both the running-process check and the LaunchAgent check ship in the first version.
7. **Global Xcode `DerivedData`:** stays in the existing Xcode entry of the dev cleaner, not in Projects.

## 4. Implementation notes (first version)

- **Code:** `Pearcleaner/Logic/Cleanup/Projects/` (rules, inspection, git gate, in-use checks, policy, scanner, `axoclean purge`). UI: `Pearcleaner/Views/Cleanup/ProjectArtifactsView.swift`, reached from the Developer page's environment menu as "Project Build Folders". Tests: `PearcleanerTests/ProjectPurgeTests.swift`.
- **Ecosystem table:** Swift data in `ProjectArtifactRules.swift` for now, not a remotely refreshed JSON file. Moving it to a rules file is a later step.
- **Marker files are always required**, inside git too. Inside a repository, git must also report the folder as ignored and untracked. This is stricter than decision 2.
- **Key-file check** covers build output only. Dependency folders (`node_modules`, virtualenvs, `vendor`, `Pods`, `deps`) routinely ship test certificates, so they're excluded.
- **Running-project check** ignores interactive shells (zsh, bash, fish and so on), since a terminal sitting in a project folder isn't the project running. Open files and executables inside a folder always count, shells included.
- **`axoclean purge`** lists by default. `--yes` moves only items that are deletable, inactive and not in cloud storage, after a fresh activity and in-use check. Output goes to stdout and progress to stderr.
