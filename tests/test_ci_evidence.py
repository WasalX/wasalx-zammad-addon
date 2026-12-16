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
        with (
            patch.dict(record["legs"]["node"], reused=["a"]),
            self.assertRaises(ValueError),
        ):
            verify(record, record["context"], {"node": {"a"}})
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

    def test_codeql_caller_timing(self):
        import json
        from datetime import date

        jobs = json.loads(Path(".github/ci-timings.json").read_bytes())["jobs"]
        self.assertIn("codeql", jobs)
        clock = Mock()
        clock.now.return_value.date.return_value = max(
            date.fromisoformat(row["measured_at"]) for row in jobs.values()
        )
        with patch.dict(api["validate_limits"].__globals__, datetime=clock):
            api["validate_limits"](api["workflow_limits"]())

    def test_optional_local_call_timing(self):
        import json
        import subprocess
        from contextlib import chdir
        from datetime import date

        caller = ".github/workflows/ci.yml"
        target = ".github/workflows/scan.yml"
        with TemporaryDirectory() as temp, chdir(temp):
            subprocess.run(["git", "init", "-q"], check=True)
            Path(caller).parent.mkdir(parents=True)
            Path(caller).write_text(
                f"jobs:\n  scan:\n    uses: ./{target}\n"
                "  remote:\n    uses: org/repo/.github/workflows/scan.yml@main\n"
            )
            Path(target).write_text(
                "jobs:\n  analyze:\n    runs-on: ubuntu-latest\n    timeout-minutes: 4\n"
            )
            subprocess.run(["git", "add", caller, target], check=True)
            limits = api["workflow_limits"]()

        today = date(2026, 12, 15)
        sample = {"measured_at": str(today), "p95_minutes": 2.5}
        required = {"analyze": {**sample, "workflow": target}}

        def validate(jobs):
            data = {"workflow": caller, "measured_at": str(today), "jobs": jobs}
            clock = Mock()
            clock.now.return_value.date.return_value = today
            with (
                patch.dict(api["validate_limits"].__globals__, datetime=clock),
                patch.object(
                    Path, "read_bytes", return_value=json.dumps(data).encode()
                ),
            ):
                api["validate_limits"](limits)

        validate(required)
        validate({**required, "scan": sample})
        for jobs in [
            {"scan": sample},
            {**required, "unknown": sample},
            {**required, "remote": sample},
            {**required, "scan": None},
            {**required, "scan": {**sample, "workflow": target}},
            {**required, "scan": {**sample, "p95_minutes": 1}},
            {**required, "scan": {**sample, "measured_at": "2025-01-01"}},
        ]:
            with self.subTest(jobs=jobs), self.assertRaises(ValueError):
                validate(jobs)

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

    def test_reference_gap_ledger_requires_owner_and_unexpired_due(self):
        import contextlib
        import io
        import json

        policy = json.loads(Path(api["BUDGETS"]).read_text())
        for name, cohort in policy["cohorts"].items():
            with self.subTest(cohort=name):
                refs = [g for g in cohort["gaps"] if g["code"] == "reference_gap"]
                self.assertEqual(len(refs), 1)
                self.assertTrue(refs[0]["owner"].strip())
                self.assertIs(refs[0]["open"], True)
                api["date"].fromisoformat(refs[0]["due"])

        context = ["repo", "sha", "ref", "13", "1", "tree", "base", "head"]
        legs = {"ruby": {self.path}}
        test = self.path + "::test"
        record = dict(
            context=context,
            legs={"ruby": dict(ids=[test], results=[[test, "passed"]])},
            wall={self.path: 10},
            python={"tests/test_a.py": 1},
        )
        cohort = policy["cohorts"]["full"]
        profile = dict(cohort["profile"], toolchain="new-toolchain")
        cohort["profile"] = profile
        cohort["history"] = [
            dict(
                run_id="1",
                date="2026-10-01",
                attempt=1,
                source="main",
                success=True,
                cached=False,
                profile=dict(profile, toolchain="old-toolchain"),
                files={self.path: 10, "tests/test_a.py": 1},
            ),
            dict(
                run_id="2",
                date="2026-12-14",
                attempt=1,
                source="main",
                success=True,
                cached=False,
                profile=profile.copy(),
                files={self.path: 10, "tests/test_a.py": 1},
            ),
            dict(
                run_id="3",
                date="2026-12-15",
                attempt=1,
                source="main",
                success=True,
                cached=False,
                profile=profile.copy(),
                files={self.path: 10, "tests/test_a.py": 1},
            ),
        ]
        cohort["healthy_run"] = "999"
        cohort["previous_run"] = "3"

        def read(*args):
            if args[0] == "show":
                return json.dumps(policy)
            if args[0] == "ls-tree":
                return "new-toolchain"
            if args[0] == "ls-files":
                return "tests/test_a.py"
            return self.path

        clock = Mock()
        clock.now.return_value.date.return_value = self.today
        report = api["cost_report"]
        with (
            patch.dict(report.__globals__, git=read, datetime=clock),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            self.assertEqual(report([record], context, legs, "full", False), 0)
            for gap in cohort["gaps"]:
                if gap["code"] == "reference_gap":
                    gap["due"] = "2026-12-14"
            self.assertEqual(report([record], context, legs, "full", False), 1)
            cohort["gaps"] = [g for g in cohort["gaps"] if g["code"] != "reference_gap"]
            self.assertEqual(report([record], context, legs, "full", False), 1)
            cohort["healthy_run"] = "1"
            self.assertEqual(report([record], context, legs, "full", False), 0)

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


class Monitoring(unittest.TestCase):
    def setUp(self):
        import json
        from datetime import datetime

        self.routes = json.loads(Path(".github/ci-evidence/routes.json").read_text())
        self.assertEqual(
            self.routes["required"],
            [
                "ci.pr_feedback",
                "ci.job_wait",
                "ci.job_setup",
                "ci.tier3_wall_clock",
                "ci.job_limits",
                "ci.shard_skew",
                "ci.low_reduction_ratio",
            ],
        )
        self.assertEqual(
            list(self.routes["rules"]),
            [*self.routes["required"], "ci.drift"],
        )
        self.assertEqual(set(self.routes["rules"].values()), {"synthetic:Delivery"})
        self.assertEqual(self.routes["healthy_llm_turns"], 0)
        self.assertEqual(self.routes["review"]["window_days"], 30)
        self.now = datetime.fromisoformat("2026-12-15T12:00:00+00:00")
        self.rows = [
            dict(id=name, status="PASS", complete=True, evidence="", metrics={})
            for name in self.routes["required"]
        ]
        self.feedback = self.rows[0]["metrics"]
        self.feedback.update(
            p50_seconds=59.999,
            p95_seconds=120,
            sample_count=30,
            expected_count=30,
            p50_breach=False,
            p95_breach=False,
        )
        self.report = dict(
            schema_version=1,
            repo=self.routes["repo"],
            generated_at="2026-12-15T12:00:00Z",
            complete=True,
            findings=self.rows,
        )
        self.state = {}
        self.sent = []
        self.failed = set()

    def evaluate(self, code=0, heartbeat=True, raw=None):
        import json

        def sink(route, event):
            if route in self.failed:
                return False
            self.sent.append((route, event))
            return True

        return api["monitor"](
            self.routes,
            raw if raw is not None else json.dumps(self.report),
            code,
            self.now,
            heartbeat,
            self.state,
            sink,
        )

    def test_boundaries_recovery_and_recurrence(self):
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(self.sent, [])
        self.feedback.update(p50_seconds=60, p50_breach=True)
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(self.sent, [("synthetic:Delivery", ("ci.pr_feedback", "p50"))])
        self.evaluate()
        self.assertEqual(len(self.sent), 1)
        self.feedback.update(p95_seconds=120.001, p95_breach=True)
        self.evaluate()
        self.assertEqual(self.sent[-1][1], ("ci.pr_feedback", "p95"))
        self.feedback.update(p50_seconds=59.999, p50_breach=False)
        self.report["complete"] = False
        self.rows[1].update(complete=False, status="UNREAD")
        self.assertEqual(self.evaluate(2), 2)
        self.feedback.update(p50_seconds=60, p50_breach=True)
        self.evaluate(2)
        self.assertEqual([e[1][1] for e in self.sent].count("p50"), 1)
        self.rows[1].update(complete=True, status="DECLARED")
        self.report["complete"] = True
        self.feedback.update(p50_seconds=59.999, p50_breach=False)
        self.evaluate()
        self.assertIn("ci.job_wait", self.state["declared"])
        self.feedback.update(p50_seconds=60, p50_breach=True)
        self.evaluate()
        self.assertEqual([e[1][1] for e in self.sent].count("p50"), 2)

    def test_report_faults_and_exit(self):
        for raw in ("", "{", "[]", "{}{}", b"\xff"):
            self.assertEqual(self.evaluate(raw=raw), 2)
        self.assertEqual(self.evaluate(1), 2)
        self.assertEqual(self.evaluate(heartbeat=False), 2)
        self.assertTrue(any(r == "synthetic:alternate" for r, _ in self.sent))
        self.report["generated_at"] = "2026-12-14T12:00:00Z"
        self.assertEqual(self.evaluate(), 0)
        for change in (
            dict(schema_version=True),
            dict(repo="other"),
            dict(generated_at="2026-12-14T11:59:59Z"),
            dict(findings=self.rows[:-1]),
            dict(findings=self.rows[:-1] + self.rows[:1]),
        ):
            with patch.dict(self.report, change):
                self.assertEqual(self.evaluate(), 2)
        for change in (
            dict(p50_breach=True),
            dict(sample_count=29),
            dict(p95_seconds=None),
            dict(p50_seconds=True),
        ):
            with patch.dict(self.feedback, change):
                self.assertEqual(self.evaluate(), 2)
        self.rows.append(dict(self.rows[-1], id="other.check", status="FAIL"))
        self.assertEqual(self.evaluate(1), 1)
        self.assertEqual(self.sent[-1][1], ("other.check", "FAIL"))
        self.assertEqual(self.evaluate(), 2)

    def test_incomplete_keeps_known_breaches_and_failed_delivery(self):
        self.feedback.update(
            p50_seconds=None, p50_breach=None, p95_seconds=121, p95_breach=True
        )
        self.rows[0].update(complete=False, status="WARN")
        self.report["complete"] = False
        self.failed.add("synthetic:Delivery")
        self.assertEqual(self.evaluate(2), 2)
        self.assertIn(("ci.pr_feedback", "p95"), self.state["unsent"])
        self.assertIn(("synthetic:alternate", ("monitor", "delivery")), self.sent)
        self.failed.clear()
        self.evaluate(2)
        self.assertFalse(self.state["unsent"])
        self.assertIn(("synthetic:Delivery", ("ci.pr_feedback", "p95")), self.sent)

    def test_changed_warn_and_fault_delivery(self):
        self.rows[2]["status"] = "WARN"
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(self.sent[-1][1], ("ci.job_setup", "WARN"))
        self.rows[2]["status"] = "FAIL"
        self.assertEqual(self.evaluate(1), 1)
        self.assertEqual(self.sent[-1][1], ("ci.job_setup", "FAIL"))
        self.failed.add("synthetic:alternate")
        self.assertEqual(self.evaluate(1, heartbeat=False), 2)
        self.assertIn(("monitor", "heartbeat"), self.state["unsent"])
        self.failed.clear()
        self.assertEqual(self.evaluate(1), 1)
        self.assertFalse(self.state["unsent"])

    def test_short_shards(self):
        self.rows[5]["metrics"]["shard_seconds"] = [1, 3]
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(self.sent, [])
        self.rows[5]["metrics"]["shard_seconds"] = [1, 3.001]
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(self.sent[-1][1], ("ci.shard_skew", "rebalance"))

    def test_drift_route_delivers_deduplicates_and_recovers(self):
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(self.sent, [])
        drift_row = dict(
            id="ci.drift",
            status="WARN",
            complete=True,
            evidence="cumulative drift",
            metrics={"conditions": ["shared_runner"]},
        )
        self.rows.append(drift_row)
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(
            self.sent, [("synthetic:Delivery", ("ci.drift", "shared_runner"))]
        )
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(len(self.sent), 1)
        # Adding critical_path while shared_runner persists produces a new delivery.
        drift_row["metrics"] = {"conditions": ["shared_runner", "critical_path"]}
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(
            self.sent[-1], ("synthetic:Delivery", ("ci.drift", "critical_path"))
        )
        self.assertEqual(len(self.sent), 2)
        # Standard 7-rule report omitting ci.drift preserves active drift conditions.
        self.rows.pop()
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(len(self.sent), 2)
        self.assertIn(("ci.drift", "shared_runner"), self.state["active"])
        self.assertIn(("ci.drift", "critical_path"), self.state["active"])
        # Re-appearing with identical conditions does not spuriously re-alert.
        self.rows.append(drift_row)
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(len(self.sent), 2)
        # Resolving only critical_path clears critical_path while keeping shared_runner.
        drift_row["metrics"] = {"conditions": ["shared_runner"]}
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(self.state["active"], [("ci.drift", "shared_runner")])
        drift_row["metrics"] = {"conditions": ["shared_runner", "critical_path"]}
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(
            self.sent[-1], ("synthetic:Delivery", ("ci.drift", "critical_path"))
        )
        self.assertEqual(len(self.sent), 3)
        # Explicit PASS recovers all drift conditions; recurrence re-alerts.
        drift_row["status"] = "PASS"
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(self.state["active"], [])
        drift_row["status"] = "WARN"
        drift_row["metrics"] = {}
        self.assertEqual(self.evaluate(), 0)
        self.assertEqual(self.sent[-1], ("synthetic:Delivery", ("ci.drift", "WARN")))
        drift_row["metrics"] = {"conditions": ["critical_path", "shared_runner"]}
        self.assertEqual(self.evaluate(), 0)
        drift_row["complete"] = False
        self.assertEqual(self.evaluate(), 2)
        drift_row.update(complete=True, status="FAIL")
        self.assertEqual(self.evaluate(1), 1)
        self.assertEqual(self.sent[-1], ("synthetic:Delivery", ("ci.drift", "FAIL")))
        # Malformed drift conditions fail closed as monitor/invalid.
        drift_row.update(status="WARN", metrics={"conditions": "not-a-list"})
        self.assertEqual(self.evaluate(), 2)
        self.assertEqual(self.sent[-1], ("synthetic:alternate", ("monitor", "invalid")))

    def test_sink_non_os_exception_and_malformed_state_map_to_exit_two(self):
        import json

        self.feedback.update(p50_seconds=60, p50_breach=True)
        raised = []

        def flaky_sink(route, event):
            if route == "synthetic:Delivery":
                raise RuntimeError("delivery boom")
            raised.append((route, event))
            return True

        self.assertEqual(
            api["monitor"](
                self.routes,
                json.dumps(self.report),
                0,
                self.now,
                True,
                self.state,
                flaky_sink,
            ),
            2,
        )
        self.assertIn(("ci.pr_feedback", "p50"), self.state["unsent"])
        self.assertIn(("ci.pr_feedback", "p50"), self.state["active"])
        self.assertIn(("synthetic:alternate", ("monitor", "delivery")), raised)

        def double_crash_sink(route, event):
            raise ValueError("all sinks down")

        state_both = {}
        self.assertEqual(
            api["monitor"](
                self.routes,
                json.dumps(self.report),
                0,
                self.now,
                True,
                state_both,
                double_crash_sink,
            ),
            2,
        )
        self.assertIn(("ci.pr_feedback", "p50"), state_both["unsent"])
        self.assertIn(("monitor", "delivery"), state_both["unsent"])

        for bad_state in (
            {"repo": self.routes["repo"], "active": "not-a-list"},
            {"repo": self.routes["repo"], "unsent": [["only-one"]]},
            {"repo": self.routes["repo"], "active": [[1, 2]]},
            {"repo": self.routes["repo"], "declared": "not-a-list"},
        ):
            with self.subTest(bad_state=bad_state):
                sent = []
                state = copy.deepcopy(bad_state)
                code = api["monitor"](
                    self.routes,
                    json.dumps(self.report),
                    0,
                    self.now,
                    True,
                    state,
                    lambda route, event: sent.append((route, event)) or True,
                )
                self.assertEqual(code, 2)
                self.assertIn(("synthetic:Delivery", ("ci.pr_feedback", "p50")), sent)
                self.assertIn(("synthetic:alternate", ("monitor", "state")), sent)
                self.assertIn(("ci.pr_feedback", "p50"), state["active"])
                self.assertIn(("monitor", "state"), state["active"])

    def test_malformed_state_salvages_same_repo_and_leaves_foreign_intact(self):
        import contextlib
        import io
        import json
        import os
        import subprocess
        import sys

        fixed_now = "2026-12-15T12:00:00Z"
        self.report["generated_at"] = fixed_now
        healthy_payload = json.dumps(self.report).encode()
        breach_report = copy.deepcopy(self.report)
        breach_report["findings"][0]["metrics"].update(p50_seconds=60, p50_breach=True)
        breach_payload = json.dumps(breach_report).encode()

        # (a) Malformed active + valid unsent retries/preserves pending warning on disk.
        with TemporaryDirectory() as temp:
            salvage_path = Path(temp) / "salvage-state.json"
            salvage_path.write_text(
                json.dumps(
                    dict(
                        repo=self.routes["repo"],
                        active="not-a-list",
                        unsent=[["ci.drift", "WARN"]],
                    )
                )
            )
            first_sent = []
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = api["synthetic_monitor"](
                    args=["--now", fixed_now, "0", str(salvage_path)],
                    raw=healthy_payload,
                    heartbeat=True,
                    send=lambda route, event: (
                        False
                        if route == "synthetic:Delivery"
                        else first_sent.append((route, event)) or True
                    ),
                )
            self.assertEqual(rc, 2)
            self.assertEqual(
                json.loads(salvage_path.read_text())["unsent"], [["ci.drift", "WARN"]]
            )
            self.assertIn(("synthetic:alternate", ("monitor", "state")), first_sent)

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = api["synthetic_monitor"](
                    args=["--now", fixed_now, "0", str(salvage_path)],
                    raw=healthy_payload,
                    heartbeat=True,
                )
            self.assertEqual(rc, 0)
            delivered = {
                (d["route"], d["id"], d["condition"])
                for d in json.loads(buf.getvalue())["deliveries"]
            }
            self.assertEqual(delivered, {("synthetic:Delivery", "ci.drift", "WARN")})
            self.assertEqual(json.loads(salvage_path.read_text())["unsent"], [])

            # (b) One malformed entry inside unsent/active preserves valid siblings.
            sibling_state = {
                "repo": self.routes["repo"],
                "active": [[1, 2], ["ci.pr_feedback", "p50"]],
                "unsent": [["only-one"], ["ci.drift", "WARN"]],
            }
            sibling_sent = []
            self.assertEqual(
                api["monitor"](
                    self.routes,
                    breach_payload,
                    0,
                    self.now,
                    True,
                    sibling_state,
                    lambda route, event: sibling_sent.append((route, event)) or True,
                ),
                2,
            )
            self.assertIn(("synthetic:Delivery", ("ci.drift", "WARN")), sibling_sent)
            self.assertIn(("synthetic:alternate", ("monitor", "state")), sibling_sent)
            self.assertNotIn(
                ("synthetic:Delivery", ("ci.pr_feedback", "p50")), sibling_sent
            )
            self.assertIn(("ci.pr_feedback", "p50"), sibling_state["active"])
            self.assertEqual(sibling_state["unsent"], [])

            # (c) Foreign-repo state stays intact in memory and byte-identical on disk.
            foreign_original = {
                "repo": "other/repo",
                "active": [["other.rule", "WARN"]],
                "unsent": [["other.rule", "WARN"]],
            }
            foreign_state = copy.deepcopy(foreign_original)
            foreign_sent = []
            self.assertEqual(
                api["monitor"](
                    self.routes,
                    breach_payload,
                    0,
                    self.now,
                    True,
                    foreign_state,
                    lambda route, event: foreign_sent.append((route, event)) or True,
                ),
                2,
            )
            self.assertEqual(foreign_state, foreign_original)
            self.assertIn(
                ("synthetic:Delivery", ("ci.pr_feedback", "p50")), foreign_sent
            )
            self.assertIn(("synthetic:alternate", ("monitor", "state")), foreign_sent)
            self.assertNotIn(
                ("synthetic:Delivery", ("other.rule", "WARN")), foreign_sent
            )

            foreign_bytes = (
                b'{\n  "repo": "other/repo",\n  "unsent": [["ci.drift", "WARN"]]\n}\n'
            )
            foreign_path = Path(temp) / "foreign-state.json"
            foreign_path.write_bytes(foreign_bytes)
            proc = subprocess.run(
                [
                    sys.executable,
                    "-I",
                    "-B",
                    ".github/actions/ci-evidence.py",
                    "monitor",
                    "--now",
                    fixed_now,
                    "0",
                    str(foreign_path),
                ],
                input=breach_payload,
                capture_output=True,
                env=dict(os.environ, MONITOR_HEARTBEAT="ok"),
                timeout=10,
            )
            self.assertEqual(proc.returncode, 2, proc.stderr.decode())
            out = json.loads(proc.stdout.decode())
            self.assertEqual(out["exit"], 2)
            delivered = {
                (d["route"], d["id"], d["condition"]) for d in out["deliveries"]
            }
            self.assertIn(("synthetic:Delivery", "ci.pr_feedback", "p50"), delivered)
            self.assertIn(("synthetic:alternate", "monitor", "state"), delivered)
            self.assertNotIn(("synthetic:Delivery", "ci.drift", "WARN"), delivered)
            self.assertEqual(foreign_path.read_bytes(), foreign_bytes)

    def test_invalid_exit_with_empty_state_preserves_valid_report_breaches(self):
        import json
        import os
        import subprocess
        import sys

        self.feedback.update(p50_seconds=60, p50_breach=True)
        fixed_now = "2026-12-15T12:00:00Z"
        self.report["generated_at"] = fixed_now
        payload = json.dumps(self.report).encode()

        # Empty state + failing sink retains both the fresh p50 breach and monitor/invalid.
        empty_fail = {}
        self.assertEqual(
            api["monitor"](
                self.routes,
                payload,
                "not-an-int",
                self.now,
                True,
                empty_fail,
                lambda route, event: False,
            ),
            2,
        )
        self.assertIn(("ci.pr_feedback", "p50"), empty_fail["unsent"])
        self.assertIn(("monitor", "invalid"), empty_fail["unsent"])
        self.assertIn(("monitor", "delivery"), empty_fail["unsent"])

        # Empty state + inconsistent integer exit also retains valid report breach.
        inconsistent_state = {}
        inconsistent_sent = []
        self.assertEqual(
            api["monitor"](
                self.routes,
                payload,
                1,
                self.now,
                True,
                inconsistent_state,
                lambda route, event: inconsistent_sent.append((route, event)) or True,
            ),
            2,
        )
        self.assertIn(
            ("synthetic:Delivery", ("ci.pr_feedback", "p50")), inconsistent_sent
        )
        self.assertIn(
            ("synthetic:alternate", ("monitor", "invalid")), inconsistent_sent
        )

        # CLI with empty state (no file) + non-integer EXIT delivers and persists both.
        with TemporaryDirectory() as temp:
            empty_path = Path(temp) / "empty-state.json"
            proc = subprocess.run(
                [
                    sys.executable,
                    "-I",
                    "-B",
                    ".github/actions/ci-evidence.py",
                    "monitor",
                    "--now",
                    fixed_now,
                    "not-an-int",
                    str(empty_path),
                ],
                input=payload,
                capture_output=True,
                env=dict(os.environ, MONITOR_HEARTBEAT="ok"),
                timeout=10,
            )
            self.assertEqual(proc.returncode, 2, proc.stderr.decode())
            out = json.loads(proc.stdout.decode())
            self.assertEqual(out["exit"], 2)
            delivered = {
                (d["route"], d["id"], d["condition"]) for d in out["deliveries"]
            }
            self.assertIn(("synthetic:Delivery", "ci.pr_feedback", "p50"), delivered)
            self.assertIn(("synthetic:alternate", "monitor", "invalid"), delivered)
            saved_empty = json.loads(empty_path.read_text())
            self.assertIn(["ci.pr_feedback", "p50"], saved_empty["active"])
            self.assertIn(["monitor", "invalid"], saved_empty["active"])

    def test_synthetic_monitor_temp_directory_exits_two_with_state_fault(self):
        import json
        import os
        import subprocess
        import sys

        self.feedback.update(p50_seconds=60, p50_breach=True)
        fixed_now = "2026-12-15T12:00:00Z"
        self.report["generated_at"] = fixed_now
        payload = json.dumps(self.report).encode()
        with TemporaryDirectory() as temp:
            dir_state = Path(temp) / "dir-state.json"
            dir_tmp = dir_state.with_suffix(".json.tmp")
            dir_tmp.mkdir()
            proc = subprocess.run(
                [
                    sys.executable,
                    "-I",
                    "-B",
                    ".github/actions/ci-evidence.py",
                    "monitor",
                    "--now",
                    fixed_now,
                    "0",
                    str(dir_state),
                ],
                input=payload,
                capture_output=True,
                env=dict(os.environ, MONITOR_HEARTBEAT="ok"),
                timeout=10,
            )
            self.assertEqual(proc.returncode, 2, proc.stderr.decode())
            out = json.loads(proc.stdout.decode())
            self.assertEqual(out["exit"], 2)
            delivered = {
                (d["route"], d["id"], d["condition"]) for d in out["deliveries"]
            }
            self.assertIn(("synthetic:Delivery", "ci.pr_feedback", "p50"), delivered)
            self.assertIn(("synthetic:alternate", "monitor", "state"), delivered)
            self.assertTrue(dir_tmp.is_dir())

    def test_synthetic_monitor_cli_faults_exit_two(self):
        import contextlib
        import io
        import json

        self.feedback.update(p50_seconds=60, p50_breach=True)
        fixed_now = "2026-12-15T12:00:00Z"
        self.report["generated_at"] = fixed_now
        payload = json.dumps(self.report).encode()
        with TemporaryDirectory() as temp:
            state_path = Path(temp) / "state.json"
            for corrupt in (b"{", b"[]", b"\xff"):
                with self.subTest(corrupt=corrupt):
                    state_path.write_bytes(corrupt)
                    buf = io.StringIO()
                    with contextlib.redirect_stdout(buf):
                        rc = api["synthetic_monitor"](
                            args=["--now", fixed_now, "0", str(state_path)],
                            raw=payload,
                            heartbeat=True,
                        )
                    self.assertEqual(rc, 2)
                    out = json.loads(buf.getvalue())
                    self.assertEqual(out["exit"], 2)
                    delivered = {
                        (d["route"], d["id"], d["condition"]) for d in out["deliveries"]
                    }
                    self.assertIn(
                        ("synthetic:Delivery", "ci.pr_feedback", "p50"), delivered
                    )
                    self.assertIn(
                        ("synthetic:alternate", "monitor", "state"), delivered
                    )
                    saved = json.loads(state_path.read_text())
                    self.assertIn(["ci.pr_feedback", "p50"], saved["active"])

            # Non-OS sink exception maps to exit 2 and retains unsent delivery.
            buf = io.StringIO()
            sink_state = Path(temp) / "sink-state.json"

            def crash_sink(route, event):
                raise RuntimeError("non-os sink error")

            with contextlib.redirect_stdout(buf):
                code = api["synthetic_monitor"](
                    args=["0", str(sink_state)],
                    raw=payload,
                    now=self.now,
                    heartbeat=True,
                    send=crash_sink,
                )
            self.assertEqual(code, 2)
            saved = json.loads(sink_state.read_text())
            self.assertIn(["ci.pr_feedback", "p50"], saved["unsent"])
            self.assertIn(["ci.pr_feedback", "p50"], saved["active"])

            # Invalid --now value fails closed with exit 2.
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                code = api["synthetic_monitor"](
                    args=["--now", "not-a-timestamp", "0", str(sink_state)],
                    raw=payload,
                    heartbeat=True,
                )
            self.assertEqual(code, 2)
            self.assertEqual(json.loads(buf.getvalue())["exit"], 2)


class Optimization(unittest.TestCase):
    def test_split_and_rename_debt(self):
        fixed = {"old": 10, "control": 2}
        previous = {"renamed": 6, "split": 6, "control": 2}
        current = {"renamed": 7, "split": 7, "control": 2}
        policy = dict(
            absolute_seconds=2,
            relative_percent=20,
            lineage={"old": ["renamed", "split"]},
        )
        compare = api["drift"]
        legs = {"node": set(current)}

        def check(wall):
            return compare(policy, fixed, previous, [wall], legs, {"control"})

        self.assertFalse(check(previous)["alerts"])
        result = check(current)
        for key in ("file:old", "suite:node", "critical_path"):
            self.assertIn(key, result["alerts"])
            self.assertEqual(result["costs"][key]["fixed"]["seconds"], 4)
            self.assertEqual(result["costs"][key]["previous"]["seconds"], 2)
        self.assertEqual(fixed, {"old": 10, "control": 2})
        shared = check(dict(current, control=3))
        self.assertEqual(
            shared["alerts"],
            ["critical_path", "file:old", "suite:node", "shared_runner"],
        )
        control_only = compare(
            policy,
            {"old": 10, "control": 2},
            {"old": 10, "control": 2},
            [{"old": 10, "control": 3}],
            {"node": {"old", "control"}},
            {"control"},
        )
        self.assertEqual(control_only["alerts"], ["shared_runner"])
        policy["relative_percent"] = 40
        self.assertFalse(check(current)["alerts"])
        policy["lineage"] = {}
        policy["relative_percent"] = 20
        self.assertIn("critical_path", check(current)["alerts"])

    def test_store_receipt_and_clean_fallback(self):
        with TemporaryDirectory() as temp:
            root = Path(temp) / "store"
            calls = []
            alerts = []

            def install(hit):
                calls.append(hit)
                if not hit:
                    self.assertFalse(root.exists())
                    root.mkdir()
                    (root / "data").write_text("clean")
                return "different" if hit and mismatch else "installed"

            def restore(key, sample=False):
                return api["install_store"](
                    root, "key", key, install, alerts.append, sample
                )

            mismatch = False
            self.assertEqual(restore(""), "miss")
            self.assertEqual(restore("key"), "verified")
            self.assertEqual(calls, [False, True])
            self.assertFalse(alerts)
            (root / "data").write_text("corrupt")
            self.assertEqual(restore("key"), "discarded")
            self.assertEqual(calls, [False, True, False])
            self.assertEqual(restore("other"), "discarded")
            self.assertEqual(len(alerts), 2)
            self.assertEqual(restore("key", True), "sampled")
            self.assertEqual(calls[-2:], [True, False])
            self.assertEqual(len(alerts), 2)

            mismatch = True
            self.assertEqual(restore("key", True), "discarded")
            self.assertEqual(alerts[-1], "sample_mismatch")
            (root / ".receipt").write_text("{")
            self.assertEqual(restore("key"), "discarded")
            self.assertEqual(alerts[-1], "restore_mismatch")

    def test_protected_reference_and_nested_timers(self):
        policy = dict(
            healthy_run="1",
            previous_run="2",
            absolute_seconds=1,
            relative_percent=10,
            minimum_history=2,
        )
        legs = {"package": {"parent"}, "contracts": {"child"}}
        rows = [dict(run_id=str(i), files={"parent": 10, "child": 2}) for i in (1, 2)]
        report = api["drift_report"]
        walls = [{"parent": 14, "child": 5}]
        result = report(policy, rows, walls, legs, {"parent", "child"})
        self.assertEqual(result["costs"]["critical_path"]["fixed"]["seconds"], 4)
        self.assertEqual(
            result["costs"]["critical_path"]["rolling_fixed"]["seconds"], 2
        )
        self.assertEqual(
            report(policy, rows[1:], walls, legs, set())["alerts"], ["reference_gap"]
        )

    def test_fixed_reference_exempt_from_history_window_and_toolchain(self):
        today = api["date"](2026, 12, 15)
        profile = dict(
            suite="ci",
            environment="ubuntu-24.04",
            runner="github-hosted-x64",
            toolchain="new-lockfile",
            workload="full",
            cache="uncached",
            parallelism=1,
        )
        fixed_row = dict(
            run_id="1",
            date="2026-10-01",
            attempt=1,
            source="main",
            success=True,
            cached=False,
            profile=dict(profile, toolchain="old-lockfile"),
            files={"parent": 10, "child": 2},
        )
        recent_rows = [
            dict(
                run_id="2",
                date="2026-12-14",
                attempt=1,
                source="main",
                success=True,
                cached=False,
                profile=profile.copy(),
                files={"parent": 11, "child": 2},
            ),
            dict(
                run_id="3",
                date="2026-12-15",
                attempt=1,
                source="main",
                success=True,
                cached=False,
                profile=profile.copy(),
                files={"parent": 12, "child": 2},
            ),
        ]
        cohort = dict(
            healthy_run="1",
            previous_run="3",
            profile=profile.copy(),
            absolute_seconds=1,
            relative_percent=10,
            minimum_history=2,
            history=[fixed_row, *recent_rows],
        )
        rows = api["comparable_history"](cohort, profile, "4", today)
        self.assertEqual([r["run_id"] for r in rows], ["2", "3"])

        legs = {"package": {"parent"}, "contracts": {"child"}}
        walls = [{"parent": 14, "child": 2}]
        result = api["drift_report"](
            cohort, rows, walls, legs, {"parent"}, profile=profile, today=today
        )
        self.assertNotIn("reference_gap", result["alerts"])
        self.assertIn("critical_path", result["alerts"])
        self.assertEqual(result["costs"]["critical_path"]["fixed"]["seconds"], 4)
        self.assertEqual(result["costs"]["critical_path"]["previous"]["seconds"], 2)

        for key in (
            "suite",
            "environment",
            "runner",
            "workload",
            "cache",
            "parallelism",
        ):
            with (
                self.subTest(key=key),
                patch.dict(fixed_row["profile"], {key: "other"}),
            ):
                gap = api["drift_report"](
                    cohort, rows, walls, legs, {"parent"}, profile=profile, today=today
                )
                self.assertEqual(gap["alerts"], ["reference_gap"])

        with patch.dict(fixed_row, cached=True), self.assertRaises(ValueError):
            api["drift_report"](
                cohort, rows, walls, legs, {"parent"}, profile=profile, today=today
            )

        with patch.dict(recent_rows[1]["profile"], toolchain="old-lockfile"):
            stale = api["comparable_history"](cohort, profile, "4", today)
            gap = api["drift_report"](
                cohort, stale, walls, legs, {"parent"}, profile=profile, today=today
            )
            self.assertEqual(gap["alerts"], ["reference_gap"])
