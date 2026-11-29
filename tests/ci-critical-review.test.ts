import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'

test('ci-gate requires a reviewer GO for risk paths', async (t) => {
  const root = new URL('../', import.meta.url)
  const read = (file: string) => readFileSync(new URL(file, root), 'utf8')
  const ruby = `
    gate = YAML.safe_load_file('.github/workflows/ci.yml', aliases: true).fetch('jobs').fetch('ci-gate')
    puts JSON.generate(gate.fetch('steps').find { |step| step['name'] == 'Require the critical-path review verdict' })
  `
  const step = JSON.parse(
    execFileSync('ruby', ['-rjson', '-ryaml', '-e', ruby], {
      cwd: root,
      encoding: 'utf8',
    }),
  )
  assert.equal(
    step.if,
    "github.event_name == 'pull_request' || github.event_name == 'merge_group'",
  )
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
  const cases = [
    ['package source without a GO', packageSource, [], missing],
    ['same package source change with an exact-head GO', packageSource, [go]],
    [
      'GO from an unlisted account',
      packageSource,
      [{ ...go, user: { id: 123 } }],
      missing,
    ],
    [
      'route and permission change without a GO',
      'zammad-package/app/frontend/apps/desktop/pages/wasalx-groups/routes.ts',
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
      'tracked package change without a GO',
      'build/zammad/wasalx-0.5.36.zpm',
      [],
      missing,
    ],
    [
      'compatibility metadata change without a GO',
      'zammad-package/compatibility-artifacts.json',
      [],
      missing,
    ],
    [
      'historical source change without a GO',
      'historical-source/0.5.36/config/routes/wasalx.rb',
      [],
      missing,
    ],
    ['workspace change without a GO', 'pnpm-workspace.yaml', [], missing],
    [
      'queued package source without a GO',
      packageSource,
      [],
      missing,
      'merge_group',
    ],
    [
      'queued package source with a GO on the PR head',
      packageSource,
      [go],
      undefined,
      'merge_group',
    ],
    ['docs-only change without a GO', 'README.md', []],
  ] as const
  for (const [name, path, comments, failure, event = 'pull_request'] of cases) {
    await t.test(name, () => {
      const queued = event === 'merge_group'
      const eventPayload = queued
        ? { merge_group: mergeGroup }
        : { pull_request: pr }
      writeFileSync(eventPath, JSON.stringify(eventPayload))
      const files = [[{ filename: path, status: 'modified' }]]
      writeFileSync(
        fixture,
        JSON.stringify({
          graphql: queueEntry,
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
