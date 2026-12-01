#!/usr/bin/env python3
"""AxoCleaner verification harness.

Runs the checks that decide whether a change is done, cheapest first, and
records what was run against exactly which state of the working tree.

    python3 scripts/verify.py            # standard: quick + e2e
    python3 scripts/verify.py quick      # Debug build, identity check, unit tests
    python3 scripts/verify.py e2e        # drive the real binary in a fake home
    python3 scripts/verify.py full       # standard + unsigned Release build
    python3 scripts/verify.py status     # does the last run cover this tree?
    python3 scripts/verify.py sandbox -- list-orphaned   # run one read-only command
    python3 scripts/verify.py install-hooks   # once per clone: turn on the commit gate

The end-to-end tier runs the built app's command line with CFFIXED_USER_HOME
pointed at a throwaway folder, so it exercises the real code paths without
ever reading or changing the developer's own Library. Only the read-only
commands in READ_ONLY_COMMANDS may be run this way: the scan also looks at
the real /Library, so a deleting command would act on real files.

CFFIXED_USER_HOME does not move the app's preferences: they still come from
the Debug build's real preferences domain. The harness therefore points that
domain at the sandbox's own app folders for each run and puts the previous
values back afterwards (see sandbox_preferences).

The verify skill (.claude/skills/verify/SKILL.md) says when to use which tier.
"""

import argparse
import fcntl
import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
STATE = ROOT / ".verify"
LOGS = STATE / "logs"
DERIVED = STATE / "derived"
DERIVED_RELEASE = STATE / "derived-release"
STAMP = STATE / "stamp.json"
KNOWN_GAPS = ROOT / ".claude" / "skills" / "verify" / "known-gaps.json"

PROJECT = "Pearcleaner.xcodeproj"
APP_NAME = "AxoCleaner.app"
DEBUG_APP = DERIVED / "Build" / "Products" / "Debug" / APP_NAME
RELEASE_APP = DERIVED_RELEASE / "Build" / "Products" / "Release" / APP_NAME

# Commands that only read. Anything else is refused by run_cli().
READ_ONLY_COMMANDS = {"--help", "help", "list", "list-orphaned", "installers", "purge", "toolchains"}
# Flags that would make a listed command move files. Refused by run_cli().
WRITE_FLAGS = {"--yes", "-y"}

# A commit that touches only these needs no build or test run.
DOCS_ONLY_SUFFIXES = (".md",)
DOCS_ONLY_PREFIXES = ("docs/", ".claude/skills/", ".github/ISSUE_TEMPLATE/")


# --------------------------------------------------------------------------
# small helpers


def sh(args, **kwargs):
    return subprocess.run(args, cwd=ROOT, text=True, capture_output=True, **kwargs)


def git(*args):
    return sh(["git", *args]).stdout


def run_logged(name, args, timeout):
    """Run a command, keep its full output in .verify/logs/<name>.log."""
    LOGS.mkdir(parents=True, exist_ok=True)
    log = LOGS / f"{name}.log"
    started = time.time()
    try:
        with log.open("w") as handle:
            proc = subprocess.run(args, cwd=ROOT, stdout=handle, stderr=subprocess.STDOUT, timeout=timeout)
        code = proc.returncode
    except subprocess.TimeoutExpired:
        code = 124
        with log.open("a") as handle:
            handle.write(f"\n[verify.py] timed out after {timeout}s\n")
    return code, log, round(time.time() - started, 1)


def result(name, ok, seconds=0.0, detail="", log=None, extra=None):
    entry = {"name": name, "ok": ok, "seconds": seconds, "detail": detail}
    if log:
        entry["log"] = str(Path(log).relative_to(ROOT))
    if extra:
        entry.update(extra)
    mark = "PASS" if ok else "FAIL"
    print(f"  [{mark}] {name} ({seconds}s) {detail}".rstrip())
    if not ok and log:
        print(f"         log: {entry['log']}")
    return entry


def tail_matching(log, needles, limit=12):
    lines = []
    for line in Path(log).read_text(errors="replace").splitlines():
        if any(needle in line for needle in needles):
            lines.append(line.strip())
    return lines[-limit:]


# --------------------------------------------------------------------------
# what state of the tree a run covers


def fingerprint():
    """Hash of the working tree's contents: tracked and untracked files alike.

    It is git's tree hash of everything that is not ignored, built in a
    throwaway index. It ignores what is staged and which commit is checked
    out, so staging, committing, squashing or rebasing identical files keeps
    a passing run valid.
    """
    with tempfile.TemporaryDirectory(prefix="axocleaner-index-") as scratch:
        env = dict(os.environ, GIT_INDEX_FILE=os.path.join(scratch, "index"))
        added = sh(["git", "add", "-A"], env=env)
        tree = sh(["git", "write-tree"], env=env)
    if added.returncode or tree.returncode or not tree.stdout.strip():
        raise SystemExit(f"could not fingerprint the working tree: {added.stderr}{tree.stderr}")
    return tree.stdout.strip()


def read_stamp():
    try:
        return json.loads(STAMP.read_text())
    except (OSError, ValueError):
        return None


def write_stamp(tiers, results):
    STATE.mkdir(parents=True, exist_ok=True)
    ok = all(entry["ok"] for entry in results)
    previous = read_stamp() or {}
    same_tree = previous.get("fingerprint") == fingerprint() and previous.get("ok")
    covered = sorted(set(tiers) | set(previous.get("tiers", []))) if (same_tree and ok) else sorted(tiers)
    STAMP.write_text(json.dumps({
        "fingerprint": fingerprint(),
        "head": git("rev-parse", "HEAD").strip(),
        "tiers": covered,
        "ok": ok,
        "when": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "results": results,
    }, indent=2) + "\n")
    return ok


def covering_stamp():
    """The last passing run, if it looked at exactly the current tree."""
    stamp = read_stamp()
    if stamp and stamp.get("ok") and stamp.get("fingerprint") == fingerprint():
        return stamp
    return None


# --------------------------------------------------------------------------
# tier: quick


def xcodebuild(action, scheme, configuration, derived, extra=()):
    return [
        "xcodebuild", "-project", PROJECT, "-scheme", scheme, "-configuration", configuration,
        "-destination", f"platform=macOS,arch={os.uname().machine}",
        "-derivedDataPath", str(derived), "CODE_SIGNING_ALLOWED=NO", *extra, action,
    ]


def step_build_debug():
    code, log, seconds = run_logged(
        "build-debug", xcodebuild("build-for-testing", "Pearcleaner Debug", "Debug", DERIVED, ["-quiet"]), 1800)
    detail = "" if code == 0 else "; ".join(tail_matching(log, ["error:"], 3))
    return result("build (Debug)", code == 0, seconds, detail, log)


def step_identity(app, configuration):
    code, log, seconds = run_logged(
        f"identity-{configuration.lower()}",
        [sys.executable, "scripts/verify-build-identity.py", str(app), "--configuration", configuration], 60)
    return result(f"identity ({configuration})", code == 0, seconds, "", log)


def test_preference_files():
    """Preference files a test suite made: "<Something>Tests.<UUID>.plist" in the real Library.

    Tests that need their own defaults create a suite with such a name. The
    file must be gone when the tests finish.
    """
    return set(Path.home().glob("Library/Preferences/*Tests.*-*-*-*-*.plist"))


def step_unit_tests():
    before = test_preference_files()
    code, log, seconds = run_logged(
        "unit-tests", xcodebuild("test-without-building", "Pearcleaner Debug", "Debug", DERIVED), 1800)
    summary = tail_matching(log, ["Executed "], 1)
    detail = summary[0] if summary else "no test summary found"
    extra = {}
    if code != 0:
        failures = tail_matching(log, [" failed (", "error:"], 12)
        extra["failures"] = failures
        for line in failures:
            print(f"         {line}")
    left_behind = sorted(path.name for path in test_preference_files() - before)
    if left_behind:
        suites = sorted({name.split(".")[0] for name in left_behind})
        detail += f"; left {len(left_behind)} preference files in ~/Library/Preferences from {', '.join(suites)}"
        extra["left_behind"] = left_behind[:20]
        code = code or 1
    return result("unit tests", code == 0 and bool(summary), seconds, detail, log, extra)


def tier_quick():
    print("quick: build, identity, unit tests")
    results = [step_build_debug()]
    if results[-1]["ok"]:
        results.append(step_identity(DEBUG_APP, "Debug"))
        results.append(step_unit_tests())
    return results


# --------------------------------------------------------------------------
# tier: e2e


def app_binary(app):
    info = plistlib.loads((app / "Contents" / "Info.plist").read_bytes())
    return app / "Contents" / "MacOS" / info["CFBundleExecutable"]


def make_app(folder, name, bundle_id):
    """A minimal but well-formed .app bundle."""
    executable = "".join(ch for ch in name if ch.isalnum())
    contents = folder / f"{name}.app" / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": bundle_id,
        "CFBundleName": name,
        "CFBundleExecutable": executable,
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
        "CFBundlePackageType": "APPL",
    }))
    binary = contents / "MacOS" / executable
    binary.write_text("#!/bin/sh\n")
    binary.chmod(0o755)
    return contents.parent


def make_home():
    """A fake home folder with one installed app, its data, and one orphan."""
    home = Path(os.path.realpath(tempfile.mkdtemp(prefix="axocleaner-verify-")))
    for sub in ("Applications", "More Applications", "Library/Application Support", "Library/Caches",
                "Library/Preferences"):
        (home / sub).mkdir(parents=True)
    make_app(home / "Applications", "Example Owner", "com.example.owner")
    for item in ("com.example.owner", "com.example.gone", "com.apple.fixtureprobe"):
        folder = home / "Library" / "Application Support" / item
        folder.mkdir()
        (folder / "data").write_text("fixture\n")
    return home


def debug_domain():
    """The Debug build's preferences domain. Separate from the installed app's."""
    info = plistlib.loads((DEBUG_APP / "Contents" / "Info.plist").read_bytes())
    domain = info["CFBundleIdentifier"]
    if not domain.endswith(".Debug"):
        raise SystemExit(f"refusing to edit preferences for {domain}: not a Debug build")
    return domain


class sandbox_preferences:
    """Saves the Debug build's preferences on entry and restores them on exit.

    The app keeps its list of app folders and scan exclusions in preferences,
    and a fake home does not redirect those. Without this, a run reads
    whatever an earlier run or a manual launch left behind.
    """

    def __enter__(self):
        STATE.mkdir(parents=True, exist_ok=True)
        self.backup = STATE / "debug-preferences-backup.plist"
        sh(["defaults", "export", debug_domain(), str(self.backup)])
        return self

    def __exit__(self, *_):
        # Import merges into what is there, so a key the sandbox added would
        # outlive the run. Clear the domain first.
        sh(["defaults", "delete", debug_domain()])
        sh(["defaults", "import", debug_domain(), str(self.backup)])
        self.backup.unlink(missing_ok=True)


def point_app_at(home):
    """Make the Debug build scan only the sandbox's app folders, with no exclusions."""
    domain = debug_domain()
    # The app falls back to the real /Applications when fewer than two folders are set.
    sh(["defaults", "write", domain, "settings.folders.apps", "-array",
        str(home / "Applications"), str(home / "More Applications")])
    for key in ("settings.folders.zombie", "settings.folders.appsExclusion"):
        sh(["defaults", "write", domain, key, "-array"])


def run_cli(home, args, timeout=120, extra_env=None):
    """Run the built app's command line inside the fake home. Read-only only."""
    if not args or args[0] not in READ_ONLY_COMMANDS:
        raise SystemExit(f"refusing to run {args!r}: only {sorted(READ_ONLY_COMMANDS)} are allowed in the sandbox")
    if WRITE_FLAGS & set(args):
        raise SystemExit(f"refusing to run {args!r}: {sorted(WRITE_FLAGS)} would move files")
    if not str(home).startswith(os.path.realpath(tempfile.gettempdir())):
        raise SystemExit(f"refusing to use {home} as a sandbox home: it is not under the temp directory")
    point_app_at(home)
    env = dict(os.environ, CFFIXED_USER_HOME=str(home), LLVM_PROFILE_FILE=str(STATE / "e2e.profraw"))
    env.update(extra_env or {})
    proc = subprocess.run([str(app_binary(DEBUG_APP)), *args], env=env, text=True, cwd=home,
                          capture_output=True, timeout=timeout)
    return proc.returncode, proc.stdout + proc.stderr


def paths_in_home(output, home):
    """Output lines that are paths inside the fake home, relative to it.

    The scan also reports real /Library items, which differ per machine, so
    scenarios only ever assert on the fixture's own paths.
    """
    found = set()
    for line in output.splitlines():
        line = line.strip()
        if not line.startswith("/"):
            continue
        real = os.path.realpath(line)
        if real.startswith(str(home) + "/"):
            found.add(os.path.relpath(real, home))
    return found


SUPPORT = "Library/Application Support"


def scenario_help(home):
    code, output = run_cli(home, ["--help"])
    wanted = ["list", "list-orphaned", "uninstall", "uninstall-all", "remove-orphaned"]
    missing = [name for name in wanted if name not in output]
    return code == 0 and not missing, f"exit {code}, missing subcommands: {missing or 'none'}"


def scenario_list_app_files(home):
    code, output = run_cli(home, ["list", str(home / "Applications" / "Example Owner.app")])
    found = paths_in_home(output, home)
    wanted = {"Applications/Example Owner.app", f"{SUPPORT}/com.example.owner"}
    unwanted = {f"{SUPPORT}/com.example.gone", f"{SUPPORT}/com.apple.fixtureprobe"}
    ok = code == 0 and wanted <= found and not (unwanted & found)
    return ok, f"exit {code}, found {sorted(found)}"


def scenario_orphan_listed(home):
    code, output = run_cli(home, ["list-orphaned"])
    found = paths_in_home(output, home)
    return code == 0 and f"{SUPPORT}/com.example.gone" in found, f"exit {code}, found {sorted(found)}"


def scenario_apple_data_never_orphaned(home):
    code, output = run_cli(home, ["list-orphaned"])
    found = paths_in_home(output, home)
    return code == 0 and f"{SUPPORT}/com.apple.fixtureprobe" not in found, f"exit {code}, found {sorted(found)}"


def scenario_installed_app_data_not_orphaned(home):
    code, output = run_cli(home, ["list-orphaned"])
    found = paths_in_home(output, home)
    return code == 0 and f"{SUPPORT}/com.example.owner" not in found, f"exit {code}, found {sorted(found)}"


def json_report(output):
    """The JSON object a command printed, ignoring progress lines around it."""
    start, end = output.find("{"), output.rfind("}")
    try:
        return json.loads(output[start:end + 1]) if start >= 0 else None
    except ValueError:
        return None


def items_in_home(report, home):
    """{path relative to the fake home: item} for reported items inside it."""
    found = {}
    for item in (report or {}).get("items", []):
        real = os.path.realpath(item.get("path", ""))
        if real.startswith(str(home) + "/"):
            found[os.path.relpath(real, home)] = item
    return found


def scenario_installers_listed(home):
    downloads = home / "Downloads"
    downloads.mkdir()
    for name in ("Example Owner 1.0.dmg", "Example Owner 2.0.dmg", "Holiday Photos.pdf"):
        (downloads / name).write_bytes(b"fixture")
    code, output = run_cli(home, ["installers", "--json"])
    found = items_in_home(json_report(output), home)
    same = found.get("Downloads/Example Owner 1.0.dmg", {})
    newer = found.get("Downloads/Example Owner 2.0.dmg", {})
    ok = ((same.get("installed_match") or {}).get("relation") == "installed_same_or_newer"
          and (newer.get("installed_match") or {}).get("relation") == "installer_newer"
          and not newer.get("preselected")
          and "Downloads/Holiday Photos.pdf" not in found)
    return ok, f"exit {code}, found {sorted(found)}"


def scenario_purge_build_folders(home):
    # One project under Documents (a user-content folder, so this exercises the
    # safety net's exception) and a folder that only looks like build output.
    project = home / "Documents" / "GitHub" / "web"
    (project / "node_modules" / "left-pad").mkdir(parents=True)
    (project / "package.json").write_text('{"name": "web"}\n')
    (project / "package-lock.json").write_text("{}\n")
    (project / "node_modules" / ".package-lock.json").write_text("{}\n")
    (project / "node_modules" / "left-pad" / "index.js").write_text("module.exports = 1\n")
    notes = home / "Documents" / "GitHub" / "notes" / "build"
    notes.mkdir(parents=True)
    (notes / "chapter.md").write_text("mine\n")
    code, output = run_cli(home, ["purge", "--json", "--path", str(home / "Documents" / "GitHub")])
    found = items_in_home(json_report(output), home)
    listed = found.get("Documents/GitHub/web/node_modules", {})
    stray = found.get("Documents/GitHub/notes/build")
    ok = (listed.get("status") == "deletable" and not listed.get("selected")  # just created, so recent
          and (stray is None or stray.get("status") != "deletable"))
    return ok, f"exit {code}, found {[(path, item.get('status')) for path, item in sorted(found.items())]}"


def scenario_unreadable_app_refuses_orphan_scan(home):
    # An app whose identity cannot be read might own anything, so the scan
    # must refuse rather than report that app's data as orphaned.
    contents = home / "Applications" / "Broken.app" / "Contents"
    contents.mkdir(parents=True)
    (contents / "Info.plist").write_text("this is not a property list\n")
    code, output = run_cli(home, ["list-orphaned"])
    offered = sorted(path for path in paths_in_home(output, home) if path.startswith("Library/"))
    ok = code != 0 and "Broken.app" in output and not offered
    return ok, f"exit {code}, names the app: {'Broken.app' in output}, offered {offered}"


def scenario_app_without_identifier_does_not_block(home):
    # A readable bundle with no identifier owns no identifier-named data,
    # so it must not stop the scan.
    contents = home / "Applications" / "No Identity.app" / "Contents"
    contents.mkdir(parents=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleName": "No Identity"}))
    code, output = run_cli(home, ["list-orphaned"])
    found = paths_in_home(output, home)
    return code == 0 and f"{SUPPORT}/com.example.gone" in found, f"exit {code}, found {sorted(found)}"


def scenario_short_or_vendor_named_app_data_not_orphaned(home):
    # Two real reports. A browser called "Zen" (app.zen-browser.zen) keeps its
    # profile in a folder called "zen", and "Creality Print"
    # (com.creality.crealityprint) keeps its data in "Creality". Neither
    # folder contains the app's full name or identifier.
    make_app(home / "Applications", "Pond", "app.pond-browser.pond")
    make_app(home / "Applications", "Orchard Print", "com.orchard.orchardprint")
    for item in ("pond", "Orchard"):
        (home / SUPPORT / item).mkdir()
        (home / SUPPORT / item / "data").write_text("fixture\n")
    code, output = run_cli(home, ["list-orphaned"])
    found = paths_in_home(output, home)
    ok = (code == 0 and f"{SUPPORT}/com.example.gone" in found
          and f"{SUPPORT}/pond" not in found and f"{SUPPORT}/Orchard" not in found)
    return ok, f"exit {code}, found {sorted(found)}"


def scenario_live_launch_agent_not_orphaned(home):
    # A launch agent whose program still exists is in use, and so is the log
    # folder it writes to. One whose program is gone is a real orphan.
    agents = home / "Library" / "LaunchAgents"
    agents.mkdir(parents=True)
    program = home / "Tools" / "keeper.sh"
    program.parent.mkdir()
    program.write_text("#!/bin/sh\n")
    program.chmod(0o755)
    logs = home / "Library" / "Logs" / "keeper-output"
    logs.mkdir(parents=True)
    (logs / "errors.log").write_text("fixture\n")
    (agents / "local.keeper.plist").write_bytes(plistlib.dumps({
        "Label": "local.keeper", "ProgramArguments": [str(program), "watch"],
        "StandardErrorPath": str(logs / "errors.log"),
    }))
    (agents / "local.departed.plist").write_bytes(plistlib.dumps({
        "Label": "local.departed", "ProgramArguments": [str(home / "Tools" / "departed.sh")],
    }))
    code, output = run_cli(home, ["list-orphaned"])
    found = paths_in_home(output, home)
    ok = (code == 0 and "Library/LaunchAgents/local.departed.plist" in found
          and "Library/LaunchAgents/local.keeper.plist" not in found
          and "Library/Logs/keeper-output" not in found)
    return ok, f"exit {code}, found {sorted(found)}"


def scenario_command_line_tool_data_not_orphaned(home):
    # A tool installed as a bare command has no app bundle. Its cache is
    # named after the command, sometimes with a prefix ("ms-playwright").
    tools = home / ".local" / "bin"
    tools.mkdir(parents=True)
    (tools / "fixturetool").write_text("#!/bin/sh\n")
    (tools / "fixturetool").chmod(0o755)
    for item in ("ms-fixturetool", "ms-departedtool"):
        (home / "Library" / "Caches" / item).mkdir()
        (home / "Library" / "Caches" / item / "data").write_text("fixture\n")
    code, output = run_cli(home, ["list-orphaned"])
    found = paths_in_home(output, home)
    ok = (code == 0 and "Library/Caches/ms-departedtool" in found
          and "Library/Caches/ms-fixturetool" not in found)
    return ok, f"exit {code}, found {sorted(found)}"


def scenario_toolchains_listed(home):
    # A Python installed by uv with a tool built on it, and a Rust toolchain
    # whose manager is gone. PATH is fixed so the result doesn't depend on
    # which managers this machine has.
    python = home / ".local/share/uv/python/cpython-3.12.4-macos-aarch64-none"
    (python / "bin").mkdir(parents=True)
    (python / "bin" / "python3").write_text("#!/bin/sh\n")
    tool = home / ".local/share/uv/tools/httpie"
    tool.mkdir(parents=True)
    (tool / "pyvenv.cfg").write_text(f"home = {python}/bin\n")
    toolchain = home / ".rustup/toolchains/stable-aarch64-apple-darwin"
    (toolchain / "bin").mkdir(parents=True)
    (toolchain / "bin" / "rustc").write_text("#!/bin/sh\n")
    (home / "Projects").mkdir()
    code, output = run_cli(home, ["toolchains", "--json", "--no-sizes", "--path", str(home / "Projects")],
                           extra_env={"PATH": "/usr/bin:/bin"})
    report = json_report(output) or {}
    installs = {os.path.relpath(os.path.realpath(item["path"]), home): item for item in report.get("installs", [])
                if os.path.realpath(item["path"]).startswith(str(home) + "/")}
    left_behind = {os.path.relpath(os.path.realpath(path), home)
                   for finding in report.get("findings", []) if finding.get("kind") == "orphaned_toolchain"
                   for path in finding.get("paths", []) if os.path.realpath(path).startswith(str(home) + "/")}
    uv_python = installs.get(os.path.relpath(python, home), {})
    ok = (code == 0
          and uv_python.get("version") == "3.12.4" and uv_python.get("source_name") == "uv"
          and any(user.get("kind") == "tool" and "httpie" in user.get("name", "") for user in uv_python.get("users", []))
          and os.path.relpath(toolchain, home) in installs
          and os.path.relpath(toolchain, home) in left_behind)
    return ok, f"exit {code}, installs {sorted(installs)}, left behind {sorted(left_behind)}"


# name, feature, function. The verify skill's table lists these by feature.
SCENARIOS = [
    ("cli-help", "CLI: help", scenario_help),
    ("cli-list-app-files", "CLI: list", scenario_list_app_files),
    ("cli-orphan-listed", "CLI: list-orphaned", scenario_orphan_listed),
    ("cli-apple-data-never-orphaned", "CLI: list-orphaned", scenario_apple_data_never_orphaned),
    ("cli-installed-app-data-not-orphaned", "CLI: list-orphaned", scenario_installed_app_data_not_orphaned),
    ("cli-short-or-vendor-named-app-data-not-orphaned", "CLI: list-orphaned",
     scenario_short_or_vendor_named_app_data_not_orphaned),
    ("cli-live-launch-agent-not-orphaned", "CLI: list-orphaned", scenario_live_launch_agent_not_orphaned),
    ("cli-command-line-tool-data-not-orphaned", "CLI: list-orphaned", scenario_command_line_tool_data_not_orphaned),
    ("cli-installers-listed", "CLI: installers", scenario_installers_listed),
    ("cli-purge-build-folders", "CLI: purge", scenario_purge_build_folders),
    ("cli-toolchains-listed", "CLI: toolchains", scenario_toolchains_listed),
    ("cli-unreadable-app-refuses-orphan-scan", "CLI: list-orphaned", scenario_unreadable_app_refuses_orphan_scan),
    ("cli-app-without-identifier-does-not-block", "CLI: list-orphaned", scenario_app_without_identifier_does_not_block),
]


def load_known_gaps():
    try:
        return {gap["scenario"]: gap for gap in json.loads(KNOWN_GAPS.read_text())["gaps"]}
    except (OSError, ValueError, KeyError):
        return {}


def tier_e2e(build=True):
    print("e2e: real binary, fake home, read-only commands")
    results = []
    if build:
        results.append(step_build_debug())
        if not results[-1]["ok"]:
            return results
    gaps = load_known_gaps()
    names = {name for name, _, _ in SCENARIOS}
    for stale in sorted(set(gaps) - names):
        results.append(result(f"e2e {stale}", False, detail="listed in known-gaps.json but no such scenario exists"))
    for name, feature, function in SCENARIOS:
        home = make_home()
        started = time.time()
        try:
            with sandbox_preferences():
                passed, detail = function(home)
        except subprocess.TimeoutExpired:
            passed, detail = False, "timed out"
        finally:
            shutil.rmtree(home, ignore_errors=True)
        seconds = round(time.time() - started, 1)
        gap = gaps.get(name)
        if gap and not passed:
            # A recorded, explained failure. It does not fail the run, and it
            # is reported every time so it cannot be forgotten.
            results.append(result(f"e2e {name}", True, seconds, f"KNOWN GAP: {gap['reason']}",
                                  extra={"feature": feature, "known_gap": True, "observed": detail}))
        elif gap and passed:
            results.append(result(f"e2e {name}", False, seconds,
                                  "now passes: remove it from .claude/skills/verify/known-gaps.json",
                                  extra={"feature": feature}))
        else:
            results.append(result(f"e2e {name}", passed, seconds, "" if passed else detail,
                                  extra={"feature": feature}))
    return results


# --------------------------------------------------------------------------
# tier: release build


def tier_release():
    print("release: unsigned Release build and identity")
    code, log, seconds = run_logged(
        "build-release",
        ["xcodebuild", "-project", PROJECT, "-scheme", "Pearcleaner Release", "-configuration", "Release",
         "-derivedDataPath", str(DERIVED_RELEASE), "CODE_SIGNING_ALLOWED=NO", "-quiet", "build"], 2400)
    detail = "" if code == 0 else "; ".join(tail_matching(log, ["error:"], 3))
    results = [result("build (Release)", code == 0, seconds, detail, log)]
    if code == 0:
        results.append(step_identity(RELEASE_APP, "Release"))
    return results


# --------------------------------------------------------------------------
# commands


def finish(tiers, results):
    ok = write_stamp(tiers, results)
    gaps = [entry for entry in results if entry.get("known_gap")]
    print()
    print(f"{'VERIFIED' if ok else 'NOT VERIFIED'}: {', '.join(tiers)} at {git('rev-parse', '--short', 'HEAD').strip()}"
          f"{' + uncommitted changes' if git('status', '--porcelain').strip() else ''}")
    if gaps:
        print(f"known gaps still open: {', '.join(entry['name'] for entry in gaps)}")
    if not ok:
        print("fix the code, not the check. After three failed rounds, stop and ask the owner.")
    return 0 if ok else 1


def exclusive_run():
    """Hold a machine-wide lock for the rest of this process.

    Every worktree builds the same Debug app with the same identity. Two test
    hosts with one bundle identifier cannot both connect to their test runner,
    and the end-to-end tier edits that build's one preferences domain, so runs
    from different worktrees or sessions must take turns.
    """
    common = Path(git("rev-parse", "--path-format=absolute", "--git-common-dir").strip())
    handle = open(common / "axocleaner-verify.lock", "w")
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("another verify run is in progress (another worktree or session); waiting for it to finish...")
        fcntl.flock(handle, fcntl.LOCK_EX)
    return handle


def cmd_run(tier):
    lock = exclusive_run()  # held until the process exits
    if tier == "quick":
        return finish(["quick"], tier_quick())
    if tier == "e2e":
        return finish(["e2e"], tier_e2e())
    results = tier_quick()
    tiers = ["quick"]
    if all(entry["ok"] for entry in results):
        results += tier_e2e(build=False)
        tiers.append("e2e")
        if tier == "full" and all(entry["ok"] for entry in results):
            results += tier_release()
            tiers.append("release")
    return finish(tiers, results)


def cmd_status():
    stamp = covering_stamp()
    if stamp:
        print(f"verified: {', '.join(stamp['tiers'])} ({stamp['when']})")
        return 0
    last = read_stamp()
    if last and not last.get("ok"):
        print("not verified: the last run failed")
    elif last:
        print("not verified: the tree has changed since the last passing run")
    else:
        print("not verified: no run recorded")
    return 1


def staged_files():
    return [name for name in git("diff", "--cached", "--name-only", "-z").split("\0") if name]


def is_docs_only(files):
    return bool(files) and all(name.endswith(DOCS_ONLY_SUFFIXES) or name.startswith(DOCS_ONLY_PREFIXES) for name in files)


def cmd_stamp_text():
    """What the commit trailer should say about how this tree was checked."""
    if is_docs_only(staged_files()):
        print("not needed (docs only)")
    else:
        stamp = covering_stamp()
        print(", ".join(stamp["tiers"]) if stamp else "none")
    return 0


def cmd_gate():
    """Pre-commit hook: code may only be committed in a state the checks passed on.

    Turn off with `git config axocleaner.verifyGate off`; skip once with
    `git commit --no-verify`.
    """
    files = staged_files()
    if git("config", "--get", "axocleaner.verifyGate").strip().lower() == "off" or not files:
        return 0
    if is_docs_only(files):
        return 0
    stamp = covering_stamp()
    if stamp and {"quick", "e2e"} <= set(stamp["tiers"]):
        return 0
    print("verify gate: no passing run of `python3 scripts/verify.py` covers the code being committed.")
    print("  Run it, then commit without changing anything in between.")
    print("  If this change truly cannot be verified, say why in the message and use `git commit --no-verify`.")
    return 1


def cmd_install_hooks():
    sh(["git", "config", "core.hooksPath", "scripts/git-hooks"])
    print("commit gate on (core.hooksPath = scripts/git-hooks)")
    return 0


def cmd_sandbox(args, keep):
    if not DEBUG_APP.exists():
        print("no Debug build yet: run `python3 scripts/verify.py quick` first")
        return 1
    lock = exclusive_run()  # held until the process exits
    home = make_home()
    try:
        expanded = [arg.replace("{home}", str(home)) for arg in args]
        with sandbox_preferences():
            code, output = run_cli(home, expanded)
        print(output, end="" if output.endswith("\n") else "\n")
        print(f"[sandbox home: {home}{'' if keep else ' (removed)'}; exit {code}]")
        return code
    finally:
        if not keep:
            shutil.rmtree(home, ignore_errors=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", nargs="?", default="standard",
                        choices=["standard", "quick", "e2e", "full", "status", "sandbox",
                                 "gate", "stamp-text", "install-hooks"])
    parser.add_argument("--keep", action="store_true", help="sandbox: keep the fake home afterwards")
    parser.add_argument("rest", nargs=argparse.REMAINDER, help="sandbox: the read-only command to run, after --")
    options = parser.parse_args()

    if options.command in ("standard", "quick", "e2e", "full"):
        return cmd_run(options.command)
    if options.command == "status":
        return cmd_status()
    if options.command == "gate":
        return cmd_gate()
    if options.command == "stamp-text":
        return cmd_stamp_text()
    if options.command == "install-hooks":
        return cmd_install_hooks()
    rest = [arg for arg in options.rest if arg != "--"]
    return cmd_sandbox(rest, options.keep)


if __name__ == "__main__":
    sys.exit(main())
