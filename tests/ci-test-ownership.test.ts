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
      concurrency?: {
        group: string
        queue: string
        'cancel-in-progress': boolean
      }
      if?: string
      uses?: string
      strategy?: {
        matrix: { include?: Array<{ language: string; slot: string }> }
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

test('every hosted job queues in one of the add-on’s two slots', () => {
  const slots = new Set()
  for (const [file, workflow] of Object.entries(readWorkflows())) {
    for (const [id, job] of Object.entries(workflow.jobs)) {
      const name = file + ':' + id
      if (job.uses) {
        assert.equal(job.concurrency, undefined, name + ' holds no runner slot')
        continue
      }
      assert(job.concurrency, name + ' must have a job-level slot')
      const { group, queue, 'cancel-in-progress': cancel } = job.concurrency
      assert.equal(queue, 'max', name)
      assert.equal(cancel, false, name)
      const groups =
        group === '${{ matrix.slot }}'
          ? job.strategy?.matrix.include?.map(({ slot }) => slot)
          : [group]
      assert(groups?.length, name + ' must declare hosted slots')
      for (const slot of groups) {
        assert.match(slot, /^wasalx-slot-0[12]$/u, name)
        slots.add(slot)
      }
    }
  }
  assert.equal(slots.size, 2)
})

test('CodeQL enters the add-on slots after the CI gate', () => {
  const workflows = readWorkflows()
  const caller = workflows['ci.yml'].jobs.codeql
  assert(caller, 'PR and main-push CodeQL must be called by CI')
  assert.deepEqual(caller.needs, ['ci-gate'])
  assert.equal(caller.uses, './.github/workflows/codeql.yml')
  assert.equal(
    caller.if,
    [
      '${{ !cancelled() &&',
      "(github.event.schedule == '17 3 * * 0' || github.event_name == 'push' ||",
      "(github.event_name == 'pull_request' && github.base_ref == 'main')) }}",
    ].join(' '),
  )
})

test('nightly checks and weekly CodeQL use the same caller as PR and main-push checks', () => {
  const ciTriggers = read('.github/workflows/ci.yml').split('permissions:')[0]
  const callee = read('.github/workflows/codeql.yml').split('permissions:')[0]
  assert.match(
    ciTriggers,
    /^  schedule:\r?\n    - cron: "17 3 \* \* 0"\r?\n    - cron: "17 3 \* \* 1-6"\r?\n  workflow_dispatch:\r?$/mu,
    'the CI caller must schedule the suite every night and allow a manual run',
  )
  assert.match(callee, /^  workflow_call:/mu)
  assert.doesNotMatch(callee, /^  (?:schedule|pull_request|push):/mu)

  const { checks, 'ci-gate': gate } = readWorkflows()['ci.yml'].jobs
  assert.equal(checks.if, undefined)
  assert.equal(gate.if, 'always()')
})

test('CodeQL splits the four languages across the two add-on slots', () => {
  const analyze = readWorkflows()['codeql.yml']?.jobs.analyze
  assert(analyze, 'CodeQL analysis job is missing')
  assert.equal(analyze.concurrency?.group, '${{ matrix.slot }}')
  assert.deepEqual(analyze.strategy?.matrix, {
    include: [
      { language: 'ruby', slot: 'wasalx-slot-01' },
      { language: 'javascript-typescript', slot: 'wasalx-slot-01' },
      { language: 'actions', slot: 'wasalx-slot-02' },
      { language: 'python', slot: 'wasalx-slot-02' },
    ],
  })
  const timings = JSON.parse(read('.github/ci-timings.json'))
  const { codeql } = timings.jobs
  assert.equal(timings.workflow, '.github/workflows/ci.yml')
  assert.equal(codeql.workflow, '.github/workflows/codeql.yml')
  const seconds: Record<string, number> = codeql.p95_seconds_by_language
  assert.deepEqual(
    Object.keys(seconds).sort(),
    analyze.strategy?.matrix.include?.map(({ language }) => language).sort(),
  )
  const durations = Object.values(seconds)
  assert(durations.every((value) => Number.isSafeInteger(value) && value > 0))
  const slowest = Math.max(...durations)
  assert.equal(codeql.p95_minutes, slowest / 60)
  assert.equal(analyze['timeout-minutes'], Math.ceil((slowest * 5) / (4 * 60)))
})

test('workflow concurrency supersedes only runs of the same pull request', () => {
  for (const [file, workflow] of Object.entries(readWorkflows())) {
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

test('PR work starts with one job on each slot', () => {
  const { jobs } = readWorkflows()['ci.yml']
  const initialJobs = Object.values(jobs).filter((job) => !job.needs)
  assert.deepEqual(initialJobs.map((job) => job.concurrency?.group).sort(), [
    'wasalx-slot-01',
    'wasalx-slot-02',
  ])
  assert.equal(jobs['pr-checks'].if, "github.event_name == 'pull_request'")
  assert.deepEqual(jobs['ci-gate'].needs, ['checks', 'pr-checks'])
})

test('pr-checks fits a slow dependency review and the advisory report', () => {
  const job = readWorkflows()['ci.yml'].jobs['pr-checks']
  const review = job.steps?.[0]['timeout-minutes']
  const report = job.steps?.at(-1)?.['timeout-minutes']
  assert(review && report)
  const deadline = (job['timeout-minutes'] ?? 0) * 60
  const observedOtherWork = 138 - 2
  const slowReview = 50
  assert(slowReview < review * 60)
  assert(
    deadline > observedOtherWork + slowReview,
    'pr-checks must fit the observed work plus a successful 50s review (186s)',
  )

  const timings = JSON.parse(read('.github/ci-timings.json')).jobs['pr-checks']
  const setup = timings.pre_consolidation_report.setup_p95_seconds
  const combinedBudget = (review + report) * 60 + Math.ceil(setup * 1.25) + 5
  assert(
    deadline > combinedBudget,
    'pr-checks must fit both step budgets and setup',
  )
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
  assert(prChecks, 'combined PR job is missing')
  assert.equal(prChecks['continue-on-error'], true)
  assert.equal(prChecks.steps?.[0].id, 'dependency-review')
  assert.equal(prChecks.steps?.[0]['continue-on-error'], true)
  assert.equal(prChecks.steps?.[0]['timeout-minutes'], 1)
  assert.deepEqual(prChecks.steps?.[0].with, { 'fail-on-severity': 'high' })
  assert.equal(
    prChecks.outputs?.['dependency-review'],
    '${{ steps.dependency-review.outcome }}',
  )
  assert.equal(
    prChecks.steps?.at(-1)?.run?.trim(),
    'python3 -B scripts/check-source-style.py report',
  )
  assert.equal(prChecks.steps?.at(-1)?.['timeout-minutes'], 2)
  assert.equal(prChecks.steps?.at(-1)?.['continue-on-error'], true)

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
    ['merge_group', 'success', 'skipped', '', 0],
    ['merge_group', 'success', 'success', 'success', 1],
    ['schedule', 'success', 'skipped', '', 0],
    ['schedule', 'failure', 'skipped', '', 1],
    ['workflow_dispatch', 'success', 'skipped', '', 0],
    ['workflow_dispatch', 'cancelled', 'skipped', '', 1],
  ] as const
  for (const [event, checks, pr, review, expected] of cases) {
    const result = spawnSync('bash', ['-c', gate.run], {
      env: {
        ...process.env,
        EVENT: event,
        CHECKS: checks,
        PR_CHECKS: pr,
        DEPENDENCY_REVIEW: review,
      },
      encoding: 'utf8',
      windowsHide: true,
    })
    assert.equal(result.status, expected, [event, checks, pr, review].join(':'))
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
