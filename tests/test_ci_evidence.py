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

    def test_gate_reuses_only_the_latest_successful_producer(self):
        job = {"name": "checks", "conclusion": "success", "run_attempt": 1}
        self.assertEqual(api["checks_attempt"]([job]), "1")
        for jobs in ([], [job, job], [{**job, "conclusion": "cancelled"}]):
            with self.assertRaises(ValueError):
                api["checks_attempt"](jobs)
