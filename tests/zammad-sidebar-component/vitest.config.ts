// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 WasalX
import { resolve } from 'node:path'
import { globSync, readFileSync, statSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

import vue from '@vitejs/plugin-vue'
import { normalizePath } from 'vite'
import { defineConfig } from 'vitest/config'

const local = (relativePath: string) =>
  normalizePath(fileURLToPath(new URL(relativePath, import.meta.url)))
const sidebar = local(
  '../../zammad-package/app/frontend/apps/desktop/pages/ticket/components/TicketSidebar/TicketSidebarWasalx/TicketSidebarWasalx.vue',
)
const sidebarTypes = local('./stubs/sidebar-types.ts')

const nativeFixture = local(
  '../fixtures/zammad-native-accessibility/app/frontend',
)
const commonButton = '#desktop/components/CommonButton/CommonButton.vue'
const nativeSupport = local('./stubs/native-accessibility.ts')
const nativeImports = new Map<string, string>([
  [
    commonButton,
    nativeFixture + '/apps/desktop/components/CommonButton/CommonButton.vue',
  ],
  [
    '#desktop/components/CommonThirdPartyAuthenticationButton/CommonThirdPartyAuthenticationButton.vue',
    nativeFixture +
      '/apps/desktop/components/CommonThirdPartyAuthenticationButton/CommonThirdPartyAuthenticationButton.vue',
  ],
  ...[
    'shared/initializer/initializeBadgeClasses.ts',
    'shared/components/CommonBadge/types.ts',
    'shared/components/CommonIcon/types.ts',
    'shared/types/authentication.ts',
    'shared/types/button.ts',
    'apps/desktop/components/CommonButton/types.ts',
  ].map((path): [string, string] => [
    '#' + path.replace(/^apps\//u, ''),
    nativeFixture + '/' + path,
  ]),
  ['#shared/i18n.ts', local('./stubs/i18n.ts')],
  ['#shared/server/apollo/utils/csrfToken.ts', nativeSupport],
  ['#shared/utils/log.ts', nativeSupport],
  ['lodash-es', nativeSupport],
])

export default defineConfig({
  plugins: [
    {
      name: 'wasalx-zammad-fixtures',
      enforce: 'pre',
      resolveId(source, importer) {
        if (
          importer &&
          !importer.includes('/node_modules/') &&
          /^(?:node:)?(?:playwright|puppeteer|pg|mysql2|undici)(?:\/|$)/u.test(
            source,
          )
        )
          throw new Error('Unit isolation: ' + source)
        if (source === './stubs/wasalx-mobile.ts') return local(source)
        if (importer?.startsWith(nativeFixture + '/'))
          return nativeImports.get(source)
        if (source === commonButton) return local('./stubs/CommonButton.vue')
      },
      load(id) {
        // Compile the shipped menu beside the simulated installed native plugin.
        if (id === local('./stubs/wasalx-mobile.ts'))
          return readFileSync(
            local(
              '../../zammad-package/app/frontend/apps/desktop/components/layout/LayoutSidebar/LeftSidebar/AvatarMenu/plugins/wasalx-mobile.ts',
            ),
            'utf8',
          )
      },
      transform(source, id) {
        if (id !== sidebar) return
        // compiler-sfc resolves imported defineProps types before Vite aliases.
        // Only the Zammad-owned type module is substituted; component behavior
        // and markup are compiled directly from the package source file.
        return source.replace(
          "from '#desktop/pages/ticket/types/sidebar.ts'",
          `from '${sidebarTypes}'`,
        )
      },
    },
    vue(),
  ],
  resolve: {
    // Package source lives outside this workspace; use its real pinned FormKit dependencies.
    dedupe: ['@formkit/rules', '@formkit/core', 'vue'],
    alias: [
      {
        find: '#shared/stores/session.ts',
        replacement: local('./stubs/session.ts'),
      },
      { find: '#shared/i18n/index.ts', replacement: local('./stubs/i18n.ts') },
      {
        find: '#desktop/pages/ticket/components/TicketSidebar/TicketSidebarContent.vue',
        replacement: local('./stubs/TicketSidebarContent.vue'),
      },
      {
        find: '#desktop/pages/ticket/components/TicketSidebar/TicketSidebarWrapper.vue',
        replacement: local('./stubs/TicketSidebarWrapper.vue'),
      },
      {
        find: '#desktop/pages/ticket/types/sidebar.ts',
        replacement: local('./stubs/sidebar-types.ts'),
      },
      {
        find: '#desktop/components/layout/LayoutContent.vue',
        replacement: local('./stubs/LayoutContent.vue'),
      },
      {
        find: '#desktop/components/CommonLoader/CommonLoader.vue',
        replacement: local('./stubs/CommonLoader.vue'),
      },
      {
        find: '#mobile/components/CommonLoader/CommonLoader.vue',
        replacement: local('./stubs/CommonLoader.vue'),
      },
      {
        find: '#shared/components/WasalxTicketOperations/WasalxTicketOperations.vue',
        replacement: local(
          '../../zammad-package/app/frontend/shared/components/WasalxTicketOperations/WasalxTicketOperations.vue',
        ),
      },
      {
        find: '#shared/components/WasalxTicketOperations/useWasalxTicketOperations.ts',
        replacement: local(
          '../../zammad-package/app/frontend/shared/components/WasalxTicketOperations/useWasalxTicketOperations.ts',
        ),
      },
      {
        find: '#shared/composables/useForceDesktop.ts',
        replacement: local('./stubs/useForceDesktop.ts'),
      },
      {
        find: '#shared/entities/ticket-article/action/plugins/wasalx.ts',
        replacement: local(
          '../../zammad-package/app/frontend/shared/entities/ticket-article/action/plugins/wasalx.ts',
        ),
      },
      {
        find: '#shared/entities/ticket-article/action/wasalxReplyPreview.ts',
        replacement: local(
          '../../zammad-package/app/frontend/shared/entities/ticket-article/action/wasalxReplyPreview.ts',
        ),
      },
      {
        find: '#shared/wasalx/accessibility.ts',
        replacement: local(
          '../../zammad-package/app/frontend/shared/wasalx/accessibility.ts',
        ),
      },
      {
        find: '#mobile/pages/ticket/composable/useTicketInformation.ts',
        replacement: local('./stubs/useTicketInformation.ts'),
      },
      {
        find: '#shared/graphql/types.ts',
        replacement: local('./stubs/graphql-types.ts'),
      },
      {
        find: '#shared/utils/files.ts',
        replacement: local('./stubs/files.ts'),
      },
      { find: 'vue-router', replacement: local('./stubs/vue-router.ts') },
    ],
  },
  test: {
    provide: {
      sources: Object.fromEntries(
        globSync(
          [
            '../../zammad-upstream.json',
            '../../zammad-package/i18n/*.po',
            '../../zammad-package/app/frontend/**/{routes,wasalx-mobile}.ts',
            '../../zammad-package/app/frontend/**/{WasalxGroups,WasalxTicketOperations}.vue',
            '../../zammad-package/app/frontend/shared/wasalx/*.css',
            '../fixtures/zammad-native-accessibility/**/*',
            '../fixtures/zammad-7.1.3/**/*',
          ],
          { cwd: local('.') },
        )
          .map((path) => resolve(local('.'), path))
          .filter((path) => statSync(path).isFile())
          .map((path) => [path, readFileSync(path, 'utf8')]),
      ),
    },
    allowOnly: false,
    passWithNoTests: false,
    retry: 0,
    // Never increase the framework defaults to accommodate a slow test.
    testTimeout: 5000,
    hookTimeout: 10000,
    teardownTimeout: 10000,
    fakeTimers: { now: Date.UTC(2026, 0, 1) },
    environment: 'jsdom',
    globals: true,
    pool: 'vmThreads',
    slowTestThreshold: 200,
    include: [
      'TicketSidebarWasalx.test.ts',
      'WasalxGroups.test.ts',
      'WasalxArticlePlugin.test.ts',
      'NativeAccessibility.test.ts',
      'WasalxTicketOperationsLayout.test.ts',
    ],
    setupFiles: [local('./setup.ts')],
  },
})
