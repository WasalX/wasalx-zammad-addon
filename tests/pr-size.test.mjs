import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import {
  appendFileSync,
  mkdtempDisposableSync,
  renameSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'

const script = fileURLToPath(new URL('../scripts/pr-size.mjs', import.meta.url))

test('PR size warns only above 1,000 counted lines', (t) => {
  const { path: cwd, remove } = mkdtempDisposableSync(join(tmpdir(), 'pr-size-'))
  t.after(remove)
  const env = {
    ...process.env,
    GIT_AUTHOR_DATE: '2000-01-01T00:00:00Z',
    GIT_COMMITTER_DATE: '2000-01-01T00:00:00Z',
  }
  const options = { cwd, env, encoding: 'utf8', windowsHide: true }
  const run = (command, ...args) => execFileSync(command, args, options)
  const git = (...args) => run('git', ...args).trim()
  const commit = (message) => {
    git('add', '-A')
    git(
      '-c',
      'user.name=Fixture',
      '-c',
      'user.email=fixture@example.com',
      '-c',
      'commit.gpgsign=false',
      'commit',
      '-qm',
      message,
    )
    return git('rev-parse', 'HEAD')
  }
  const write = (path, contents) => writeFileSync(join(cwd, path), contents)

  git('init', '-q')
  write(
    '.gitattributes',
    [
      'generated.txt linguist-generated',
      'generated-true.txt linguist-generated=true',
      'counted.txt linguist-generated=false',
      '',
    ].join('\n'),
  )
  write('edited.txt', 'before\nkeep\n')
  write('deleted.txt', 'one\n')
  write('old.txt', 'one\ntwo\n')
  const base = commit('base')

  write('edited.txt', 'after\nkeep\n')
  unlinkSync(join(cwd, 'deleted.txt'))
  renameSync(join(cwd, 'old.txt'), join(cwd, 'renamed file.txt'))
  write('generated.txt', 'generated\n'.repeat(1200))
  write('generated-true.txt', 'generated\n'.repeat(1200))
  write('binary.bin', Buffer.from('\0binary\n'.repeat(1200)))
  write('counted.txt', 'one\n'.repeat(997))
  const atLimit = commit('at limit')
  const atLimitOutput = run(process.execPath, script, base, atLimit)
  assert.equal(atLimitOutput, 'PR changes 1000 lines.\n')

  appendFileSync(join(cwd, 'counted.txt'), 'one more\n')
  const overLimit = commit('over limit')
  const warning = run(process.execPath, script, base, overLimit).trim()
  assert.equal(
    warning,
    '::warning::PR changes 1001 lines (limit 1000). Explain why it cannot be split in the PR description.',
  )
  t.diagnostic(warning)
})
