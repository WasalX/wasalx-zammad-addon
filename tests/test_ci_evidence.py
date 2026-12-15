# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

import copy
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import Mock, patch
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
                patch("subprocess.Popen") as run,
            ):
                process = run.return_value.__enter__.return_value
                process.returncode = 0
                api["run"]("node", "--test")
                run.assert_called_once_with(("node", "--test"), start_new_session=True)

                process.wait.assert_called_once_with(timeout=seconds + 5)

    def test_limits(self):
        from datetime import date, timedelta

        today = date(2026, 12, 15)
        sample = {"measured_at": str(today - timedelta(days=35)), "p95_minutes": 2.1}
        check = api["check_limit"]
        check("job", 4, sample, today)
        check("job", 3, {**sample, "p95_minutes": 0.1}, today)
        for limit, row in [
            (3, None),
            (0, sample),
            (None, sample),
            (False, sample),
            (5, sample),
            (3, {**sample, "p95_minutes": 0}),
            (3, {**sample, "measured_at": str(today - timedelta(days=36))}),
        ]:
            with (
                self.subTest(limit=limit, row=row),
                self.assertRaisesRegex(ValueError, "job"),
            ):
                check("job", limit, row, today)

    def test_unit_fixtures_and_waits(self):
        check = api["check_fixture"]
        for file in ("tests/sample.test.ts", "tests/fixtures/helper.ts"):
            check(file, "const value = 42", True)
            for source in (
                "import 'node:fs'",
                "import('http')",
                "new Date()",
                "Date.now()",
                "import 'playwright'",
                "fetch('/api')",
                "import 'pg'",
            ):
                with (
                    self.subTest(file=file, source=source),
                    self.assertRaises(ValueError),
                ):
                    check(file, source, True)
        for wait in (
            "sleep " + "1",
            "time.sle" + "ep(1)",
            "waitFor" + "Timeout(1)",
            "set" + "Timeout(done, 10)",
        ):
            with self.assertRaises(ValueError):
                check("tests/integration", wait, False)

    def test_full_file_wall(self):
        import json

        now = 0
        with TemporaryDirectory() as temp:
            directory = Path(temp)
            file = directory / "sample.test.mjs"
            file.write_text("import 'node:test'")

            def lifecycle(*args, **kwargs):
                nonlocal now
                self.assertEqual(args[0][-1], str(file))
                now += 3  # import
                now += 5  # transform and collection
                now += 7  # fixture setup
                now += 11  # execution
                (directory / "node.jsonl").write_text(
                    "".join(
                        json.dumps(["test", status]) + "\n"
                        for status in ("registered", "passed")
                    )
                )
                now += 13  # teardown after the terminal result

            wall = {}
            with (
                patch("time.monotonic", side_effect=lambda: now),
                patch("subprocess.Popen") as launch,
            ):
                process = launch.return_value.__enter__.return_value
                process.returncode = 0
                process.wait.side_effect = lambda **kwargs: lifecycle(
                    launch.call_args.args[0]
                )
                api["collect"]({"node": {str(file)}}, directory, wall)
            self.assertEqual(wall, {str(file): 39})

    def test_hang_names_file(self):
        import signal
        import sys
        import os

        with (
            patch.dict(
                api["run"].__globals__,
                runner_limit=lambda: ("checks", 1),
                DIAGNOSTIC_GRACE=1,
            ),
            patch("os.killpg", wraps=os.killpg) as kill,
            self.assertRaisesRegex(TimeoutError, "hang after 2s in stuck.test.ts"),
        ):
            api["run"](
                sys.executable, "-c", "import signal; signal.pause()", "stuck.test.ts"
            )
        kill.assert_called_once_with(kill.call_args.args[0], signal.SIGKILL)

    def test_compare_candidate(self):
        plan = {"ruby": {"sample.rb"}}
        ids = ["sample.rb::a", "sample.rb::b"]
        base = {
            "context": [],
            "legs": {
                "ruby": {"ids": ids, "results": [[name, "passed"] for name in ids]}
            },
        }
        candidate = copy.deepcopy(base)
        leg = candidate["legs"]["ruby"]
        leg["ids"].reverse()
        api["compare_reports"](base, candidate, [], plan)
        leg["ids"][0] = leg["results"][1][0] = "sample.rb::other"
        with self.assertRaisesRegex(ValueError, "candidate ids"):
            api["compare_reports"](base, candidate, [], plan)

    def test_runtime_guard_before_unit_and_fixture_import(self):
        import subprocess

        with TemporaryDirectory() as temp:
            directory = Path(temp)
            guard = directory / "guard.mjs"
            guard.write_text(api["NODE_UNIT"])
            entry = directory / "unit.mjs"
            helper = directory / "fixture.mjs"
            for source in (
                "import 'node:fs/promises'",
                "import 'node:http'",
                "import 'node:sqlite'",
                "globalThis['fetch']()",
                "Date.now()",
                "set" + "Timeout(()=>{},5)",
            ):
                for fixture in (True, False):
                    helper.write_text(source)
                    entry.write_text("import './fixture.mjs'" if fixture else source)
                    result = subprocess.run(
                        ["node", f"--import={guard}", str(entry)],
                        capture_output=True,
                        text=True,
                        timeout=5,
                    )
                    with self.subTest(source=source, fixture=fixture):
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn("Error: Unit isolation:", result.stderr)

    def test_wall_coverage_and_phases(self):
        check = api["check_wall"]
        plan = {"node": {"a", "b"}}
        check({"a": 1, "b": 2}, plan)
        for wall in (
            {"a": 1},
            {"a": 1, "b": 0},
            {"a": 1, "b": float("inf")},
            {"a": 1, "b": 1, "c": 1},
        ):
            with self.assertRaises(ValueError):
                check(wall, plan)
        job = {
            "created_at": "2026-01-01T00:00:00Z",
            "started_at": "2026-01-01T00:00:02Z",
            "steps": [
                {
                    "name": "Lint GitHub Actions workflows",
                    "started_at": "2026-01-01T00:00:07Z",
                    "conclusion": "success",
                }
            ],
            "completed_at": "2026-01-01T00:00:17Z",
        }
        self.assertEqual(
            api["phases"](job), {"queue": 2, "setup": 5, "run": 10, "feedback": 17}
        )

    def test_hung_test_names_id(self):
        import subprocess

        with TemporaryDirectory() as temp:
            directory = Path(temp)
            reporter = directory / "reporter.mjs"
            reporter.write_text(api["NODE"])
            path = directory / "hang.test.mjs"
            path.write_text("""import test from 'node:test'
test('blocked fixture', async t => {
  const {port1, port2} = new MessageChannel()
  t.after(() => {port1.close();port2.close()})
  port1.on('message', () => {})
  await new Promise(() => {})
})""")
            with (
                patch.dict(api["run"].__globals__, runner_limit=lambda: ("checks", 1)),
                (directory / "stderr").open("w+") as errors,
            ):
                with self.assertRaises(subprocess.CalledProcessError):
                    api["run"](
                        "node",
                        "--test",
                        "--test-timeout=1000",
                        f"--test-reporter={reporter}",
                        str(path),
                        stderr=errors,
                    )
                errors.seek(0)
                message = errors.read()
                self.assertIn("hang.test.mjs::blocked fixture", message)
                self.assertIn("timed out", message)

    def test_ruby_watchdog_reports_active_id(self):
        import os
        import subprocess

        with TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "tests").mkdir()
            guard = root / "guard.rb"
            guard.write_text(api["RUBY"])
            file = "tests/hang-test.rb"
            (root / file).write_text("""require 'minitest/autorun'
class Hang < Minitest::Test
  def test_blocked
    loop { Thread.pass }
  end
end
""")
            with (
                patch.dict(api["run"].__globals__, runner_limit=lambda: ("checks", 1)),
                (root / "stderr").open("w+") as errors,
            ):
                with self.assertRaises(subprocess.CalledProcessError):
                    api["run"](
                        "ruby",
                        f"-r{guard}",
                        file,
                        cwd=root,
                        stderr=errors,
                        env=dict(
                            os.environ, RUBY_LIMIT="1", RUBY_EVENTS=str(root / "events")
                        ),
                    )
                errors.seek(0)
                self.assertIn(
                    "Hang in tests/hang-test.rb::Hang#test_blocked", errors.read()
                )

    def test_new_workflows_require_limits(self):
        import subprocess
        from contextlib import chdir

        with TemporaryDirectory() as temp, chdir(temp):
            subprocess.run(["git", "init", "-q"], check=True)
            path = Path(".github/workflows/new.yaml")
            path.parent.mkdir(parents=True)
            path.write_text(
                "jobs:\n  local:\n    runs-on: ubuntu-latest\n  remote:\n    uses: org/repo/workflow@main\n"
            )
            subprocess.run(["git", "add", str(path)], check=True)
            limits = api["workflow_limits"]()
            self.assertEqual(limits, {str(path): {"local": None}})
        with self.assertRaisesRegex(ValueError, "local"):
            api["validate_limits"](limits)

    def test_ruby_classification(self):
        classify = api["ruby_unit"]
        self.assertTrue(classify("tests/portal-upload-expiry-test.rb"))
        for name in ("example-native.rb", "new-contract.rb"):
            self.assertFalse(classify(name))
        with self.assertRaisesRegex(ValueError, "unclassified"):
            classify("tests/other.rb")

    def test_ruby_guard(self):
        import subprocess
        import os

        cases = [
            "YAML.load_file('missing')",
            "JSON.load_file('missing')",
            "FileUtils.touch('probe')",
            "Tempfile.new('probe')",
            "Open3.capture3('true')",
            "Net::HTTP.get('localhost', '/')",
            "Socket.tcp('localhost', 1)",
            "`true`",
            "open('missing')",
            "fork { exit! }",
            "DateTime.now",
        ]
        with TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "tests").mkdir()
            guard = root / "guard.rb"
            guard.write_text(api["RUBY"])
            file = "tests/probe-test.rb"
            for source in cases:
                with self.subTest(source=source, layer="static"):
                    with self.assertRaisesRegex(ValueError, "unit isolation"):
                        api["check_fixture"](file, source, True)
                (root / file).write_text(
                    "%w[yaml tempfile fileutils open3 net/http socket date].each { |lib| require lib }\nwarn 'fixture ready'\n"
                    + source
                )
                with self.subTest(source=source, layer="runtime"):
                    result = subprocess.run(
                        ["ruby", f"-r{guard}", file],
                        cwd=root,
                        env=dict(
                            os.environ, RUBY_EVENTS=str(root / "events"), RUBY_LIMIT="5"
                        ),
                        text=True,
                        capture_output=True,
                        timeout=8,
                    )
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("fixture ready", result.stderr)
                    self.assertIn("Unit isolation:", result.stderr)

    def test_vitest_guard_before_fixture_import(self):
        import subprocess

        components = api["COMPONENTS"]
        with TemporaryDirectory(dir=components) as temp:
            root = Path(temp)
            (root / "fixture.ts").write_text("import 'node:fs'")
            (root / "probe.test.ts").write_text("import './fixture'")
            config = root / "vitest.config.ts"
            config.write_text(f"""import config from '../vitest.config'
export default {{ ...config, test: {{ ...config.test, include: ['{root.name}/probe.test.ts'] }} }}
""")
            result = subprocess.run(
                [
                    "node",
                    "node_modules/vitest/vitest.mjs",
                    "run",
                    "--config",
                    str(config.resolve()),
                ],
                cwd=components,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Unit isolation: node:fs", result.stderr)

    def test_collect_preloads_node_unit_guard(self):
        with TemporaryDirectory(dir=".") as temp:
            directory = Path(temp).resolve()
            file = directory / "unit.test.mjs"
            file.write_text("""import test from 'node:test'
import assert from 'node:assert/strict'
test('guarded', async () => {
  await assert.rejects(import('node:fs'), /Unit isolation: node:fs/)
})
""")
            name = file.relative_to(Path.cwd()).as_posix()
            report = api["collect"]({"node": {name}}, directory)["node"]
            self.assertEqual(report["ids"], [name + "::guarded"])
            self.assertEqual(report["results"], [[name + "::guarded", "passed"]])


class Cost(unittest.TestCase):
    def setUp(self):
        self.today = api["date"](2026, 12, 15)
        self.path = "tests/example.rb"
        self.profile = dict(
            suite="ruby",
            environment="linux",
            runner="hosted",
            toolchain="ruby",
            workload="full",
            cache="uncached",
            parallelism=1,
        )
        self.policy = dict(
            profile=self.profile,
            absolute_seconds=2,
            relative_percent=20,
            minimum_history=2,
            history=[],
            gaps=[],
        )
        for code in ("recent_gap", "conflict_gap", "attribution_gap"):
            self.policy["gaps"].append(
                dict(code=code, owner="Delivery", due="2026-12-15", open=True)
            )
        for run in ("11", "12"):
            self.policy["history"].append(
                dict(
                    run_id=run,
                    attempt=1,
                    success=True,
                    source="main",
                    profile=self.profile.copy(),
                    cached=False,
                    date="2026-11-10",
                    files={self.path: 10},
                )
            )

    def decide(self, *values, primary=False, attributed=True, **kwargs):
        return api["cost_decision"](
            self.policy,
            self.profile,
            self.path,
            values,
            "13",
            self.today,
            attributed,
            primary,
            **kwargs,
        )

    def test_confirmed_ceiling_and_cold_start(self):
        for baseline in ([], self.policy["history"]):
            for row in baseline:
                row["files"][self.path] = 0
            self.policy["history"] = baseline
            self.assertEqual(self.decide(30.000)["exit"], 0)
            self.assertEqual(self.decide(30.001, primary=True)["exit"], 3)
            self.assertEqual(self.decide(30.001)["exit"], 1)
            self.assertIn(
                "ceiling", self.decide(30.001, 30.001, attributed=False)["failures"]
            )

    def test_strict_thresholds(self):
        for absolute, relative in ((3, 10), (1, 30), (2, 10), (1, 20)):
            self.policy.update(absolute_seconds=absolute, relative_percent=relative)
            self.assertEqual(self.decide(12, primary=True)["exit"], 0)
        self.policy.update(absolute_seconds=1.999, relative_percent=19.999)
        self.assertEqual(self.decide(12, primary=True)["exit"], 3)
        self.assertIn("regression", self.decide(12, 12)["failures"])
        self.assertEqual(
            self.decide(12, 12, attributed=False)["warnings"], ["attribution_gap"]
        )

    def test_gap_deadline_survives_quiet_run(self):
        result = self.decide(14, 10)
        self.assertEqual(result["exit"], 0)
        self.assertIn("conflict_gap", result["warnings"])
        self.assertEqual(result["seconds"], [14, 10])
        self.policy["history"] = []
        self.assertIn("recent_gap", self.decide(10)["warnings"])
        self.today = self.today.replace(day=16)
        self.assertEqual(self.decide(10)["failures"], ["expired_recent_gap"])
        self.assertIn("expired_conflict_gap", self.decide(31, 10)["failures"])
        self.assertIn("ceiling", self.decide(31, 31)["failures"])

    def test_only_current_file_gaps_block(self):
        for gap in self.policy["gaps"]:
            gap["due"] = "2026-12-14"
        self.assertEqual(self.decide(10)["exit"], 0)
        self.assertEqual(self.decide(14, 10)["failures"], ["expired_conflict_gap"])
        self.policy["gaps"].clear()
        self.assertEqual(self.decide(10)["exit"], 0)
        self.path = "tests/new.rb"
        self.assertEqual(self.decide(10)["failures"], ["missing_recent_gap"])

    def test_history_window_and_toolchain_rollover(self):
        self.assertEqual(self.decide(10)["count"], 2)
        row = self.policy["history"][0]
        with patch.dict(row, date="2026-11-09"):
            result = self.decide(10)
            self.assertEqual(result["count"], 1)
            self.assertIsNone(result["baseline"])
            self.assertEqual(result["warnings"], ["recent_gap"])
        self.policy["profile"] = self.profile.copy()
        for key in self.profile:
            with self.subTest(key=key), patch.dict(self.profile, {key: "other"}):
                self.assertEqual(self.decide(30)["warnings"], ["recent_gap"])
                self.assertEqual(self.decide(30.001, primary=True)["exit"], 3)
                self.assertEqual(self.decide(31, 31)["failures"], ["ceiling"])

    def test_partial_paired_base(self):
        for plan in ("node", "package", "ruby", "components", "components+ruby"):
            self.profile["workload"] = plan
            for row in self.policy["history"]:
                row.update(profile=self.profile.copy(), source="paired_base")
            self.assertEqual(self.decide(10)["baseline"], 10)
            self.assertEqual(self.decide(14, 14)["failures"], ["regression"])

    def test_history_provenance(self):
        self.assertEqual(self.decide(10)["exit"], 0)
        row = self.policy["history"][0]
        for key, value in dict(
            source="candidate",
            date="2026-12-16",
            cached=True,
            attempt=2,
            success=False,
            run_id="13",
        ).items():
            with (
                self.subTest(key=key),
                patch.dict(row, {key: value}),
                self.assertRaises(ValueError),
            ):
                self.decide(10)
        with patch.dict(row, run_id="12"), self.assertRaises(ValueError):
            self.decide(10)
        for key in self.profile:
            with self.subTest(key=key), patch.dict(row["profile"], {key: "other"}):
                self.assertEqual(self.decide(10)["count"], 1)
                self.assertEqual(self.decide(10)["warnings"], ["recent_gap"])

    def test_independent_observations(self):
        first = dict(
            run_id=13,
            run_attempt=1,
            id=14,
            labels=["ubuntu-24.04"],
            name="checks",
            head_sha="head",
            conclusion="success",
        )
        second = dict(first, id=15, name="confirmation")
        bind = api["observation_ids"]
        self.assertEqual(
            len(bind([first, second], 13, "head", ["checks", "confirmation"])), 2
        )
        for change in (
            dict(id=14),
            dict(labels=["ubuntu-slim"]),
            dict(name="checks"),
            dict(run_attempt=2),
            dict(run_id=22),
            dict(head_sha="other"),
            dict(conclusion="failure"),
        ):
            with (
                self.subTest(change=change),
                patch.dict(second, change),
                self.assertRaises(ValueError),
            ):
                bind([first, second], 13, "head", ["checks", "confirmation"])
        with self.assertRaises(ValueError):
            bind([first], 13, "head", ["checks", "confirmation"])
        with self.assertRaises(ValueError):
            self.decide()
        with self.assertRaises(ValueError):
            self.decide(10, 10, primary=True)
        self.assertEqual(self.decide(31, primary=True, functional=False)["exit"], 1)

    def test_protected_workloads_and_mandatory_timers(self):
        import json

        report = api["cost_report"]
        for name in ("fast", "full", "node"):
            with self.subTest(workload=name):
                policy = json.loads(Path(api["BUDGETS"]).read_text())
                cohort = policy["cohorts"][name]
                context = ["repo", "sha", "ref", "13", "1", "tree", "base", "head"]
                legs = {"ruby": {self.path}}
                test = self.path + "::test"
                record = dict(
                    context=context,
                    legs={"ruby": dict(ids=[test], results=[[test, "passed"]])},
                    wall={self.path: 30.001},
                    python={"tests/test_a.py": 1},
                )

                def read(*args):
                    if args[0] == "show":
                        self.assertEqual(args[1], "base:" + api["BUDGETS"])
                        return json.dumps(policy)
                    if args[0] == "ls-tree":
                        return "changed package.json and pnpm-lock.yaml"
                    if args[0] == "ls-files":
                        return "tests/test_a.py"
                    return self.path

                clock = Mock()
                clock.now.return_value.date.return_value = self.today
                with patch.dict(report.__globals__, git=read, datetime=clock):
                    self.assertEqual(report([record], context, legs, name, True), 3)
                    self.assertEqual(report([record], context, legs, name, False), 1)
                    self.assertEqual(
                        report(
                            [record, copy.deepcopy(record)], context, legs, name, False
                        ),
                        1,
                    )
                    record["wall"][self.path] = 30
                    self.assertEqual(report([record], context, legs, name, False), 0)
                    with self.assertRaises(ValueError):
                        report([record, record], context, legs, name, False)
                    for gap in cohort["gaps"]:
                        gap["due"] = "2026-12-14"
                    self.assertEqual(report([record], context, legs, name, False), 1)
                    self.assertEqual(
                        report([record], context, legs, name, True, collect_only=True),
                        0,
                    )
                    record["wall"][self.path] = 31
                    self.assertEqual(
                        report([record], context, legs, name, True, collect_only=True),
                        3,
                    )
                    record["wall"].clear()
                    with self.assertRaises(ValueError):
                        report([record], context, legs, name, False)

    def test_workflow_confirmation_is_conditional(self):
        workflow = Path(".github/workflows/ci.yml").read_text()
        confirmation = workflow.split("\n  confirmation:\n")[1].split("\n  ci-gate:\n")[
            0
        ]
        for clause in (
            "github.run_attempt == 1",
            "needs.checks.result == 'success'",
            "needs.checks.outputs.confirm == 'true'",
            "needs.candidate-gate.result == 'success'",
            "needs.pr-checks.outputs.dependency-review == 'success'",
            "- *collect",
        ):
            self.assertIn(clause, confirmation)
        self.assertIn('python3 -I -B "$RUNNER_TEMP/ci-evidence.py" python', workflow)
        self.assertIn("- *python-tests", confirmation)
        gate = workflow.split("\n  ci-gate:\n")[1].split("\n  codeql:\n")[0]
        self.assertIn('"$RUNNER_TEMP/ci-evidence.py" gate', gate)
        self.assertNotIn(" -B .github/actions/ci-evidence.py", gate)
        self.assertIn("needs.confirmation.outputs.reports", gate)
