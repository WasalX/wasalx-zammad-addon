# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch


REPO_ROOT = Path(__file__).resolve().parents[1]
SELECTOR = REPO_ROOT / ".github/actions/ci-selection.py"
FRONTEND = "zammad-package/app/frontend/view.ts"
BACKEND = "zammad-package/lib/wasalx/portal_delegation.rb"
COMPONENT = "tests/zammad-sidebar-component/WasalxGroups.test.ts"
RUBY = "tests/portal-delegation-test.rb"
INERT_DOC = "SECURITY.md"
WORKFLOW = ".github/workflows/ci.yml"
SUITES = {"package", "ruby", "components"}
PLATFORM_NATIVE_ALLOWLIST = {
    "tests/portal-service-identity-native.rb",
    "tests/portal-service-identity-race-native.rb",
    "tests/portal-service-initialize-native.rb",
}


def load_selector():
    spec = importlib.util.spec_from_file_location("ci_selection", SELECTOR)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class TestTierOneSelection(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._dir_ctx = TemporaryDirectory()
        cls.directory = Path(cls._dir_ctx.name)
        cls._state_ctx = TemporaryDirectory()
        cls.state = Path(cls._state_ctx.name)
        cls.selector = load_selector()
        cls._git("init", "-qb", "main")
        cls._git("config", "user.name", "CI Fixture")
        cls._git("config", "user.email", "ci@example.test")
        for path in (
            FRONTEND,
            BACKEND,
            COMPONENT,
            RUBY,
            INERT_DOC,
            WORKFLOW,
            "pnpm-lock.yaml",
            "unmapped.txt",
            "tests/zammad-sidebar-component/vitest.config.ts",
        ):
            file = cls.directory / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text("initial\n")
        cls._git("add", "-A")
        cls._git("commit", "-qm", "Base")
        cls.base = cls._git("rev-parse", "HEAD")

    @classmethod
    def tearDownClass(cls):
        cls._state_ctx.cleanup()
        cls._dir_ctx.cleanup()

    @classmethod
    def _git(cls, *args):
        return subprocess.check_output(
            ["git", *args], cwd=cls.directory, text=True, stderr=subprocess.PIPE
        ).strip()

    def setUp(self):
        self._git("checkout", "-qf", "main")
        self._git("reset", "--hard", "-q", self.base)
        self._git("clean", "-fdq")
        self._git("switch", "-qC", "candidate", self.base)

    def write(self, path, contents):
        file = self.directory / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(contents)

    def commit(self, message):
        self._git("add", "-A")
        self._git("commit", "-qm", message)

    def merge(self):
        head = self._git("rev-parse", "HEAD")
        self._git("switch", "-q", "main")
        self._git("merge", "--no-ff", "-qm", "Merge candidate", "candidate")
        return {"base": {"sha": self.base}, "head": {"sha": head}}

    def select(self, pr, event="pull_request", checkout=None):
        event_path = self.state / "event.json"
        event_path.write_text(json.dumps({"pull_request": pr}))
        prev_cwd = os.getcwd()
        try:
            os.chdir(checkout or self.directory)
            return self.selector.select(event, str(event_path))
        finally:
            os.chdir(prev_cwd)

    def test_cli_outputs_all_suite_flags(self):
        self.write(INERT_DOC, "changed\n")
        self.commit("Update security policy text")
        event_path = self.state / "cli-event.json"
        event_path.write_text(json.dumps({"pull_request": self.merge()}))
        output = self.state / "cli-output"
        output.unlink(missing_ok=True)
        result = subprocess.run(
            [sys.executable, "-I", "-B", SELECTOR],
            cwd=self.directory,
            env={
                **os.environ,
                "GITHUB_EVENT_NAME": "pull_request",
                "GITHUB_EVENT_PATH": str(event_path),
                "GITHUB_OUTPUT": str(output),
            },
            text=True,
            capture_output=True,
            check=True,
        )
        values = dict(line.split("=") for line in output.read_text().splitlines())
        self.assertEqual(values, {suite: "false" for suite in SUITES})
        self.assertIn("inert docs", result.stdout)

    def test_bad_diff_cannot_narrow_selection(self):
        base, head = "a" * 40, "b" * 40
        pr = {"base": {"sha": base}, "head": {"sha": head}}
        parents = f"{base} {head}".encode()
        metadata = f":100644 100644 {base} {head} M".encode()
        record = metadata + b"\0SECURITY.md\0"
        for diff in (
            b"",
            record[:-1],
            record * 2,
            record.replace(b"SECURITY.md", b"docs/../unknown.md"),
            record.replace(b"SECURITY.md", b"docs/\xff.md"),
            record.replace(base.encode(), b"0"),
            subprocess.TimeoutExpired("git", 5),
        ):
            with (
                self.subTest(diff=diff),
                patch.object(self.selector, "git", side_effect=[parents, diff]),
            ):
                self.assertEqual(self.select(pr)[0], SUITES)

    def test_unknown_or_empty_owner_runs_all(self):
        for owners in (set(), {"missing"}):
            with (
                self.subTest(owners=owners),
                patch.dict(self.selector.EXTRA_OWNERS, {"AGENTS.md": owners}),
            ):
                self.assertEqual(self.selector.affected("AGENTS.md"), SUITES)

    def test_platform_contracts_and_policy_inputs_run_all(self):
        for path in PLATFORM_NATIVE_ALLOWLIST | {
            ".github/ci-timings.json",
            ".github/ci-settings.json",
            ".github/actions/ci-selection.py",
            "tests/zammad-sidebar-component/vitest.config.ts",
        }:
            with self.subTest(path=path):
                self.assertEqual(self.selector.affected(path), SUITES)

    def test_inert_docs_skip_heavy_suites(self):
        self.write(INERT_DOC, "changed\n")
        self.commit("Update security policy text")
        selected, _ = self.select(self.merge())
        self.assertEqual(selected, set())

    def test_frontend_change_checks_package_and_components(self):
        self.write(FRONTEND, "changed\n")
        self.commit("Change frontend")
        self.assertEqual(self.select(self.merge())[0], {"package", "components"})

    def test_backend_and_sidebar_changes_combine(self):
        self.write(BACKEND, "changed\n")
        self.write(COMPONENT, "changed\n")
        self.commit("Change backend and component contract")
        self.assertEqual(self.select(self.merge())[0], SUITES)

    def test_sidebar_test_only_avoids_package_setup(self):
        self.write(COMPONENT, "changed\n")
        self.commit("Change component contract")
        self.assertEqual(self.select(self.merge())[0], {"components"})

    def test_known_standalone_contract_change_selects_ruby(self):
        self.write(RUBY, "raise 'synthetic affected contract failure'\n")
        self.commit("Change standalone contract")
        selected, _ = self.select(self.merge())
        self.assertEqual(selected, {"ruby"})
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        self.assertIn('ci-evidence.py" run', ci_text)
        self.assertEqual(
            load_plan(selected)["ruby"], load_selector().STANDALONE_CONTRACTS
        )

    def test_workflow_change_forces_all_suites(self):
        self.write(WORKFLOW, "changed\n")
        self.commit("Change workflow")
        selected, decision = self.select(self.merge())
        self.assertEqual(selected, SUITES)
        self.assertIn("full", decision)

    def test_shared_config_and_unmapped_changes_force_all_suites(self):
        for path in (
            "pnpm-lock.yaml",
            "tests/zammad-sidebar-component/vitest.config.ts",
            "unmapped.txt",
        ):
            with self.subTest(path=path):
                self._git("checkout", "-qf", "main")
                self._git("reset", "--hard", "-q", self.base)
                self._git("switch", "-qC", "candidate", self.base)
                self.write(path, "changed\n")
                self.commit("Change shared or unmapped input")
                self.assertEqual(self.select(self.merge())[0], SUITES)

    def test_structural_changes_force_all_suites(self):
        self._git("mv", FRONTEND, FRONTEND + ".renamed")
        self.commit("Rename frontend source")
        self.assertEqual(self.select(self.merge())[0], SUITES)

    def test_shallow_checkout_without_parents_forces_all_suites(self):
        self.write(COMPONENT, "changed\n")
        self.commit("Change component contract")
        pr = self.merge()
        shallow = self.state / "shallow"
        self._git("clone", "-q", "--depth=1", "--no-local", ".", str(shallow))
        self.assertEqual(self.select(pr, checkout=shallow)[0], SUITES)

    def test_unverified_pr_and_non_pr_events_force_all_suites(self):
        self.write(COMPONENT, "changed\n")
        self.commit("Change component contract")
        pr = self.merge()
        for event in ("push", "schedule", "workflow_dispatch"):
            with self.subTest(event=event):
                self.assertEqual(self.select(pr, event)[0], SUITES)
        self.assertEqual(self.select({})[0], SUITES)
        self.assertEqual(self.select({**pr, "head": {"sha": self.base}})[0], SUITES)


def load_plan(selection):
    import runpy

    return runpy.run_path(str(REPO_ROOT / ".github/actions/ci-evidence.py"))["plan"](
        selection
    )


class TestSelectorInvariants(unittest.TestCase):
    def test_suite_coverage_and_zero_orphan_test_files(self):
        selector = load_selector()
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")

        # 100% suite coverage: every selectable suite is wired in ci.yml.
        for suite in selector.SUITES:
            self.assertIn('ci-evidence.py" run', ci_text)
            self.assertIn(suite, load_plan({suite}))
            self.assertNotIn(suite, load_plan(set()))
        reachable = (
            selector.affected(FRONTEND)
            | selector.affected(BACKEND)
            | selector.affected(COMPONENT)
            | selector.affected(RUBY)
            | selector.affected("AGENTS.md")
        )
        self.assertEqual(reachable, selector.SUITES)
        self.assertEqual(selector.affected("docs/guide.md"), set())

        self.assertEqual(selector.PLATFORM_NATIVE_TESTS, PLATFORM_NATIVE_ALLOWLIST)

        # 0 orphan test files: every tracked test maps to a runner or allowlist.
        tracked = subprocess.check_output(
            [
                "git",
                "ls-files",
                "-z",
                "--",
                ":(glob)**/*.test.*",
                ":(glob)**/*.spec.*",
                ":(glob)**/test*.py",
                ":(glob)**/*_test.py",
                ":(glob)tests/**/*.rb",
            ],
            cwd=REPO_ROOT,
            text=True,
        ).split("\0")
        test_files = [path for path in tracked if path]
        package_test = (REPO_ROOT / "tests/zammad-package.test.ts").read_text(
            encoding="utf-8"
        )
        vitest_cfg = (
            REPO_ROOT / "tests/zammad-sidebar-component/vitest.config.ts"
        ).read_text(encoding="utf-8")
        orphans = []
        for path in test_files:
            if path in PLATFORM_NATIVE_ALLOWLIST:
                continue
            if path in selector.STANDALONE_CONTRACTS:
                continue
            if re.fullmatch(r"tests/test[A-Za-z0-9_]*\.py", path):
                continue
            if path in {
                "tests/ci-pr-opener.test.ts",
                "tests/ci-critical-review.test.ts",
                "tests/ci-test-ownership.test.ts",
                "tests/pr-size.test.mjs",
                "tests/zammad-package.test.ts",
            }:
                continue
            if path.startswith("tests/zammad-sidebar-component/") and (
                Path(path).name in vitest_cfg
            ):
                continue
            if (
                path.startswith("tests/")
                and path.endswith(".rb")
                and Path(path).name in package_test
            ):
                continue
            orphans.append(path)
        self.assertEqual(orphans, [], f"Orphan test files: {orphans}")


if __name__ == "__main__":
    unittest.main()
