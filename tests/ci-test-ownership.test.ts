import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'

const repository = fileURLToPath(new URL('../', import.meta.url))
const read = (file: string) => readFileSync(join(repository, file), 'utf8')
const git = (cwd: string, ...args: string[]) =>
  execFileSync('git', args, { cwd, encoding: 'utf8', windowsHide: true })
const tracked = (cwd: string, ...patterns: string[]) =>
  git(
    cwd,
    'ls-files',
    '-z',
    '--',
    ...patterns.map((pattern) => `:(glob)${pattern}`),
  )
    .split('\0')
    .filter(Boolean)
const trackedTests = (cwd: string) =>
  tracked(
    cwd,
    '**/*.test.*',
    '**/*.spec.*',
    'tests/**/*.rb',
    '**/*-test.rb',
    '**/*_test.rb',
    '**/test_*.rb',
    '**/*_spec.rb',
    '**/*-contract.rb',
    '**/*-native.rb',
  )
const quoted = (source: string) =>
  Array.from(source.matchAll(/["']([^"']+)["']/gu), ([, file]) => file)

const platformNativeTests = new Map(
  [
    'tests/portal-service-identity-native.rb',
    'tests/portal-service-identity-race-native.rb',
    'tests/portal-service-initialize-native.rb',
  ].map((file) => [
    file,
    "run by the WasalX platform's image compatibility test against the built Zammad image",
  ]),
)

function packageRubyTests(source: string) {
  const owned: string[] = []
  for (const [, , file] of source.matchAll(
    /^[ \t]*const result = spawnSync\(\s*(?:"ruby"|'ruby'),\s*\[\s*path\.join\(\s*workspace,\s*(["'])(tests\/[^"'\r\n]+\.rb)\1\s*,?\s*\)\s*,?\s*\]/gmu,
  )) {
    owned.push(file)
  }
  for (const [, files] of source.matchAll(
    /^for \(const file of \[([^\]]+)\]\) \{\s+test\([^\n]+\n\s+const result = spawnSync\((?:"ruby"|'ruby'), \[path\.join\(workspace, (?:"tests"|'tests'), file\)\]/gmu,
  )) {
    for (const file of quoted(files)) owned.push('tests/' + file)
  }
  return owned
}

type Workflow = {
  concurrency?: unknown
  jobs: Record<
    string,
    {
      concurrency?: unknown
      if?: string
      uses?: string
      strategy?: {
        matrix: { language: string[] }
      }
      'timeout-minutes'?: number
      needs?: string[]
      outputs?: Record<string, string>
      'continue-on-error'?: boolean
      steps?: Array<{
        id?: string
        name?: string
        run?: string
        with?: Record<string, unknown>
        'timeout-minutes'?: number
        'continue-on-error'?: boolean
      }>
    }
  >
}

function readWorkflows(): Record<string, Workflow> {
  const workflows = tracked(
    repository,
    '.github/workflows/*.yml',
    '.github/workflows/*.yaml',
  )
  return JSON.parse(
    execFileSync(
      'ruby',
      [
        '-rjson',
        '-ryaml',
        '-e',
        'puts JSON.generate(ARGV.to_h { |file| [File.basename(file), YAML.safe_load_file(file, aliases: true)] })',
        ...workflows,
      ],
      { cwd: repository, encoding: 'utf8', windowsHide: true },
    ),
  )
}

test('jobs use GitHub’s hosted-runner queue', () => {
  for (const [file, workflow] of Object.entries(readWorkflows())) {
    for (const [id, job] of Object.entries(workflow.jobs)) {
      assert.equal(
        job.concurrency,
        undefined,
        file + ':' + id + ' must use GitHub’s hosted-runner queue',
      )
    }
  }
})

test('CI calls CodeQL after the gate on main pushes and full-suite runs', () => {
  const workflows = readWorkflows()
  const caller = workflows['ci.yml'].jobs.codeql
  assert(caller, 'CodeQL must be called by CI')
  assert.deepEqual(caller.needs, ['ci-gate'])
  assert.equal(caller.uses, './.github/workflows/codeql.yml')
  assert.equal(
    caller.if,
    [
      '${{ !cancelled() &&',
      "(github.event_name == 'schedule' ||",
      "(github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main') ||",
      "github.event_name == 'push') }}",
    ].join(' '),
  )
})

test('the full suite uses the PR gate workflow on an unconditional daily schedule', () => {
  const ciTriggers = read('.github/workflows/ci.yml').split('permissions:')[0]
  const callee = read('.github/workflows/codeql.yml').split('permissions:')[0]
  assert.match(ciTriggers, /^  push: \{branches: \[main\]\}\r?$/mu)
  assert.doesNotMatch(ciTriggers, /^  merge_group:/mu)
  assert.match(
    ciTriggers,
    /^  schedule:\r?\n    - cron: "17 3 \* \* \*"\r?\n  workflow_dispatch:\r?$/mu,
    'the CI caller must schedule the suite every night and allow a manual run',
  )
  assert.match(callee, /^  workflow_call:/mu)
  assert.doesNotMatch(callee, /^  (?:schedule|pull_request|push):/mu)

  const { checks, 'ci-gate': gate } = readWorkflows()['ci.yml'].jobs
  assert.equal(checks.if, undefined)
  assert.equal(gate.if, 'always()')
})

test('CodeQL scans four languages within its measured budget', () => {
  const analyze = readWorkflows()['codeql.yml']?.jobs.analyze
  assert(analyze, 'CodeQL analysis job is missing')
  assert.deepEqual(analyze.strategy?.matrix.language, [
    'ruby',
    'javascript-typescript',
    'actions',
    'python',
  ])
  const timings = JSON.parse(read('.github/ci-timings.json'))
  const { codeql } = timings.jobs
  assert.equal(timings.workflow, '.github/workflows/ci.yml')
  assert.equal(codeql.workflow, '.github/workflows/codeql.yml')
  const seconds: Record<string, number> = codeql.p95_seconds_by_language
  assert.deepEqual(
    Object.keys(seconds).sort(),
    analyze.strategy?.matrix.language.toSorted(),
  )
  const durations = Object.values(seconds)
  assert(durations.every((value) => Number.isSafeInteger(value) && value > 0))
  const slowest = Math.max(...durations)
  assert.equal(codeql.p95_minutes, slowest / 60)
  assert.equal(analyze['timeout-minutes'], Math.ceil((slowest * 5) / (4 * 60)))
})

test('Tier 2 builds, typechecks and tests sidebar integration on every main push', () => {
  const workflow = read('.github/workflows/main-fast.yml')
  assert.match(
    workflow,
    /^on:\r?\n  push:\r?\n    branches: \[main\]\r?\n\r?\npermissions:/mu,
  )
  const guard = readWorkflows()['main-fast.yml'].jobs['build-and-test']
  assert.equal(guard.if, undefined)
  assert.equal(guard['continue-on-error'], undefined)
  assert.deepEqual(
    guard.steps?.flatMap((step) => (step.run ? [step.run] : [])),
    [
      'pnpm run zammad:package',
      'pnpm --filter @wasalx/zammad-frontend-test run typecheck',
      'pnpm run test:components --maxWorkers=4 --no-file-parallelism',
    ],
  )
})

test('workflow concurrency supersedes runs of the same PR and older Tier 2 main runs', () => {
  const { 'main-fast.yml': fastGuard, ...workflows } = readWorkflows()
  assert.deepEqual(fastGuard.concurrency, {
    group: 'wasalx-addon-tier-2-main',
    'cancel-in-progress': true,
  })

  for (const [file, workflow] of Object.entries(workflows)) {
    const name = file.replace(/\.ya?ml$/u, '')
    assert.deepEqual(
      workflow.concurrency,
      {
        group:
          'wasalx-run-' +
          name +
          "-${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) || format('run-{0}', github.run_id) }}",
        'cancel-in-progress': "${{ github.event_name == 'pull_request' }}",
      },
      file,
    )
  }
})

test('PR checks run independently before the CI gate', () => {
  const { jobs } = readWorkflows()['ci.yml']
  const initialJobs = Object.keys(jobs).filter((id) => !jobs[id].needs)
  assert.deepEqual(initialJobs.sort(), [
    'checks',
    'pr-checks',
    'source-style-report',
  ])
  assert.equal(jobs['pr-checks'].if, "github.event_name == 'pull_request'")
  assert.deepEqual(jobs['ci-gate'].needs, ['checks', 'pr-checks'])
})

test('dependency review and the advisory report each have room for setup', () => {
  const { jobs } = readWorkflows()['ci.yml']
  const review = jobs['pr-checks']
  const report = jobs['source-style-report']
  const reviewLimit = review.steps?.[0]['timeout-minutes']
  const reportLimit = report.steps?.at(-1)?.['timeout-minutes']
  assert(reviewLimit && reportLimit)
  assert((review['timeout-minutes'] ?? 0) > reviewLimit)

  const timing = JSON.parse(read('.github/ci-timings.json')).jobs[
    'source-style-report'
  ]
  const timeout = report['timeout-minutes'] ?? 0
  assert.equal(timeout, Math.ceil(timing.p95_minutes * 1.25))
  const setup = timing.pre_consolidation_report.setup_p95_seconds
  assert(timeout * 60 > reportLimit * 60 + setup)
})

test('ci-gate fits consecutive recoverable API reads', () => {
  const gate = readWorkflows()['ci.yml'].jobs['ci-gate']
  const deadline = (gate['timeout-minutes'] ?? 0) * 60
  const fourRecoveries = 4 * (5 + 1 + 10)
  assert(
    deadline > fourRecoveries,
    'ci-gate must fit four successful retries and their first attempts (64s)',
  )
  const shellReads = 2
  const verifierReads = 10
  assert(
    deadline > (shellReads + verifierReads) * 20,
    'ci-gate must leave setup time beyond the full API read budget',
  )
})

test('the gate requires dependency review independently of the advisory report', () => {
  const { jobs } = readWorkflows()['ci.yml']
  const prChecks = jobs['pr-checks']
  assert(prChecks, 'dependency review job is missing')
  assert.equal(prChecks.steps?.length, 1)
  assert.equal(prChecks['continue-on-error'], true)
  assert.equal(prChecks.steps?.[0].id, 'dependency-review')
  assert.equal(prChecks.steps?.[0]['continue-on-error'], true)
  assert.equal(prChecks.steps?.[0]['timeout-minutes'], 1)
  assert.deepEqual(prChecks.steps?.[0].with, { 'fail-on-severity': 'high' })
  assert.equal(
    prChecks.outputs?.['dependency-review'],
    '${{ steps.dependency-review.outcome }}',
  )
  const report = jobs['source-style-report']
  assert.equal(report.if, "github.event_name == 'pull_request'")
  assert.equal(report['continue-on-error'], true)
  assert(!jobs['ci-gate'].needs?.includes('source-style-report'))
  assert.equal(
    report.steps?.at(-1)?.run?.trim(),
    'python3 -B scripts/check-source-style.py report',
  )
  assert.equal(report.steps?.at(-1)?.['timeout-minutes'], 2)
  assert.equal(report.steps?.at(-1)?.['continue-on-error'], true)

  const gate = jobs['ci-gate'].steps?.find(
    (step) => step.name === 'Require checks and applicable dependency review',
  )
  assert(gate?.run)
  const cases = [
    ['pull_request', 'success', 'success', 'success', 0],
    ['pull_request', 'success', 'failure', 'success', 0],
    ['pull_request', 'failure', 'success', 'success', 1],
    ['pull_request', 'success', 'success', 'failure', 1],
    ['pull_request', 'success', 'success', 'skipped', 1],
    ['pull_request', 'success', 'success', '', 1],
    ['pull_request', 'success', 'skipped', '', 1],
    ['pull_request', 'success', 'cancelled', 'success', 1],
    ['push', 'success', 'skipped', '', 0],
    ['merge_group', 'success', 'skipped', '', 1],
    ['merge_group', 'success', 'success', 'success', 1],
    ['schedule', 'success', 'skipped', '', 0],
    ['schedule', 'failure', 'skipped', '', 1],
    ['workflow_dispatch', 'success', 'skipped', '', 0, 'refs/heads/main'],
    ['workflow_dispatch', 'cancelled', 'skipped', '', 1, 'refs/heads/main'],
    ['workflow_dispatch', 'success', 'skipped', '', 1, 'refs/heads/work'],
    ['workflow_dispatch', 'success', 'skipped', '', 1, 'refs/tags/example'],
    ['workflow_dispatch', 'success', 'skipped', '', 1, ''],
  ] as const
  for (const [event, checks, pr, review, expected, ref] of cases) {
    const result = spawnSync('bash', ['-c', gate.run], {
      env: {
        ...process.env,
        EVENT: event,
        GITHUB_REF: ref ?? 'refs/heads/main',
        CHECKS: checks,
        PR_CHECKS: pr,
        DEPENDENCY_REVIEW: review,
      },
      encoding: 'utf8',
      windowsHide: true,
    })
    assert.equal(
      result.status,
      expected,
      [event, ref, checks, pr, review].join(':'),
    )
  }
})

function ciOwnedTests() {
  const workflowRuns = Object.values(readWorkflows()).flatMap(({ jobs }) =>
    Object.values(jobs).flatMap(({ steps }) =>
      (steps ?? []).flatMap(({ run }) => (run ? [run] : [])),
    ),
  )
  const ciCommands = workflowRuns.flatMap((run) =>
    run.split(/\r?\n/u).map((line) => line.trim()),
  )
  const { scripts } = JSON.parse(read('package.json'))
  const commands = [
    ...ciCommands,
    ...ciCommands.flatMap((command) => {
      const script = /^pnpm (?:run )?([\w:-]+)(?:\s|$)/u.exec(command)?.[1]
      return script && Object.hasOwn(scripts, script)
        ? [scripts[script] as string]
        : []
    }),
  ]

  const owned = new Set<string>()
  for (const command of commands) {
    const [runner, ...args] = command.split(/\s+/u)
    if (runner === 'ruby' && args[0]) owned.add(args[0])
    const testFlag = args.indexOf('--test')
    if (runner === 'node' && testFlag !== -1) {
      for (const file of args.slice(testFlag + 1)) owned.add(file)
    }
  }

  const packageTest = 'tests/zammad-package.test.ts'
  if (owned.has(packageTest)) {
    for (const file of packageRubyTests(read(packageTest))) owned.add(file)
  }

  const componentDir = 'tests/zammad-sidebar-component'
  const component = JSON.parse(read(componentDir + '/package.json'))
  if (
    commands.includes('pnpm --filter ' + component.name + ' test') &&
    component.scripts.test === 'vitest run --config vitest.config.ts'
  ) {
    const include =
      /^\s*include: \[([^\]]+)\]/mu.exec(
        read(componentDir + '/vitest.config.ts'),
      )?.[1] ?? ''
    for (const file of quoted(include)) owned.add(componentDir + '/' + file)
  }
  return owned
}

function assertOwned(tests: string[], owned: Set<string>) {
  const missing = tests.filter(
    (file) => !owned.has(file) && !platformNativeTests.has(file),
  )
  assert.deepEqual(
    missing,
    [],
    'Tests missing a CI runner or allowlist entry: ' + missing.join(', '),
  )
}

test('package Ruby contracts have the same ownership before and after formatting', () => {
  const original = `
const result = spawnSync("ruby", [path.join(workspace, "tests/direct.rb")], {});
for (const file of ["first.rb", "second.rb"]) {
  test(file, () => {
    const result = spawnSync("ruby", [path.join(workspace, "tests", file)], {});
  });
}`
  const formatted = `
const result = spawnSync(
  'ruby',
  [
    path.join(
      workspace,
      'tests/direct.rb',
    ),
  ],
  {},
)
for (const file of [
  'first.rb',
  'second.rb',
]) {
  test(file, () => {
    const result = spawnSync('ruby', [path.join(workspace, 'tests', file)], {})
  })
}`
  const expected = ['tests/direct.rb', 'tests/first.rb', 'tests/second.rb']
  assert.deepEqual(packageRubyTests(original), expected)
  assert.deepEqual(packageRubyTests(formatted), expected)
})

test('tracked test files have a CI runner or a platform allowlist entry', () => {
  const files = trackedTests(repository)
  const owned = ciOwnedTests()
  assertOwned(files, owned)
  for (const [file, reason] of platformNativeTests) {
    assert.ok(
      reason && files.includes(file) && !owned.has(file),
      'Stale test allowlist entry: ' + file,
    )
  }
})

test('test ownership rejects a new tracked file with no runner', (t) => {
  const directory = mkdtempSync(join(tmpdir(), 'zammad-test-ownership-'))
  t.after(() => rmSync(directory, { recursive: true }))
  const file = 'unreferenced-guard-fixture.test.ts'
  writeFileSync(join(directory, file), '')
  git(directory, 'init', '--quiet')
  git(directory, 'add', '--', file)
  assert.throws(
    () => assertOwned(trackedTests(directory), ciOwnedTests()),
    /Tests missing a CI runner or allowlist entry: unreferenced-guard-fixture\.test\.ts/u,
  )
})

test('copyright guard rejects an unapproved source header', (t) => {
  const directory = mkdtempSync(join(tmpdir(), 'zammad-copyright-'))
  t.after(() => rmSync(directory, { recursive: true }))
  const guard = join(repository, 'scripts/check-copyright-headers.mjs')
  const file = 'copyright-fixture.mjs'
  const approved = 'Copyright (c) 2026 WasalX'
  git(directory, 'init', '--quiet')
  writeFileSync(
    join(directory, file),
    `// ${approved}\n<!-- ${approved} --!>\n`,
  )
  git(directory, 'add', '--', file)
  const options = {
    cwd: directory,
    encoding: 'utf8' as const,
    windowsHide: true,
    stdio: 'pipe' as const,
  }
  assert.equal(execFileSync(process.execPath, [guard], options), '')

  const unapproved = 'Copyright (c) 2026 Unapproved Fixture Holder'
  const headers = [
    '## ' + unapproved,
    '/// ' + unapproved,
    '<!-- ' + unapproved + ' -->',
    '/* ' + unapproved + ' */',
  ]
  writeFileSync(join(directory, file), headers.join('\n') + '\n')
  assert.throws(() => execFileSync(process.execPath, [guard], options), {
    status: 1,
    stderr: headers
      .map(
        (_, index) =>
          file + ':' + (index + 1) + ': unapproved copyright header\n',
      )
      .join(''),
  })
})
