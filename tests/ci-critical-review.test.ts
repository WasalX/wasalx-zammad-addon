import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import {
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { join, relative, sep } from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'

const root = new URL('../', import.meta.url)
const read = (file: string) => readFileSync(new URL(file, root), 'utf8')

function workflowStep(job: string, name: string) {
  const ruby = `
    job = YAML.safe_load_file('.github/workflows/ci.yml', aliases: true).fetch('jobs').fetch(ARGV[0])
    puts JSON.generate(job.fetch('steps').find { |step| step['name'] == ARGV[1] })
  `
  return JSON.parse(
    execFileSync('ruby', ['-rjson', '-ryaml', '-e', ruby, job, name], {
      cwd: root,
      encoding: 'utf8',
    }),
  )
}

test('native accessibility fixture inventory matches its provenance manifest', () => {
  const fixture = 'tests/fixtures/zammad-native-accessibility'
  const fixturePath = fileURLToPath(new URL(fixture, root))
  const frontend = join(fixturePath, 'app', 'frontend')
  const { files } = JSON.parse(read(fixture + '/source.json'))
  const actual = readdirSync(frontend, { recursive: true, withFileTypes: true })
    .filter((entry) => !entry.isDirectory())
    .map((entry) => relative(fixturePath, join(entry.parentPath, entry.name)))
    .map((path) => path.split(sep).join('/'))
  assert.deepEqual(actual.sort(), Object.keys(files).sort())
})

test('verifier parity ignores formatting and detects logic drift', (t) => {
  const step = workflowStep('checks', 'Check critical review verifier parity')
  const directory = mkdtempSync(join(tmpdir(), 'critical-review-parity-'))
  t.after(() => rmSync(directory, { recursive: true, force: true }))
  const fixture = join(directory, 'platform.py')
  const gh = '#!/bin/sh\ncat "$PLATFORM_FIXTURE"\n'
  writeFileSync(join(directory, 'gh'), gh, { mode: 0o755 })
  const source = read('.github/critical-review.py')
  const args = ['-e', '-o', 'pipefail', '-c', step.run]
  const compare = (content: string) => {
    writeFileSync(fixture, content)
    const result = spawnSync(step.shell, args, {
      cwd: root,
      encoding: 'utf8',
      env: {
        ...process.env,
        PATH: `${directory}:${process.env.PATH}`,
        RUNNER_TEMP: directory,
        PLATFORM_VERIFIER_SHA: step.env.PLATFORM_VERIFIER_SHA,
        PLATFORM_FIXTURE: fixture,
      },
    })
    assert.ifError(result.error)
    return result
  }
  const formatted = compare('\n' + source)
  assert.equal(formatted.status, 0, formatted.stderr)
  const drifted = compare(source + '\nprint("Unexpected verifier output")\n')
  assert.equal(drifted.status, 1, drifted.stdout + drifted.stderr)
  assert.match(drifted.stderr, /differs from the pinned platform verifier/u)
})

test('ci-gate requires a reviewer GO for risk paths', async (t) => {
  const step = workflowStep(
    'ci-gate',
    'Require the critical-path review verdict',
  )
  assert.equal(step.if, "github.event_name == 'pull_request'")
  assert.equal(step.shell, 'bash')
  assert.equal(step['continue-on-error'], undefined)

  const directory = mkdtempSync(join(tmpdir(), 'critical-review-'))
  t.after(() => rmSync(directory, { recursive: true, force: true }))
  const fixture = join(directory, 'responses.json')
  const eventPath = join(directory, 'event.json')
  writeFileSync(
    join(directory, 'gh'),
    [
      '#!/usr/bin/env bash',
      'set -euo pipefail',
      'test "$1" = api',
      'shift',
      'if [[ -n "$REVIEW_RETRY_ENDPOINT" && ( "${!#}" == "$REVIEW_RETRY_ENDPOINT" || "$1" == "$REVIEW_RETRY_ENDPOINT" ) ]]; then',
      '  printf "attempt\\n" >> "$REVIEW_FIXTURE.attempts"',
      '  if [[ "$REVIEW_RETRY_MODE" == always || $(wc -l < "$REVIEW_FIXTURE.attempts") == 1 ]]; then',
      '    printf "partial response\\n"',
      '    exit 124',
      '  fi',
      'fi',
      'if [[ "$1" == graphql ]]; then',
      '  jq -e .graphql "$REVIEW_FIXTURE"',
      'elif [[ "${2:-}" == --jq ]]; then',
      '  jq -e --arg key "$1" \'.[$key]\' "$REVIEW_FIXTURE" | jq -r "$3"',
      'else',
      '  jq -er --arg key "${!#}" \'.[$key]\' "$REVIEW_FIXTURE"',
      'fi',
    ].join('\n'),
    { mode: 0o755 },
  )

  const sleepScript = '#!/usr/bin/env bash\n[[ "$*" == 1 ]]\n'
  writeFileSync(join(directory, 'sleep'), sleepScript, { mode: 0o755 })
  const base = 'a'.repeat(40)
  const head = 'b'.repeat(40)
  const candidate = 'c'.repeat(40)
  const repository = 'example/addon'
  const repo = `repos/${repository}`
  const pr = {
    number: 1,
    state: 'open',
    changed_files: 1,
    head: { sha: head },
    base: { ref: 'main', sha: base },
  }
  const queueRef = `refs/heads/gh-readonly-queue/main/pr-1-${head}`
  const mergeGroup = {
    base_ref: 'refs/heads/main',
    base_sha: base,
    head_ref: queueRef,
    head_sha: candidate,
  }
  const queueEntry = {
    data: {
      repository: {
        pullRequest: {
          headRefOid: head,
          mergeQueueEntry: {
            baseCommit: { oid: base },
            headCommit: { oid: candidate },
          },
        },
      },
    },
  }

  const policyPath = '.github/critical-paths.json'
  const scriptPath = '.github/critical-review.py'
  const policy = JSON.parse(read(policyPath))
  const script = read(scriptPath)
  assert.deepEqual(policy.reviewerAccountIds, [357558349])
  const go = {
    id: 1,
    body: `VERDICT: GO ${head}`,
    user: { id: policy.reviewerAccountIds[0] },
  }
  const packageSource = 'zammad-package/package-source.json'
  const missing = /needs a VERDICT: GO/u
  const relaxed = structuredClone(policy)
  delete relaxed.classes.production
  const additive = structuredClone(policy)
  additive.classes.production.push('new/file')
  const policyCases = [
    ['deleted policy even with GO', null, [go], /Candidate policy/u],
    ['relaxed policy even with GO', relaxed, [go], /Candidate policy/u],
    [
      'candidate cannot authorize its own reviewer',
      { ...policy, reviewerAccountIds: [123] },
      [go],
      /Candidate policy/u,
    ],
    ['additive policy without GO', additive, [], missing],
    ['additive policy with GO', additive, [go], undefined],
  ] as const
  const cases = [
    ...policyCases.map(
      ([name, proposed, comments, failure]) =>
        [
          name,
          policyPath,
          comments,
          failure,
          'pull_request',
          '',
          'once',
          proposed,
        ] as const,
    ),
    ...[
      '.github/ci-timings.json',
      '.github/ci-settings.json',
      '.github/test-inventory.json',
      '.github/ci-exceptions.json',
      '.github/actions/ci-evidence.py',
      '.github/evidence/results.json',
      'scripts/check-changed.py',
      'tests/zammad-package.test.ts',
      'tests/zammad-sidebar-component/vitest.config.ts',
      'tests/zammad-sidebar-component/tsconfig.json',
    ].map((path) => [path + ' without GO', path, [], missing] as const),
    ['package source without a GO', packageSource, [], missing],
    ['same package source change with an exact-head GO', packageSource, [go]],
    [
      'GO from an unlisted account',
      packageSource,
      [{ ...go, user: { id: 123 } }],
      missing,
    ],
    [
      'server route and permission change without a GO',
      'zammad-package/config/routes/wasalx.rb',
      [],
      missing,
    ],
    [
      'membership permission change without a GO',
      'zammad-package/lib/wasalx/membership_access.rb',
      [],
      missing,
    ],
    [
      'secrets and delegation change without a GO',
      'zammad-package/lib/wasalx/portal_delegation.rb',
      [],
      missing,
    ],
    [
      'tracked package change without a GO',
      'build/zammad/wasalx-0.5.36.zpm',
      [],
      missing,
    ],
    [
      'workflow gate change without a GO',
      '.github/workflows/ci.yml',
      [],
      missing,
    ],
    [
      'code-scanning gate script without a GO',
      'scripts/check-code-scanning.sh',
      [],
      missing,
    ],
    [
      'outbound message admission change without a GO',
      'zammad-package/app/models/ticket/article/enqueue_communicate_wasalx_job.rb',
      [],
      missing,
    ],
    [
      'reply preview authorization change without a GO',
      'zammad-package/lib/wasalx/reply_preview.rb',
      [],
      missing,
    ],
    [
      'source style gate script without a GO',
      'scripts/check-source-style.py',
      [],
      missing,
    ],
    ['selector test without a GO', 'tests/test_ci_selection.py', [], missing],
    [
      'routine frontend UI route change without a GO',
      'zammad-package/app/frontend/apps/desktop/pages/wasalx-groups/routes.ts',
      [],
    ],
    [
      'routine frontend view change without a GO',
      'zammad-package/app/frontend/apps/desktop/pages/wasalx-groups/views/WasalxGroups.vue',
      [],
    ],
    [
      'compatibility metadata change without a GO',
      'zammad-package/compatibility-artifacts.json',
      [],
    ],
    [
      'historical source change without a GO',
      'historical-source/0.5.36/config/routes/wasalx.rb',
      [],
    ],
    ['workspace change without a GO', 'pnpm-workspace.yaml', [], missing],
    ['Zammad compatibility pin without a GO', 'zammad-upstream.json', []],
    [
      'Zammad accessibility fixture without a GO',
      'tests/fixtures/zammad-native-accessibility/source.json',
      [],
    ],
    ['docs-only change without a GO', 'SECURITY.md', []],
    ['root package.json dependency update without a GO', 'package.json', []],
    [
      'sidebar package.json dependency update without a GO',
      'tests/zammad-sidebar-component/package.json',
      [],
    ],
    ['Prettier config change without a GO', '.prettierrc.json', [], missing],
    ['Stylelint config change without a GO', '.stylelintrc.json', [], missing],
    [
      'base policy directory read recovers after one timeout',
      packageSource,
      [go],
      undefined,
      'pull_request',
      `${repo}/contents/.github?ref=${base}`,
    ],
    [
      'verifier API read recovers after one timeout',
      packageSource,
      [go],
      undefined,
      'pull_request',
      `${repo}/pulls/1/files?per_page=100`,
    ],
    [
      'verifier API read fails closed after both attempts',
      packageSource,
      [go],
      /Critical review gate failed/u,
      'pull_request',
      `${repo}/pulls/1/files?per_page=100`,
      'always',
    ],
  ] as const
  for (const [
    name,
    path,
    comments,
    failure,
    event = 'pull_request',
    retryEndpoint = '',
    retryMode = 'once',
    proposed = policy,
  ] of cases) {
    await t.test(name, () => {
      const queued = event === 'merge_group'
      const eventPayload = queued
        ? { merge_group: mergeGroup }
        : { pull_request: pr }
      writeFileSync(eventPath, JSON.stringify(eventPayload))
      writeFileSync(fixture + '.attempts', '')
      const deleted = proposed === null
      const files = [
        [{ filename: path, status: deleted ? 'removed' : 'modified' }],
      ]
      writeFileSync(
        fixture,
        JSON.stringify({
          graphql: queueEntry,
          [`${repo}/contents/.github?ref=${candidate}`]: [
            ...(deleted ? [] : [{ name: 'critical-paths.json', type: 'file' }]),
            { name: 'critical-review.py', type: 'file' },
          ],
          [`${repo}/contents/${policyPath}?ref=${candidate}`]: deleted
            ? null
            : proposed,
          [`${repo}/contents/.github?ref=${base}`]: [
            { name: 'critical-paths.json', type: 'file' },
            { name: 'critical-review.py', type: 'file' },
          ],
          [`${repo}/contents/${policyPath}?ref=${base}`]: policy,
          [`${repo}/contents/${scriptPath}?ref=${base}`]: script,
          [`${repo}/pulls/1`]: pr,
          [`${repo}/pulls/1/files?per_page=100`]: files,
          [`${repo}/issues/1/comments?per_page=100`]: [comments],
        }),
      )
      const args = ['-e', '-o', 'pipefail', '-c', step.run]
      const result = spawnSync(step.shell, args, {
        encoding: 'utf8',
        env: {
          ...process.env,
          PATH: `${directory}:${process.env.PATH}`,
          GH_TOKEN: '',
          REVIEW_FIXTURE: fixture,
          REVIEW_RETRY_ENDPOINT: retryEndpoint,
          REVIEW_RETRY_MODE: retryMode,
          REVIEW_BASE: base,
          RUNNER_TEMP: directory,
          GITHUB_EVENT_NAME: event,
          GITHUB_EVENT_PATH: eventPath,
          GITHUB_REPOSITORY: repository,
          GITHUB_REF: queued ? queueRef : 'refs/pull/1/merge',
          GITHUB_SHA: candidate,
        },
      })
      assert.ifError(result.error)
      const expected = failure ? 1 : 0
      assert.equal(result.status, expected, result.stdout + result.stderr)
      if (retryEndpoint) {
        assert.equal(
          readFileSync(fixture + '.attempts', 'utf8'),
          'attempt\nattempt\n',
        )
        assert.match(result.stderr, /Review API read failed \(exit 124/u)
      }
      if (failure) {
        assert.match(result.stderr, failure)
      } else if (comments.length) {
        assert.match(result.stdout, /is covered by the GO/u)
      } else {
        assert.match(result.stdout, /changes no listed critical paths/u)
      }
    })
  }
})

const dependencySections = new Set([
  'dependencies',
  'devDependencies',
  'optionalDependencies',
  'peerDependencies',
])

const expectedManifestContracts: Record<string, Record<string, unknown>> = {
  'package.json': {
    name: '@wasalx/zammad-addon',
    version: '0.0.0',
    private: true,
    type: 'module',
    license: 'AGPL-3.0-only',
    packageManager: 'pnpm@11.16.0',
    scripts: {
      format: 'prettier --write',
      'format:check': 'prettier --check',
      'zammad:package': 'node scripts/build-zammad-package.mjs',
      'test:package':
        'node --experimental-strip-types --test tests/zammad-package.test.ts tests/ci-test-ownership.test.ts',
      'test:components':
        'pnpm --filter @wasalx/zammad-frontend-test --fail-if-no-match test',
      'check:changed': 'python3 -I -B scripts/check-changed.py',
    },
  },
  'tests/zammad-sidebar-component/package.json': {
    name: '@wasalx/zammad-frontend-test',
    version: '0.0.0',
    private: true,
    type: 'module',
    scripts: {
      test: 'vitest run --config vitest.config.ts',
      typecheck: 'tsc --noEmit',
    },
  },
}

function assertPackageManifestContract(manifests: Record<string, unknown>) {
  assert.deepEqual(
    Object.keys(manifests).sort(),
    Object.keys(expectedManifestContracts).sort(),
    'Tracked package.json inventory must match the reviewed manifest contract',
  )
  for (const [file, manifest] of Object.entries(manifests)) {
    assert.ok(
      manifest && typeof manifest === 'object' && !Array.isArray(manifest),
      `${file} must parse to a JSON object`,
    )
    const rest: Record<string, unknown> = {}
    for (const [key, value] of Object.entries(manifest)) {
      if (dependencySections.has(key)) {
        assert.ok(
          value && typeof value === 'object' && !Array.isArray(value),
          `${file}:${key} must be a dependency map`,
        )
        for (const [pkg, range] of Object.entries(value)) {
          assert.equal(
            typeof range,
            'string',
            `${file}:${key}.${pkg} must be a version string`,
          )
          assert.ok(
            range.trim().length > 0,
            `${file}:${key}.${pkg} must be non-empty`,
          )
        }
        continue
      }
      rest[key] = value
    }
    assert.deepEqual(
      rest,
      expectedManifestContracts[file],
      `${file} non-dependency fields require critical-path review`,
    )
  }
}

test('package manifests keep gate scripts and config outside routine dependency bumps', () => {
  const files = execFileSync(
    'git',
    ['ls-files', '-z', '--', ':(glob)package.json', ':(glob)**/package.json'],
    { cwd: root, encoding: 'utf8' },
  )
    .split('\0')
    .filter(Boolean)
  const manifests = Object.fromEntries(
    files.map((file) => [
      file,
      JSON.parse(read(file)) as Record<string, unknown>,
    ]),
  )
  assertPackageManifestContract(manifests)

  // Routine dependency bumps stay accepted without modifying this critical test.
  const bumped = structuredClone(manifests)
  ;(bumped['package.json'].devDependencies as Record<string, string>).prettier =
    '3.10.2'
  ;(
    bumped['tests/zammad-sidebar-component/package.json']
      .devDependencies as Record<string, string>
  ).vitest = '5.1.3'
  assertPackageManifestContract(bumped)

  const rootScripts = structuredClone(manifests)
  ;(rootScripts['package.json'].scripts as Record<string, string>)[
    'test:package'
  ] = 'true'
  assert.throws(
    () => assertPackageManifestContract(rootScripts),
    /non-dependency fields require critical-path review/u,
  )

  const changedManager = structuredClone(manifests)
  changedManager['package.json'].packageManager = 'pnpm@11.21.0'
  assert.throws(
    () => assertPackageManifestContract(changedManager),
    /non-dependency fields require critical-path review/u,
  )

  const embeddedPrettier = structuredClone(manifests)
  embeddedPrettier['package.json'].prettier = { semi: true }
  assert.throws(
    () => assertPackageManifestContract(embeddedPrettier),
    /non-dependency fields require critical-path review/u,
  )

  const embeddedStylelint = structuredClone(manifests)
  embeddedStylelint['package.json'].stylelint = { rules: {} }
  assert.throws(
    () => assertPackageManifestContract(embeddedStylelint),
    /non-dependency fields require critical-path review/u,
  )

  const sidebarTypecheck = structuredClone(manifests)
  ;(
    sidebarTypecheck['tests/zammad-sidebar-component/package.json']
      .scripts as Record<string, string>
  ).typecheck = 'true'
  assert.throws(
    () => assertPackageManifestContract(sidebarTypecheck),
    /non-dependency fields require critical-path review/u,
  )

  const extraManifest = {
    ...structuredClone(manifests),
    'scripts/package.json': { name: 'extra', private: true },
  }
  assert.throws(
    () => assertPackageManifestContract(extraManifest),
    /Tracked package\.json inventory must match/u,
  )

  const invalidDep = structuredClone(manifests)
  ;(invalidDep['package.json'].devDependencies as Record<string, unknown>).bad =
    123
  assert.throws(
    () => assertPackageManifestContract(invalidDep),
    /must be a version string/u,
  )
})
