// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 WasalX
import { sourceText } from '../sources.ts'
import { resolve } from 'node:path'
import { initializeBadgeClasses } from '../../fixtures/zammad-native-accessibility/app/frontend/shared/initializer/initializeBadgeClasses.ts'

export const shippedFixture = resolve(
  process.cwd(),
  '../fixtures/zammad-native-accessibility',
)

export const getCSRFToken = () => 'synthetic'
export const startCase = (text: string) => text
export default { warn: () => undefined }

export const initializeDesktopBadgeClasses = () => {
  const initializer = sourceText(
    resolve(
      shippedFixture,
      'app/frontend/apps/desktop/initializer/initializeGlobalComponentStyles.ts',
    ),
  )
  const badge = /initializeBadgeClasses\(\{([^}]+)\}\)/u.exec(initializer)?.[1]
  if (!badge) throw new Error('The pinned desktop badge class map is missing')
  const classes = Object.fromEntries(
    Array.from(badge.matchAll(/(\w+):\s*'([^']+)'/gu), ([, key, value]) => [
      key,
      value,
    ]),
  )
  initializeBadgeClasses(
    classes as Parameters<typeof initializeBadgeClasses>[0],
  )
}
