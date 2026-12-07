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
        for link in [
            "Closes #42",
            "Refs #42",
            "No issue: Update release tooling",
            "Refs WasalX/wasalx-platform#1280",
            "Closes WasalX/wasalx-platform#1134",
            "Closes #12, Refs WasalX/wasalx-platform#1280",
            "Refs team_1/Repo.Example-2#9,Closes #42, Refs #43",
        ]:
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
            "Refs owner/repo#0",
            "Refs owner/repo#42x",
            "Refs /repo#1",
            "Refs owner/#1",
            "Refs a/b/c#1",
            "Refs øwner/repo#1",
            "Fixes #42",
            "Refs #42, Tracks owner/repo#1",
            "Refs #42, Closes #0",
            "Refs #42,",
            "Refs #42, owner/repo#1",
            "Refs #42 Refs #43",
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

    def test_accepts_markdown_prefixes_on_links_and_fields(self):
        for link in [
            "- **Refs WasalX/wasalx-platform#1280**",
            "* *Refs* #42",
            "## __Closes #42__ ##",
            "> _No issue:_ Update release tooling",
            "1. **Closes #42**, Refs owner/repo#1",
        ]:
            with self.subTest(link=link):
                result = self.check_text(
                    body=f"""{link}
- **What:** Validate the metadata.
* *Why:* Keep the body readable.
## __Test:__ ##
- Run unit tests.
+ _Changelog_: none
"""
                )
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_scans_past_blank_lines_and_markdown_separators(self):
        result = self.check_text(
            body=BODY.replace(
                "Test: Run unit tests.",
                "Test:\n\n---\n\n> * * *\n\n___\n\n===\n\n- Run unit tests.",
            )
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_empty_fields_end_at_the_next_label_heading_or_link(self):
        for boundary in [
            "Changelog: none",
            "- *Changelog:* none",
            "## Changelog: none",
            "## Other section\nThis prose belongs to the other section.",
            "- ## Other section\nThis prose belongs to the other section.",
            "- **Refs owner/repo#4**\nThis prose follows the link.",
            "## _No issue:_ Follow-up\nThis prose follows the link.",
            "Refs #0\nThis prose follows the malformed link.",
        ]:
            with self.subTest(boundary=boundary):
                for gap in ["\n", "\n\n---\n\n"]:
                    result = self.check_text(
                        body=BODY.replace(
                            "Test: Run unit tests.", f"Test:{gap}{boundary}"
                        )
                    )
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn("non-empty Test: field", result.stderr)

    def test_rejects_a_value_containing_only_separators(self):
        result = self.check_text(
            body=BODY.replace("Changelog: none", "Changelog:\n\n===\n\n---\n\n___\n")
        )
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("non-empty Changelog: field", result.stderr)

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

    def test_rejects_status_tags_at_either_end(self):
        for status in [
            "WIP",
            "draft",
            "DO  NOT   MERGE",
            "DNM",
            "todo",
            "blocked",
            "in   progress",
        ]:
            for title in [
                f"[{status}] {TITLE}",
                f"  {status}: {TITLE}",
                f"{TITLE} ({status})  ",
            ]:
                with self.subTest(title=title):
                    result = self.check_text(title=title)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn("omit status tags", result.stderr)

    def test_accepts_status_terms_inside_titles(self):
        for title in [
            "Handle ticket draft: restore unsaved reply",
            "Explain why mail is blocked: show the delivery reason",
            "Show (draft) badge in composer",
            "Display [IN   PROGRESS] on pending tickets",
        ]:
            with self.subTest(title=title):
                result = self.check_text(title=title)
                self.assertEqual(result.returncode, 0, result.stderr)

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
