// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 WasalX
import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'

const guard = fileURLToPath(
  new URL('../scripts/check-copyright-headers.mjs', import.meta.url),
)
const approved = 'Copyright (c) 2026 WasalX'
const holder = 'Unapproved Fixture Holder'
const unapproved = `Copyright (c) 2026 ${holder}`

function runGuard(t, files) {
  const directory = mkdtempSync(join(tmpdir(), 'zammad-copyright-'))
  t.after(() => rmSync(directory, { recursive: true }))
  for (const [file, lines] of Object.entries(files)) {
    mkdirSync(join(directory, dirname(file)), { recursive: true })
    writeFileSync(join(directory, file), lines.join('\n') + '\n')
  }
  const options = { cwd: directory, encoding: 'utf8', windowsHide: true }
  execFileSync('git', ['init', '--quiet'], options)
  execFileSync('git', ['add', '--all'], options)
  const { status, stdout, stderr } = spawnSync(process.execPath, [guard], {
    ...options,
    timeout: 60_000,
  })
  return { status, stdout, stderr }
}

const passes = { status: 0, stdout: '', stderr: '' }
const rejects = (...findings) => ({
  status: 1,
  stdout: '',
  stderr: findings
    .map((finding) => `${finding}: unapproved copyright header\n`)
    .join(''),
})

for (const file of ['COPYING', 'zammad-package/LICENSE']) {
  test(`${file} is not exempt from the copyright guard`, (t) => {
    assert.deepEqual(
      runGuard(t, { [file]: [unapproved] }),
      rejects(`${file}:1`),
    )
  })
}

// Each value holds the fixture lines and the line that must be reported.
const rejected = {
  'hash marker': [[`## ${unapproved}`], 1],
  'slash marker': [[`/// ${unapproved}`], 1],
  'HTML comment': [[`<!-- ${unapproved} -->`], 1],
  'block comment': [[`/* ${unapproved} */`], 1],
  'trailing slash comment': [[`run() // ${unapproved}`], 1],
  'trailing hash comment': [[`run # ${unapproved}`], 1],
  'trailing block comment': [[`run() /* ${unapproved} */`], 1],
  'trailing HTML comment': [[`<br /> <!-- ${unapproved} -->`], 1],
  'trailing SQL comment': [[`SELECT 1 -- ${unapproved}`], 1],
  'trailing comment without a year': [[`run() // Copyright ${holder}`], 1],
  'trailing comment after a string': [[`run('#') // ${unapproved}`], 1],
  'trailing comment after an apostrophe': [
    [`<p>don't</p> <!-- (c) 2026 ${holder}'s -->`],
    1,
  ],
  'letter c mark': [[`# (c) 2026 ${holder}`], 1],
  'upper-case letter C mark': [[`/* (C) 2026 ${holder} */`], 1],
  'trailing letter c mark': [[`run() // (c) 2026 ${holder}`], 1],
  '© mark': [[`# © 2026 ${holder}`], 1],
  '© mark without a year': [[`// © ${holder}`], 1],
  'trailing © mark': [[`run() // © 2026 ${holder}`], 1],
  'SPDX tag': [[`# SPDX-FileCopyrightText: 2026 ${holder}`], 1],
  'trailing SPDX tag': [[`run() // SPDX-FileCopyrightText: 2026 ${holder}`], 1],
  'REM marker': [[`REM ${unapproved}`], 1],
  '@rem marker': [[`@rem ${unapproved}`], 1],
  'dnl marker': [[`dnl ${unapproved}`], 1],
  'trailing dnl marker': [[`AC_INIT dnl (c) 2026 ${holder}`], 1],
  'ERB comment': [[`<%# ${unapproved} %>`], 1],
  'Jinja comment': [[`{# ${unapproved} #}`], 1],
  docstring: [[`"""${unapproved}"""`], 1],
  'docstring with a © mark': [[`"""© 2026 ${holder}"""`], 1],
  'indented holder in line comments': [[`# ${approved}`, `#   ${holder}`], 2],
  'indented holder in a block comment': [
    [`/* ${approved}`, ` *     ${holder}`, ' */'],
    2,
  ],
  'indented holder in an HTML comment': [
    [`<!-- ${approved}`, `       ${holder} -->`],
    2,
  ],
  'year on the continuation line': [
    [`// ${approved}`, `// 2024-2026 ${holder}`],
    2,
  ],
  '"and" on the continuation line': [[`// ${approved}`, `// and ${holder}`], 2],
  'holder below a trailing comment': [
    [`run() // ${approved}`, `// and ${holder}`],
    2,
  ],
}

// Runs the guard once and gives each shape its own subtest.
async function checkShapes(t, shapes) {
  const files = Object.fromEntries(
    Object.values(shapes).map(([lines], index) => [`shape-${index}`, lines]),
  )
  const { status, stderr } = runGuard(t, files)
  const findings = stderr.split('\n').filter(Boolean)
  for (const [index, [shape, [, line]]] of Object.entries(shapes).entries()) {
    const file = `shape-${index}`
    await t.test(shape, () => {
      assert.deepEqual(
        findings.filter((finding) => finding.startsWith(`${file}:`)),
        line ? [`${file}:${line}: unapproved copyright header`] : [],
      )
    })
  }
  const expected = Object.values(shapes).filter(([, line]) => line).length
  assert.equal(findings.length, expected)
  assert.equal(status, expected ? 1 : 0)
}

test('the copyright guard rejects every unapproved header shape', (t) =>
  checkShapes(t, rejected))

const accepted = {
  'line comment': [`// ${approved}`],
  'block comment': [`/* ${approved} */`],
  'HTML comments': [`<!-- ${approved} -->`, `<!-- ${approved} --!>`],
  'ERB comments': [`<%# ${approved} %>`, `<%# ${approved} -%>`],
  'Jinja comments': [`{# ${approved} #}`, `{#- ${approved} -#}`],
  docstrings: [`"""${approved}"""`, `'''${approved}'''`],
  'letter markers': [`REM ${approved}`, `dnl ${approved}`],
  'trailing comment': [`run() // ${approved}`],
  'description below the header': [
    `# ${approved}`,
    '# Schedules one delivery for each article',
    '# and keeps the order.',
  ],
  'block comment body below the header': [
    '/*',
    ` * ${approved}`,
    ' * Renders the sidebar.',
    ' */',
  ],
  'indented comment below the header': [
    `# ${approved}`,
    '    # Runs before each delivery.',
  ],
  'indented code below the header': [
    `<!-- ${approved} -->`,
    '     <template>',
    `# ${approved}`,
    '    run',
  ],
}
const ordinaryCode = {
  strings: [
    "const mark = '(c)'",
    "const label = '(c) 2026 Example'",
    'const comment = "// (c) 2026 Example"',
    'const hash = "# © 2026 Example"',
    "const quoted = 'it\\'s # © 2026 Example'",
    'const tag = `# SPDX-FileCopyrightText: 2026 Example`',
    "  '(c) 2026 Example',",
    "  '© 2026 Example',",
    "  '©',",
  ],
  'identifiers and calls': [
    'const next = (c) => c + 2026',
    'items.map((c) => c.id) // (c) is one conversation',
    'render(c) // 2026 rows',
    'const copyrightHeader = readCopyright(c)',
    'copyright_notice = (c)',
    'margin: 1rem;',
  ],
  'comments about copyright': [
    'node check.mjs # copyright headers are checked here',
    '// Shows the copyright notice',
    '# Options: (a) keep, (b) drop, (c) ask',
  ],
  'rendered text': ['<p>© 2026 Example</p>', '<a href="#">© 2026 Example</a>'],
}

const withoutFindings = (fixtures) =>
  Object.fromEntries(
    Object.entries(fixtures).map(([shape, lines]) => [shape, [lines]]),
  )

test('the copyright guard accepts approved headers in every comment form', (t) =>
  checkShapes(t, withoutFindings(accepted)))

test('the copyright guard ignores ordinary code', (t) =>
  checkShapes(t, withoutFindings(ordinaryCode)))

test('the copyright guard stays fast on very long lines', (t) => {
  const long = 200_000
  assert.deepEqual(
    runGuard(t, {
      fixture: [
        `x${' '.repeat(long)}x`,
        `x ${'"\\'.repeat(long)} © x`,
        `x '${'©'.repeat(long)}'`,
        `x ${"'#',".repeat(long)} '©'`,
        `x ${'rem '.repeat(long)}x © x`,
      ],
    }),
    passes,
  )
})
