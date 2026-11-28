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

const ticketAttributes = (ticket: TicketById) => {
  const values = ticket.objectAttributeValues || []
  return new Map(values.map((item) => [item.attribute.name, item.value]))
}

const canUseWasalxComposer = (ticket: TicketById) => {
  const attributes = ticketAttributes(ticket)
  if (
    !attributes.get('wasalx_connection_id') ||
    !attributes.get('wasalx_group_id')
  )
    return false

  const marker = attributes.get('wasalx_bot_conversation')
  const state = attributes.get('wasalx_bot_state')
  const direct =
    marker === true || String(marker).toLowerCase() === 'true' || Boolean(state)
  return (
    !direct ||
    state === 'HUMAN' ||
    (state === 'BOT' && attributes.get('wasalx_bot_keep_open') === 'true')
  )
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

const actionPlugin: TicketArticleActionPlugin = {
  order: 350,

  addActions(ticket, article) {
    if (!canUseWasalxComposer(ticket)) return []
    if (article.type?.name !== ARTICLE_TYPE) return []
    if (article.internal !== false || !replyIdentity(article)) return []
    if (
      article.sender?.name !== EnumTicketArticleSenderName.Customer &&
      article.sender?.name !== EnumTicketArticleSenderName.Agent
    )
      return []

    const action: TicketArticleAction = {
      apps: ['mobile', 'desktop'],
      label: __('Reply on WhatsApp'),
      name: ARTICLE_TYPE,
      icon: 'reply',
      alwaysVisible: true,
      view: { agent: ['change'] },
      perform(_ticket, currentArticle, { openReplyForm }) {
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
    if (!canUseWasalxComposer(ticket)) return []

    const type: TicketArticleType = {
      apps: ['mobile', 'desktop'],
      value: ARTICLE_TYPE,
      label: __('WhatsApp'),
      buttonLabel: __('Send on WhatsApp'),
      icon: 'whatsapp',
      view: { agent: ['change'] },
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
      internal: false,
      contentType: 'text/plain',
      onOpened: prepareWasalxComposer,
      onSelected: prepareWasalxComposer,
      onDeselected: detachWasalxReplyPreviewFromComposer,
      editorMeta: {
        footer: {
          maxlength: 4096,
          allowExceedMaxLength: false,
        },
      },
    }
    return [type]
  },
}

export default actionPlugin
