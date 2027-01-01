// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 WasalX

import type { FieldEditorContext } from '#shared/components/Form/fields/FieldEditor/types.ts'
import type { FormRef } from '#shared/components/Form/types.ts'
import type {
  TicketArticle,
  TicketById,
} from '#shared/entities/ticket/types.ts'
import { EnumTicketArticleSenderName } from '#shared/graphql/types.ts'
import { getAcceptableFileTypesString } from '#shared/utils/files.ts'

import { directTextEligible } from '../wasalxReplyEligibility.ts'
import { observeWasalxValidationRemoval } from '../../../../form/validation/rules/wasalx-require-one.ts'

import {
  attachWasalxReplyPreview,
  detachWasalxReplyPreview,
} from '../wasalxReplyPreview.ts'

import type {
  TicketArticleAction,
  TicketArticleActionPlugin,
  TicketArticleType,
} from './types.ts'

const ARTICLE_TYPE = 'wasalx group message'
const textReplyLabel = __('Reply with text')

// This is the deliberately conservative intersection of the media types and
// sizes accepted by WasalX's scanner and both provider adapters. Agents get a
// useful validation error before an unsupported file becomes a terminal
// delivery failure.
const allowedFiles = [
  {
    label: __('Image file'),
    types: ['image/jpeg', 'image/png'],
    size: 5 * 1024 * 1024,
  },
  {
    label: __('Audio file'),
    types: ['audio/mp4', 'audio/mpeg', 'audio/ogg'],
    size: 16 * 1024 * 1024,
  },
  { label: __('Video file'), types: ['video/mp4'], size: 16 * 1024 * 1024 },
  {
    label: __('Document file'),
    types: [
      'application/pdf',
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    ],
    size: 25 * 1024 * 1024,
  },
]
const acceptableFileTypes = getAcceptableFileTypesString(allowedFiles)

const connectionIdPattern =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu

// A blank optional field is absent. An invalid one must never select a fallback.
const identifier = (value: unknown) => {
  if (value == null || (typeof value === 'string' && !value.trim())) return
  if (
    typeof value !== 'string' ||
    value !== value.trim() ||
    value.length > 512 ||
    /[\p{Cc}\p{Cf}]/u.test(value)
  )
    return null
  return value
}

// Only choose the UI. Preflight authorizes the locked ticket and its destination.
export const wasalxComposerKind = (ticket: TicketById) => {
  const attributes = new Map<string, unknown>()
  for (const { attribute, value } of ticket.objectAttributeValues || []) {
    if (!attribute.name.startsWith('wasalx_')) continue
    if (attributes.has(attribute.name)) return
    attributes.set(attribute.name, value)
  }
  const connection = attributes.get('wasalx_connection_id')
  if (typeof connection !== 'string' || !connectionIdPattern.test(connection))
    return

  const group = identifier(attributes.get('wasalx_group_id'))
  const channel = identifier(attributes.get('wasalx_channel'))
  const conversation = identifier(attributes.get('wasalx_conversation_id'))
  const message = identifier(attributes.get('wasalx_message_id'))
  if ([group, channel, conversation, message].includes(null)) return

  const marker = attributes.get('wasalx_bot_conversation')
  const state = attributes.get('wasalx_bot_state')
  const keepOpen = attributes.get('wasalx_bot_keep_open')
  const direct =
    marker === true || String(marker).toLowerCase() === 'true' || Boolean(state)

  if (channel || conversation || message) {
    if (
      !channel ||
      !/^[A-Z][A-Z0-9_]{0,63}$/u.test(channel) ||
      !conversation ||
      (group && group !== conversation) ||
      channel === 'EMAIL'
    )
      return
    if (channel !== 'WHATSAPP') {
      if (!message || direct || keepOpen === 'true') return
      if (
        directTextEligible(ticket, {
          connection_id: connection.toLowerCase(),
          channel,
          conversation_id: conversation,
          message_id: message,
          group_id: group ?? undefined,
        })
      )
        return 'message'
      return
    }
  }

  if (!group) return
  if (!direct || state === 'HUMAN' || (state === 'BOT' && keepOpen === 'true'))
    return 'whatsapp'
}

const replyIdentity = (article: TicketArticle): string | undefined => {
  if (article.messageId) return article.messageId
  const id = String(article.internalId ?? '')
  return /^[1-9][0-9]{0,15}$/.test(id) ? `wasalx-article:${id}` : undefined
}

// Zammad 7.2 passes FormRef; older versions pass the editor context separately.
type ComposerTarget = FormRef | { body: FieldEditorContext } | undefined

const isComposerForm = (target: ComposerTarget): target is FormRef =>
  Boolean(target && 'getNodeByName' in target)

const replyEditor = (target: ComposerTarget) => {
  const context = isComposerForm(target)
    ? (target.getNodeByName('body')?.context as FieldEditorContext | undefined)
    : target?.body
  return typeof context?.getEditorValue === 'function' ? context : undefined
}

type ComposerHook = (
  ticket: TicketById,
  target: ComposerTarget,
  legacyForm?: FormRef,
) => void

const prepareWasalxComposer: ComposerHook = (ticket, target, legacyForm) => {
  const form = isComposerForm(target) ? target : legacyForm
  observeWasalxValidationRemoval(form?.getNodeByName('body'))
  observeWasalxValidationRemoval(form?.getNodeByName('attachments'))
  const body = replyEditor(target)
  if (body) attachWasalxReplyPreview(ticket, body, form)
}

const detachWasalxReplyPreviewFromComposer: ComposerHook = (
  _ticket,
  target,
) => {
  const body = replyEditor(target)
  if (body) detachWasalxReplyPreview(body)
}

const clearRetainedQuote: ComposerHook = (_ticket, target, legacyForm) => {
  const form = isComposerForm(target) ? target : legacyForm
  const quote = form?.getNodeByName('inReplyTo')
  if (quote?.value) void quote.input(null, false)
}

const canReplyTo = (article: TicketArticle) =>
  article.type?.name === ARTICLE_TYPE &&
  article.internal === false &&
  (article.sender?.name === EnumTicketArticleSenderName.Customer ||
    article.sender?.name === EnumTicketArticleSenderName.Agent) &&
  Boolean(replyIdentity(article))

const actionPlugin: TicketArticleActionPlugin = {
  order: 350,

  addActions(ticket, article) {
    if (!canReplyTo(article)) return []
    const kind = wasalxComposerKind(ticket)
    if (!kind) return []

    const action: TicketArticleAction = {
      apps: ['mobile', 'desktop'],
      ...(kind === 'message'
        ? { label: textReplyLabel }
        : { label: __('Reply on WhatsApp') }),
      name: ARTICLE_TYPE,
      icon: 'reply',
      alwaysVisible: true,
      view: { agent: ['change'] },
      perform(currentTicket, currentArticle, { openReplyForm }) {
        if (
          !canReplyTo(currentArticle) ||
          wasalxComposerKind(currentTicket) !== kind
        )
          return
        // Neutral routes have no provider quote or comment-visibility contract.
        if (kind === 'message') {
          openReplyForm({
            articleType: ARTICLE_TYPE,
            internal: false,
            inReplyTo: null,
          })
          return
        }
        openReplyForm({
          articleType: ARTICLE_TYPE,
          inReplyTo: replyIdentity(currentArticle),
          internal: false,
        })
      },
    }
    return [action]
  },

  addTypes(ticket) {
    const kind = wasalxComposerKind(ticket)
    if (!kind) return []

    const common = {
      apps: ['mobile', 'desktop'],
      value: ARTICLE_TYPE,
      view: { agent: ['change'] },
      internal: false,
      contentType: 'text/plain',
      editorMeta: {
        footer: {
          maxlength: 4096,
          allowExceedMaxLength: false,
        },
      },
    } satisfies Partial<TicketArticleType>
    if (kind === 'message') {
      return [
        {
          ...common,
          label: __('Message'),
          buttonLabel: textReplyLabel,
          icon: 'message',
          onSelected: clearRetainedQuote,
          onOpened: clearRetainedQuote,
          fields: {
            body: { required: true, validation: 'length:1,4096' },
          },
        },
      ]
    }
    const type: TicketArticleType = {
      ...common,
      label: __('WhatsApp'),
      buttonLabel: __('Send on WhatsApp'),
      icon: 'whatsapp',
      fields: {
        body: {
          required: false,
          validation: 'wasalx_require_one:attachments|length:1,4096',
        },
        attachments: {
          validation: 'wasalx_require_one:body',
          accept: acceptableFileTypes,
          multiple: true,
          allowedFiles,
        },
      },
      onOpened: prepareWasalxComposer,
      onSelected: prepareWasalxComposer,
      onDeselected: detachWasalxReplyPreviewFromComposer,
    }
    return [type]
  },
}

export default actionPlugin
