import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { delimiter, join } from 'node:path'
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
    '**/test*.py',
    '**/*_test.py',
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

// These contracts belong to the platform image compatibility runner.
const platformNativeTests: string[] = JSON.parse(
  execFileSync(
    'python3',
    [
      '-I',
      '-B',
      '-c',
      'import json, runpy; print(json.dumps(sorted(runpy.run_path(".github/actions/ci-selection.py")["PLATFORM_NATIVE_TESTS"])))',
    ],
    { cwd: repository, encoding: 'utf8' },
  ),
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
  on: Record<string, { branches?: string[]; types?: string[] }>
  permissions: Record<string, string>
  concurrency?: unknown
  jobs: Record<
    string,
    {
      concurrency?: unknown
      if?: string
      uses?: string
      'runs-on'?: string
      permissions?: Record<string, string>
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
        uses?: string
        env?: Record<string, string>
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
        // Psych reads an unquoted "on" key as boolean true.
        `puts JSON.generate(ARGV.to_h do |file|
          workflow = YAML.safe_load_file(file, aliases: true)
          workflow['on'] = workflow.delete(true) if workflow.key?(true)
          [File.basename(file), workflow]
        end)`,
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

test('CI calls CodeQL independently on main pushes and full-suite runs', () => {
  const workflows = readWorkflows()
  const caller = workflows['ci.yml'].jobs.codeql
  assert(caller, 'CodeQL must be called by CI')
  assert.equal(caller.needs, undefined)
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

test('Tier 3 checks open scanning alerts after CodeQL succeeds', () => {
  const gate = readWorkflows()['ci.yml'].jobs['code-scanning-gate']
  assert(gate, 'the code-scanning gate is missing')
  assert.equal(
    gate.if,
    "${{ github.event_name == 'schedule' || (github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main') }}",
  )
  assert.deepEqual(gate.needs, ['codeql'])
  assert.equal(gate['runs-on'], 'ubuntu-slim')
  assert.equal(gate['timeout-minutes'], 3)
  assert.equal(gate['continue-on-error'], undefined)
  assert.deepEqual(gate.permissions, {
    contents: 'read',
    'security-events': 'read',
  })
  assert.equal(
    gate.steps?.[0].uses,
    'actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1',
  )
  assert.deepEqual(gate.steps?.[0].with, { 'persist-credentials': false })
  assert.equal(gate.steps?.[1].run, 'bash scripts/check-code-scanning.sh')
  assert.deepEqual(gate.steps?.[1].env, { GH_TOKEN: '${{ github.token }}' })

  const { classes } = JSON.parse(read('.github/critical-paths.json'))
  assert(
    classes['repo-settings-branch-protection-and-release-gates'].includes(
      'scripts/check-code-scanning.sh',
    ),
  )
})

test('CI refreshes the PR gate when labels are added or removed', () => {
  const { types } = readWorkflows()['ci.yml'].on.pull_request
  assert.ok(types?.includes('labeled'))
  assert.ok(types?.includes('unlabeled'))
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

test('Tier 1 selects suites after checkout and retains full qualification', () => {
  const checks = readWorkflows()['ci.yml'].jobs.checks
  const steps = checks.steps ?? []
  const selector = steps.findIndex((step) => step.id === 'suites')
  assert(selector > 0, 'suite selection must run after checkout')
  assert(
    steps
      .slice(0, selector)
      .some((step) => step.uses?.startsWith('actions/checkout@')),
  )
  assert.equal(steps[selector].if, "github.event_name == 'pull_request'")
  assert.equal(
    steps[selector].env?.REVIEW_BASE,
    '${{ github.event.pull_request.base.sha }}',
  )
  assert.ok(
    steps[selector].run?.includes(
      'git show "$REVIEW_BASE:.github/actions/ci-selection.py"',
    ),
  )
  assert.ok(
    steps[selector].run?.includes(
      'python3 -I -B "$RUNNER_TEMP/base-selection.py"',
    ),
  )
  const shadow = steps.find((step) => step.id === 'shadow')
  assert.equal(shadow?.if, steps[selector].if)
  assert.equal(shadow?.run, 'python3 -I -B .github/actions/ci-selection.py')
  const flags = (id: string) =>
    ['package', 'ruby', 'components']
      .map((suite) => '${{ steps.' + id + '.outputs.' + suite + ' }}')
      .join(',')
  assert.equal(checks.outputs?.['base-plan'], flags('suites'))
  assert.equal(checks.outputs?.['shadow-plan'], flags('shadow'))
  const run = (command: string) =>
    steps.find((step) => step.run?.includes(command))
  const whenSelected = (suite: string) =>
    'steps.suites.outputs.' + suite + " != 'false'"

  const prepare = steps.find(
    (step) => step.name === 'Load protected evidence rules',
  )
  assert.ok(
    prepare?.run?.includes('git show "$BASE:.github/actions/ci-evidence.py"'),
  )
  assert.doesNotMatch(prepare.run, /BASE=/u)
  const evidence = steps.find((step) => step.id === 'evidence')
  assert.equal(evidence?.run, 'python3 -I -B "$RUNNER_TEMP/ci-evidence.py" run')
  assert.equal(evidence.if, undefined)
  assert.equal(checks.outputs?.reports, '${{ steps.evidence.outputs.reports }}')
  assert.equal(
    run('ci-evidence.py shadow')?.env?.REPORTS,
    '${{ steps.evidence.outputs.reports }}',
  )
  const candidate = steps.find((step) => step.id === 'candidate')
  assert.equal(
    candidate?.run,
    'python3 -I -B .github/actions/ci-evidence.py run',
  )
  assert.equal(
    candidate?.env?.WASALX_TEST_NATIVE_ROOT,
    evidence.env?.WASALX_TEST_NATIVE_ROOT,
  )
  assert.equal(
    checks.outputs?.candidate,
    "${{ steps.runner-changes.outputs.changed == 'false' && steps.evidence.outputs.reports || steps.candidate.outputs.reports }}",
  )
  assert.equal(
    run('ci-evidence.py shadow')?.env?.CANDIDATE,
    '${{ steps.candidate.outputs.reports }}',
  )
  const gateSteps = readWorkflows()['ci.yml'].jobs['ci-gate'].steps!
  assert.ok(
    gateSteps.some(
      (step) => step.name === 'Require the critical-path review verdict',
    ),
  )
  assert.ok(
    gateSteps.every(
      (step) => !step.run?.includes(' .github/actions/ci-evidence.py'),
    ),
  )
  const changes = steps.find((step) => step.id === 'runner-changes')
  assert.equal(changes?.if, "github.event_name == 'pull_request'")
  assert.ok(
    changes.run?.includes(
      'git diff --name-only "$BASE" "$GITHUB_SHA" -- .github/actions/ci-evidence.py .github/actions/ci-selection.py',
    ),
  )
  assert.equal(candidate.if, "steps.runner-changes.outputs.changed == 'true'")
  assert.equal(run('ci-evidence.py shadow')?.if, candidate.if)
  const isolated = readWorkflows()['ci.yml'].jobs['candidate-gate']
  assert.deepEqual(isolated.needs, ['checks'])
  assert.equal(isolated.if, "github.event_name == 'pull_request'")
  assert.deepEqual(isolated.permissions, {
    actions: 'read',
    contents: 'read',
    'pull-requests': 'read',
  })
  const shadowGate = isolated.steps?.find(
    (step) => step.run === 'python3 -I -B .github/actions/ci-evidence.py gate',
  )
  assert.equal(
    shadowGate?.env?.REPORTS,
    '${{ needs.checks.outputs.candidate }}',
  )
  const gate = readWorkflows()['ci.yml'].jobs['ci-gate'].steps?.find((step) =>
    step.run?.endsWith('ci-evidence.py" gate'),
  )
  assert.equal(gate?.env?.REPORTS, '${{ needs.checks.outputs.reports }}')
  assert.equal(gate?.if, undefined)
  assert.ok(
    read('.github/actions/ci-evidence.py').includes('"--fail-if-no-match"'),
  )
  assert.equal(
    steps.find((step) => step.name === 'Fetch platform test contracts')?.if,
    whenSelected('package'),
  )
  assert.equal(
    steps.find(
      (step) => step.name === 'Supply the pinned native transport sources',
    )?.if,
    whenSelected('package'),
  )
  for (const command of [
    'pnpm run zammad:package',
    'pnpm --filter @wasalx/zammad-frontend-test --fail-if-no-match run typecheck',
  ]) {
    const step = run(command)
    assert(step, command)
    assert.equal(step.if, undefined, command)
  }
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
  const { analyze: codeql } = timings.jobs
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
  assert.equal(
    analyze['timeout-minutes'],
    Math.max(3, Math.ceil((slowest * 1.5) / 60)),
  )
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
      'pnpm --filter @wasalx/zammad-frontend-test --fail-if-no-match run typecheck',
      'python3 -I -B .github/actions/ci-evidence.py fast',
    ],
  )
})

const policyPin = '0c415b795f020aa7d1a088e6be3324c66766b3fb'
const readOnly = { contents: 'read' }
const writePR = { ...readOnly, 'pull-requests': 'write' }
const writeLanes = { ...writePR, actions: 'write' }
const policyCallers = [
  [
    'label-sync.yml',
    'sync',
    ['schedule', 'workflow_dispatch'],
    { ...readOnly, issues: 'write' },
  ],
  [
    'lane-writer.yml',
    'reconcile',
    ['push', 'schedule', 'workflow_dispatch'],
    writeLanes,
  ],
  [
    'pr-hygiene-report.yml',
    'report',
    ['pull_request'],
    { ...readOnly, 'pull-requests': 'read' },
  ],
  ['pr-hygiene.yml', 'hygiene', ['push', 'schedule'], writePR],
  ['promote.yml', 'promote', ['pull_request', 'schedule'], writeLanes],
] as const

test('shared policy callers pin the matching workflow and scope writes to the expected events', () => {
  const workflows = readWorkflows()
  for (const [file, workflow] of Object.entries(workflows)) {
    assert(!Object.hasOwn(workflow.on, 'pull_request_target'), file)
  }
  for (const [file, id, events, permissions] of policyCallers) {
    const workflow = workflows[file]
    assert.ok(workflow, file)
    assert.deepEqual(Object.keys(workflow.on).sort(), events, file)
    if (Object.hasOwn(workflow.on, 'push'))
      assert.deepEqual(workflow.on.push?.branches, ['main'], file)
    assert.deepEqual(
      workflow.permissions,
      id === 'promote' ? {} : readOnly,
      file,
    )
    assert.deepEqual(Object.keys(workflow.jobs), [id], file)
    const job = workflow.jobs[id]
    assert.equal(
      job.uses,
      `OpsTechs3-Platform/ci-workflows/.github/workflows/${file}@${policyPin}`,
      file,
    )
    assert.deepEqual(job.permissions, permissions, file)
    assert(!Object.hasOwn(job, 'secrets'), file)
  }
  assert.deepEqual(workflows['promote.yml'].on.pull_request.types, [
    'closed',
    'converted_to_draft',
  ])
})

test('lane settings retain native PR CI and start with an unbound ledger', () => {
  const settings = JSON.parse(read('.github/ci-settings.json'))
  assert.equal(settings.pr_workflow, 'ci.yml')
  assert.equal(settings.dispatch_pr_workflow, false)
  assert.equal(settings.lane_cap, 3)
  assert.deepEqual(
    Object.keys(settings.lane_paths).sort(),
    [...settings.lanes].sort(),
  )
  for (const lane of settings.lanes) {
    const paths = settings.lane_paths[lane]
    assert.ok(Array.isArray(paths) && paths.length > 0, lane)
    for (const path of paths)
      assert.ok(typeof path === 'string' && path.trim(), lane)
  }
  assert.deepEqual(settings.lane_paths['lane:backend'], ['*'])
  assert.ok(
    settings.lane_paths['lane:frontend'].includes(
      'zammad-package/app/frontend/*',
    ),
  )
  assert.ok(settings.lane_paths['lane:ci'].includes('.github/workflows/*'))
  assert.deepEqual(JSON.parse(read('.github/lane-state.json')), {
    comment_id: null,
  })
  assert.throws(() => read('.github/labels.json'), { code: 'ENOENT' })
})

test('workflow concurrency supersedes runs of the same PR and older Tier 2 main runs', () => {
  const { 'main-fast.yml': fastGuard, ...workflows } = readWorkflows()
  assert.deepEqual(fastGuard.concurrency, {
    group: 'wasalx-addon-tier-2-main',
    'cancel-in-progress': true,
  })

  for (const [file, workflow] of Object.entries(workflows)) {
    if (file === 'promote.yml') {
      assert.deepEqual(workflow.concurrency, {
        group: '${{ github.workflow }}-${{ github.run_id }}',
        'cancel-in-progress': false,
      })
      continue
    }
    if (policyCallers.some(([caller]) => file === caller)) {
      // The reusable writers serialize their own work.
      assert.deepEqual(
        workflow.concurrency,
        file === 'pr-hygiene-report.yml'
          ? {
              group:
                'wasalx-run-pr-hygiene-report-pr-${{ github.event.pull_request.number }}',
              'cancel-in-progress': true,
            }
          : undefined,
        file,
      )
      continue
    }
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
    'codeql',
    'pr-checks',
    'source-style-report',
  ])
  assert.equal(jobs['pr-checks'].if, "github.event_name == 'pull_request'")
  assert.deepEqual(jobs['ci-gate'].needs, [
    'checks',
    'candidate-gate',
    'confirmation',
    'pr-checks',
    'codeql',
    'code-scanning-gate',
  ])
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
  assert.equal(timeout, Math.max(3, Math.ceil(timing.p95_minutes * 1.5)))
  const setup = timing.pre_consolidation_report.setup_p95_seconds
  assert(timeout * 60 > reportLimit * 60 + setup)
})

test('ci-gate fits consecutive recoverable API reads within the 3m cap', () => {
  const gate = readWorkflows()['ci.yml'].jobs['ci-gate']
  const timeout = gate['timeout-minutes'] ?? 0
  const gateTiming = JSON.parse(read('.github/ci-timings.json')).jobs['ci-gate']
  assert.equal(timeout, Math.max(3, Math.ceil(gateTiming.p95_minutes * 1.5)))
  const deadline = timeout * 60
  const fourRecoveries = 4 * (5 + 1 + 10)
  assert(
    deadline > fourRecoveries,
    'ci-gate must fit four successful retries and their first attempts (64s)',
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
})

test('ci-gate accepts only the required results for each event and ref', () => {
  const gate = readWorkflows()['ci.yml'].jobs['ci-gate'].steps?.[0]
  assert(gate?.run)
  const run = gate.run
  const main = 'refs/heads/main'
  const results = ['success', 'failure', 'skipped', 'cancelled', ''] as const
  const events = [
    [
      'pull_request',
      'refs/pull/12/merge',
      'success',
      'success',
      'skipped',
      'skipped',
    ],
    ['push', main, 'skipped', '', 'success', 'skipped'],
    ['schedule', main, 'skipped', '', 'success', 'success'],
    ['workflow_dispatch', main, 'skipped', '', 'success', 'success'],
  ] as const
  function requireResult(values: Record<string, string>, expected: number) {
    const result = spawnSync('bash', ['-c', run], {
      env: { ...process.env, ...values },
      encoding: 'utf8',
      windowsHide: true,
    })
    assert.equal(result.status, expected, JSON.stringify(values))
  }
  for (const [event, ref, pr, review, codeql, scanning] of events) {
    const values = {
      EVENT: event,
      GITHUB_REF: ref,
      CHECKS: 'success',
      CANDIDATE_GATE: event === 'pull_request' ? 'success' : 'skipped',
      PR_CHECKS: pr,
      DEPENDENCY_REVIEW: review,
      CODEQL: codeql,
      CODE_SCANNING_GATE: scanning,
    }
    requireResult({ ...values, EVENT: 'merge_group' }, 1)
    requireResult({ ...values, EVENT: 'unknown' }, 1)
    if (event === 'workflow_dispatch') {
      for (const invalidRef of ['refs/heads/work', 'refs/tags/example', '']) {
        requireResult({ ...values, GITHUB_REF: invalidRef }, 1)
      }
    }
    for (const result of results) {
      if (result !== 'success') requireResult({ ...values, CHECKS: result }, 1)
      if (result !== values.CANDIDATE_GATE)
        requireResult({ ...values, CANDIDATE_GATE: result }, 1)
      if (result !== review)
        requireResult({ ...values, DEPENDENCY_REVIEW: result }, 1)
      const prAccepted =
        result === pr || (event === 'pull_request' && result === 'failure')
      requireResult({ ...values, PR_CHECKS: result }, prAccepted ? 0 : 1)
      for (const scanningResult of results) {
        requireResult(
          { ...values, CODEQL: result, CODE_SCANNING_GATE: scanningResult },
          result === codeql && scanningResult === scanning ? 0 : 1,
        )
      }
    }
  }
  assert.equal(gate.env?.CANDIDATE_GATE, '${{ needs.candidate-gate.result }}')
  assert.equal(gate.env?.CODEQL, '${{ needs.codeql.result }}')
  assert.equal(
    gate.env?.CODE_SCANNING_GATE,
    '${{ needs.code-scanning-gate.result }}',
  )
})

type ApiFailure = [status: number, diagnostic?: string]

function checkScanning(
  response: string,
  failures: ApiFailure[] = [],
  sourced = false,
) {
  const directory = mkdtempSync(join(tmpdir(), 'zammad-code-scanning-'))
  try {
    const calls = join(directory, 'calls')
    const delays = join(directory, 'delays')
    writeFileSync(calls, '')
    writeFileSync(delays, '')
    writeFileSync(
      join(directory, 'gh'),
      [
        '#!/usr/bin/env bash',
        'printf "%s\\n" "$*" >> "$SCANNING_CALLS"',
        'attempt=$(wc -l < "$SCANNING_CALLS")',
        'if [[ -f "$SCANNING_CALLS.$attempt" ]]; then',
        '  { read -r status; cat >&2; } < "$SCANNING_CALLS.$attempt"',
        '  printf "%s\\n" "fixture partial response"',
        '  exit "$status"',
        'fi',
        'printf "%s\\n" "$SCANNING_RESPONSE"',
      ].join('\n') + '\n',
      { mode: 0o700 },
    )
    writeFileSync(
      join(directory, 'sleep'),
      '#!/usr/bin/env bash\nprintf "%s\\n" "$*" >> "$SCANNING_DELAYS"\n',
      { mode: 0o700 },
    )
    for (const [index, [status, diagnostic = '']] of failures.entries()) {
      writeFileSync(calls + '.' + (index + 1), status + '\n' + diagnostic)
    }
    const script = 'scripts/check-code-scanning.sh'
    const result = spawnSync(
      'bash',
      sourced
        ? [
            '-euo',
            'pipefail',
            '-c',
            'source "$1"; [[ ! -s "$SCANNING_CALLS" ]]; require_clean_code_scanning',
            'bash',
            script,
          ]
        : [script],
      {
        cwd: repository,
        env: {
          ...process.env,
          PATH: directory + delimiter + process.env.PATH,
          GITHUB_REPOSITORY: 'fixture/addon',
          SCANNING_CALLS: calls,
          SCANNING_DELAYS: delays,
          SCANNING_RESPONSE: response,
        },
        encoding: 'utf8',
        timeout: 10_000,
        windowsHide: true,
      },
    )
    return {
      ...result,
      calls: readFileSync(calls, 'utf8').trim().split('\n').filter(Boolean),
      delays: readFileSync(delays, 'utf8').trim().split('\n').filter(Boolean),
    }
  } finally {
    rmSync(directory, { recursive: true, force: true })
  }
}

const alertRequest =
  'api --paginate --slurp repos/fixture/addon/code-scanning/alerts?state=open&per_page=100'

function scanningAlert(
  number: number,
  security: string | null,
  severity: string | null,
) {
  return {
    number,
    rule: { id: 'fixture-rule', security_severity_level: security, severity },
    most_recent_instance: { message: { text: 'fixture alert message' } },
  }
}

test('code-scanning accepts empty pages and nonblocking alerts', () => {
  const alerts = [
    scanningAlert(1, 'medium', 'warning'),
    scanningAlert(2, 'low', 'note'),
    scanningAlert(3, null, null),
  ]
  for (const pages of [[[]], [alerts]]) {
    const result = checkScanning(JSON.stringify(pages), [], true)
    assert.equal(result.status, 0, result.stderr)
    assert.equal(result.stdout.trim(), '0 open blocking code-scanning alerts.')
    assert.deepEqual(result.calls, [alertRequest])
    assert.deepEqual(result.delays, [])
  }
})

test('code-scanning blocks case-insensitive high, critical and error alerts on any page', () => {
  const result = checkScanning(
    JSON.stringify([
      [scanningAlert(1, 'low', 'warning')],
      [
        scanningAlert(2, 'HIGH', 'warning'),
        scanningAlert(3, 'Critical', 'note'),
        scanningAlert(4, 'low', 'ERROR'),
      ],
    ]),
  )
  assert.equal(result.status, 1, result.stderr)
  const [count, ...summaries] = result.stdout.trim().split('\n')
  assert.equal(count, '3 open blocking code-scanning alerts.')
  assert.deepEqual(
    summaries.map((summary) => JSON.parse(summary)),
    [
      { number: 2, rule: 'fixture-rule', severity: ['high'] },
      { number: 3, rule: 'fixture-rule', severity: ['critical'] },
      { number: 4, rule: 'fixture-rule', severity: ['error'] },
    ],
  )
  assert.doesNotMatch(result.stderr, /fixture alert message/u)
  assert.deepEqual(result.calls, [alertRequest])
})

test('code-scanning retries only transient errors with bounded backoff', () => {
  const server: ApiFailure = [1, 'gh: fixture server error (HTTP 502)']
  const network: ApiFailure = [
    1,
    'Get "https://example.invalid": connection reset',
  ]
  const cases: Array<[ApiFailure[], number, number, string[]]> = [
    [[server, network], 0, 3, ['1', '2']],
    [[[124]], 0, 2, ['1']],
    [[[137]], 0, 2, ['1']],
    [[server, server, server], 1, 3, ['1', '2']],
    [[[1, 'gh: fixture body (HTTP 403)']], 1, 1, []],
    [[[1, 'gh: fixture body (HTTP 404)']], 1, 1, []],
    [[[124, 'gh: fixture timed out (HTTP 429)']], 1, 1, []],
    [[[1, 'gh: fixture permanent failure']], 1, 1, []],
  ]
  for (const [failures, status, attempts, delays] of cases) {
    const result = checkScanning('[[]]', failures)
    assert.equal(result.status, status, JSON.stringify(failures))
    assert.deepEqual(result.calls, Array(attempts).fill(alertRequest))
    assert.deepEqual(result.delays, delays)
    if (status)
      assert.match(result.stderr, /Could not read open code-scanning alerts/u)
    assert.doesNotMatch(
      result.stdout + result.stderr,
      /fixture (?:body|server|timed|permanent|partial response)/u,
    )
  }
})

test('code-scanning rejects malformed JSON, incomplete pages and invalid alert metadata', () => {
  const alert = scanningAlert(1, null, null)
  const invalid = [
    '',
    '[[]] broken',
    '[[]] [[]]',
    '[]',
    '{}',
    '[null]',
    '[[null]]',
    '[[{"number":1e999,"rule":{"id":"fixture-rule"}}]]',
    JSON.stringify([[{ ...alert, number: 0 }]]),
    JSON.stringify([[{ ...alert, number: 1.5 }]]),
    JSON.stringify([[{ ...alert, number: '1' }]]),
    JSON.stringify([[{ ...alert, rule: { ...alert.rule, id: '' } }]]),
    JSON.stringify([
      [{ ...alert, rule: { ...alert.rule, security_severity_level: false } }],
    ]),
    JSON.stringify([[{ ...alert, rule: { ...alert.rule, severity: [] } }]]),
  ]
  for (const response of invalid) {
    const result = checkScanning(response)
    assert.equal(result.status, 1, response)
    assert.match(result.stderr, /Invalid code-scanning alert response/u)
    assert.deepEqual(result.calls, [alertRequest])
    assert.deepEqual(result.delays, [])
  }
})

function ciOwnedTests() {
  const steps = readWorkflows()['ci.yml'].jobs.checks.steps ?? []
  const owned: string[] = []
  if (
    steps.some(
      ({ run }) =>
        run?.split('\n')[0] ===
        'python3 -I -B "$RUNNER_TEMP/ci-evidence.py" python | tee "$RUNNER_TEMP/python.log"',
    )
  ) {
    for (const file of tracked(repository, 'tests/test*.py')) {
      if (/^tests\/test[\p{L}\p{N}_]*\.py$/u.test(file)) owned.push(file)
    }
  }
  if (
    steps.some(
      ({ run }) => run === 'python3 -I -B "$RUNNER_TEMP/ci-evidence.py" run',
    )
  ) {
    const plan: Record<string, string[]> = JSON.parse(
      execFileSync(
        'python3',
        [
          '-I',
          '-B',
          '-c',
          'import json,runpy; api=runpy.run_path(".github/actions/ci-evidence.py"); print(json.dumps(api["plan"]({"package","ruby","components"}), default=sorted))',
        ],
        { cwd: repository, encoding: 'utf8' },
      ),
    )
    owned.push(...plan.node, ...plan.package, ...plan.ruby)
    const contracts = packageRubyTests(read('tests/zammad-package.test.ts'))
    assert.deepEqual(contracts.sort(), plan.contracts)
    owned.push(...contracts)
    const componentDir = 'tests/zammad-sidebar-component'
    const include =
      /^\s*include: \[([^\]]+)\]/mu.exec(
        read(componentDir + '/vitest.config.ts'),
      )?.[1] ?? ''
    const files = quoted(include).map((file) => componentDir + '/' + file)
    assert.deepEqual(files.sort(), plan.components)
    owned.push(...files)
  }
  return owned
}

function assertOwned(tests: string[], owned: string[]) {
  const missing = tests.filter((file) => !owned.includes(file))
  assert.deepEqual(
    missing,
    [],
    'Tests missing a CI runner or allowlist entry: ' + missing.join(', '),
  )
  assert.deepEqual(
    [...owned].sort(),
    [...tests].sort(),
    'Duplicate or stale test assignments',
  )
}

test('ownership requires exact file identity and multiplicity', () => {
  const files = ['a.test.ts', 'b.test.ts']
  assertOwned(files, [...files])
  for (const plan of [
    ['a.test.ts', 'c.test.ts'],
    ['a.test.ts', 'a.test.ts'],
    [...files, 'b.test.ts'],
    [...files, 'stale.test.ts'],
  ])
    assert.throws(() => assertOwned(files, plan))
})

test('gate rejects a relaxed selector and accepts a full fallback', () => {
  const step = readWorkflows()['ci.yml'].jobs['ci-gate'].steps?.find(
    (step) => step.name === 'Compare suite decisions',
  )
  assert.ok(step?.run)
  assert.equal(step.if, "github.event_name == 'pull_request'")
  assert.deepEqual(step.env, {
    BASE_PLAN: '${{ needs.checks.outputs.base-plan }}',
    SHADOW_PLAN: '${{ needs.checks.outputs.shadow-plan }}',
  })
  const compare = (base: string, shadow: string) =>
    spawnSync('bash', ['-eo', 'pipefail', '-c', step.run!], {
      env: { BASE_PLAN: base, SHADOW_PLAN: shadow },
    }).status
  const full = 'true,true,true'
  assert.equal(compare(full, full), 0)
  assert.equal(compare('false,true,false', 'false,true,false'), 0)
  for (const plan of ['true,false,true', '', 'true,true', 'true,true,unknown'])
    assert.equal(compare(full, plan), 1)
  assert.equal(compare(',,', ',,'), 1)
})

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
  assertOwned(files, [...owned, ...platformNativeTests])
  for (const file of platformNativeTests) {
    assert.match(file, /^tests\/[^/]+-native\.rb$/u)
    assert.ok(
      files.includes(file) && !owned.includes(file),
      'Stale test allowlist entry: ' + file,
    )
  }
})

test('test ownership rejects a new tracked file with no runner', (t) => {
  const directory = mkdtempSync(join(tmpdir(), 'zammad-test-ownership-'))
  t.after(() => rmSync(directory, { recursive: true }))
  const unowned = [
    'test_unreferenced_guard_fixture.py',
    'testunreferencedguardfixture.py',
    'unreferenced-guard-fixture.test.ts',
    'unreferenced_guard_fixture_test.py',
  ]
  for (const file of unowned) writeFileSync(join(directory, file), '')
  git(directory, 'init', '--quiet')
  git(directory, 'add', '--', ...unowned)
  assert.throws(() => assertOwned(trackedTests(directory), ciOwnedTests()), {
    message: /^Tests missing a CI runner or allowlist entry:/u,
    actual: unowned,
  })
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

test('pnpm cache uses exact input keys and reports verified restores', () => {
  const action = read('.github/actions/ci-pnpm/action.yml')
  assert(!action.includes('restore-keys:'))
  for (const input of [
    'pnpm-lock.yaml',
    'pnpm-workspace.yaml',
    '**/package.json',
    'patches/**',
    'node --version',
    'pnpm --version',
    'ci-evidence.py cache',
  ]) {
    assert(action.includes(input), input)
  }
  assert(
    read('.github/workflows/ci.yml').includes(
      'steps.pnpm-cache.outputs.integrity',
    ),
  )
})
