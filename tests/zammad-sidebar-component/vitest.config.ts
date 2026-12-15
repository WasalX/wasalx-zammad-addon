// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 WasalX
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
        if (importer?.startsWith(nativeFixture + '/'))
          return nativeImports.get(source)
        if (source === commonButton) return local('./stubs/CommonButton.vue')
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
    dedupe: ['@formkit/rules', '@formkit/core'],
    alias: [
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
    allowOnly: false,
    passWithNoTests: false,
    retry: 0,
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
