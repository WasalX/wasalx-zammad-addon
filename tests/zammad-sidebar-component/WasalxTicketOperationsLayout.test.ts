// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 WasalX
import { sourceText } from './sources.ts'
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest'
import { flushPromises, mount, type VueWrapper } from '@vue/test-utils'
import { ref } from 'vue'
import TicketSidebarWasalx from '../../zammad-package/app/frontend/apps/desktop/pages/ticket/components/TicketSidebar/TicketSidebarWasalx/TicketSidebarWasalx.vue'
import TicketInformationWasalx from '../../zammad-package/app/frontend/apps/mobile/pages/ticket/views/TicketInformation/TicketInformationWasalx.vue'

type FetchResult = Pick<Response, 'json' | 'ok' | 'status'>

const fetchMock = vi.fn<typeof fetch>()
const mounted: VueWrapper[] = []

function ok(body: unknown): FetchResult {
  return { json: async () => body, ok: true, status: 200 }
}

function groupPanel() {
  return {
    ticket: {
      id: 42,
      number: '420042',
      reference: 'SHIP-41',
      correlation_status: 'OPEN',
      rule_version: 'rule-7',
      bot_state: 'HUMAN',
    },
    group: { id: 'group-1', name: 'Riyadh Operations' },
    connection: {
      id: 'connection-1',
      provider: 'WAHA',
      state: 'WORKING',
      binding_state: 'ACTIVE',
      available: true,
      last_heartbeat_at: '2026-08-20T10:00:00.000Z',
      last_provider_event_at: '2026-08-20T10:03:00.000Z',
    },
    delivery: {
      id: 'delivery-1',
      article_id: '99',
      state: 'SENT',
      updated_at: '2026-08-20T10:03:00.000Z',
      retry_allowed: false,
      retry_requires_confirmation: false,
    },
    portal_url: 'https://portal.example.test/cases/SHIP-41',
    message_context: {
      group_id: '40000000-0000-4000-8000-000000000004',
      message_id: '50000000-0000-4000-8000-000000000005',
    },
    message_contexts: [
      {
        group_id: '40000000-0000-4000-8000-000000000004',
        message_id: '50000000-0000-4000-8000-000000000005',
      },
      {
        group_id: '40000000-0000-4000-8000-000000000004',
        message_id: '50000000-0000-4000-8000-000000000006',
      },
    ],
    message_contexts_truncated: false,
    trigger_sender: {
      sender_name: null,
      sender_phone: null,
      from_me: false,
    },
    can_retry: false,
    email_routing: null,
  }
}

const routerLinkStub = {
  props: ['to'],
  template:
    '<a :href="typeof to === \'string\' ? to : `/wasalx/groups?group=${to.query.group}&message=${to.query.message}`"><slot /></a>',
}

function mountView(view: 'desktop' | 'mobile'): VueWrapper {
  const wrapper =
    view === 'desktop'
      ? mount(TicketSidebarWasalx, {
          attachTo: document.body,
          props: {
            context: { ticket: { value: { internalId: 42 } } },
            selected: true,
            sidebar: 'wasalx',
            sidebarPlugin: { icon: 'whatsapp', title: 'WasalX' },
          },
          global: {
            config: {
              globalProperties: { $t: (message: string) => message },
            },
            stubs: { RouterLink: routerLinkStub },
          },
        })
      : mount(TicketInformationWasalx, {
          attachTo: document.body,
          global: {
            provide: {
              'wasalx-mobile-ticket-information': {
                ticket: ref({ internalId: 42 }),
              },
            },
            config: {
              globalProperties: { $t: (message: string) => message },
            },
            stubs: { RouterLink: routerLinkStub },
          },
        })
  mounted.push(wrapper)
  return wrapper
}

describe('group ticket panel stacked action button layout', () => {
  beforeEach(() => {
    fetchMock.mockReset()
    vi.stubGlobal('fetch', fetchMock)
  })

  afterEach(() => {
    while (mounted.length) mounted.pop()?.unmount()
    document.documentElement.removeAttribute('dir')
    vi.unstubAllGlobals()
  })

  test.each([
    ['mobile', 'ltr'],
    ['mobile', 'rtl'],
    ['desktop', 'ltr'],
    ['desktop', 'rtl'],
  ] as const)(
    'aligns triggering-message and sibling actions to full-width stacked layout (%s, %s)',
    async (view, dir) => {
      document.documentElement.setAttribute('dir', dir)
      const value = groupPanel()
      fetchMock.mockResolvedValue(ok(value) as Response)
      const wrapper = mountView(view)
      await flushPromises()

      const trigger = wrapper.get(
        `a[href="/wasalx/groups?group=${value.message_contexts[0].group_id}&message=${value.message_contexts[0].message_id}"]`,
      )
      const linked = wrapper.get(
        `a[href="/wasalx/groups?group=${value.message_contexts[1].group_id}&message=${value.message_contexts[1].message_id}"]`,
      )
      const portal = wrapper.get(`a[href="${value.portal_url}"]`)

      expect(trigger.text()).toBe('Show triggering message')
      expect(trigger.classes()).toEqual(
        expect.arrayContaining([
          'flex',
          'w-full',
          'items-center',
          'justify-center',
        ]),
      )
      expect(linked.classes()).toEqual(
        expect.arrayContaining(['flex', 'w-full', 'items-center']),
      )
      expect(portal.classes()).toEqual(
        expect.arrayContaining([
          'flex',
          'w-full',
          'items-center',
          'justify-center',
        ]),
      )

      if (view === 'mobile') {
        const groups = wrapper.get('a[href="/wasalx/groups"]')
        expect(groups.classes()).toEqual(
          expect.arrayContaining([
            'flex',
            'w-full',
            'items-center',
            'justify-center',
          ]),
        )
      }
    },
  )

  test('preserves coarse-pointer targets without downgrading flex links to inline-flex', () => {
    const source = sourceText(
      `${process.cwd()}/../../zammad-package/app/frontend/shared/components/WasalxTicketOperations/WasalxTicketOperations.vue`,
    )
    const coarseRule = /@media \(any-pointer: coarse\) \{([\s\S]*?)\n\}/u
    const coarse = coarseRule.exec(source)?.[1]
    expect(coarse).toBeDefined()
    expect(coarse).toContain('min-block-size: 44px;')
    expect(coarse).toContain('min-inline-size: 44px;')
    expect(coarse).toMatch(
      /a:not\(\.flex\) \{\s*display:\s*inline-flex;\s*align-items:\s*center;\s*\}/u,
    )
    expect(coarse).not.toMatch(/^\s*a \{\s*display:\s*inline-flex;/mu)
  })
})

test('blocks real transports and dynamic unit fixture imports', async () => {
  expect(() => Reflect.get(globalThis, 'fetch')('/fixture')).toThrow(
    'Unit isolation',
  )
  const specifier = ['node', ['f', 's'].join('')].join(':')
  await expect(import(specifier)).rejects.toMatchObject({
    cause: expect.objectContaining({
      message: expect.stringContaining('Unit isolation'),
    }),
  })
})
