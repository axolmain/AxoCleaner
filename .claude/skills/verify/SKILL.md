---
name: verify
description: Verify an AxoCleaner change by building it, running the tests and driving the real app in a safe sandbox. Use before every commit that touches code, before saying a change is done or fixed, when asked to "verify", "test this", "check it works" or "run the checks", when the commit gate blocks a commit, and when writing or choosing tests for a change.
---

# Verify a change

A change is done when the checks pass on the exact code being committed and you have seen the changed behaviour work. Passing unit tests alone is not that: they can pass while the feature is broken.

## Run the checks

```
python3 scripts/verify.py           # build, unit tests, end-to-end. Run before committing code.
python3 scripts/verify.py quick     # build + unit tests only, while iterating
python3 scripts/verify.py full      # also an unsigned Release build
python3 scripts/verify.py status    # does the last passing run cover the current tree?
```

- The standard run takes about a minute once the first build is cached. Full output for each step is in `.verify/logs/`.
- Run `full` when the change touches `Pearcleaner.xcodeproj`, `scripts/`, `Info.plist`, entitlements, resources or anything about identity and signing. Debug and Release differ there.
- The commit gate (`scripts/git-hooks/pre-commit`) refuses a code commit unless a passing standard run covers exactly the tree being committed, so run it last and change nothing afterwards. Docs-only commits pass. Each commit gets a `Verified:` trailer saying what was run. Turn the gate on in a fresh clone with `python3 scripts/verify.py install-hooks`.

## See the change work

The end-to-end tier runs the built app's command line inside a throwaway home folder containing one installed app, that app's data, one orphaned folder and one Apple-owned folder. To try a command yourself:

```
python3 scripts/verify.py sandbox -- list-orphaned
python3 scripts/verify.py sandbox -- list "{home}/Applications/Example Owner.app"
```

`{home}` is replaced with the sandbox path. Add `--keep` to inspect the folder afterwards.

What is covered today:

| Feature | Check |
|---|---|
| Command line: help and subcommand list | e2e `cli-help` |
| `list`: an app's own files, and nothing else | e2e `cli-list-app-files` |
| `list-orphaned`: finds a real orphan | e2e `cli-orphan-listed` |
| `list-orphaned`: never offers Apple-owned data | e2e `cli-apple-data-never-orphaned` |
| `list-orphaned`: never offers an installed app's data | e2e `cli-installed-app-data-not-orphaned` |
| `list-orphaned`: refuses to run when an installed app cannot be read | e2e `cli-unreadable-app-refuses-orphan-scan` |
| `list-orphaned`: an app with no bundle identifier does not block the scan | e2e `cli-app-without-identifier-does-not-block` |
| `list-orphaned`: keeps the data of an app with a short name, or named after part of its identifier | e2e `cli-short-or-vendor-named-app-data-not-orphaned` |
| `list-orphaned`: keeps a launch agent whose program exists and the logs it writes; offers one whose program is gone | e2e `cli-live-launch-agent-not-orphaned` |
| `list-orphaned`: keeps data named after an installed command-line tool | e2e `cli-command-line-tool-data-not-orphaned` |
| Orphan scan owner list: unreadable folders, missing folders, Homebrew formulae, commands, launch jobs, ownership matching | `OrphanOwnerInventoryTests` |
| `installers`: lists installers, matches installed versions, ignores documents | e2e `cli-installers-listed` |
| `purge`: offers a reinstallable `node_modules` (inside Documents), not a folder that only looks like build output | e2e `cli-purge-build-folders` |
| `toolchains`: lists a language install with what uses it, and reports a toolchain whose manager is gone | e2e `cli-toolchains-listed` |
| Toolchains: which install a command runs, users, leftovers, version files, `global.json` SDK choice | `ToolchainScanTests` |
| Scans list a root-only folder through the helper; the helper's lister refuses symlinks, odd paths and huge folders | `ScanDirectoryListingTests` |
| App scan folder walk: depth, skipped system folders, strict versus enhanced matching | `AppScanWalkTests` |
| Remembered folder listings: reused only while a folder is unchanged, symlinks re-checked, same answer as the plain reader | `ScanListingCacheTests` |
| An app's last scan is shown again only within a minute, at the same sensitivity and app version | `RecentAppScansTests` |
| Outdated Homebrew packages are tracked by name and kind, so a formula and cask sharing a name stay separate | `HomebrewOutdatedIndexTests` |
| Name matching, version ordering | `NamingPropertyTests` |
| Tests leave no preference files in the real `~/Library/Preferences` | the unit test step fails if a `<Name>Tests.<UUID>.plist` appears during the run |
| Everything else in `PearcleanerTests/` | unit tests |

The app's windows (app list, Orphaned Files, Homebrew, Updater, Lipo, Services, Packages, Plugins, File Search, Toolchains), Sentinel, the Finder extension, the privileged helper and deep links have no automated end-to-end check. For a change there, build with `quick`, open `.verify/derived/Build/Products/Debug/AxoCleaner.app`, exercise the changed screen and report what you saw. The Debug build has its own identity and settings, but it sees the real home folder: look, do not delete. If you could not check something, say so plainly instead of implying it was checked.

## Which kind of test to add

Add the check that would have caught the bug, in the same change as the fix. Read [writing-tests.md](writing-tests.md) first: it covers what makes a test worth keeping and the mistakes to avoid.

- **End-to-end scenario** (`SCENARIOS` in `scripts/verify.py`): for anything reachable from the command line. It runs the real binary, so it is hard to fool. Put what the scenario needs into `make_home()`, assert only on paths inside the sandbox, and add a row to the table above.
- **Property test** (`forAll` in `PearcleanerTests/PropertyTestSupport.swift`): for pure logic with many possible inputs, such as matching, parsing, normalising and comparing. State something that must hold for every input: applying it twice changes nothing, a round trip returns the original, an ordering is consistent, a value never leaves its valid range. A failure prints the smallest failing input and a seed to replay it.
- **Differential test** (`assertSameBehaviour`, same file): when rewriting or optimising code that already works. Keep the old version as the reference and require the new one to match it on generated inputs. List intended differences in `approved` with a comment saying why. Delete the old version, and the test, once the new one has earned trust.
- **Unit test**: for one specific case worth pinning, especially the exact input from a bug report.

Tests that touch the file system build their own folders under the temp directory. Tests that need their own `UserDefaults` use `InMemoryDefaults` (`PearcleanerTests/TestDefaults.swift`), never `UserDefaults(suiteName:)`: a suite writes a file into the real Library that cannot be cleaned up from inside the test.

## When a check fails

- Fix the code, not the check. Do not weaken, skip or delete a failing check to get a commit through, and do not edit a check in the same commit as the code it judges unless the commit message says why.
- After three failed rounds on the same failure, stop and tell the owner what you tried.
- A test that passes on retry is flaky. Do not rerun it until it passes, add sleeps or skip it. Find the cause. If you cannot, delete the test and say why in the commit message.
- `known-gaps.json` (next to this file) lists end-to-end scenarios that fail for a known reason. They are reported on every run without failing it. When one starts passing, the run fails until its entry is removed, so the list only shrinks. Adding an entry needs the owner's agreement.

## Gotchas

- The orphan scan also reads the real `/Library`, even in the sandbox. That is why the sandbox only allows `--help`, `list`, `list-orphaned`, `toolchains`, and `installers`/`purge` without `--yes`. Never run `remove-orphaned`, `uninstall` or `uninstall-all` to test something, in the sandbox or outside it.
- Sandbox output includes real `/Library` paths that differ per machine. Assert only on paths inside the sandbox home (`paths_in_home`).
- The stamp covers the contents of the whole working tree, including untracked files. Any edit after a run, even to a comment, means the run no longer covers the tree. Staging, committing, squashing or rebasing the same contents does not.
- Only one run at a time. Every worktree builds the same Debug app, and two of its test hosts cannot run together (the second fails with "test runner hung before establishing connection"). `verify.py` takes a machine-wide lock and waits its turn. Do not run `xcodebuild test` by hand alongside it.
- The fake home does not redirect the app's preferences. The harness points the Debug build's preferences at the sandbox for each run and restores them afterwards (`sandbox_preferences`). A scenario that depends on a setting must set it the same way, never assume a default.
- New Swift files are picked up automatically in most folders, but not directly inside `Pearcleaner/Logic/`. A new file there needs the four `project.pbxproj` entries an existing file in that folder has (copy the lines for `ReversePathsFetch.swift` with fresh IDs).
- Builds here are unsigned (`CODE_SIGNING_ALLOWED=NO`). The privileged helper and anything that depends on a real signature cannot be exercised this way.
- macOS prints paths under `/tmp` and `/var` in two forms. Compare with `os.path.realpath`, as `paths_in_home` does.
