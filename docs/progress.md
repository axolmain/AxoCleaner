# Progress

What has changed in AxoCleaner since it branched from Onglai, and what is planned. Newest first. Design notes for the scanning work are in [scanning.md](scanning.md).

## Done

### 2026-11-30

- **The orphan scan no longer offers data that is still in use.** It listed a browser profile, running launch agents and tool caches. Apps with short names, apps that come with macOS, commands installed outside Homebrew and launch jobs whose program exists now count as owners.
- **Tests no longer leave files in the real Library.** Two updater test classes left about 60 empty preference files per run; the unit test step now fails if any appear.
- **Homebrew packages are tracked by name and kind.** Two outdated packages sharing a name (a formula and a cask) could crash the app, and one being outdated marked both. Upgrade and the forced uninstall now tell `brew` which kind they mean.
- **The file list appears before the sizes.** Selecting an app shows its files as soon as they are found; sizes follow.
- **A scan is kept for 60 seconds.** Clicking away from an app and back shows the scan again, with the selection, without rescanning.
- **App scans are faster.** Folder listings are remembered while a folder is unchanged and read once at launch, the matching loop does far less per entry, and the scan no longer runs at background priority. On a test build the folder stage fell from 1.2-1.6 s to 0.2 s.
- **The helper works for team IDs that start with a digit.** It used to abort on every connection, and the app reported "Authorization required".
- **Turning on the helper opens Login Items.** The call that opens System Settings did nothing when made from a background task.
- **Scans read root-only folders through the helper**, using a new read-only operation, so they no longer end with "Scan may be incomplete".
- **The orphan scan only runs on a complete list of owners**, and Homebrew formulae count as owners. On the command line it used to treat every installed app's data as orphaned.
- **Toolchains page and `axoclean toolchains`.** See [toolchains.md](toolchains.md).
- **`axoclean settings`** for scan folders and cleanup options.
- **Installer sweeper and project build-folder purge**, with `axoclean installers` and `axoclean purge`. See [mole-port/](mole-port/).
- **Verification harness**: `scripts/verify.py`, a commit gate, and the `verify` skill. Runs take turns across worktrees, the sandbox isolates the Debug build's settings, and a passing run stays valid across staging, squashing and rebasing.
- **Own identity**: the AxoCleaner name and icon, bundle IDs, the `axoclean` command, and `axocleaner://` links.

## Planned

- **Deep links ask before acting**, and the scheduled Homebrew job keeps its log out of `/tmp` and is attributed to the app instead of `ruby`.
- **Narrow the helper's `runCommand`**, which still runs any shell text as root.
- **Orphan deletion safeguards**: re-check each item right before deleting it, and a confirm step for `remove-orphaned`.
- **Releases**: an update-signing key of the fork's own, and notarization. Until then the app is built from source and automatic updates are off.

## Known gaps

- The app's windows have no automated end-to-end check. Changes to the Files, Orphaned Files and Homebrew screens are checked by hand.
- The helper cannot be exercised by the test builds, which are unsigned.
- The set of Homebrew packages "currently updating" is tracked by name only.
- Three credit strings on the About page are not translated.
