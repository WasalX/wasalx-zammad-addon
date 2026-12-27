// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 WasalX
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'

const allowed = JSON.parse(
  readFileSync(new URL('./copyright-headers.json', import.meta.url), 'utf8'),
)
const exempt = new Set(['LICENSE', 'THIRD-PARTY-NOTICES'])
const closers = ['*/', '-->', '--!>', '-%>', '%>', '-#}', '#}', '"""', "'''"]

const letterOrDigit = /[\p{L}\p{N}]/u
// The word opens the line. This also reads prose and strings as headers, which
// fails closed.
const headerLine = /^[^\p{L}\p{N}]*(?=Copyright\b)/iu
// Elsewhere the word needs a mark, year or name after it, so that a comment
// about copyright is not a header.
const notice =
  /(?:[Cc]opyright|COPYRIGHT)\b[\s:,]*(?:\([Cc]\)|©|\d{4}|by\b|\p{Lu})|\([Cc]\)\s*(?:19|20)\d{2}(?!\d)|©|SPDX-FileCopyrightText:/gu
const commentOpener = /<!--|<%[-=]?#|\{#|\/\/|\/\*|#|--|"""|'''/gu
const letterMarker = /(?<![\p{L}\p{N}_])(?:rem|dnl)$/iu
const lineComment = /^(?:\/\/|#|--|;|%|rem$|dnl$)/iu
const holderContinuation =
  /^(?:and|by|&)\s|^(?:19|20)\d{2}(?:\s*[-–,]\s*(?:19|20)\d{2})*,?\s+\p{L}/u

// Marks the characters inside strings that open and close on this line. Triple
// quotes open a docstring, and an unclosed quote is not a string.
function stringMask(line) {
  const mask = new Uint8Array(line.length)
  const unclosed = new Set()
  for (let start = 0; start < line.length; start++) {
    const quote = line[start]
    if (!'"\'`'.includes(quote) || unclosed.has(quote)) continue
    if (line.startsWith(quote.repeat(3), start)) {
      start += 2
      continue
    }
    const apostrophe =
      quote === "'" &&
      /\p{L}/u.test(line[start - 1] ?? '') &&
      /\p{L}/u.test(line[start + 1] ?? '')
    if (apostrophe) continue
    let end = start + 1
    while (end < line.length && line[end] !== quote)
      end += line[end] === '\\' ? 2 : 1
    if (end >= line.length) {
      unclosed.add(quote)
      continue
    }
    mask.fill(1, start, end + 1)
    start = end
  }
  return mask
}

// Returns where the notice starts and the comment marker before it.
function findNotice(line) {
  const opening = headerLine.exec(line)
  if (opening) return { index: opening[0].length, marker: opening[0].trim() }

  let mask
  let previousEnd = 0
  for (const match of line.matchAll(notice)) {
    mask ??= stringMask(line)
    let runStart = match.index
    while (runStart > previousEnd && !letterOrDigit.test(line[runStart - 1]))
      runStart--
    const run = line.slice(runStart, match.index)

    if (runStart === 0 && !mask[match.index])
      return { index: match.index, marker: run.trim() }
    const word = letterMarker.exec(
      line.slice(Math.max(previousEnd, runStart - 4), runStart),
    )
    if (word && !mask[runStart - 1])
      return { index: match.index, marker: word[0] }
    for (const opener of run.matchAll(commentOpener)) {
      if (!mask[runStart + opener.index])
        return {
          index: match.index,
          marker: run.slice(opener.index).trim(),
        }
    }
    previousEnd = match.index + match[0].length
  }
  return null
}

function stripCloser(text) {
  const trimmed = text.trimEnd()
  const closer = closers.find((candidate) => trimmed.endsWith(candidate))
  return closer
    ? { text: trimmed.slice(0, -closer.length).trimEnd(), closed: true }
    : { text: trimmed, closed: false }
}

// An approved header can still name a second holder on the next comment line:
// indented further than the first one, or starting with a year or "and".
function continuesHolder(header, line, { index, marker }, closed) {
  let start = line.length - line.trimStart().length
  let column = index
  if (lineComment.test(marker)) {
    const end = start + marker.length
    if (line.slice(start, end).toLowerCase() !== marker.toLowerCase())
      return false
    // The two markers can sit in different columns, so compare the gaps.
    column = end + index - header.slice(0, index).trimEnd().length
    start = end
  } else {
    if (closed) return false
    if (line[start] === '*') start++
  }
  const { text } = stripCloser(line.slice(start))
  if (!letterOrDigit.test(text)) return false
  const content = text.trimStart()
  return (
    start + text.length - content.length > column ||
    holderContinuation.test(content)
  )
}

function copyrightFindings(path, source) {
  const findings = []
  const lines = source.split(/\r?\n/u)
  for (const [index, line] of lines.entries()) {
    const found = findNotice(line)
    if (!found) continue
    const { text, closed } = stripCloser(line.slice(found.index))
    const approved = allowed.some(
      (rule) => text === rule.header && path.startsWith(rule.pathPrefix),
    )
    if (!approved) {
      findings.push(path + ':' + (index + 1))
      continue
    }
    const next = lines[index + 1] ?? ''
    if (!findNotice(next) && continuesHolder(line, next, found, closed))
      findings.push(path + ':' + (index + 2))
  }
  return findings
}

const paths = execFileSync('git', ['ls-files', '-z'], {
  encoding: 'utf8',
  windowsHide: true,
}).split('\0')
for (const path of paths) {
  if (!path || exempt.has(path)) continue
  const bytes = readFileSync(path)
  // Files containing NUL bytes are treated as binaries and have no source headers.
  if (bytes.includes(0)) continue
  for (const finding of copyrightFindings(path, bytes.toString('utf8'))) {
    console.error(finding + ': unapproved copyright header')
    process.exitCode = 1
  }
}
