import { execFileSync } from 'node:child_process'

const limit = 1000
const [base, head] = process.argv.slice(2)

function git(args, input) {
  return execFileSync('git', args, {
    encoding: 'latin1',
    input,
    maxBuffer: 16 * 1024 * 1024,
    windowsHide: true,
  })
}

function changedLines() {
  const records = git([
    'diff',
    '--numstat',
    '-z',
    '--find-renames',
    '--no-ext-diff',
    '--no-textconv',
    base,
    head,
    '--',
  ]).split('\0')
  records.pop()

  const changes = []
  for (let index = 0; index < records.length; index++) {
    const [added, deleted, ...pathParts] = records[index].split('\t')
    let path = pathParts.join('\t')
    if (!path) {
      // Git puts the old and new paths in separate records for renames.
      path = records[index + 2]
      index += 2
    }
    if (added !== '-' && deleted !== '-') {
      changes.push({ path, lines: Number(added) + Number(deleted) })
    }
  }

  // Keep path bytes intact between the two NUL-delimited Git commands.
  const paths = changes.map(({ path }) => path + '\0').join('')
  const attributes = git(
    ['check-attr', `--source=${head}`, '--stdin', '-z', 'linguist-generated'],
    Buffer.from(paths, 'latin1'),
  ).split('\0')

  return changes.reduce((total, { lines }, index) => {
    const generated = attributes[index * 3 + 2].toLowerCase()
    return generated === 'set' || generated === 'true' ? total : total + lines
  }, 0)
}

const total = changedLines()
if (total > limit) {
  console.log(
    `::warning::PR changes ${total} lines (limit ${limit}). Explain why it cannot be split in the PR description.`,
  )
} else {
  console.log(`PR changes ${total} lines.`)
}
