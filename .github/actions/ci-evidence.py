# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX
"""Collect runner events in checks. Reconcile the raw records again in ci-gate."""

import base64
import hashlib
import shutil
from collections import Counter
from datetime import date, datetime, timezone
from decimal import Decimal
from statistics import median
import time
import json
import math
import os
from pathlib import Path
import re
import runpy
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
import zlib

COMPONENTS = Path("tests/zammad-sidebar-component")
# This completed platform job fetched the add-on revision in its zammad-addon.json.
PLATFORM = {
    "id": 152279434140,
    "head_branch": "main",
    "head_sha": "2935db73d5cd7e5262c4cbc8bcc75afe950b1a3e",
    "name": "zammad-compatibility / Zammad compatibility (native)",
    "run_id": 49467476243,
    "run_attempt": 1,
}
PIN = "e644fbcfb5f84613fd8d33a8cb2cb054e4aad95f"


def platform_receipt(job):
    if (
        not isinstance(job, dict)
        or not {**PLATFORM, "status": "completed", "conclusion": "success"}.items()
        <= job.items()
        or [
            step["conclusion"]
            for step in job["steps"]
            if step["name"] == "Run the Zammad compatibility part"
        ]
        != ["success"]
    ):
        raise ValueError("Missing or unsuccessful platform native receipt")


def reconcile(ids, results):
    if (
        not ids
        or len(set(ids)) != len(ids)
        or Counter(map(tuple, results)) != Counter((name, "passed") for name in ids)
    ):
        raise ValueError("Expected exactly one passing result per discovered test")


def verify(record, context, plan):
    if record["context"] != context or record["legs"].keys() != plan.keys():
        raise ValueError("Wrong execution context or missing/unexpected leg")
    for leg, files in plan.items():
        report = record["legs"][leg]
        if set(report) != {"ids", "results"}:
            raise ValueError("Only native per-ID results are supported")
        if {name.split("::", 1)[0] for name in report["ids"]} != files:
            raise ValueError(f"{leg}: discovered files differ from plan")
        reconcile(report["ids"], report["results"])
        print(f"{leg}: {len(report['ids'])} verified")


def check_source(source):
    if re.search(
        r"\b(?:test|it|describe|suite)\s*\.\s*(?:only|skip|todo)\b|\bonly\s*:\s*true\b|\b(?:fit|fdescribe)\s*\(",
        source,
    ):
        raise ValueError("Focused or disabled test")


# These suites exercise repository contents and subprocesses as their contract.
# New Node test files are isolated by default.
REPOSITORY_TESTS = {
    "tests/ci-critical-review.test.ts",
    "tests/ci-pr-opener.test.ts",
    "tests/ci-test-ownership.test.ts",
    "tests/pr-size.test.mjs",
    "tests/zammad-package.test.ts",
}
# The standalone TLS script is owned by the protected base selector.
TLS_SCRIPT = "tests/zammad-redis-tls.test.rb"


def ruby_unit(file):
    if file.endswith("-test.rb"):
        return True
    if file.endswith(("-contract.rb", "-native.rb")) or file == TLS_SCRIPT:
        return False
    raise ValueError(f"{file}: unclassified Ruby test")


WAIT = re.compile(
    r"\b(?:setTimeout|waitForTimeout)\b|\b(?:sleep|usleep|nanosleep)\s*\(|\bsleep\s+[$\w.]|\bAtomics\.wait\("
)
UNIT = re.compile(
    r"""['"](?:node:)?(?:fs|module|process|http[s2]?|net|tls|dns|dgram|timers|worker_threads|child_process|sqlite|pg|mysql2|playwright|puppeteer|undici|@playwright/test)(?:/|['"])"""
    r"|\b(?:fetch|Date\.now|performance\.now|process\.(?:hrtime|getBuiltinModule)|XMLHttpRequest|WebSocket|createServer|indexedDB\.open)\s*\("
    r"|\bnew Date\s*\(\s*\)"
    r"|\bvi\.(?:useRealTimers|getRealSystemTime)\s*\("
)


def check_fixture(file, source, unit):
    # A bounded condition poll yields between observations, never as proof of readiness.
    if file.endswith("-native.rb"):
        source = re.sub(
            r"(Timeout\.timeout\(\d+\) do\s+loop do\s+[^\n]+\n\s+break if [^\n]+\n\s+)sleep 0\.\d+(?=\s+end\s+end)",
            r"\1",
            source,
        )
    if WAIT.search(source):
        raise ValueError(f"{file}: fixed wait")
    if file.endswith(".rb") and unit:
        if re.search(
            r"`|\b(?:Time\.now|DateTime\.now|Date\.today|(?:YAML|JSON)\.load_file|FileUtils|Tempfile|Open3|Socket\.|(?:open|fork|system|spawn|exec)\b|File\.|IO\.|Dir\.|Process\.|TCPSocket|TCPServer|Net::HTTP|SQLite3|Selenium|Playwright|PG\.)",
            source,
        ):
            raise ValueError(f"{file}: unit isolation")
        return
    if unit and UNIT.search(source):
        raise ValueError(f"{file}: unit isolation")


def scan_sources():
    for file in git("ls-files", "tests").splitlines():
        path = Path(file)
        if path.suffix not in {
            ".ts",
            ".js",
            ".cjs",
            ".mjs",
            ".vue",
            ".py",
            ".rb",
            ".sh",
            ".tsx",
            ".jsx",
            ".mts",
            ".cts",
        }:
            continue
        unit = (
            path.suffix not in {".py", ".rb", ".sh"}
            and file not in REPOSITORY_TESTS
            and path not in {COMPONENTS / "vitest.config.ts", COMPONENTS / "setup.ts"}
        )
        check_fixture(
            file, path.read_text(), ruby_unit(file) if file.endswith(".rb") else unit
        )


def check_limit(job, limit, sample, today):
    if not isinstance(sample, dict):
        raise ValueError(f"{job}: missing job sample")
    p95 = sample.get("p95_minutes")
    if type(p95) not in (int, float) or not math.isfinite(p95) or p95 <= 0:
        raise ValueError(f"{job}: invalid p95")
    if type(limit) is not int or not 0 < limit <= max(3, math.ceil(p95 * 1.5)):
        raise ValueError(f"{job}: invalid timeout-minutes")
    if not 0 <= (today - date.fromisoformat(sample["measured_at"])).days <= 35:
        raise ValueError(f"{job}: stale or future timing sample")


def workflow_limits():
    # Reuse the ownership suite's Psych parser on checks, where Ruby is installed.
    paths = git(
        "ls-files", ":(glob).github/workflows/*.yml", ":(glob).github/workflows/*.yaml"
    ).splitlines()
    return json.loads(
        subprocess.check_output(
            [
                "ruby",
                "-ryaml",
                "-rjson",
                "-e",
                """
      puts JSON.generate(ARGV.to_h do |file|
        jobs = YAML.safe_load_file(file, aliases: true).fetch('jobs')
        limits = jobs.each_with_object({}) do |(name, job), result|
          if job.key?('uses') && !job.key?('runs-on') && !job.key?('steps')
            source = job['uses']
            if source.is_a?(String) && source.start_with?('./.github/workflows/')
              result[name] = source.delete_prefix('./')
            end
          else
            timeout = job['timeout-minutes']
            result[name] = timeout.is_a?(Integer) ? timeout : nil
          end
        end
        [file, limits]
      end)
    """,
                *paths,
            ],
            timeout=10,
        )
    )


def validate_limits(workflows):
    timings = json.loads(Path(".github/ci-timings.json").read_bytes())
    today = datetime.now(timezone.utc).date()
    if not 0 <= (today - date.fromisoformat(timings["measured_at"])).days <= 35:
        raise ValueError("Invalid timing history date")
    seen = set()
    for path, jobs in workflows.items():
        for job, limit in jobs.items():
            if isinstance(limit, str):
                # Local calls inherit the largest timeout in the called workflow.
                if job not in timings["jobs"]:
                    continue
                called = workflows.get(limit, {})
                if not called or any(
                    type(value) is not int for value in called.values()
                ):
                    raise ValueError(f"{job}: unresolved workflow limits")
                limit = max(called.values())
            sample = timings["jobs"].get(job)
            check_limit(job, limit, sample, today)
            if sample.get("workflow", timings["workflow"]) != path or job in seen:
                raise ValueError(f"{job}: wrong workflow")
            seen.add(job)
    if seen != timings["jobs"].keys():
        raise ValueError("Incomplete job inventory")


def measure(wall, file, action, *args, clock=None, **kwargs):
    clock = clock or time.monotonic
    start = clock()
    result = action(*args, **kwargs)
    wall[file] = clock() - start
    return result


def git(*args):
    return subprocess.check_output(["git", *args], timeout=30).decode()


def plan(selection, fast=False):
    components = set(git("ls-files", f"{COMPONENTS}/*.test.ts").splitlines())
    if fast:
        return {"components": components}
    selector = runpy.run_path(str(Path(__file__).with_name("ci-selection.py")))
    ruby = selector["STANDALONE_CONTRACTS"]
    external = selector["PLATFORM_NATIVE_TESTS"]
    package = "tests/zammad-package.test.ts"
    node = (
        set(git("ls-files", "tests/*.test.ts", "tests/*.test.mjs").splitlines())
        - components
    )
    legs = {"node": node - {package}}
    if "package" in selection:
        legs["package"] = {package}
        legs["contracts"] = (
            set(git("ls-files", "tests/*.rb").splitlines()) - ruby - external
        )
    if "ruby" in selection:
        legs["ruby"] = ruby
    if "components" in selection:
        legs["components"] = components
    return legs


# Node exposes registration before execution, including dynamically generated subtests.
NODE = """
import { relative } from 'node:path'
export default async function* report(events) {
  for await (const { type, data } of events) {
    if (!data.entryFile || !['test:enqueue', 'test:pass', 'test:fail'].includes(type)) continue
    const id = relative(process.cwd(), data.entryFile) + '::' + data.name
    if (type === 'test:fail') console.error(id, data.details.error)
    const status = type === 'test:enqueue' ? 'registered'
      : type === 'test:pass' && !data.skip && !data.todo ? 'passed' : 'incomplete'
    yield JSON.stringify([id, status]) + '\\n'
  }
}
"""

# Observe nested package subprocesses too. Minitest starts reporters before
# applying its name filter. The TLS script has a single process-level contract.
RUBY = r"""
if File.basename($0).end_with?('.rb') && File.dirname(File.expand_path($0)) == File.expand_path('tests')
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  file = "tests/#{File.basename($0)}"
  current = "import"
  watchdog = Thread.new do
    IO.select(nil, nil, nil, Integer(ENV.fetch('RUBY_LIMIT')))
    abort "Hang in #{file}::#{current}"
  end
  require 'json'
  at_exit do
    watchdog.kill
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
    File.open(ENV.fetch('RUBY_EVENTS'), 'a') { |f| f.puts JSON.generate([file, elapsed]) }
  end
  require 'minitest'
  Minitest::Test.prepend(Module.new do
    define_method(:run) do
      current = "#{self.class}##{name}"
      super()
    end
  end)
  class EvidenceReporter < Minitest::AbstractReporter
    def emit(name, status)
      id = "tests/#{File.basename($0)}::#{name}"
      File.open(ENV.fetch('RUBY_EVENTS'), 'a') { |f| f.puts JSON.generate([id, status]) }
    end
    def start
      Minitest::Runnable.runnables.each do |suite|
        suite.runnable_methods.each { |name| emit("#{suite.name}##{name}", 'registered') }
      end
    end
    def record(result)
      emit("#{result.class_name}##{result.name}", result.passed? && !result.skipped? ? 'passed' : 'incomplete')
    end
  end
  if file.end_with?('-test.rb')
    # Loaded before the entry file. Leave runner and stdlib module loading intact.
    roots = %w[tests zammad-package].map { |path| File.expand_path(path) + '/' }
    TracePoint.new(:call, :c_call) do |call|
      method = call.method_id
      next if %i[require require_relative load].include?(method)
      receiver = call.self
      name = (receiver.is_a?(Module) ? receiver.name : receiver.class.name).to_s
      io = [File, IO, Dir, Process].include?(receiver) ||
           (receiver.is_a?(IO) && %i[read readlines gets write sysread syswrite].include?(method))
      clock = (receiver.equal?(Time) && %i[now new].include?(method)) ||
              (name == 'Date' && method == :today) || (name == 'DateTime' && method == :now)
      next unless io || clock || %i[` open fork sleep system spawn exec connect listen bind tcp udp].include?(method) ||
                  name.match?(/\A(?:FileUtils|Tempfile|Open3|Net::HTTP|TCPServer|TCPSocket|Socket|UDPSocket|PG|SQLite3|Selenium|Playwright)\b/)
      frames = caller_locations.take_while { |frame| !%w[require require_relative load].include?(frame.base_label) }
      if frames.any? { |frame| File.expand_path(frame.absolute_path || frame.path).start_with?(*roots) }
        raise "Unit isolation: #{file} #{method}"
      end
    end.enable
  end
  Minitest.extensions << 'evidence'
  def Minitest.plugin_evidence_init(options)
    reporter << EvidenceReporter.new
  end
end
"""


def events(path, wall=None):
    ids, results = [], []
    for line in path.read_text().splitlines():
        name, status = json.loads(line)
        if type(status) is float:
            if name in wall:
                raise ValueError(f"{name}: duplicate wall time")
            wall[name] = status
        elif status == "registered":
            ids.append(name)
        else:
            results.append([name, status])
    return {"ids": ids, "results": results}


def runner_limit():
    timings = json.loads(Path(".github/ci-timings.json").read_bytes())
    job = os.environ.get("GITHUB_JOB")
    if job not in ("build-and-test", "fast-confirmation", "confirmation"):
        job = "checks"
    p95 = timings["jobs"][job]["p95_minutes"]
    if type(p95) not in (int, float) or not math.isfinite(p95) or p95 <= 0:
        raise ValueError(f"{job}: invalid runner limit")
    return job, math.ceil(p95 * 60 * 1.5)


# Allow the inner watchdog to flush the failing test ID before group cleanup.
DIAGNOSTIC_GRACE = 5


def run(*args, diagnostic=None, **kwargs):
    job, limit = runner_limit()
    with subprocess.Popen(args, start_new_session=True, **kwargs) as process:
        try:
            process.wait(timeout=limit + DIAGNOSTIC_GRACE)
        except subprocess.TimeoutExpired as exc:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
            raise TimeoutError(
                f"{job}: hang after {exc.timeout}s in {diagnostic or args[-1]}"
            ) from exc
        if process.returncode:
            raise subprocess.CalledProcessError(process.returncode, args)


# Loaded before the unit entry point, including imports made by fixtures.
NODE_UNIT = r"""
import { registerHooks } from 'node:module'
const deny = name => { throw new Error('Unit isolation: ' + name) }
registerHooks({
  resolve(name, context, next) {
    if (/^(?:node:)?(?:fs|module|process|net|tls|dns|dgram|https?|http2|child_process|worker_threads|sqlite|timers|pg|mysql2|playwright|puppeteer|undici|@playwright\/test)(?:\/|$)/.test(name)) deny(name)
    return next(name, context)
  }
})
for (const name of ['fetch','WebSocket','setTimeout','setInterval']) globalThis[name] = () => deny(name)
process.getBuiltinModule = name => deny(name)
globalThis.Date = class extends Date {
  static now() { deny('real clock') }
  constructor(...args) {
    if (!args.length) deny('real clock')
    super(...args)
  }
}
performance.now = () => deny('real clock')
"""


def component_listing(directory):
    runner = [
        "pnpm",
        "--filter",
        "@wasalx/zammad-frontend-test",
        "--fail-if-no-match",
        "exec",
        "vitest",
    ]
    options = ["--config", "vitest.config.ts", "--no-file-parallelism"]
    listing = directory / "list.json"
    run(
        *runner,
        "list",
        "--no-static-parse",
        *options,
        f"--json={listing}",
        diagnostic="Vitest discovery",
    )
    return [
        f"{Path(row['file']).relative_to(Path.cwd())}::{row['name']}"
        for row in json.loads(listing.read_bytes())
    ]


def component_results(directory, file):
    output = directory / "results.json"
    run(
        "node",
        "node_modules/vitest/vitest.mjs",
        "run",
        "--config",
        "vitest.config.ts",
        "--no-file-parallelism",
        "--reporter=json",
        f"--outputFile={output}",
        Path(file).name,
        cwd=COMPONENTS,
    )
    report = json.loads(output.read_bytes())
    if report["success"] is not True:
        raise ValueError("Vitest failed")
    results = []
    for suite in report["testResults"]:
        if suite["status"] != "passed":
            raise ValueError("Unsuccessful Vitest file")
        for test in suite["assertionResults"]:
            name = " > ".join([*test["ancestorTitles"], test["title"]])
            results.append(
                [
                    f"{Path(suite['name']).relative_to(Path.cwd())}::{name}",
                    test["status"],
                ]
            )
    return results


def collect(legs, directory, wall=None):
    if re.search(
        r"--test-(?:only|name-pattern|skip-pattern|shard)\b",
        os.environ.get("NODE_OPTIONS", ""),
    ):
        raise ValueError("Runner filtering is forbidden")
    if wall is None:
        wall = {}
    reports = {}
    reporter = directory / "node.mjs"
    reporter.write_text(NODE)
    guard = directory / "isolate.mjs"
    guard.write_text(NODE_UNIT)
    plugin = directory / "evidence.rb"
    plugin.write_text(RUBY)
    for leg, files in legs.items():
        if leg == "contracts":
            continue
        path = directory / f"{leg}.jsonl"
        ruby_events = directory / "contracts.jsonl" if leg == "package" else path
        env = dict(
            os.environ,
            RUBYOPT=f"-r{plugin}",
            RUBY_EVENTS=str(ruby_events),
            RUBY_LIMIT=str(runner_limit()[1]),
        )
        reports[leg] = {"ids": [], "results": []}
        if leg == "components":
            reports[leg]["ids"] = component_listing(directory)
        for file in sorted(files):
            if not file.endswith(".rb"):
                check_source(Path(file).read_text())
            if leg == "components":
                reports[leg]["results"].extend(
                    measure(wall, file, component_results, directory, file)
                )
                continue
            elif leg == "ruby":
                script = file == TLS_SCRIPT
                if script:
                    with path.open("a") as stream:
                        print(
                            json.dumps([file + "::script", "registered"]), file=stream
                        )
                run(
                    "ruby",
                    file,
                    env=env,
                )
                if script:
                    with path.open("a") as stream:
                        print(json.dumps([file + "::script", "passed"]), file=stream)
                continue
            else:
                options = [] if file in REPOSITORY_TESTS else [f"--import={guard}"]
                measure(
                    wall,
                    file,
                    run,
                    "node",
                    "--test",
                    *options,
                    f"--test-timeout={runner_limit()[1] * 1000}",
                    f"--test-reporter={reporter}",
                    f"--test-reporter-destination={path}",
                    file,
                    env=env,
                )
                result = events(path)
            for key in ("ids", "results"):
                reports[leg][key].extend(result[key])
        if leg in ("package", "ruby"):
            reports["contracts" if leg == "package" else "ruby"] = events(
                ruby_events, wall
            )
    return reports


# Public patterns from the platform's scripts/public-privacy.py. Never log input.
OCTET = r"(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[0-9]{1,2})"
RULES = {
    "github-token": r"\b(?:gh[pousr]_[a-zA-Z0-9]{36}|github_pat_[a-zA-Z0-9_]{82})\b",
    "aws-key-id": r"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b",
    "slack-token": r"\bxox[baprs]-[0-9]{8,}-[a-zA-Z0-9-]{12,}\b",
    "jwt": r"\beyJ[a-zA-Z0-9_-]{5,}\.eyJ[a-zA-Z0-9_-]{5,}\.[a-zA-Z0-9_-]{16,}\b",
    "private-key": r"-----BEGIN (?:(?:RSA|DSA|EC|OPENSSH|ENCRYPTED) )?PRIVATE KEY-----",
    "private-ipv4": rf"(?<![0-9.])(?:10\.{OCTET}|172\.(?:1[6-9]|2[0-9]|3[01])|192\.168)\.{OCTET}\.{OCTET}(?![0-9]|\.[0-9])",
    "private-path": r"""(?i)(?<![\w])(?:[a-z]:[\\/]+[^\s"'<>|/\\]+|/(?:home|users)/[\w.-]+/)""",
}
RULES = {name: re.compile(pattern) for name, pattern in RULES.items()}
PRIVATE_HOST = re.compile(
    r"(?i)(?:\b[a-z][a-z0-9+.-]*://|@)"
    r"((?:[a-z0-9-]+\.)+(?:internal|lan|local|home\.arpa))"
    r"""\.?(?::[0-9]+)?(?=$|[/?#\s"'\x60),;}\]<>])"""
)


def privacy(text):
    for rule, pattern in RULES.items():
        if pattern.search(text):
            raise ValueError(f"Public privacy check failed: {rule}")
    if PRIVATE_HOST.search(text):
        raise ValueError("Public privacy check failed: private host")


def screen(event, payload):
    if event == "pull_request":
        pr = payload["pull_request"]
        for text in (pr["title"], pr["body"] or "", pr["head"]["ref"]):
            privacy(text)
        base = pr["base"]["sha"]
    elif event == "push":
        base = payload["before"]
    else:
        return
    if not re.fullmatch("[0-9a-f]{40}", base):
        raise ValueError("Missing privacy baseline")
    privacy(git("log", "--format=%an <%ae>%n%cn <%ce>%n%B", base + "..HEAD"))
    changes = git(
        "log",
        "--format=",
        "--diff-merges=first-parent",
        "--no-ext-diff",
        "--no-textconv",
        "--no-renames",
        "--no-color",
        "--text",
        "-p",
        "-U0",
        base + "..HEAD",
    )
    privacy("\n".join(line for line in changes.split("\n") if not line.startswith("-")))


def api(endpoint):
    return json.loads(subprocess.check_output(["gh", "api", endpoint], timeout=20))


def checks_attempt(jobs, run_id, head_sha, current):
    # Failed-only reruns copy successful jobs under new IDs and attempts, but
    # retain execution timestamps. The copy can appear after ci-gate starts.
    checks = {}
    for job in jobs:
        if job["name"] != "checks":
            continue
        attempt = job["run_attempt"]
        if (
            type(attempt) is not int
            or not 1 <= attempt <= current
            or attempt in checks
            or job["run_id"] != run_id
            or job["head_sha"] != head_sha
        ):
            raise ValueError("Ambiguous or mismatched checks job")
        checks[attempt] = job

    latest = max(checks, default=0)
    if not latest or latest < current - 1 or len(checks) != latest:
        raise ValueError("Incomplete checks history")
    producer = latest
    while True:
        job = checks[producer]
        if job["status"] != "completed" or job["conclusion"] != "success":
            raise ValueError("Unsuccessful checks job")
        times = (job["started_at"], job["completed_at"])
        if not all(times):
            raise ValueError("Missing checks execution times")
        if producer == 1:
            break
        previous = checks[producer - 1]
        if times != (previous["started_at"], previous["completed_at"]):
            break
        producer -= 1
    return str(producer)


def check_wall(wall, legs):
    if wall.keys() != set().union(*legs.values()):
        raise ValueError("Missing or unexpected file timing")
    for file, value in wall.items():
        if type(value) not in (int, float) or not math.isfinite(value) or value <= 0:
            raise ValueError(f"{file}: invalid wall time")
    print("Full file seconds", json.dumps(wall, sort_keys=True))


def phases(job):
    # A completed job is the first point where the end timestamp is known.
    first = next(
        step
        for step in job["steps"]
        if step["name"]
        in {"Check pull request title and body", "Lint GitHub Actions workflows"}
        and step["conclusion"] != "skipped"
    )
    points = [
        datetime.fromisoformat(stamp.replace("Z", "+00:00"))
        for stamp in (
            job["created_at"],
            job["started_at"],
            first["started_at"],
            job["completed_at"],
        )
    ]
    if points != sorted(points):
        raise ValueError("Invalid checks timestamps")
    return {
        **{
            name: (end - start).total_seconds()
            for name, start, end in zip(("queue", "setup", "run"), points, points[1:])
        },
        "feedback": (points[-1] - points[0]).total_seconds(),
    }


def python_tests():
    wall = {}
    for file in sorted(python_files()):
        measure(
            wall,
            file,
            run,
            sys.executable,
            "-I",
            "-B",
            "-m",
            "unittest",
            "discover",
            "-s",
            "tests",
            "-v",
            "-p",
            Path(file).name,
        )
    if not wall:
        raise ValueError("No Python test files")
    print("Python file seconds", json.dumps(wall))


def decode(encoded):
    raw = base64.b64decode(encoded, validate=True)
    decoded = zlib.decompressobj()
    data = decoded.decompress(raw, 500000)
    if not decoded.eof or decoded.unused_data:
        raise ValueError("Invalid or oversized evidence")
    return json.loads(data)


def compare_reports(base, candidate, context, legs):
    verify(candidate, context, legs)
    for leg in legs:
        for key in ("ids", "results"):
            if sorted(base["legs"][leg][key]) != sorted(candidate["legs"][leg][key]):
                raise ValueError(f"{leg}: candidate {key} differ from base")


def observation_ids(jobs, run, head, names):
    """Bind samples to original successful jobs, never to labels in a report."""
    result = []
    seen = set()
    for name, sample in zip(names, ("primary", "confirmation")):
        matches = [j for j in jobs if j["name"] == name and j["run_attempt"] == 1]
        if len(matches) != 1:
            raise ValueError("Missing or duplicate first attempt")
        job = matches[0]
        if (
            job["run_id"] != run
            or job["head_sha"] != head
            or job["labels"] != ["ubuntu-24.04"]
            or job["conclusion"] != "success"
            or type(job["id"]) is not int
            or job["id"] <= 0
            or job["id"] in seen
        ):
            raise ValueError("Invalid observation identity")
        seen.add(job["id"])
        result.append(
            dict(run_id=str(run), attempt=1, job_id=str(job["id"]), sample=sample)
        )
    return result


def amount(value):
    if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
        raise ValueError("Invalid cost")
    return Decimal(str(value))


GAP_CODES = ("recent_gap", "conflict_gap", "attribution_gap", "reference_gap")


def trusted_history_row(row, seen, today=None):
    day = date.fromisoformat(row["date"])
    if (
        row["source"] not in ("main", "paired_base")
        or row["success"] is not True
        or row["cached"] is not False
        or type(row["attempt"]) is not int
        or row["attempt"] != 1
        or not re.fullmatch("[1-9][0-9]*", row["run_id"])
        or row["run_id"] in seen
        or (today is not None and day > today)
    ):
        raise ValueError("Untrusted comparison")
    return day


def comparable_history(policy, profile, run, today):
    rows = []
    seen = {run}
    for row in policy["history"]:
        day = trusted_history_row(row, seen, today)
        seen.add(row["run_id"])
        if policy["profile"] == row["profile"] == profile and (today - day).days <= 35:
            rows.append(row)
    return rows


def protected_gaps(policy):
    gaps = {}
    for gap in policy["gaps"]:
        code = gap["code"]
        if (
            code in gaps
            or code not in GAP_CODES
            or not gap["owner"].strip()
            or gap["open"] is not True
        ):
            raise ValueError("Invalid protected gap")
        gaps[code] = date.fromisoformat(gap["due"])
    return gaps


def cost_decision(
    policy, profile, path, values, run, today, attributed, primary, functional=True
):
    if not functional:
        return {"exit": 1, "failures": ["functional"]}
    if (
        len(values) not in (1, 2)
        or (primary and len(values) != 1)
        or policy["minimum_history"] < 2
    ):
        raise ValueError("Invalid observation or cohort")
    rows = comparable_history(policy, profile, run, today)
    history = [amount(row["files"][path]) for row in rows if path in row["files"]]
    base = median(history) if len(history) >= policy["minimum_history"] else None
    if policy["absolute_seconds"] is None and policy["relative_percent"] is None:
        if len(rows) >= policy["minimum_history"]:
            raise ValueError("Missing reviewed margins")
        absolute = relative = None
    else:
        absolute = amount(policy["absolute_seconds"])
        relative = amount(policy["relative_percent"])
    times = list(map(amount, values))
    ceiling = [t > 30 for t in times]
    regression = [
        bool(base) and t - base > absolute and (t - base) * 100 > base * relative
        for t in times
    ]
    trigger = ceiling[0] or regression[0]
    warnings = [] if base else ["recent_gap"]
    failures = []
    if len(times) == 2:
        if all(ceiling):
            failures.append("ceiling")
        if all(regression):
            if attributed:
                failures.append("regression")
            else:
                warnings.append("attribution_gap")
        if ceiling[0] != ceiling[1] or regression[0] != regression[1]:
            warnings.append("conflict_gap")
    gaps = protected_gaps(policy)
    for code in warnings:
        if code not in gaps:
            failures.append("missing_" + code)
        elif today > gaps[code]:
            failures.append("expired_" + code)
    return dict(
        file=path,
        seconds=list(values),
        baseline=base,
        count=len(history),
        mad=median(abs(t - base) for t in history) if base is not None else None,
        warnings=warnings,
        failures=failures,
        trigger=trigger,
        exit=1
        if failures
        else (3 if primary else 1)
        if trigger and len(times) == 1
        else 0,
    )


BUDGETS = ".github/ci-evidence/budgets.json"


def drift(policy, fixed, previous, walls, legs, controls, recent=()):
    """Aggregate each snapshot before comparing costs, including removed paths."""
    absolute = amount(policy["absolute_seconds"])
    relative = amount(policy["relative_percent"])
    groups = {path: leg for leg, files in legs.items() for path in files}
    aliases = {}
    for parent, children in policy.get("lineage", {}).items():
        for path in [parent, *children]:
            if path in aliases:
                raise ValueError("ambiguous file lineage")
            aliases[path] = parent
            if path in groups:
                groups[parent] = groups[path]

    def totals(files):
        result = Counter()
        for path, seconds in files.items():
            value = amount(seconds)
            name = aliases.get(path, path)
            result["file:" + name] += value
            group = groups.get(path, groups.get(name))
            if not group:
                if path.endswith(".py"):
                    group = "python"
                elif path.startswith(str(COMPONENTS) + "/"):
                    group = "components"
                elif path.endswith(".rb"):
                    group = "contracts"
                else:
                    group = "node"
            result["suite:" + group] += value
            # The package test already includes its child Ruby processes.
            if group != "contracts":
                result["critical_path"] += value
        return result

    def delta(value, base):
        change = value - base
        return dict(seconds=change, percent=change * 100 / base if base else None)

    def crossed(change):
        return (
            change["seconds"] > absolute
            and change["percent"] is not None
            and change["percent"] > relative
        )

    reference, base = totals(fixed), totals(previous)
    samples = list(map(totals, walls))
    rolling = [
        *map(totals, recent),
        Counter({k: median(row[k] for row in samples) for k in samples[0]}),
    ]
    alerts = []
    costs = {}
    for name in sorted(reference.keys() | base.keys() | samples[-1].keys()):
        value = median(row[name] for row in samples)
        changes = dict(
            fixed=delta(value, reference[name]), previous=delta(value, base[name])
        )
        rolling_value = median(row[name] for row in rolling)
        changes.update(
            rolling_fixed=delta(rolling_value, reference[name]),
            rolling_previous=delta(rolling_value, base[name]),
        )
        costs[name] = changes
        if any(map(crossed, changes.values())):
            alerts.append(name)
    ratios = [
        (median(amount(w[path]) for w in walls) - amount(previous[path]))
        * 100
        / amount(previous[path])
        for path in controls
        if path in previous and amount(previous[path]) and all(path in w for w in walls)
    ]
    if ratios and median(ratios) > relative:
        alerts.append("shared_runner")
    return dict(costs=costs, alerts=alerts, control_count=len(ratios))


def same_reference_profile(left, right):
    if (
        not isinstance(left, dict)
        or not isinstance(right, dict)
        or not isinstance(left.get("toolchain"), str)
        or not left["toolchain"].strip()
        or not isinstance(right.get("toolchain"), str)
        or not right["toolchain"].strip()
    ):
        return False
    return {k: v for k, v in left.items() if k != "toolchain"} == {
        k: v for k, v in right.items() if k != "toolchain"
    }


def fixed_reference(cohort, rows, profile=None, today=None):
    fixed = cohort.get("healthy_run")
    if not fixed:
        return None
    for row in rows:
        if row["run_id"] == fixed:
            return row["files"]
    target = profile if profile is not None else cohort.get("profile")
    if target is None:
        return None
    seen = set()
    match = None
    for row in cohort.get("history", ()):
        trusted_history_row(row, seen, today)
        seen.add(row["run_id"])
        if row["run_id"] == fixed:
            match = row
    if match is not None and same_reference_profile(match.get("profile"), target):
        return match["files"]
    return None


def drift_report(cohort, rows, walls, legs, changed, profile=None, today=None):
    by_id = {r["run_id"]: r["files"] for r in rows}
    fixed = cohort.get("healthy_run")
    previous = cohort.get("previous_run")
    fixed_files = fixed_reference(cohort, rows, profile, today)
    if (
        fixed_files is None
        or previous not in by_id
        or len(rows) < cohort["minimum_history"]
    ):
        return dict(alerts=["reference_gap"], fixed=fixed, previous=previous)
    result = drift(
        cohort,
        fixed_files,
        by_id[previous],
        walls,
        legs,
        walls[0].keys() - changed,
        [files for run, files in by_id.items() if run != fixed],
    )
    return dict(result, fixed=fixed, previous=previous)


def cost_report(
    records, context, legs, workload, primary, shadow=False, collect_only=False
):
    if context[4] != "1":
        raise ValueError("Cost evidence requires first-attempt producers")
    revision = "HEAD" if shadow or len(context) == 6 else context[6]
    policy = json.loads(git("show", f"{revision}:{BUDGETS}"))
    if (
        policy["schema_version"] != 1
        or policy["ceiling_seconds"] != 30
        or policy["confirmation"]
        != {"trigger": "ceiling_or_both", "samples": 2, "stop": "after_second"}
    ):
        raise ValueError("Unexpected cost policy")
    profile = dict(
        suite="components" if workload == "fast" else "ci",
        environment="ubuntu-24.04",
        runner="github-hosted-x64",
        toolchain=git(
            "ls-tree",
            "HEAD",
            "pnpm-lock.yaml",
            ".github/actions/ci-pnpm/action.yml",
            "package.json",
        ).strip(),
        workload=workload,
        cache="uncached",
        parallelism=1,
    )
    cohort = policy["cohorts"][workload]
    changed = set(
        git(
            "diff",
            "--name-only",
            "--no-renames",
            context[6] if len(context) > 6 else "HEAD^",
            "HEAD",
        ).splitlines()
    )

    today = datetime.now(timezone.utc).date()
    walls = []
    for record in records:
        verify(record, context, legs)
        check_wall(record["wall"], legs)
        wall = record["wall"].copy()
        if workload != "fast":
            check_wall(record["python"], {"python": python_files()})
            wall.update(record["python"])
        walls.append(wall)
    # Use unchanged files as controls. Require a reference on both observations
    # and refuse attribution when the median control also crosses the noise band.
    rows = comparable_history(cohort, profile, context[3], today)
    controls = []
    for path in walls[0].keys() - changed:
        samples = [amount(r["files"][path]) for r in rows if path in r["files"]]
        if len(samples) >= cohort["minimum_history"] and median(samples):
            controls.append((path, median(samples)))
    attributable = bool(controls) and all(
        median((amount(wall[path]) - base) * 100 / base for path, base in controls)
        <= amount(cohort["relative_percent"])
        for wall in walls
    )
    metrics = [
        cost_decision(
            cohort,
            profile,
            path,
            [wall[path] for wall in walls],
            context[3],
            today,
            attributable and path in changed,
            primary,
        )
        for path in sorted(walls[0])
    ]
    trend = drift_report(
        cohort, rows, walls, legs, changed, profile=profile, today=today
    )
    gaps = protected_gaps(cohort)
    drift_failures = []
    if "reference_gap" in trend["alerts"]:
        if "reference_gap" not in gaps:
            drift_failures.append("missing_reference_gap")
        elif today > gaps["reference_gap"]:
            drift_failures.append("expired_reference_gap")
    if drift_failures:
        trend["failures"] = drift_failures
    if trend["alerts"]:
        print(
            "::warning::" + json.dumps(dict(id="ci.drift", conditions=trend["alerts"]))
        )
    trigger = any(m["trigger"] for m in metrics)
    if len(records) == 2 and not trigger:
        raise ValueError("Unplanned confirmation")
    failed = bool(drift_failures) or any(m["exit"] == 1 for m in metrics)
    code = 1 if failed else 3 if trigger and primary else 0
    print(
        json.dumps(
            dict(
                schema_version=1,
                profile=profile,
                metrics=metrics,
                drift=trend,
                gaps=cohort["gaps"],
                history_runs=[(r["run_id"], r["date"]) for r in rows],
                status={
                    1: "FAIL",
                    3: "CONFIRMATION_NEEDED",
                    0: "WARN"
                    if trend["alerts"] or any(m["warnings"] for m in metrics)
                    else "PASS",
                }[code],
            ),
            default=float,
            sort_keys=True,
        )
    )
    # Functional checks schedule confirmation. The gate enforces file failures.
    if collect_only:
        return 3 if trigger else 0
    return code


def python_files():
    return {
        file
        for file in git("ls-files", "tests/test*.py").splitlines()
        if Path(file).parent == Path("tests") and Path(file).stem.isidentifier()
    }


def store_digest(root):
    digest = hashlib.sha256()
    for path in sorted(root.rglob("*")):
        if path == root / ".receipt":
            continue
        if path.is_symlink():
            digest.update(
                os.fsencode(path.relative_to(root))
                + b"\0link\0"
                + os.fsencode(path.readlink())
                + b"\0"
            )
            continue
        if not (path.is_file() or path.is_dir()):
            raise ValueError("invalid store entry")
        if path.is_file():
            digest.update(str(path.relative_to(root)).encode() + b"\0")
            digest.update(str(path.stat().st_mode).encode() + b"\0")
            with path.open("rb") as stream:
                digest.update(hashlib.file_digest(stream, "sha256").digest())
    return digest.hexdigest()


def install_store(root, key, matched, install, alert, sample):
    receipt = root / ".receipt"
    valid = False
    if matched:
        try:
            valid = (
                key == matched
                and not receipt.is_symlink()
                and json.loads(receipt.read_bytes())
                == dict(key=key, sha256=store_digest(root))
            )
        except (OSError, ValueError):
            valid = False
    if valid:
        cached = install(True)
        if not sample:
            return "verified"
    elif matched:
        alert("restore_mismatch")
    if root.exists():
        shutil.rmtree(root)
    clean = install(False)
    receipt.write_text(json.dumps(dict(key=key, sha256=store_digest(root))))
    if valid:
        if clean == cached:
            return "sampled"
        alert("sample_mismatch")
    return "discarded" if matched else "miss"


def cache():
    root = Path(os.environ["RUNNER_TEMP"]) / "addon-store"
    key = os.environ["STORE_KEY"]
    if not key or str(root) != os.environ["PNPM_STORE_PATH"]:
        raise ValueError("invalid store configuration")

    def install(hit):
        if not hit:
            for modules in (Path("node_modules"), COMPONENTS / "node_modules"):
                if modules.exists():
                    shutil.rmtree(modules)
        args = ["--offline", "--frozen-store"] if hit else []
        run(
            "pnpm",
            "install",
            "--frozen-lockfile",
            "--verify-store-integrity",
            "--store-dir",
            str(root),
            *args,
        )
        manifests = sorted(
            Path("node_modules/.pnpm").glob("*/node_modules/*/package.json")
        )
        manifests += sorted(
            Path("node_modules/.pnpm").glob("*/node_modules/@*/*/package.json")
        )
        if not manifests:
            raise ValueError("empty dependency installation")
        return {str(p): hashlib.sha256(p.read_bytes()).hexdigest() for p in manifests}

    def warn(reason):
        print(
            "::warning::"
            + json.dumps(
                dict(id="ci.cache_integrity", condition=reason, action="discard")
            )
        )

    status = install_store(
        root,
        key,
        os.environ["MATCHED_KEY"],
        install,
        warn,
        os.environ["GITHUB_EVENT_NAME"] == "schedule",
    )
    print(json.dumps(dict(id="ci.cache_integrity", key=key, status=status)))
    with open(os.environ["GITHUB_OUTPUT"], "a") as out:
        print("integrity=" + status, file=out)


ROUTES = ".github/ci-evidence/routes.json"


def feedback_conditions(metrics, complete):
    count, expected = metrics["sample_count"], metrics["expected_count"]
    for n in (count, expected):
        if n is not None and (type(n) is not int or n < 0):
            raise ValueError("sample count")
    if complete and (not count or count < 30 or count != expected):
        raise ValueError("partial sample")
    for key in ("p50", "p95"):
        seconds = metrics[key + "_seconds"]
        if seconds is None:
            if complete:
                raise ValueError("missing percentile")
            breach = None
        else:
            breach = amount(seconds) >= 60 if key == "p50" else amount(seconds) > 120
        if metrics[key + "_breach"] is not breach:
            raise ValueError("inconsistent percentile")
        if breach:
            yield key


def shard_skew(seconds):
    if not isinstance(seconds, list) or len(seconds) < 2:
        raise ValueError("missing shards")
    times = list(map(amount, seconds))
    if min(times) <= 0:
        raise ValueError("invalid shard time")
    return max(times) * len(times) > Decimal("1.5") * sum(times)


def invalid_number(value):
    raise ValueError("invalid JSON number")


def unique_object(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate key")
    return obj


ISO_UTC = r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?Z"


def parse_utc_timestamp(value):
    if not isinstance(value, str) or not re.fullmatch(ISO_UTC, value):
        raise ValueError("invalid UTC timestamp")
    return datetime.fromisoformat(value[:-1] + "+00:00")


def drift_conditions(metrics):
    if "conditions" not in metrics:
        return ()
    items = metrics["conditions"]
    if not isinstance(items, list) or not all(
        isinstance(item, str) and item.strip() for item in items
    ):
        raise ValueError("invalid drift conditions")
    return tuple(dict.fromkeys(items))


def report_conditions(routes, raw, now):
    doc = json.loads(
        raw.decode("utf-8") if isinstance(raw, bytes) else raw,
        object_pairs_hook=unique_object,
        parse_constant=invalid_number,
    )
    stamp = doc["generated_at"]
    if (
        type(doc["schema_version"]) is not int
        or doc["schema_version"] != 1
        or doc["repo"] != routes["repo"]
        or type(doc["complete"]) is not bool
        or not isinstance(doc["findings"], list)
    ):
        raise ValueError("invalid envelope")
    age = (now - parse_utc_timestamp(stamp)).total_seconds()
    if not 0 <= age <= 3600 * routes["max_age_hours"]:
        raise ValueError("stale report")
    ids = set()
    declared = []
    events = set()
    failed = False
    for row in doc["findings"]:
        key, status, metrics, complete = (
            row["id"],
            row["status"],
            row["metrics"],
            row["complete"],
        )
        if (
            not isinstance(key, str)
            or not key.strip()
            or key in ids
            or status not in ("PASS", "WARN", "FAIL", "DECLARED", "UNREAD")
            or type(complete) is not bool
            or not isinstance(row["evidence"], str)
            or not isinstance(metrics, dict)
            or (status == "UNREAD" and complete)
            or (key in routes["rules"] and doc["complete"] and not complete)
        ):
            raise ValueError("invalid finding")
        ids.add(key)
        if status == "DECLARED":
            declared.append(key)
        failed |= status == "FAIL"
        if key == "ci.drift":
            drift_items = drift_conditions(metrics)
            if status == "FAIL":
                events.add((key, "FAIL"))
                events.update((key, c) for c in drift_items)
            elif status == "WARN":
                if drift_items:
                    events.update((key, c) for c in drift_items)
                else:
                    events.add((key, "WARN"))
        elif status == "FAIL" or (status == "WARN" and key in routes["rules"]):
            events.add((key, status))
        if key == "ci.pr_feedback":
            events.update((key, c) for c in feedback_conditions(metrics, complete))
        if (
            key == "ci.shard_skew"
            and "shard_seconds" in metrics
            and shard_skew(metrics["shard_seconds"])
        ):
            events.add((key, "rebalance"))
    required = routes.get("required", list(routes["rules"]))
    if (
        not isinstance(required, list)
        or not required
        or not all(isinstance(item, str) for item in required)
        or not set(required).issubset(routes["rules"])
    ):
        raise ValueError("invalid required rules")
    if not ids.issuperset(required):
        raise ValueError("missing required rules")
    expected = int(failed) if doc["complete"] else 2
    optional_rules = set(routes["rules"]) - set(required)
    return events, declared, expected, ids, optional_rules


def conditions(routes, raw, code, now):
    events, declared, expected, _, _ = report_conditions(routes, raw, now)
    if type(code) is not int or code != expected:
        raise ValueError("inconsistent exit")
    return events, declared


def valid_event_pair(item):
    return (
        isinstance(item, (list, tuple))
        and len(item) == 2
        and all(isinstance(part, str) and part for part in item)
    )


def load_monitor_state(state, repo):
    loaded = dict(active=set(), unsent=set(), declared=[], fault=False, foreign=False)
    if not isinstance(state, dict):
        loaded["fault"] = True
        return loaded
    if "repo" in state and state["repo"] != repo:
        loaded["fault"] = True
        if isinstance(state["repo"], str):
            loaded["foreign"] = True
        return loaded
    if "declared" in state:
        declared = state["declared"]
        if isinstance(declared, list):
            for item in declared:
                if isinstance(item, str) and item.strip():
                    loaded["declared"].append(item)
                else:
                    loaded["fault"] = True
        else:
            loaded["fault"] = True
    for field in ("active", "unsent"):
        if field not in state:
            continue
        items = state[field]
        if not isinstance(items, list):
            loaded["fault"] = True
            continue
        for item in items:
            if valid_event_pair(item):
                loaded[field].add((item[0], item[1]))
            else:
                loaded["fault"] = True
    return loaded


def monitor(routes, raw, code, now, heartbeat, state, send, state_fault=False):
    """Caller persists one state per repository and independently supplies heartbeat."""
    loaded = (
        dict(active=set(), unsent=set(), declared=[], fault=True, foreign=False)
        if state_fault
        else load_monitor_state(state, routes["repo"])
    )
    foreign = loaded["foreign"]
    state_fault = state_fault or loaded["fault"]
    active, pending = loaded["active"], loaded["unsent"]
    pending_before = set(pending)
    declared = list(loaded["declared"])
    present_ids = None
    optional_rules = set()
    try:
        events, declared, expected, present_ids, optional_rules = report_conditions(
            routes, raw, now
        )
        if expected == 2:
            events.add(("monitor", "incomplete"))
        if type(code) is not int or code != expected:
            events.add(("monitor", "invalid"))
            code = 2
    except (KeyError, ValueError, TypeError, OverflowError, RecursionError):
        events = {("monitor", "invalid")}
        code = 2
    if state_fault:
        events.add(("monitor", "state"))
        code = 2
    if heartbeat is not True:
        events.add(("monitor", "heartbeat"))
        code = 2

    def deliver(event):
        key, _ = event
        route = (
            routes["monitor_faults"]
            if key == "monitor"
            else routes["rules"].get(key, routes["all_failures"])
        )
        try:
            return send(route, event) is True
        except Exception:
            return False

    pending = {e for e in sorted(pending | (events - active)) if not deliver(e)}
    if pending:
        fault = ("monitor", "delivery")
        if fault not in active and not deliver(fault):
            pending.add(fault)
        events.add(fault)
        code = 2
    if not foreign and isinstance(state, dict):
        preserved_optional = (
            {
                event
                for event in active
                if event[0] in optional_rules and event[0] not in present_ids
            }
            if present_ids is not None
            else set()
        )
        state.clear()
        state["repo"] = routes["repo"]
        state["declared"] = declared
        state["active"] = sorted(
            events | active | pending_before
            if code == 2
            else events | preserved_optional
        )
        state["unsent"] = sorted(pending)
    return code


def parse_monitor_args(args):
    now_arg = None
    positional = []
    index = 0
    while index < len(args):
        token = args[index]
        if token == "--now":
            if now_arg is not None or index + 1 >= len(args):
                raise ValueError("expected [--now UTC] EXIT STATE_FILE")
            now_arg = args[index + 1]
            index += 2
        elif isinstance(token, str) and token.startswith("--now="):
            if now_arg is not None:
                raise ValueError("expected [--now UTC] EXIT STATE_FILE")
            now_arg = token.split("=", 1)[1]
            index += 1
        else:
            positional.append(token)
            index += 1
    if len(positional) != 2:
        raise ValueError("expected [--now UTC] EXIT STATE_FILE")
    return positional[0], positional[1], now_arg


def synthetic_monitor(
    args=None, raw=None, now=None, heartbeat=None, send=None, routes_path=ROUTES
):
    args = sys.argv[2:] if args is None else list(args)
    try:
        raw_code, state_arg, now_arg = parse_monitor_args(args)
        if now is None:
            now = (
                parse_utc_timestamp(now_arg)
                if now_arg is not None
                else datetime.now(timezone.utc)
            )
    except ValueError as error:
        print(json.dumps(dict(exit=2, error=str(error), deliveries=[], state={})))
        return 2
    try:
        routes = json.loads(
            Path(routes_path).read_bytes(), object_pairs_hook=unique_object
        )
    except (OSError, ValueError) as error:
        print(json.dumps(dict(exit=2, error=str(error), deliveries=[], state={})))
        return 2
    state_path = Path(state_arg)
    state = {}
    state_fault = False
    if state_path.exists():
        try:
            loaded = json.loads(
                state_path.read_bytes(), object_pairs_hook=unique_object
            )
            if isinstance(loaded, dict):
                state = loaded
            else:
                state_fault = True
        except (OSError, ValueError):
            state_fault = True
    foreign_repo = (
        isinstance(state, dict)
        and isinstance(state.get("repo"), str)
        and isinstance(routes, dict)
        and state["repo"] != routes.get("repo")
    )
    if type(raw_code) is int:
        code = raw_code
    elif isinstance(raw_code, str) and re.fullmatch(r"[0-9]+", raw_code):
        code = int(raw_code)
    else:
        code = raw_code
    deliveries = []

    def capture(route, event):
        deliveries.append(dict(route=route, id=event[0], condition=event[1]))
        return True

    sink = capture if send is None else send
    if heartbeat is None:
        heartbeat = os.environ.get("MONITOR_HEARTBEAT") == "ok"
    if raw is None:
        raw = sys.stdin.buffer.read()
    try:
        result = monitor(
            routes,
            raw,
            code,
            now,
            heartbeat,
            state,
            sink,
            state_fault=state_fault,
        )
    except (KeyError, TypeError, ValueError) as error:
        print(
            json.dumps(dict(exit=2, error=str(error), deliveries=deliveries, state={}))
        )
        return 2
    if not foreign_repo:
        temporary = state_path.with_suffix(state_path.suffix + ".tmp")
        try:
            temporary.write_text(json.dumps(state))
            temporary.replace(state_path)
        except OSError:
            try:
                temporary.unlink(missing_ok=True)
            except OSError:
                pass
            result = 2
            fault = ("monitor", "state")
            active_set = {tuple(item) for item in state.get("active", ())}
            unsent_set = {tuple(item) for item in state.get("unsent", ())}
            if not state_fault and fault not in active_set:
                active_set.add(fault)
                delivered = False
                try:
                    delivered = sink(routes["monitor_faults"], fault) is True
                except Exception:
                    delivered = False
                if not delivered:
                    unsent_set.add(fault)
                    delivery_fault = ("monitor", "delivery")
                    if delivery_fault not in active_set:
                        active_set.add(delivery_fault)
                        try:
                            if (
                                sink(routes["monitor_faults"], delivery_fault)
                                is not True
                            ):
                                unsent_set.add(delivery_fault)
                        except Exception:
                            unsent_set.add(delivery_fault)
                state["active"] = sorted(active_set)
                state["unsent"] = sorted(unsent_set)
    print(json.dumps(dict(exit=result, deliveries=deliveries, state=state)))
    return result


def main(mode):
    if mode == "monitor":
        return synthetic_monitor()
    if mode == "cache":
        return cache()

    if mode == "python":
        scan_sources()
        python_tests()
        return
    event = os.environ["GITHUB_EVENT_NAME"]
    payload = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_bytes())
    selector = runpy.run_path(str(Path(__file__).with_name("ci-selection.py")))
    selection, _ = selector["select"](event, os.environ["GITHUB_EVENT_PATH"])
    fast = mode in ("fast", "fast-final")
    legs = plan(selection, fast)
    workload = (
        "fast"
        if fast
        else "full"
        if selection == selector["SUITES"]
        else "+".join(sorted(selection)) or "node"
    )
    context = [
        os.environ[key]
        for key in (
            "GITHUB_REPOSITORY",
            "GITHUB_SHA",
            "GITHUB_WORKFLOW_REF",
            "GITHUB_RUN_ID",
            "GITHUB_RUN_ATTEMPT",
        )
    ]
    if mode in ("gate", "fast-final"):
        endpoint = (
            f"repos/{context[0]}/actions/runs/{context[3]}/jobs?filter=all&per_page=100"
        )
        jobs = api(endpoint)
        rows = jobs["jobs"]
        for page in range(2, math.ceil(jobs["total_count"] / 100) + 1):
            rows.extend(api(f"{endpoint}&page={page}")["jobs"])
        if len(rows) != jobs["total_count"]:
            raise ValueError("Incomplete workflow job list")
        head = (
            payload["pull_request"]["head"]["sha"]
            if event == "pull_request"
            else context[1]
        )
        if fast:
            observations = observation_ids(
                rows, int(context[3]), head, ["build-and-test", "fast-confirmation"]
            )
            print(json.dumps(observations))
        else:
            context[-1] = checks_attempt(rows, int(context[3]), head, int(context[-1]))
            producer = next(
                job
                for job in rows
                if job["name"] == "checks" and str(job["run_attempt"]) == context[-1]
            )
            print("Checks seconds", json.dumps(phases(producer)))
    context.append(git("rev-parse", "HEAD^{tree}").strip())
    if git("rev-parse", "HEAD").strip() != context[1]:
        raise ValueError("Wrong tested revision")
    if event == "pull_request":
        context.extend(
            payload["pull_request"][side]["sha"] for side in ("base", "head")
        )
    if mode in ("run", "fast"):
        scan_sources()
        if mode == "run":
            limits = workflow_limits()
            validate_limits(limits)
        wall = {}
        with TemporaryDirectory() as temp:
            record = {
                "context": context,
                "legs": collect(legs, Path(temp), wall),
                "wall": wall,
            }
        check_wall(wall, legs)
        verify(record, context, legs)
        if mode == "run":
            record["limits"] = limits
            record["python"] = json.loads(os.environ["PYTHON_WALL"])
        record["producer"] = os.environ["GITHUB_JOB"]
        if (
            record["producer"] in ("checks", "build-and-test")
            and os.environ.get("COST_PRIMARY") == "true"
        ):
            code = cost_report(
                [record], context, legs, workload, True, collect_only=mode == "run"
            )
            if code == 1:
                return 1
            with open(os.environ["GITHUB_OUTPUT"], "a") as out:
                print("confirm=" + str(code == 3).lower(), file=out)
        if "GITHUB_OUTPUT" in os.environ:
            encoded = base64.b64encode(
                zlib.compress(json.dumps(record).encode())
            ).decode()
            with open(os.environ["GITHUB_OUTPUT"], "a") as out:
                print("reports=" + encoded, file=out)
        return
    if mode == "fast-final":
        first, second = map(decode, (os.environ["REPORTS"], os.environ["CONFIRMATION"]))
        compare_reports(first, second, context, legs)
        if [first["producer"], second["producer"]] != [
            "build-and-test",
            "fast-confirmation",
        ]:
            raise ValueError("Wrong fast producers")
        return cost_report([first, second], context, legs, workload, False)
    if mode not in ("gate", "shadow"):
        raise ValueError("Unknown evidence mode")
    screen(event, payload)
    record = decode(os.environ["REPORTS"])
    verify(record, context, legs)
    scan_sources()
    if mode == "shadow":
        candidate = decode(os.environ["CANDIDATE"])
        compare_reports(record, candidate, context, legs)
        if candidate["limits"] != workflow_limits():
            raise ValueError("Candidate workflow limits differ from checkout")
        validate_limits(candidate["limits"])
        check_wall(candidate["wall"], legs)
    else:
        validate_limits(record["limits"])
        check_wall(record["wall"], legs)
        platform_receipt(
            api(f"repos/WasalX/wasalx-platform/actions/jobs/{PLATFORM['id']}")
        )
        external = selector["PLATFORM_NATIVE_TESTS"]
        if git("diff", "--name-only", PIN, "HEAD", "--", *sorted(external)):
            raise ValueError("Native contracts differ from the platform receipt")
        if os.environ["GITHUB_JOB"] == "candidate-gate":
            # A proposed policy is data for the isolated shadow only.
            return int(
                cost_report([record], context, legs, workload, True, shadow=True) == 1
            )
        records = [record]
        names = ["checks"]
        result = os.environ["CONFIRMATION_RESULT"]
        if result == "success":
            second = decode(os.environ["CONFIRMATION"])
            compare_reports(record, second, context, legs)
            records.append(second)
            names.append("confirmation")
        elif result != "skipped" or os.environ.get("CONFIRMATION"):
            raise ValueError("Failed or unexpected confirmation")
        if [r["producer"] for r in records] != names:
            raise ValueError("Wrong cost producers")
        print(json.dumps(observation_ids(rows, int(context[3]), head, names)))
        return cost_report(records, context, legs, workload, False)


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1]))
    except (ValueError, KeyError, TypeError, ArithmeticError) as error:
        print(json.dumps(dict(status="INVALID", error=str(error))))
        sys.exit(2)
