// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 WasalX

import { shallowRef, type ShallowRef } from 'vue'
import type { TicketById } from '#shared/entities/ticket/types.ts'
import * as session from '#shared/stores/session.ts'

type Destination = {
  connection_id: string
  channel: string
  conversation_id: string
  message_id: string
  group_id?: string
}

type Decision = {
  key: string
  allowed: ShallowRef<boolean>
  expires: number
}

// Native article actions and types are computed synchronously, once per article
// and once per form. Share the same reactive lookup for one live ticket object.
const decisions = new WeakMap<TicketById, Decision>()

export const directTextEligible = (
  ticket: TicketById,
  destination: Destination,
) => {
  const id = ticket.internalId
  const user = session.useSessionStore().userId
  const group = ticket.group?.id
  const nativeGroupId =
    typeof group === 'string'
      ? Number(/^gid:\/\/zammad\/Group\/([1-9][0-9]*)$/u.exec(group)?.[1])
      : NaN
  if (
    !ticket.policy?.agentReadAccess ||
    !ticket.policy.update ||
    !user ||
    !Number.isSafeInteger(nativeGroupId) ||
    !Number.isSafeInteger(id) ||
    id <= 0
  )
    return false

  const key = JSON.stringify([user, id, nativeGroupId, destination])
  const current = decisions.get(ticket)
  if (current?.key === key && Date.now() < current.expires)
    return current.allowed.value

  const decision = {
    key,
    allowed: shallowRef(false),
    expires: Date.now() + 15_000,
  }
  decisions.set(ticket, decision)
  if (current) current.allowed.value = false
  void loadEligibility(id, nativeGroupId, destination).then((allowed) => {
    if (decisions.get(ticket) === decision && Date.now() < decision.expires)
      decision.allowed.value = allowed
  })
  return decision.allowed.value
}

const loadEligibility = async (
  ticketId: number,
  nativeGroupId: number,
  destination: Destination,
) => {
  try {
    const response = await fetch(
      `/api/v1/wasalx/tickets/${ticketId}/reply-eligibility`,
      {
        credentials: 'same-origin',
        cache: 'no-store',
        headers: { Accept: 'application/json' },
        signal: AbortSignal.timeout(10_000),
      },
    )
    if (!response.ok) return false
    const value = await response.json()
    return (
      value?.direct_text_reply === true &&
      value.ticket_id === ticketId &&
      value.connection_id === destination.connection_id &&
      value.channel === destination.channel &&
      value.conversation_id === destination.conversation_id &&
      value.message_id === destination.message_id &&
      value.native_group_id === nativeGroupId &&
      value.group_id === destination.group_id
    )
  } catch {
    // Absence of a current decision can never grant a reply.
    return false
  }
}
