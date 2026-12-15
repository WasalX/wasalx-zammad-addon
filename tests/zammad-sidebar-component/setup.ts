// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 WasalX
import { vi } from 'vitest'

Object.defineProperty(globalThis, '__', {
  configurable: true,
  value: (message: string) => message,
})

Object.defineProperty(globalThis.crypto, 'randomUUID', {
  configurable: true,
  value: vi.fn(() => '00000000-0000-4000-8000-000000000042'),
})

const epoch = Date.UTC(2026, 0, 1)
export function resetClock() {
  vi.useFakeTimers({
    toFake: ['Date', 'performance', 'setInterval', 'clearInterval'],
  })
  vi.clearAllTimers()
  vi.setSystemTime(epoch)
}
resetClock()
for (const key of [
  'fetch',
  'XMLHttpRequest',
  'WebSocket',
  'EventSource',
  'open',
]) {
  Object.defineProperty(globalThis, key, {
    configurable: true,
    writable: true,
    value: function denied() {
      throw new Error('Unit isolation: ' + key)
    },
  })
}

for (const name of [
  'fs',
  'fs/promises',
  'net',
  'http',
  'https',
  'http2',
  'tls',
  'dns',
  'dns/promises',
  'dgram',
  'sqlite',
  'child_process',
  'worker_threads',
  'timers',
  'timers/promises',
  'module',
  'process',
]) {
  for (const specifier of [name, 'node:' + name]) {
    vi.doMock(specifier, () => {
      throw new Error('Unit isolation: ' + specifier)
    })
  }
}
