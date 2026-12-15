// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 WasalX
import { inject } from 'vitest'
import { resolve } from 'node:path'

// Vite supplies immutable source text before tests run. No path opens a file.
declare module 'vitest' {
  export interface ProvidedContext {
    sources: Record<string, string>
  }
}
const snapshot = inject('sources')

export function sourceText(path: string) {
  const text = snapshot[resolve(path)]
  if (text === undefined) throw new Error('Unknown source fixture: ' + path)
  return text
}
