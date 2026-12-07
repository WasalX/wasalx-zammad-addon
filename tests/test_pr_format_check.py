# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "pr-format-check.py"
TITLE = "Require pull request metadata"
BODY = """<!-- Fill in every field. -->
Refs #42

What: Validate the metadata.
Why: Keep squash commits readable.
Test: Run unit tests.
Changelog: none
"""


class PullRequestFormatTest(unittest.TestCase):
    def setUp(self):
        self.directory = Path(self.enterContext(TemporaryDirectory()))

    def run_check(self, *args):
        return subprocess.run(
            [sys.executable, "-I", "-B", SCRIPT, *args],
            capture_output=True,
            text=True,
            timeout=5,
        )

    def check_text(self, title=TITLE, body=BODY, author=""):
        body_file = self.directory / "body.md"
        body_file.write_text(body, encoding="utf-8")
        return self.run_check(
            "--title", title, "--body-file", body_file, "--author", author
        )

    def check_event(self, pull_request, action="edited"):
        event_file = self.directory / "event.json"
        event_file.write_text(
            json.dumps({"action": action, "pull_request": pull_request}),
            encoding="utf-8",
        )
        return self.run_check("--event", event_file)

    def test_accepts_each_issue_option_and_multiline_fields(self):
        for link in ["Closes #42", "Refs #42", "No issue: Update release tooling"]:
            with self.subTest(link=link):
                body = BODY.replace("Refs #42", link).replace(
                    "Test: Run unit tests.", "**Test:**\n\n- Run unit tests."
                )
                result = self.check_text(body=body)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_unfilled_template_and_reports_every_gap(self):
        template = (ROOT / ".github" / "pull_request_template.md").read_text(
            encoding="utf-8"
        )
        result = self.check_text(body=template)
        self.assertEqual(result.returncode, 1, result.stderr)
        for field in ["first non-empty line", "What:", "Why:", "Test:", "Changelog:"]:
            self.assertIn(field, result.stderr)

    def test_rejects_missing_or_invalid_first_line(self):
        for link in [
            "",
            "No issue: <!-- explain -->",
            "Refs #0",
            "Closes #42x",
            "Intro\nCloses #42",
        ]:
            with self.subTest(link=link):
                result = self.check_text(body=BODY.replace("Refs #42", link))
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("first non-empty line", result.stderr)

    def test_rejects_empty_or_commented_out_fields(self):
        for test_line in [
            "Test: <!-- run\nchecks -->",
            "<!-- Test: run checks -->",
            "**Test:**",
        ]:
            with self.subTest(test_line=test_line):
                result = self.check_text(
                    body=BODY.replace("Test: Run unit tests.", test_line)
                )
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("Test:", result.stderr)

    def test_title_length_boundary_and_disallowed_title_content(self):
        result = self.check_text(title="Add " + "a" * 66)
        self.assertEqual(result.returncode, 0, result.stderr)
        for title in [
            "",
            "Add " + "a" * 67,
            "Require\npull request metadata",
            "[WIP] " + TITLE,
            TITLE + " [Draft]",
            "WIP: " + TITLE,
            "dRaFt: " + TITLE,
            TITLE + " for 2026-12-07",
        ]:
            with self.subTest(title=title):
                result = self.check_text(title=title)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("PR title", result.stderr)

    def test_edited_event_uses_pr_author_and_validates_publisher_app(self):
        pr = {"title": TITLE, "body": BODY, "user": {"login": "tree-publisher[bot]"}}
        result = self.check_event(pr)
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.check_event({**pr, "body": None})
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("What:", result.stderr)

    def test_exempts_only_dependency_update_bots(self):
        for author in [
            "dependabot[bot]",
            "renovate[bot]",
            "app/dependabot",
            "app/renovate",
        ]:
            with self.subTest(author=author):
                result = self.check_event(
                    {
                        "title": "Bump a dependency",
                        "body": None,
                        "user": {"login": author},
                    }
                )
                self.assertEqual(result.returncode, 0, result.stderr)
        result = self.check_text(body="", author="another[bot]")
        self.assertEqual(result.returncode, 1, result.stderr)

    def test_malformed_input_fails_without_printing_pr_content(self):
        for pr in [
            None,
            {"title": TITLE, "body": {}},
            {"title": TITLE, "body": BODY, "user": []},
        ]:
            with self.subTest(pr=pr):
                result = self.check_event(pr)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertNotIn(TITLE, result.stdout + result.stderr)
        event_file = self.directory / "event.json"
        event_file.write_text("invalid JSON", encoding="utf-8")
        result = self.run_check("--event", event_file)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("event JSON", result.stderr)
        result = self.run_check("--title", TITLE)
        self.assertEqual(result.returncode, 2, result.stderr)


if __name__ == "__main__":
    unittest.main()
