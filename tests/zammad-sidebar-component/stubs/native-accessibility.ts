// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 WasalX
import { readFileSync } from 'node:fs'
import { URL } from 'node:url'

export const shippedFixture = new URL(
  '../../fixtures/zammad-native-accessibility/',
  import.meta.url,
)

export const getCSRFToken = () => 'synthetic'
export const startCase = (text: string) => text
export default { warn: () => undefined }

export const usePrivateIcon = () => ({
  iconClass: '',
  finalSize: { width: 12, height: 12 },
})

export const useIcons = () => ({
  icons: {
    'check-circle-outline': '',
    'check-circle-outline-dashed': '',
    'openid-connect': '',
  },
  aliases: {},
})

export const getBadgeClasses = () => {
  const initializer = readFileSync(
    new URL(
      'app/frontend/apps/desktop/initializer/initializeGlobalComponentStyles.ts',
      shippedFixture,
    ),
    'utf8',
  )
  const badge = /initializeBadgeClasses\(\{([^}]+)\}\)/u.exec(initializer)?.[1]
  if (!badge) throw new Error('The pinned desktop badge class map is missing')
  return Object.fromEntries(
    Array.from(badge.matchAll(/(\w+):\s*'([^']+)'/gu), ([, key, value]) => [
      key,
      value,
    ]),
  )
}
