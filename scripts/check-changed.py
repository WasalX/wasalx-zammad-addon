# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

"""Run locally affected add-on test suites using the Tier 1 CI selector."""

import argparse
import importlib.util
from pathlib import Path
import subprocess
import sys


REPO_ROOT = Path(__file__).resolve().parents[1]
SELECTOR_PATH = REPO_ROOT / ".github/actions/ci-selection.py"


def load_selector():
    spec = importlib.util.spec_from_file_location("ci_selection", SELECTOR_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def git(*args):
    return subprocess.check_output(
        ["git", *args], cwd=REPO_ROOT, stderr=subprocess.DEVNULL, timeout=10
    )


def resolve_base(explicit_base):
    if explicit_base:
        return git("merge-base", explicit_base, "HEAD").decode("utf-8").strip()
    for candidate in ("origin/main", "main"):
        try:
            return git("merge-base", candidate, "HEAD").decode("utf-8").strip()
        except subprocess.SubprocessError:
            continue
    return None


def select_local(selector, base_ref):
    merge_base = resolve_base(base_ref)
    if not merge_base:
        return set(selector.SUITES), "full suite (base ref unavailable)"

    untracked = git("ls-files", "--others", "--exclude-standard", "-z")
    if untracked:
        return set(selector.SUITES), "full suite (untracked files present)"

    diff = git(
        "diff",
        "--raw",
        "-z",
        "--no-renames",
        "--no-ext-diff",
        "--no-textconv",
        merge_base,
        "--",
    )
    fields = diff.split(b"\0")
    if not diff or fields[-1] or len(fields) % 2 != 1:
        return set(), "no local changes against base"

    selected = set()
    for metadata, raw_path in zip(fields[0:-1:2], fields[1::2], strict=True):
        path = raw_path.decode("utf-8")
        suites = selector.affected(path)
        if (
            not selector.MODIFIED_FILE.fullmatch(metadata)
            or not path.isprintable()
            or suites == selector.SUITES
        ):
            return (
                set(selector.SUITES),
                "full suite (structural, shared, or unmapped changes)",
            )
        selected.update(suites)
    return selected, "selected suites from local diff"


def run_step(command):
    print(f"+ {' '.join(command)}", flush=True)
    subprocess.run(command, cwd=REPO_ROOT, check=True)


def main():
    parser = argparse.ArgumentParser(
        description="Run affected local suites via .github/actions/ci-selection.py."
    )
    parser.add_argument(
        "--base",
        help="Git ref to compare against (defaults to origin/main or main).",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print the selected suites without running them.",
    )
    args = parser.parse_args()

    selector = load_selector()
    try:
        suites, reason = select_local(selector, args.base)
    except (OSError, ValueError, subprocess.SubprocessError):
        suites, reason = set(selector.SUITES), "full suite (unreadable git state)"

    label = ", ".join(sorted(suites)) if suites else "none"
    print(f"check:changed ({reason}): {label}", flush=True)
    if args.dry_run or not suites:
        return 0

    if "package" in suites:
        run_step(["pnpm", "run", "zammad:package"])
        run_step(["pnpm", "run", "test:package"])
    if "ruby" in suites:
        for contract in sorted(selector.STANDALONE_CONTRACTS):
            run_step(["ruby", contract])
    if "components" in suites:
        run_step(["pnpm", "run", "test:components"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
