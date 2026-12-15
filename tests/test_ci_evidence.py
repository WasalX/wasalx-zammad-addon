# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

import copy
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
import runpy
import unittest

api = runpy.run_path(".github/actions/ci-evidence.py")


class Evidence(unittest.TestCase):
    def test_exact_terminal_results(self):
        passed = [["a", "passed"], ["b", "passed"]]
        verify = api["reconcile"]
        verify(["a", "b"], passed)
        for results in [
            passed[:1],
            passed + [["c", "passed"]],
            passed[:1] * 2,
            [passed[0], ["c", "passed"]],
            *[
                [passed[0], ["b", state]]
                for state in ("skipped", "todo", "cancelled", "failed")
            ],
        ]:
            with self.subTest(results=results), self.assertRaises(ValueError):
                verify(["a", "b"], results)
        for ids in [[], ["a", "a"]]:
            with self.assertRaises(ValueError):
                verify(ids, [[name, "passed"] for name in ids])

    def test_legs_and_provenance(self):
        record = {
            "context": ["tree", "attempt"],
            "legs": {"node": {"ids": ["a"], "results": [["a", "passed"]]}},
        }
        verify = api["verify"]
        verify(record, record["context"], {"node": {"a"}})
        for key, replacement in [
            ("legs", {}),
            ("context", ["other", "attempt"]),
            ("context", ["tree", "other"]),
        ]:
            with self.assertRaises(ValueError):
                verify({**record, key: replacement}, record["context"], {"node": {"a"}})
        cancelled = copy.deepcopy(record)
        cancelled["legs"]["node"]["results"][0][1] = "cancelled"
        with self.assertRaises(ValueError):
            verify(cancelled, record["context"], {"node": {"a"}})

    def test_focus_and_static_skip(self):
        check = api["check_source"]
        check("test('ordinary', () => {})")
        for source in (
            "test.only('focused')",
            "it.skip('hidden')",
            "test('name', { only: true })",
            "describe.todo('later')",
        ):
            with self.assertRaises(ValueError):
                check(source)

    def test_platform_receipt(self):
        receipt = {
            **api["PLATFORM"],
            "status": "completed",
            "conclusion": "success",
            "steps": [
                {"name": "Run the Zammad compatibility part", "conclusion": "success"}
            ],
        }
        check = api["platform_receipt"]
        check(receipt)
        for change in (
            {"steps": []},
            {"conclusion": "cancelled"},
            {"head_sha": "other"},
            {"run_attempt": 2},
        ):
            with self.assertRaises(ValueError):
                check({**receipt, **change})
        with self.assertRaises(ValueError):
            check(None)

    def test_public_privacy(self):
        check = api["privacy"]
        check("https://example.invalid/path")
        for blocked in (
            "ghp" + "_" + "X" * 36,
            "https://fixture." + "internal",
            "10" + ".99.98.97",
        ):
            with self.assertRaises(ValueError):
                check(blocked)

    def test_native_runtime_skip(self):
        with TemporaryDirectory() as temp:
            directory = Path(temp)
            path = directory / "sample.test.mjs"
            for body in ("", "t.skip('dynamic')"):
                path.write_text(
                    "import test from 'node:test'; test('sample', t => {" + body + "})"
                )
                report = api["collect"]({"node": {str(path)}}, directory)["node"]
                self.assertEqual(len(report["ids"]), 1)
                if body:
                    with self.assertRaises(ValueError):
                        api["reconcile"](**report)
                else:
                    api["reconcile"](**report)
        with (
            patch.dict("os.environ", NODE_OPTIONS="--test-only"),
            self.assertRaises(ValueError),
        ):
            api["collect"]({}, Path("."))

    def test_failed_only_rerun_copies_checks_with_a_new_attempt(self):
        # Run 49556537329, projected to the fields used by the gate.
        original = {
            "id": 152584504816,
            "name": "checks",
            "run_id": 49556537329,
            "head_sha": "13d0d1aeaa01084f0a187e5eba54e6e49362394b",
            "run_attempt": 1,
            "status": "completed",
            "conclusion": "success",
            "started_at": "2026-12-15T13:55:51Z",
            "completed_at": "2026-12-15T13:57:07Z",
        }
        copied = {**original, "id": 152590837912, "run_attempt": 2}

        def check(jobs):
            return api["checks_attempt"](
                jobs, original["run_id"], original["head_sha"], 2
            )

        attempt_two = [
            {"name": "ci-gate", "conclusion": "failure"},
            {"name": "codeql", "conclusion": "skipped"},
            {"name": "pr-checks", "conclusion": "success"},
            {"name": "code-scanning-gate", "conclusion": "skipped"},
            copied,
            {"name": "source-style-report", "conclusion": "success"},
        ]
        self.assertEqual(check([original, *attempt_two]), "1")
        self.assertEqual(check([original, *attempt_two[:3]]), "1")
        self.assertEqual(check([original]), "1")
        fresh = {
            **copied,
            "started_at": "2026-12-15T14:04:33Z",
            "completed_at": "2026-12-15T14:05:49Z",
        }
        self.assertEqual(check([original, fresh]), "2")
        for jobs in ([], [original, original], [copied]):
            with self.assertRaises(ValueError):
                check(jobs)
        for change in (
            {"conclusion": "cancelled"},
            {"conclusion": "failure"},
            {"head_sha": "other"},
            {"run_id": 1},
            {"run_attempt": 3},
            {"status": "in_progress"},
            {"completed_at": None},
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                check([original, {**copied, **change}])
        with self.assertRaises(ValueError):
            check([{**original, "conclusion": "failure"}, copied])

    def test_runner_uses_measured_job_limit(self):
        timings = b'{"jobs":{"checks":{"p95_minutes":1.25},"build-and-test":{"p95_minutes":0.55}}}'
        for job, seconds in (("checks", 113), ("build-and-test", 50)):
            with (
                patch.dict("os.environ", GITHUB_JOB=job),
                patch.object(Path, "read_bytes", return_value=timings),
                patch("subprocess.run") as run,
            ):
                api["run"]("node", "--test")
                run.assert_called_once_with(
                    ("node", "--test"), check=True, timeout=seconds
                )
