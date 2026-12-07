<!-- SPDX-License-Identifier: AGPL-3.0-only -->
<!-- Copyright (c) 2026 WasalX -->
<script setup lang="ts">
import { computed, ref } from 'vue'
import { useWasalxTicketOperations } from '#shared/components/WasalxTicketOperations/useWasalxTicketOperations.ts'
import WasalxTicketOperations from '#shared/components/WasalxTicketOperations/WasalxTicketOperations.vue'
import { useTicketInformation } from '#mobile/pages/ticket/composable/useTicketInformation.ts'
const { ticket } = useTicketInformation()
const ticketId = computed(() => ticket.value?.internalId)
const unavailable = ref(false)
const operations = useWasalxTicketOperations(ticketId, {
  show: () => {
    unavailable.value = false
  },
  hide: () => {
    unavailable.value = true
  },
})
</script>
<template>
  <section
    class="wasalx-font space-y-3 rounded-lg bg-white p-3 text-neutral-950 dark:bg-gray-950 dark:text-white"
    :aria-label="$t('WasalX operations')"
  >
    <WasalxTicketOperations :operations="operations" />
    <button
      v-if="operations.canSendTemplate.value"
      type="button"
      class="min-h-11 w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 font-medium text-neutral-950 focus-visible:outline-2 focus-visible:outline-offset-2 dark:border-gray-700 dark:bg-gray-950 dark:text-white"
      data-test-id="wasalx-send-template"
      @click="operations.openTemplatePicker"
    >
      {{ $t('Send WhatsApp template') }}
    </button>
    <p v-if="unavailable" role="status">
      {{ $t('No WasalX operations are available for this ticket.') }}
    </p>
    <RouterLink
      to="/wasalx/groups"
      class="flex min-h-11 w-full items-center justify-center rounded-lg border border-current px-3 py-2 font-medium focus-visible:outline-2 focus-visible:outline-offset-2"
    >
      {{ $t('WhatsApp Groups') }}
    </RouterLink>
  </section>
</template>
