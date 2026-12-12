# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest


SELECTOR = Path(__file__).resolve().parents[1] / ".github/actions/ci-selection.py"
FRONTEND = "zammad-package/app/frontend/view.ts"
BACKEND = "zammad-package/lib/wasalx/portal_delegation.rb"
COMPONENT = "tests/zammad-sidebar-component/WasalxGroups.test.ts"
RUBY = "tests/portal-delegation-test.rb"
WORKFLOW = ".github/workflows/ci.yml"
SUITES = {"package", "ruby", "components"}


class TestTierOneSelection(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        state = TemporaryDirectory()
        self.addCleanup(state.cleanup)
        self.state = Path(state.name)
        self.git("init", "-qb", "main")
        self.git("config", "user.name", "CI Fixture")
        self.git("config", "user.email", "ci@example.test")
        for path in (
            FRONTEND,
            BACKEND,
            COMPONENT,
            RUBY,
            WORKFLOW,
            "pnpm-lock.yaml",
            "unmapped.txt",
            "tests/zammad-sidebar-component/vitest.config.ts",
        ):
            self.write(path, "initial\n")
        self.commit("Base")
        self.base = self.git("rev-parse", "HEAD")
        self.git("switch", "-qc", "candidate")

    def git(self, *args):
        return subprocess.check_output(
            ["git", *args], cwd=self.directory, text=True, stderr=subprocess.PIPE
        ).strip()

    def write(self, path, contents):
        file = self.directory / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(contents)

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-qm", message)

    def merge(self):
        head = self.git("rev-parse", "HEAD")
        self.git("switch", "-q", "main")
        self.git("merge", "--no-ff", "-qm", "Merge candidate", "candidate")
        return {"base": {"sha": self.base}, "head": {"sha": head}}

    def select(self, pr, event="pull_request", checkout=None):
        event_path = self.state / "event.json"
        event_path.write_text(json.dumps({"pull_request": pr}))
        output = self.state / "output"
        output.unlink(missing_ok=True)
        result = subprocess.run(
            [sys.executable, "-I", "-B", SELECTOR],
            cwd=checkout or self.directory,
            env={
                **os.environ,
                "GITHUB_EVENT_NAME": event,
                "GITHUB_EVENT_PATH": str(event_path),
                "GITHUB_OUTPUT": str(output),
            },
            text=True,
            capture_output=True,
            check=True,
        )
        values = dict(line.split("=") for line in output.read_text().splitlines())
        self.assertEqual(set(values), SUITES)
        self.assertLessEqual(set(values.values()), {"true", "false"})
        return {suite for suite in SUITES if values[suite] == "true"}, result.stdout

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
        failing_suite = subprocess.run(
            ["ruby", RUBY], cwd=self.directory, capture_output=True, text=True
        )
        self.assertNotEqual(failing_suite.returncode, 0)
        self.assertIn("synthetic affected contract failure", failing_suite.stderr)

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
                self.git("switch", "-qC", "candidate", self.base)
                self.git("branch", "-f", "main", self.base)
                self.write(path, "changed\n")
                self.commit("Change shared or unmapped input")
                self.assertEqual(self.select(self.merge())[0], SUITES)

    def test_structural_changes_force_all_suites(self):
        self.git("mv", FRONTEND, FRONTEND + ".renamed")
        self.commit("Rename frontend source")
        self.assertEqual(self.select(self.merge())[0], SUITES)

    def test_shallow_checkout_without_parents_forces_all_suites(self):
        self.write(COMPONENT, "changed\n")
        self.commit("Change component contract")
        pr = self.merge()
        shallow = self.state / "shallow"
        self.git("clone", "-q", "--depth=1", "--no-local", ".", str(shallow))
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


if __name__ == "__main__":
    unittest.main()
