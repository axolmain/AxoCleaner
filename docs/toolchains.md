# Toolchains

The Toolchains page shows every language install on the Mac: who installed it, which one runs when a command is typed, what uses it, how much space it takes, and what looks wrong. The same data is available from the command line as `axoclean toolchains`.

The first version covers .NET, Python, Node.js, Rust and Java, and only reads. It removes nothing.

## What it answers

| Question | Where it shows |
| --- | --- |
| What is installed, and who installed it? | The version grid: one row per source (Homebrew, a vendor installer, uv, rustup, Xcode, an editor extension), one column per version line. |
| What runs when I type `dotnet`? | The "what runs" strip, and the colour of each chip: runs, never runs (another install comes first on PATH), reachable by another name or through its manager, not on PATH. |
| What uses each install? | The uses map: Homebrew formulae that depend on it, projects whose version file selects it, virtual environments and tools built on it. |
| What takes the space? | Sizes on every install and on the caches each language's tools keep. |
| What is wrong or left over? | Findings, listed per language and counted in the sidebar. |

## How it is built

Every language reports into one shared model, so the page, the findings and the command line never special-case a language.

| File (in `Pearcleaner/Logic/Cleanup/Toolchains/`) | Job |
| --- | --- |
| `ToolchainModels.swift` | The shared types: install, source, reach, user, store, finding, report. |
| `ToolchainEnvironment.swift` | Every location the scan reads, in one value. Tests point it at folders they built. Also reads PATH from the user's shell for the app. |
| `ToolchainDiscovery.swift` | Finds installs per language by reading folders, and reads Homebrew's own install records. |
| `ToolchainResolver.swift` | Walks PATH in order, follows symlinks, and matches each command to an install. |
| `ToolchainProjects.swift` | Reads project version files and virtual environments, and decides which install each one selects. |
| `ToolchainFindings.swift` | The rules that turn the scan into findings. |
| `ToolchainScanner.swift` | Runs the steps in order, measures sizes and returns the report. |
| `ToolchainsCLI.swift` | `axoclean toolchains`, as text or JSON. |

The page is `Pearcleaner/Views/Cleanup/ToolchainsView.swift`. Tests are in `PearcleanerTests/ToolchainScanTests.swift`, with one end-to-end scenario (`cli-toolchains-listed`) in `scripts/verify.py`.

### The shared model

- **Install**: one version in one place. It has a language, a component (SDK, runtime, interpreter, toolchain, JDK), a version, a location, a source and a size.
- **Claim root**: the folder a command must resolve into to count as running this install. One `dotnet` serves several SDKs and runtimes, so those installs share a claim root.
- **Reach**: `active` (first on PATH for a main command), `shadowed` (on PATH, but another install comes first), `available` (reached by a versioned name such as `python3.14`, or through its manager), `offPath`, or `unknown` when PATH couldn't be read.
- **User**: a Homebrew formula, a project version file, a virtual environment, or a tool installed into its own environment.
- **Store**: a cache or package store that belongs to a language's tools, with the command that fills it when that can be judged from PATH.
- **Finding**: a kind, a severity (`problem`, `cleanup`, `note`), a plain-language title and detail, the affected paths, and sometimes a command the user can run themselves.

### What is read

Nothing is executed to find installs or versions. Versions come from folder names and the small description files each install carries.

| Language | Installs found in | Projects read |
| --- | --- | --- |
| .NET | Microsoft's installer folder, `~/.dotnet`, Homebrew, the VS Code C# extension's private runtimes | `global.json`, following `dotnet`'s roll-forward policies |
| Python | Homebrew, uv, pyenv, python.org's framework, Xcode and the Command Line Tools | `.python-version`, and `pyvenv.cfg` in virtual environments, uv tools and pipx |
| Node.js | Homebrew, nvm, fnm, Volta, nodejs.org's installer | `.nvmrc`, `.node-version` |
| Rust | Homebrew, rustup | `rust-toolchain.toml`, `rust-toolchain` |
| Java | The system and user JDK folders, Homebrew, SDKMAN | `.java-version` |

Projects are looked for in the same scan folders as the Developer page's build-folder purge.

The one process the app starts is the user's login shell, with a fixed command that prints PATH and JAVA_HOME. An app started from the Dock has a bare PATH of its own, so without this the page would describe the wrong machine. The command line uses the PATH it was started with.

### Findings

| Kind | Meaning |
| --- | --- |
| `shadowed_install` | Two installs answer to one command. A problem for .NET, where the copy that never runs holds SDKs the other can't see. |
| `hidden_pin` | A project's `global.json` is satisfied only by an SDK in the copy of .NET that `dotnet` doesn't run. |
| `unmet_pin` | Projects ask for a version that isn't installed. Grouped per version. |
| `broken_virtualenv` | A virtual environment was built on a Python that no longer exists. |
| `orphaned_toolchain` | A manager installed it, the manager is gone, and nothing on PATH runs it. |
| `superseded_version` | An older patch sits beside a newer one of the same line in the same place, and nothing found uses it. |
| `orphaned_store` | A package store whose tool isn't on PATH. |
| `duplicate_version` | The same version line installed by two different sources. |
| `dead_path_entry` | A PATH entry that leads nowhere, with the file that adds it when known. |

## Rules to keep

- **Read-only until removal is designed.** Nothing in this feature deletes, uninstalls or edits a file. A finding may carry a command for the user to copy; the app never runs it.
- **Unknown is not unused.** `usersStatus` is partial when a Homebrew record couldn't be read, a project folder couldn't be read or finished in time, or no project folder was scanned. An install with no users then has unknown users. The page and the command line both say so, and any future removal must treat it the same way.
- **No claims without PATH.** When the shell's PATH can't be read, reach is `unknown` and every finding that depends on PATH is left out.
- **Nothing depends on this Mac in tests.** `ToolchainEnvironment.confined(to:pathEntries:)` moves every system location under a temp folder.
- **Our own descriptions only.** Locations and rules are written from each tool's documented layout, not copied from other cleaners' lists.

## Command line

```
axoclean toolchains                      # text report
axoclean toolchains --json               # everything the page shows
axoclean toolchains --json --language dotnet --language python
axoclean toolchains --no-sizes           # skip measuring sizes: much faster
axoclean toolchains --path ~/Code        # look for projects here instead of the configured folders
```

`--help` describes the JSON fields. The command always exits 0 when it ran; check `scan_status` and `users_status` in the output for anything that couldn't be read.

## Adding a language

1. Add a case to `ToolchainLanguage` with its title and the main commands that decide what is active.
2. Add a method to the finder in `ToolchainDiscovery.swift` that reads the language's install locations and calls `add(...)` for each version. Give Homebrew installs their keg so stale versions and dependents work.
3. If a manager installs it, add the manager to `ToolchainManager` and how to tell it is present to `ToolchainResolver.presentManagers`.
4. If a pass-through program stands in for the real one (a launcher in `/usr/bin`, a manager's proxy), teach `ToolchainResolver` which install it hands over to.
5. Add its version files to `ToolchainPinFiles` and its matching to `ToolchainPins.evaluate`.
6. Add its caches to `ToolchainScanner.knownStores`. Leave the command list empty when the tool can't be judged from PATH.
7. In `ToolchainsView`, set how wide a version line is for the grid's columns (`line(_:)`).
8. Add tests that build the layout under the temp folder, in the style of `ToolchainScanTests`.

The findings rules, the page and the command line need no change for a language that fits the model.

## Where it can grow

### Actions

The reason to add these in order is that each one needs less trust in the scan than the next.

1. **Hand removal to the owner.** For an install a manager owns, run that manager's own command with fixed arguments: `brew uninstall`, `brew cleanup`, `uv python uninstall`, `rustup toolchain uninstall`. The existing Homebrew code already runs `brew` safely.
2. **Trash what nothing owns.** An orphaned toolchain or store goes through `CleanupTrash` and `Locations.isProtectedFromDeletion`, never preselected, with the evidence shown in the confirmation.
3. **Clear caches** with the tool's own command where one exists (`dotnet nuget locals`, `npm cache clean`, `uv cache prune`), since deleting a cache folder under a running tool can corrupt it. The Developer page already lists many of these folders; the two should share one list.
4. **Old patches in root-owned folders** (Microsoft's .NET runtimes) need the privileged helper. That needs a helper entry point that takes a validated version and removes only that folder, not a command string.
5. **Repair rather than remove**: recreate a broken virtual environment, or show the exact line and file to change for a PATH problem. Shell files are not edited automatically.

Before any of these, decide what counts as proof that an install is unused. Today's answer is "nothing in the scanned folders uses it", which is enough to show and not enough to delete on.

### Knowing more about use

- Read lock files and project files for the version a project really builds with (`.csproj` target frameworks, `pyproject.toml`, `package.json` engines, `.tool-versions`, `.sdkmanrc`).
- .NET global tools and workloads, and which runtime each installed .NET app needs.
- Find projects anywhere, not only in the scan folders, by asking Spotlight for version files.
- Last-used evidence: shell history, Homebrew's link times, the first-use markers .NET keeps per SDK.

### More to list

- More languages: Go, Ruby, PHP, Swift toolchains, Deno, Bun, Elixir, conda environments.
- Other version managers: asdf and mise, whose shims need the same hand-over treatment as rustup's proxies.
- Runtimes bundled inside apps (JetBrains IDEs, Electron apps, Unity), shown as owned by the app and never actionable.
- Xcode itself: the selected developer folder, simulator runtimes, old device support.
- Docker and other container tools, whose images are often the largest developer data on the machine.

### More findings

- End-of-life versions. This needs a version table that goes stale, so it should be loaded the way the updater rules are (`docs/updater-rules.md`) rather than compiled in.
- A command that resolves to a different install in the app's PATH than in the shell's.
- Shell configuration that loads a manager that isn't installed, and duplicate PATH entries.
- An architecture mismatch: an Intel-only toolchain running under Rosetta beside a native one.

### The page

- A search field across languages; it was dropped when the page moved to the sidebar layout.
- Draw project pins under the grid column they need, so a missing version shows as an empty column with a marker.
- Remember the selected language, and let a deep link open one.
- Changes since the last scan: what appeared, what went, what grew.
