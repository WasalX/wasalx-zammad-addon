# SPDX-License-Identifier: AGPL-3.0-only
Zammad::Application.routes.draw do
  # Copyright (c) 2026 WasalX
  get '/api/v1/wasalx/health', to: 'api/v1/wasalx_health#show'
  post '/api/v1/wasalx/service/identity', to: 'api/v1/wasalx_service_identities#create'
  get '/api/v1/wasalx/service/readiness', to: 'api/v1/wasalx#service_readiness'
  get '/api/v1/wasalx/service/catalog', to: 'api/v1/wasalx#service_catalog'
  post '/api/v1/wasalx/privacy', to: 'api/v1/wasalx#privacy_operation'
  post '/api/v1/wasalx/membership', to: 'api/v1/wasalx_memberships#create'
  post '/api/v1/wasalx/portal-workspace/upload', to: 'api/v1/wasalx_portal_workspace#upload'
  post '/api/v1/wasalx/portal-workspace', to: 'api/v1/wasalx_portal_workspace#create'
  post '/api/v1/wasalx/routing/configuration', to: 'api/v1/wasalx_routing_configurations#create'
  post '/api/v1/wasalx/workspace/settings', to: 'api/v1/wasalx_workspace_settings#create'
  get '/api/v1/wasalx/owners/:user_id/availability', to: 'api/v1/wasalx#owner_availability'
  get '/api/v1/wasalx/tickets/:ticket_id/panel', to: 'api/v1/wasalx#panel'
  get '/api/v1/wasalx/tickets/:ticket_id/templates', to: 'api/v1/wasalx#ticket_templates'
  post '/api/v1/wasalx/tickets/:ticket_id/templates', to: 'api/v1/wasalx#ticket_templates'
  post '/api/v1/wasalx/tickets/:ticket_id/read-signal', to: 'api/v1/wasalx#read_signal'
  get '/api/v1/wasalx/tickets/:ticket_id/reply-eligibility', to: 'api/v1/wasalx#reply_eligibility'
  post '/api/v1/wasalx/tickets/:ticket_id/reply-preview', to: 'api/v1/wasalx#reply_preview'
  post '/api/v1/wasalx/tickets/:ticket_id/native-intents/:operation_id/reconcile-absent',
       to: 'api/v1/wasalx#reconcile_direct_native_intent'
  post '/api/v1/wasalx/tickets/:ticket_id/customer-close-context', to: 'api/v1/wasalx#customer_close_context'
  get '/api/v1/wasalx/tickets/:ticket_id/customer-closes/:command_id', to: 'api/v1/wasalx#customer_close'
  post '/api/v1/wasalx/tickets/:ticket_id/customer-closes/:command_id', to: 'api/v1/wasalx#customer_close'
  post '/api/v1/wasalx/tickets/:ticket_id/rating-answers', to: 'api/v1/wasalx#rating_answer'
  get '/api/v1/wasalx/tickets/:ticket_id/quoted-commands/:execution_id', to: 'api/v1/wasalx#quoted_command'
  post '/api/v1/wasalx/tickets/:ticket_id/quoted-commands/:execution_id', to: 'api/v1/wasalx#quoted_command'
  post '/api/v1/wasalx/tickets/:ticket_id/quoted-command-context', to: 'api/v1/wasalx#quoted_command_context'
  post '/api/v1/wasalx/tickets/:ticket_id/articles/:article_id/retry', to: 'api/v1/wasalx#retry_delivery'
  post '/api/v1/wasalx/tickets/:ticket_id/articles/:article_id/routing/retry', to: 'api/v1/wasalx#retry_email_routing'
  get '/api/v1/wasalx/group_workspace/groups', to: 'api/v1/wasalx#group_workspace_groups'
  get '/api/v1/wasalx/group_workspace/groups/:group_id/messages', to: 'api/v1/wasalx#group_workspace_messages'
  get '/api/v1/wasalx/group_workspace/groups/:group_id/participants', to: 'api/v1/wasalx#group_workspace_participants'
  get '/api/v1/wasalx/group_workspace/groups/:group_id/messages/:message_id/context',
      to: 'api/v1/wasalx#group_workspace_context'
  get '/api/v1/wasalx/group_workspace/groups/:group_id/tickets', to: 'api/v1/wasalx#group_workspace_tickets'
  get '/api/v1/wasalx/group_workspace/ticket_groups', to: 'api/v1/wasalx#group_workspace_ticket_groups'
  post '/api/v1/wasalx/group_workspace/groups/:group_id/messages/:message_id/tickets',
       to: 'api/v1/wasalx#group_workspace_create_ticket'
  post '/api/v1/wasalx/group_workspace/groups/:group_id/messages/:message_id/ticket_links',
       to: 'api/v1/wasalx#group_workspace_link_ticket'
  post '/api/v1/wasalx/group_workspace/groups/:group_id/read', to: 'api/v1/wasalx#group_workspace_read'
  post '/api/v1/wasalx/group_workspace/groups/:group_id/send', to: 'api/v1/wasalx#group_workspace_send'
  post '/api/v1/wasalx/group_workspace/groups/:group_id/messages/:message_id/reactions',
       to: 'api/v1/wasalx#group_workspace_reaction'
  get '/api/v1/wasalx/group_workspace/groups/:group_id/messages/:message_id/media',
      to: 'api/v1/wasalx#group_workspace_message_media'
  get '/api/v1/wasalx/group_workspace/uploads/:upload_id/:store_id', to: 'api/v1/wasalx#group_workspace_upload'
  delete '/api/v1/wasalx/group_workspace/uploads/:upload_id/:store_id',
         to: 'api/v1/wasalx#group_workspace_upload_destroy'
end
