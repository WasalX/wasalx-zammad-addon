# SPDX-License-Identifier: AGPL-3.0-only
# Delegated requests contain customer content and verified human assurance.
# Copyright (c) 2026 WasalX
Rails.application.config.filter_parameters += %i[input actor assurance file]
# The worker sends the customer's rating message with its WhatsApp chat and message identifiers, which contain a phone number.
Rails.application.config.filter_parameters += [/\A(?:chat_id|message_id|text)\z/]
