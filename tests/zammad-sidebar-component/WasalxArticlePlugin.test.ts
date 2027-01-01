// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 WasalX
import { sourceText } from './sources.ts'
import { createNode, type FormKitNode } from '@formkit/core'
import * as defaultRules from '@formkit/rules'
import { createValidationPlugin } from '@formkit/validation'
import { afterEach, describe, expect, test, vi } from 'vitest'
import { computed } from 'vue'
import { flushPromises } from '@vue/test-utils'
import { session } from './stubs/session.ts'

import { i18n } from './stubs/i18n.ts'

const pluginModule = `${process.cwd()}/../../zammad-package/app/frontend/shared/entities/ticket-article/action/plugins/wasalx.ts`
const { default: plugin } = await import(pluginModule)

const ticket = (attributes: Record<string, unknown>) =>
  ({
    internalId: 42,
    group: { id: 'gid://zammad/Group/4' },
    policy: { agentReadAccess: true, update: true },
    objectAttributeValues: Object.entries(attributes).map(([name, value]) => ({
      attribute: { name },
      value,
    })),
  }) as never

const wasalx_connection_id = '21000000-0000-4000-8000-000000000001'
const base = { wasalx_connection_id, wasalx_group_id: 'chat-1' }
const handoff = {
  wasalx_connection_id,
  wasalx_channel: 'WEB_CHAT',
  wasalx_conversation_id: 'chat-1',
  wasalx_message_id: 'source-1',
}
const customerMessage = {
  type: { name: 'wasalx group message' },
  sender: { name: 'Customer' },
  internal: false,
  internalId: 8,
  messageId: 'native-message',
}

describe('WasalX neutral text replies', () => {
  const decision = {
    ticket_id: 42,
    connection_id: wasalx_connection_id,
    direct_text_reply: true,
    channel: 'WEB_CHAT',
    conversation_id: 'chat-1',
    message_id: 'source-1',
    native_group_id: 4,
  }
  const serve = (reply: unknown, status = 200) => {
    const request = vi.fn(async () => Response.json(reply, { status }))
    vi.stubGlobal('fetch', request)
    return request
  }
  afterEach(() => {
    session.userId = 'agent-1'
    vi.unstubAllGlobals()
  })

  test('includes the text reply action in the installed Arabic catalogue', () => {
    const catalog = sourceText(
      `${process.cwd()}/../../zammad-package/i18n/wasalx.ar.po`,
    )
    expect(catalog).toContain('msgid "Reply with text"\nmsgstr "الرد بنص"')
  })

  test.each([
    handoff,
    { ...handoff, wasalx_group_id: '  ', wasalx_message_id: 'رسالة' },
    { ...handoff, wasalx_group_id: 'chat-1', wasalx_channel: 'SMS' },
  ])(
    'uses the native agent-only text composer for handoff %#',
    async (attributes) => {
      const current = ticket(attributes)
      const request = serve({
        ...decision,
        channel: attributes.wasalx_channel,
        message_id: attributes.wasalx_message_id,
        group_id:
          ('wasalx_group_id' in attributes &&
            attributes.wasalx_group_id.trim()) ||
          undefined,
      })
      const types = computed(() => plugin.addTypes(current))
      const available = computed(() =>
        plugin.addActions(current, customerMessage),
      )
      expect(types.value).toEqual([])
      expect(available.value).toEqual([])
      await flushPromises()
      expect(request).toHaveBeenCalledExactlyOnceWith(
        '/api/v1/wasalx/tickets/42/reply-eligibility',
        expect.objectContaining({
          credentials: 'same-origin',
          cache: 'no-store',
        }),
      )
      const type = types.value
      expect(type).toHaveLength(1)
      expect(type[0]).toMatchObject({
        apps: ['mobile', 'desktop'],
        value: 'wasalx group message',
        label: 'Message',
        buttonLabel: 'Reply with text',
        icon: 'message',
        internal: false,
        contentType: 'text/plain',
        editorMeta: {
          footer: { maxlength: 4096, allowExceedMaxLength: false },
        },
      })
      expect(type[0].view).toEqual({ agent: ['change'] })
      expect(type[0].fields).toEqual({
        body: { required: true, validation: 'length:1,4096' },
      })
      const quote = createNode({ name: 'inReplyTo', value: 'previous-email' })
      try {
        type[0].onSelected(current, {
          getNodeByName: (name: string) =>
            name === 'inReplyTo' ? quote : undefined,
        })
        expect(quote.value).toBeNull()
      } finally {
        quote.destroy()
      }
      const actions = available.value
      expect(actions).toHaveLength(1)
      expect(actions[0].label).toBe('Reply with text')
      expect(actions[0].view).toEqual({ agent: ['change'] })
      const openReplyForm = vi.fn()
      actions[0].perform(current, customerMessage, { openReplyForm })
      expect(openReplyForm).toHaveBeenCalledExactlyOnceWith({
        articleType: 'wasalx group message',
        internal: false,
        inReplyTo: null,
      })
    },
  )

  test.each([
    { wasalx_connection_id: undefined },
    { wasalx_connection_id: 'bad' },
    { wasalx_channel: 'EMAIL', wasalx_group_id: 'chat-1' },
    { wasalx_channel: 'WHATSAPP' },
    { wasalx_channel: 'web_chat' },
    { wasalx_channel: 'X'.repeat(65) },
    { wasalx_channel: undefined, wasalx_group_id: 'chat-1' },
    { wasalx_conversation_id: undefined, wasalx_group_id: 'chat-1' },
    { wasalx_conversation_id: ' ' },
    { wasalx_conversation_id: ' padded' },
    { wasalx_conversation_id: 'chat\u202e' },
    { wasalx_conversation_id: 42 },
    { wasalx_message_id: undefined },
    { wasalx_message_id: '  ' },
    { wasalx_message_id: 'x'.repeat(513) },
    { wasalx_group_id: 'other' },
    { wasalx_bot_state: 'BOT', wasalx_bot_keep_open: 'true' },
    { wasalx_bot_conversation: true },
    { wasalx_bot_state: 'HUMAN' },
  ])('refuses partial, malformed or mixed handoff %#', (override) => {
    const request = serve(decision)
    const current = ticket({ ...handoff, ...override })
    expect(plugin.addTypes(current)).toEqual([])
    expect(plugin.addActions(current, customerMessage)).toEqual([])
    expect(request).not.toHaveBeenCalled()
  })

  test.each([
    { type: { name: 'email' } },
    { type: { name: 'note' } },
    { internal: true },
    { sender: { name: 'System' } },
  ])('never derives a reply from another article kind %#', (override) => {
    expect(
      plugin.addActions(ticket(handoff), { ...customerMessage, ...override }),
    ).toEqual([])
  })

  test('does not infer public or private comment replies from a complete handoff', async () => {
    const current = ticket({
      ...handoff,
      wasalx_channel: 'SOCIAL',
      wasalx_group_id: 'chat-1',
      wasalx_message_id: 'comment-1',
      wasalx_direct_text_reply: true,
    })
    const request = serve({
      ticket_id: 42,
      connection_id: wasalx_connection_id,
      channel: 'SOCIAL',
      conversation_id: 'chat-1',
      group_id: 'chat-1',
      message_id: 'comment-1',
      native_group_id: 4,
      available: true,
      keep_open: false,
    })
    const article = {
      ...customerMessage,
      preferences: { kind: 'PUBLIC_COMMENT', direct_text_reply: true },
    }
    expect(plugin.addActions(current, article)).toEqual([])
    await flushPromises()
    expect(request).toHaveBeenCalledTimes(1)
    expect(plugin.addTypes(current)).toEqual([])
    expect(plugin.addActions(current, article)).toEqual([])
  })

  test.each([
    { direct_text_reply: false },
    { direct_text_reply: 'true' },
    { direct_text_reply: undefined, available: true },
    { ticket_id: 43 },
    { channel: 'OTHER' },
    { conversation_id: 'other' },
    { message_id: undefined },
    { message_id: 'different' },
    { native_group_id: undefined },
    { native_group_id: 5 },
    { native_group_id: '4' },
    { group_id: 'chat-1' },
    { connection_id: 'other' },
  ])(
    'denies missing, ambiguous or mismatched server evidence %#',
    async (override) => {
      const current = ticket(handoff)
      serve({ ...decision, ...override })
      expect(plugin.addTypes(current)).toEqual([])
      await flushPromises()
      expect(plugin.addTypes(current)).toEqual([])
      expect(plugin.addActions(current, customerMessage)).toEqual([])
    },
  )

  test.each([
    undefined,
    'gid://zammad/Ticket/4',
    'gid://zammad/Group/4x',
    'gid://zammad/Group/0',
  ])('rejects invalid native group %# before preflight', (id) => {
    const request = serve(decision)
    const current = Object.assign(ticket(handoff), { group: { id } })
    expect(plugin.addTypes(current)).toEqual([])
    expect(request).not.toHaveBeenCalled()
  })

  test.each(['message', 'group'])(
    'discards approval when the %s changes on a live ticket',
    async (field) => {
      const current = ticket(handoff)
      const request = serve(decision)
      expect(plugin.addTypes(current)).toEqual([])
      await flushPromises()
      const action = plugin.addActions(current, customerMessage)[0]
      if (field === 'message')
        Object.assign(
          current,
          ticket({ ...handoff, wasalx_message_id: 'source-2' }),
        )
      else Object.assign(current, { group: { id: 'gid://zammad/Group/9' } })
      const openReplyForm = vi.fn()
      action.perform(current, customerMessage, { openReplyForm })
      await flushPromises()
      expect(openReplyForm).not.toHaveBeenCalled()
      expect(request).toHaveBeenCalledTimes(2)
      expect(plugin.addTypes(current)).toEqual([])
    },
  )

  test('refuses a failed response and makes no request for a read-only agent', async () => {
    const current = ticket(handoff)
    const request = serve(decision, 403)
    expect(
      plugin.addTypes({
        ...(current as object),
        policy: { agentReadAccess: true, update: false },
      }),
    ).toEqual([])
    expect(request).not.toHaveBeenCalled()
    expect(plugin.addTypes(current)).toEqual([])
    await flushPromises()
    expect(plugin.addTypes(current)).toEqual([])
    expect(request).toHaveBeenCalledTimes(1)
  })

  test('rechecks expired eligibility before opening a retained action', async () => {
    const current = ticket(handoff)
    const request = serve(decision)
    const types = computed(() => plugin.addTypes(current))
    expect(types.value).toEqual([])
    await flushPromises()
    expect(types.value).toHaveLength(1)
    const action = plugin.addActions(current, customerMessage)[0]
    request.mockResolvedValueOnce(Response.json({ direct_text_reply: false }))
    const openReplyForm = vi.fn()
    await vi.advanceTimersByTimeAsync(15_000)
    action.perform(current, customerMessage, { openReplyForm })
    await flushPromises()
    expect(types.value).toEqual([])
    expect(openReplyForm).not.toHaveBeenCalled()
    expect(request).toHaveBeenCalledTimes(2)
  })

  test('does not open a stale reply action after the ticket, article or agent changes', async () => {
    const current = ticket(handoff)
    serve(decision)
    expect(plugin.addTypes(current)).toEqual([])
    await flushPromises()
    const action = plugin.addActions(current, customerMessage)[0]
    const openReplyForm = vi.fn()
    action.perform(ticket(base), customerMessage, { openReplyForm })
    action.perform(
      current,
      { ...customerMessage, internal: true },
      { openReplyForm },
    )
    session.userId = 'agent-2'
    action.perform(current, customerMessage, { openReplyForm })
    expect(openReplyForm).not.toHaveBeenCalled()
  })

  test('rejects conflicting copies of a handoff field', () => {
    const current = {
      objectAttributeValues: [
        { attribute: { name: 'wasalx_channel' }, value: 'EMAIL' },
        ...Object.entries(handoff).map(([name, value]) => ({
          attribute: { name },
          value,
        })),
      ],
    }
    expect(plugin.addTypes(current)).toEqual([])
    expect(plugin.addActions(current, customerMessage)).toEqual([])
  })

  test('preserves WhatsApp when both destinations match and the bot permits a reply', () => {
    const current = ticket({
      ...handoff,
      ...base,
      wasalx_channel: 'WHATSAPP',
      wasalx_message_id: undefined,
      wasalx_bot_state: 'BOT',
      wasalx_bot_keep_open: 'true',
    })
    expect(plugin.addTypes(current)[0].label).toBe('WhatsApp')
    expect(plugin.addActions(current, customerMessage)[0].label).toBe(
      'Reply on WhatsApp',
    )
    const partial = ticket({ ...base, wasalx_message_id: 'message-only' })
    expect(plugin.addTypes(partial)).toEqual([])
    expect(plugin.addActions(partial, customerMessage)).toEqual([])
  })
})

describe('WasalX ticket composer ownership', () => {
  test('keeps the group composer unchanged', () => {
    expect(plugin.addTypes?.(ticket(base))).toHaveLength(1)
  })

  test('fails closed for direct conversations until human handoff is projected', () => {
    expect(
      plugin.addTypes?.(ticket({ ...base, wasalx_bot_conversation: 'true' })),
    ).toEqual([])
    expect(
      plugin.addTypes?.(
        ticket({
          ...base,
          wasalx_bot_conversation: 'true',
          wasalx_bot_state: 'BOT',
        }),
      ),
    ).toEqual([])
    expect(
      plugin.addTypes?.(
        ticket({ ...base, wasalx_bot_state: 'HANDOFF_PENDING' }),
      ),
    ).toEqual([])
    expect(
      plugin.addTypes?.(ticket({ ...base, wasalx_bot_state: 'HUMAN' })),
    ).toHaveLength(1)
  })

  test('only offers a direct reply action while a person owns the conversation', () => {
    const article = {
      type: { name: 'wasalx group message' },
      sender: { name: 'Customer' },
      internal: false,
      internalId: 8,
      messageId: 'message-1',
    } as never
    expect(
      plugin.addActions?.(
        ticket({ ...base, wasalx_bot_state: 'BOT' }),
        article,
      ),
    ).toEqual([])
    const actions =
      plugin.addActions?.(
        ticket({ ...base, wasalx_bot_state: 'HUMAN' }),
        article,
      ) || []
    const openReplyForm = vi.fn()
    actions[0]?.perform?.(ticket(base), article, { openReplyForm } as never)
    expect(openReplyForm).toHaveBeenCalledWith(
      expect.objectContaining({ inReplyTo: 'message-1' }),
    )
  })
  test.each(['Customer', 'Agent'])(
    'quotes the exact public %s article in desktop and mobile',
    (sender) => {
      const article = {
        type: { name: 'wasalx group message' },
        sender: { name: sender },
        internal: false,
        internalId: 8,
        messageId: 'selected-native-id',
        preferences: {},
      } as never
      const action = plugin.addActions?.(ticket(base), article)?.[0]
      expect(action?.apps).toEqual(['mobile', 'desktop'])
      const openReplyForm = vi.fn()
      action?.perform?.(ticket(base), article, { openReplyForm } as never)
      expect(openReplyForm).toHaveBeenCalledExactlyOnceWith({
        articleType: 'wasalx group message',
        inReplyTo: 'selected-native-id',
        internal: false,
      })
    },
  )

  test.each([null, undefined, ''])(
    'uses the stable native article ID when messageId is %s',
    (messageId) => {
      const article = {
        type: { name: 'wasalx group message' },
        sender: { name: 'Agent' },
        internal: false,
        internalId: 812,
        messageId,
        preferences: {},
      } as never
      const action = plugin.addActions?.(ticket(base), article)?.[0]
      const openReplyForm = vi.fn()
      action?.perform?.(ticket(base), article, { openReplyForm } as never)
      expect(openReplyForm).toHaveBeenCalledExactlyOnceWith({
        articleType: 'wasalx group message',
        inReplyTo: 'wasalx-article:812',
        internal: false,
      })
    },
  )

  test.each([
    { internal: true },
    { internal: undefined },
    { sender: { name: 'System' } },
    { type: { name: 'note' } },
    { messageId: null, internalId: undefined },
    { messageId: '', internalId: 0 },
    { messageId: null, internalId: '12x' },
    { messageId: null, internalId: '12345678901234567' },
  ])('does not offer unsafe native reply identity %#', (override) => {
    const article = {
      type: { name: 'wasalx group message' },
      sender: { name: 'Customer' },
      internal: false,
      internalId: 8,
      messageId: 'message-1',
      ...override,
    } as never
    expect(plugin.addActions?.(ticket(base), article)).toEqual([])
  })

  test.each(['BOT', 'HANDOFF_PENDING', 'RESOLVED'])(
    'keeps direct %s replies unavailable for agents too',
    (state) => {
      const article = {
        type: { name: 'wasalx group message' },
        sender: { name: 'Agent' },
        internal: false,
        internalId: 8,
        messageId: null,
      } as never
      expect(
        plugin.addActions?.(
          ticket({ ...base, wasalx_bot_state: state }),
          article,
        ),
      ).toEqual([])
    },
  )
})

const ruleModule = `${process.cwd()}/../../zammad-package/app/frontend/shared/form/validation/rules/wasalx-require-one.ts`
const { default: replyRule } = await import(ruleModule)

describe('WasalX retained reply validation lifecycle', () => {
  const fixture = (
    withArticleType = true,
    hook: 'onOpened' | 'onSelected' = 'onOpened',
    legacy = false,
  ) => {
    const article = createNode({ name: 'article', type: 'group' })
    const articleType = withArticleType
      ? createNode({
          name: 'articleType',
          value: 'wasalx group message',
          parent: article,
        })
      : undefined
    const fields = plugin.addTypes?.(ticket(base))?.[0]?.fields
    const validation = createValidationPlugin({
      ...defaultRules,
      [replyRule.ruleType]: replyRule.rule,
    })
    const body = createNode({
      name: 'body',
      value: '',
      parent: article,
      props: { validation: fields?.body?.validation },
      plugins: [validation],
    })
    const attachments = createNode({
      name: 'attachments',
      value: [],
      parent: article,
      props: { validation: fields?.attachments?.validation },
      plugins: [validation],
    })
    const form = { getNodeByName: (name: string) => article.at(name) }
    const onCompose = plugin.addTypes?.(ticket(base))?.[0]?.[hook]
    if (legacy) onCompose?.(ticket(base), { body: {} }, form)
    else onCompose?.(ticket(base), form)
    // Same blocking counter used by the native FormKit Vue binding; a core
    // node without this counter would report zero even with failed validation.
    void body.ledger.count('blocking', (message) => message.blocking)
    void attachments.ledger.count('blocking', (message) => message.blocking)
    expect(
      body.props.parsedRules.map((rule: { name: string }) => rule.name),
    ).toEqual(['wasalx_require_one', 'length'])
    expect(
      attachments.props.parsedRules.map((rule: { name: string }) => rule.name),
    ).toEqual(['wasalx_require_one'])
    return { article, articleType, body, attachments }
  }
  const expectValid = async (node: FormKitNode, valid: boolean) => {
    await vi.waitFor(() => {
      expect(node.store.validating).toBeUndefined()
      expect(node.ledger.value('blocking') === 0).toBe(valid)
    })
  }

  test('revalidates the same retained nodes across reply, attachment, and state-only edits', async () => {
    const { article, articleType, body, attachments } = fixture()
    try {
      await expectValid(body, false)
      await expectValid(attachments, false)
      await body.input('Arabic reply: مرحبًا')
      await expectValid(body, true)
      await expectValid(attachments, true)
      await body.input('x'.repeat(4097))
      await expectValid(body, false)
      await body.input('')
      await expectValid(body, false)
      await expectValid(attachments, false)
      await attachments.input([
        new File(['owned test'], 'إيصال.pdf', { type: 'application/pdf' }),
      ])
      await expectValid(body, true)
      await expectValid(attachments, true)
      await attachments.input([])
      await expectValid(body, false)
      await expectValid(attachments, false)
      await articleType!.input(undefined)
      await expectValid(body, true)
      await expectValid(attachments, true)
      await articleType!.input('wasalx group message')
      await expectValid(body, false)
      await expectValid(attachments, false)
    } finally {
      article.destroy()
    }
  })

  test.each([
    ['onOpened', false],
    ['onSelected', false],
    ['onOpened', true],
    ['onSelected', true],
  ] as const)(
    'keeps Note saves ready after WhatsApp via %s (legacy form: %s)',
    async (hook, legacy) => {
      const { article, articleType, body, attachments } = fixture(
        true,
        hook,
        legacy,
      )
      const internal = createNode({
        name: 'internal',
        value: false,
        parent: article,
      })
      void article.ledger.count('blocking', (message) => message.blocking)
      try {
        await body.input('Public reply: مرحبًا')
        await expectValid(body, true)
        await expectValid(attachments, true)
        // Successful native save resets retained values before the next draft.
        await article.input({
          articleType: undefined,
          internal: undefined,
          body: '',
          attachments: [],
        })
        await expectValid(body, true)
        await expectValid(attachments, true)
        // Channel selection queues dependency validation while reactive field props
        // replace WhatsApp rules with Note's required body and optional attachment.
        await articleType!.input('note', false)
        body.props.validation = 'required'
        attachments.props.validation = null
        await internal.input(true, false)
        await body.input('<p>ملاحظة داخلية محفوظة</p>')
        await expectValid(body, true)
        await expectValid(attachments, true)
        expect(article.ledger.value('blocking')).toBe(0)
        expect(article.value).toMatchObject({
          articleType: 'note',
          internal: true,
          body: '<p>ملاحظة داخلية محفوظة</p>',
        })
        // Removed-rule cleanup must not bypass Note's remaining required rule.
        await body.input('')
        await expectValid(body, false)
        expect(article.ledger.value('blocking')).toBeGreaterThan(0)
        const fields = plugin.addTypes?.(ticket(base))?.[0]?.fields
        await articleType!.input('wasalx group message', false)
        body.props.validation = fields?.body?.validation
        attachments.props.validation = fields?.attachments?.validation
        await internal.input(false, false)
        await expectValid(body, false)
        await expectValid(attachments, false)
        await body.input('A new public reply')
        await expectValid(body, true)
        await expectValid(attachments, true)
        expect(article.ledger.value('blocking')).toBe(0)
      } finally {
        article.destroy()
      }
    },
  )

  test('fails closed when the native channel sibling is absent, even with reply content', async () => {
    const { article, body, attachments } = fixture(false)
    try {
      await body.input('A reply must have a native channel node')
      await expectValid(body, false)
      await expectValid(attachments, false)
    } finally {
      article.destroy()
    }
  })

  test('preserves native length, editor, and media constraints', () => {
    const type = plugin.addTypes?.(ticket(base))?.[0]
    expect(type?.fields?.body?.validation).toBe(
      'wasalx_require_one:attachments|length:1,4096',
    )
    expect(type?.editorMeta?.footer).toMatchObject({
      maxlength: 4096,
      allowExceedMaxLength: false,
    })
    expect(type?.fields?.attachments?.allowedFiles).toContainEqual({
      label: 'Document file',
      types: [
        'application/pdf',
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      ],
      size: 25 * 1024 * 1024,
    })
  })
})

describe('WasalX template dialog', () => {
  const modulePath = `${process.cwd()}/../../zammad-package/app/frontend/shared/entities/ticket-article/action/wasalxTemplateDialog.ts`
  const stubShowModal = () => {
    const prototype = HTMLDialogElement.prototype
    const showModal = Object.getOwnPropertyDescriptor(prototype, 'showModal')
    Object.defineProperty(prototype, 'showModal', {
      configurable: true,
      value(this: HTMLDialogElement) {
        this.open = true
      },
    })
    return () => {
      if (showModal) Object.defineProperty(prototype, 'showModal', showModal)
      else Reflect.deleteProperty(prototype, 'showModal')
    }
  }

  test('recovers without retaining inputs and starts a new request only on explicit action', async () => {
    const { openWasalxTemplateDialog } = await import(modulePath)
    const originalLang = document.documentElement.lang
    const originalDir = document.documentElement.dir
    document.documentElement.lang = 'ar'
    document.documentElement.dir = 'rtl'
    const restoreShowModal = stubShowModal()
    const scope = 'b'.repeat(64)
    vi.mocked(globalThis.crypto.randomUUID)
      .mockReturnValueOnce('00000000-0000-4000-8000-000000000042')
      .mockReturnValueOnce('00000000-0000-4000-8000-000000000043')
    const storageKey = `wasalx:ticket-template:${scope}`
    const deliveryId = '45000000-0000-4000-8000-000000000005'
    const submissions: string[] = []
    let statusLookups = 0
    const fetchTemplate = vi.fn(async (url: string, init: RequestInit) => {
      const query = new URL(url, 'https://example.test').searchParams
      if (query.has('recovery')) return Response.json({ scope })
      if (query.has('request_token')) {
        statusLookups += 1
        expect(query.get('request_token')).toBe(
          JSON.parse(submissions[0]!).input.request_token,
        )
        if (query.has('delivery_id'))
          expect(query.get('delivery_id')).toBe(deliveryId)
        return Response.json({
          delivery:
            submissions.length >= 2
              ? { id: deliveryId, state: 'DELIVERED' }
              : null,
        })
      }
      if (init.method === 'POST') {
        submissions.push(String(init.body))
        if (submissions.length === 3) return new Response(null, { status: 409 })
        throw new TypeError('simulated lost response')
      }
      return Response.json({
        window: 'CLOSED',
        templates: [
          {
            id: '44',
            name: 'order_update',
            language: 'ar',
            text: 'Order {{1}}',
            parameterCount: 1,
            semanticSha256: 'a'.repeat(64),
          },
        ],
      })
    })
    vi.stubGlobal('fetch', fetchTemplate)
    const translations: Record<string, string> = {
      'Send WhatsApp template': 'إرسال قالب واتساب',
      'An earlier send was already queued. Your changes were not sent.':
        'أُدرج إرسال سابق في قائمة الانتظار. لم تُرسل تغييراتك.',
      Delivered: 'تم التسليم',
    }
    const translate = vi
      .spyOn(i18n, 't')
      .mockImplementation((message) => translations[message] ?? message)
    const open = async () => {
      await openWasalxTemplateDialog('42', (state: string) =>
        i18n.t(state === 'DELIVERED' ? 'Delivered' : state),
      )
      return document.querySelector('dialog')!
    }
    const submit = (dialog: HTMLDialogElement, value: string) => {
      const select = dialog.querySelector('select')!
      expect(select.disabled).toBe(false)
      if (!select.value) {
        select.value = '44'
        select.dispatchEvent(new Event('change'))
        expect(dialog.querySelector('input')?.value).toBe('')
      }
      const input = dialog.querySelector('input')!
      expect(input.dir).toBe('auto')
      expect(input.readOnly).toBe(false)
      input.value = value
      dialog
        .querySelector('form')!
        .dispatchEvent(new Event('submit', { cancelable: true }))
    }
    const expectRetry = (dialog: HTMLDialogElement) =>
      vi.waitFor(() =>
        expect(dialog.textContent).toContain('You can change the template'),
      )
    const tokenAt = (index: number) =>
      JSON.parse(submissions[index]!).input.request_token
    try {
      let dialog = await open()
      expect(dialog.dir).toBe('rtl')
      expect(dialog.querySelector('h2')?.textContent).toBe('إرسال قالب واتساب')
      submit(dialog, 'synthetic order')
      await expectRetry(dialog)
      expect(JSON.parse(sessionStorage.getItem(storageKey)!)).toEqual({
        token: JSON.parse(submissions[0]!).input.request_token,
      })
      dialog.remove()
      dialog = await open()
      await expectRetry(dialog)
      submit(dialog, 'corrected order')
      await expectRetry(dialog)
      expect(JSON.parse(submissions[1]!).input.parameters).toEqual([
        'corrected order',
      ])
      expect(tokenAt(1)).toBe(tokenAt(0))
      submit(dialog, 'another correction')
      await vi.waitFor(() => expect(dialog.querySelector('form')).toBeNull())
      const receiptStatus = dialog.querySelector('[role="status"]')
      expect(receiptStatus?.textContent).toContain('تم التسليم')
      expect(receiptStatus?.textContent).toContain(
        'أُدرج إرسال سابق في قائمة الانتظار. لم تُرسل تغييراتك.',
      )
      expect(statusLookups).toBe(2)
      expect(tokenAt(2)).toBe(tokenAt(0))
      dialog.remove()
      dialog = await open()
      expect(dialog.querySelector('[role="status"]')?.textContent).toBe(
        'تم التسليم',
      )
      expect(dialog.querySelector('form')).toBeNull()
      expect(JSON.parse(sessionStorage.getItem(storageKey)!)).toEqual({
        token: JSON.parse(submissions[0]!).input.request_token,
        id: deliveryId,
      })
      const button = (label: string) =>
        Array.from(dialog.querySelectorAll('button')).find(
          (item) => item.textContent === label,
        )!
      button('Check template delivery status').click()
      await vi.waitFor(() =>
        expect(button('Check template delivery status').disabled).toBe(false),
      )
      button('Send another template').click()
      await vi.waitFor(() =>
        expect(dialog.querySelector('form')).not.toBeNull(),
      )
      submit(dialog, 'new order')
      await expectRetry(dialog)
      expect(tokenAt(3)).not.toBe(tokenAt(0))
    } finally {
      translate.mockRestore()
      sessionStorage.removeItem(storageKey)
      document.querySelector('dialog')?.remove()
      document.documentElement.lang = originalLang
      document.documentElement.dir = originalDir
      restoreShowModal()
      vi.unstubAllGlobals()
    }
  })

  test.each([
    [
      'en-us',
      'ltr',
      'Set payment responsibility for this Meta account before sending a template.',
    ],
    [
      'ar',
      'rtl',
      'حدّد الجهة المسؤولة عن الدفع لهذا الحساب على ميتا قبل إرسال قالب.',
    ],
  ])(
    'shows the payment responsibility conflict in %s',
    async (locale, direction, message) => {
      const { openWasalxTemplateDialog } = await import(modulePath)
      const catalog = sourceText(
        `${process.cwd()}/../../zammad-package/i18n/wasalx.${locale}.po`,
      )
      const translations = new Map(
        Array.from(
          catalog.matchAll(/^msgid (".*")\r?\nmsgstr (".*")$/gmu),
          ([, source, target]): [string, string] => [
            JSON.parse(source),
            JSON.parse(target),
          ],
        ),
      )
      const html = document.documentElement
      const { lang: originalLang, dir: originalDir } = html
      const scope = 'c'.repeat(64)
      const restoreShowModal = stubShowModal()
      html.lang = locale
      html.dir = ''
      const translate = vi
        .spyOn(i18n, 't')
        .mockImplementation((key) => translations.get(key) ?? key)
      const fetchTemplate = vi.fn(async (url: string, init: RequestInit) => {
        if (url.endsWith('?recovery=1')) return Response.json({ scope })
        if (init.method === 'POST')
          return Response.json(
            { code: 'META_TICKET_TEMPLATE_PAYMENT_RESPONSIBILITY_REQUIRED' },
            { status: 409 },
          )
        return Response.json({
          window: 'CLOSED',
          templates: [
            {
              id: '44',
              name: 'order_update',
              language: 'en',
              text: 'Order update',
              parameterCount: 0,
              semanticSha256: 'a'.repeat(64),
            },
          ],
        })
      })
      vi.stubGlobal('fetch', fetchTemplate)

      try {
        await openWasalxTemplateDialog('42', (state: string) => state)
        const dialog = document.querySelector('dialog')!
        expect(dialog.dir).toBe(direction)
        const select = dialog.querySelector('select')!
        select.value = '44'
        select.dispatchEvent(new Event('change'))
        dialog
          .querySelector('form')!
          .dispatchEvent(new Event('submit', { cancelable: true }))

        const status = dialog.querySelector('[role="status"]')!
        await vi.waitFor(() => expect(status.textContent).toBe(message))
        expect(
          translations.get(
            'Set payment responsibility for this Meta account before sending a template.',
          ),
        ).toBe(message)
        expect(fetchTemplate).toHaveBeenCalledTimes(3)
        expect(select.disabled).toBe(false)
      } finally {
        translate.mockRestore()
        sessionStorage.removeItem(`wasalx:ticket-template:${scope}`)
        document.querySelector('dialog')?.remove()
        html.lang = originalLang
        html.dir = originalDir
        restoreShowModal()
        vi.unstubAllGlobals()
      }
    },
  )
})

describe('WasalX native navigation registration', () => {
  const frontend = `${process.cwd()}/../../zammad-package/app/frontend`
  const routeModule = `${frontend}/apps/desktop/pages/wasalx-groups/routes.ts`
  const menuModule = `${frontend}/apps/desktop/components/layout/LayoutSidebar/LeftSidebar/AvatarMenu/plugins/wasalx-mobile.ts`

  test('registers the agent Groups link on both supported desktop versions', () => {
    const routes = sourceText(routeModule)
    expect(routes).toMatch(/mainNavigation: true/u)
    expect(routes).toMatch(/level: 1/u)
    expect(routes).toMatch(/requiredPermission: \['ticket\.agent'\]/u)
  })

  const zammadVersions = [
    ['7.1.3', 'level', 1],
    ['7.2.3', 'mainNavigation', true],
  ] as const

  type NavigationRoute = { meta?: Record<string, unknown> }

  test.each(zammadVersions)(
    'registers an authenticated agent Groups route in Zammad %s navigation',
    async (_, field, value) => {
      const { default: routes }: { default: NavigationRoute[] } = await import(
        routeModule
      )
      const navigation = routes.filter((route) => route.meta?.[field] === value)
      expect(navigation).toContainEqual(
        expect.objectContaining({
          path: '/wasalx/groups',
          meta: expect.objectContaining({
            requiresAuth: true,
            requiredPermission: ['ticket.agent'],
          }),
        }),
      )
    },
  )

  test('keeps a mobile switch fallback when the native menu item is unavailable', () => {
    const menu = sourceText(menuModule)
    expect(menu).toMatch(
      /import\.meta\.glob<AvatarMenuPlugin>\('\.\/continue-to-mobile\.ts'/u,
    )
    expect(menu).toMatch(
      /show: \(\) => !nativeMobileItem \|\| !\(nativeMobileItem\.show\?\.\(\) \?\? true\)/u,
    )
  })

  test('shows the fallback if Zammad provides no native mobile switch', async () => {
    const { default: menu } = await import(menuModule)
    expect(menu.permission).toBe('ticket.agent')
    expect(menu.show?.()).toBe(true)
  })

  test('suppresses the fallback only while the native mobile switch is visible', async () => {
    const installedMenu = './stubs/wasalx-mobile.ts'
    const nativeMenu = './stubs/continue-to-mobile.ts'
    const { default: menu } = await import(installedMenu)
    const { default: native }: { default: { show?: () => boolean } } =
      await import(nativeMenu)

    expect(menu.show?.()).toBe(false)
    native.show = () => false
    expect(menu.show?.()).toBe(true)
    native.show = () => true
    expect(menu.show?.()).toBe(false)
  })
})
