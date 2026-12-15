# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

"""Select add-on test suites from the verified pull request merge diff."""

import json
import os
from pathlib import Path
import re
import subprocess


SUITES = {"package", "ruby", "components"}
SHA = re.compile(r"[0-9a-f]{40}")
MODIFIED_FILE = re.compile(rb":(100644|100755) \1 [0-9a-f]+ [0-9a-f]+ M")
STANDALONE_CONTRACTS = {
    "tests/portal-delegation-test.rb",
    "tests/portal-mail-delivery-contract.rb",
    "tests/zammad-redis-tls.test.rb",
}
# External ownership does not exempt these files from full local selection.
PLATFORM_NATIVE_TESTS = {
    "tests/portal-service-identity-native.rb",
    "tests/portal-service-identity-race-native.rb",
    "tests/portal-service-initialize-native.rb",
}
INERT_DOCS = {"SECURITY.md", "COPYING"}
# Explicit cross-suite ownership edges; add missing edges on Selection Escape.
EXTRA_OWNERS = {
    "AGENTS.md": {"package"},
    "DELIVERY.md": {"package"},
    "tests/zammad-package.test.ts": {"package"},
}


def git(*args):
    return subprocess.check_output(["git", *args], stderr=subprocess.DEVNULL, timeout=5)


def affected(path):
    if path in INERT_DOCS or (path.startswith("docs/") and path.endswith(".md")):
        return set()
    if path in PLATFORM_NATIVE_TESTS:
        return set(SUITES)
    if path in EXTRA_OWNERS:
        owners = EXTRA_OWNERS[path]
        return set(owners) if owners and owners <= SUITES else set(SUITES)
    if path.startswith("zammad-package/app/frontend/"):
        return {"package", "components"}
    if path.startswith("zammad-package/") and path.endswith(".rb"):
        return {"package", "ruby"}
    if path.startswith("tests/zammad-sidebar-component/") and path.endswith(".test.ts"):
        return {"components"}
    if path in STANDALONE_CONTRACTS:
        return {"ruby"}
    return set(SUITES)


def select(event, event_path):
    try:
        return verified_selection(event, event_path)
    except (KeyError, OSError, TypeError, ValueError, subprocess.SubprocessError):
        return set(SUITES), "full suite for unreadable inputs"


def verified_selection(event, event_path):
    if event != "pull_request":
        return set(SUITES), "full suite for non-PR event"

    pr = json.loads(Path(event_path).read_bytes())["pull_request"]
    base, head = (pr[side]["sha"] for side in ("base", "head"))
    # Verify both parents so an incomplete checkout or a different revision cannot narrow CI.
    if not all(SHA.fullmatch(commit) for commit in (base, head)) or git(
        "show", "-s", "--format=%P", "HEAD"
    ).split() != [base.encode(), head.encode()]:
        return set(SUITES), "full suite for unverified merge checkout"

    diff = git(
        "diff",
        "--raw",
        "--no-abbrev",
        "-z",
        "--no-renames",
        "--no-ext-diff",
        "--no-textconv",
        "HEAD^1",
        "HEAD",
        "--",
    )
    fields = diff.split(b"\0")
    if not diff or fields[-1] or len(fields) % 2 != 1:
        return set(SUITES), "full suite for empty or unreadable diff"

    selected = set()
    seen = set()
    for metadata, raw_path in zip(fields[0:-1:2], fields[1::2], strict=True):
        path = raw_path.decode("utf-8")
        suites = affected(path)
        if (
            not MODIFIED_FILE.fullmatch(metadata)
            or any(
                not SHA.fullmatch(oid.decode("ascii")) or oid == b"0" * 40
                for oid in metadata.split()[2:4]
            )
            or not path.isprintable()
            or path in seen
            or {"", ".", ".."} & set(path.split("/"))
            or suites == SUITES
        ):
            return set(SUITES), "full suite for structural, shared, or unmapped changes"
        seen.add(path)
        selected.update(suites)
    return selected, "selected suites from verified merge diff"


def main():
    suites, reason = select(
        os.environ.get("GITHUB_EVENT_NAME"), os.environ.get("GITHUB_EVENT_PATH")
    )
    label = ", ".join(sorted(suites)) if suites else "none (inert docs only)"
    print(f"Tier 1 {reason}: {label}")
    with Path(os.environ["GITHUB_OUTPUT"]).open("a", encoding="utf-8") as output:
        for suite in sorted(SUITES):
            print(f"{suite}={str(suite in suites).lower()}", file=output)


if __name__ == "__main__":
    main()
