# AxoCleaner

A macOS app cleaner: it uninstalls apps with their leftovers, finds orphaned files, and manages Homebrew and app updates. It is a personal fork of Onglai, which continues Pearcleaner. Many internal names still say Pearcleaner (the project, targets and source folders); that is deliberate.

## Commands

```
python3 scripts/verify.py                 # build, unit tests, end-to-end checks
python3 scripts/verify.py quick           # build + unit tests
python3 scripts/verify.py full            # also an unsigned Release build
python3 scripts/verify.py install-hooks   # once per clone: turn on the commit gate
```

Use the `verify` skill before committing code or calling a change done. It explains the tiers, the sandbox, and which kind of test to add.

How the app scan and the orphan scan work, and what each guarantees, is in `docs/scanning.md`: read it before changing either. `docs/progress.md` lists what has landed and what is planned; add to it when a change lands.

The Toolchains page (language installs, what runs, what uses them) is described in `docs/toolchains.md`, including how to add a language. It is read-only: keep it that way until removal is designed.

## Rules

- This app deletes files, sometimes as root. Never run `remove-orphaned`, `uninstall` or `uninstall-all` to try something out. Tests build their own folders under the temp directory and never touch the real home folder.
- What a scan could not read is not gone. A list of apps, packages or owners that may be incomplete must never be the reason something is offered for deletion: fail closed and say what could not be read.
- Every path that offers or performs a deletion goes through `Locations.isProtectedFromDeletion` and `DeletionSafetyPolicy`. The cleanup features (installer sweeper, project build-folder purge) use `isProtectedFromDeletion(_:cleanup:)`, whose only exception lets a confirmed installer file or project build folder inside the user-content folders through; keep that exception that narrow.
- Do not add callers of the privileged helper's `runCommand` that pass text built from file names, URLs or user input.
- The repository is public. Commit as `axolmain <85575775+axolmain@users.noreply.github.com>` (set in the repo's git config), and keep real names, personal emails, signing team IDs and local paths out of commits.
- The license is Apache 2.0 with the Commons Clause. Do not copy code, scripts or data lists from GPL projects such as Mole. Their ideas are fine to reimplement.
- Keep the credits to Pearcleaner (alienator88) and Onglai (ysya) and leave `LICENSE.md` unchanged.
