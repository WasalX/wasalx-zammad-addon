# WasalX Zammad add-on delivery

This repository builds and tests the AGPL-3.0-only WasalX Zammad add-on package. The platform repository ([WasalX/wasalx-platform](https://github.com/WasalX/wasalx-platform)) owns deployments and releases.

## Branching and merging

- Open one focused PR per change from a short-lived branch, synced with `origin/main`, using the [PR template](.github/pull_request_template.md).
- Squash-merge when `ci-gate` is green. Only changes on the [critical paths](AGENTS.md#critical-paths) also need an independent review.
- Keep unfinished work in a draft PR. Never leave it only on a local branch.
- If `main` turns red, revert first through a PR, then land a forward fix with a regression test.

## CI

[CI](.github/workflows/ci.yml) runs on pull requests, pushes to `main`, daily schedule, and manual dispatch:

- **`checks`**: installs pinned Node/pnpm dependencies and Ruby (`ruby-minitest`), tests and runs the copyright header guard (`scripts/check-copyright-headers.mjs`), builds the `.zpm` package (`pnpm run zammad:package`), checks `build/zammad` for unexpected changes, runs package and Ruby contract tests (`pnpm run test:package` plus standalone Ruby contracts), and runs sidebar typecheck and Vitest component tests (`pnpm run typecheck` and `pnpm run test:components`).
- **`codeql`** and **`code-scanning-gate`**: run [CodeQL](.github/workflows/codeql.yml) across Ruby, JavaScript/TypeScript, and GitHub Actions on `main` pushes, daily schedules, and manual dispatches, and fail scheduled/dispatched runs if open blocking alerts exist (`scripts/check-code-scanning.sh`).
- **`ci-gate`**: required status check on `main` verifying that `checks` (and CodeQL where applicable) succeeded.

## Source checks

Local formatting and linting are configured via `.pre-commit-config.yaml`, `.prettierrc.json`, `.stylelintrc.json`, and `.rubocop.yml`:

- `pnpm run format <paths>` / `pnpm run format:check <paths>` for Prettier
- `pnpm exec oxlint --deny-warnings <paths>` for JS/TS/Vue
- `pnpm exec stylelint <paths>` for CSS/Vue styles
- `pre-commit run --files <paths>` for all configured hooks including RuboCop

The Ruby contract tests need more than `pnpm install`:

- Ruby with Minitest on `PATH`.
- The platform contracts that the `Fetch pinned platform test contracts` step in [CI](.github/workflows/ci.yml) downloads. Run that step's commands from the repository root. Git ignores the fetched files.
- Optional: the upstream Zammad files from the next CI step, with `WASALX_TEST_NATIVE_ROOT` set to their folder. Without them, the membership contract skips its native transport case. CI always runs it.

For the [mailbox OAuth contract](tests/zammad-mailbox-oauth-contract.rb), run the CI step that fetches the pinned Zammad and Mail transport sources, set `WASALX_TEST_NATIVE_ROOT` to the resulting directory, then run `ruby tests/zammad-mailbox-oauth-contract.rb`. The contract uses synthetic records and replaces the network clients.

## Mailbox OAuth driver boundary

The [IMAP](zammad-package/app/models/wasalx/mailbox_oauth_imap.rb) and [SMTP](zammad-package/app/models/wasalx/mailbox_oauth_smtp.rb) drivers are server-only subclasses. They have no registered channel adapter, broker endpoint, enrollment or activation path. Password mailboxes and their verification jobs continue using the existing drivers. Do not provision these adapter names on a live channel.

A trusted caller must supply an authorized channel and an in-process callable. [MailboxOauth](zammad-package/app/models/wasalx/mailbox_oauth.rb) defines the Ruby contract. It binds the tenant, instance, mailbox, team, configuration version, address, provider and protocol, and rechecks the active verified team sender before and after obtaining a grant. Its version includes the selected sender, so any future activation must account for changes to that selection. The callable must independently verify the current grant, directory, account, client and protocol permissions. It returns only the exact binding, a transient access token and its UTC Unix millisecond expiry.

The callable defines no HTTP API. Connecting a broker requires authenticated, request-bound service authorization and verified HTTPS. The general control client also permits HTTP, which is unsuitable for token delivery. Keep native `options.auth`, passwords and refresh tokens out of this configuration. Both destinations must pass `WASALX_MAIL_ALLOWED_HOSTS` and the fixed [Google Workspace](https://support.google.com/a/answer/9003945) or [Microsoft 365](https://learn.microsoft.com/en-us/exchange/clients-and-mobile-in-exchange-online/pop3-and-imap4/pop3-and-imap4) transport profile. The drivers use verified TLS on IMAP 993 and mandatory STARTTLS on SMTP 587.

### Signed mailbox target confirmation

The broker can read [`POST /api/v1/wasalx/mailbox-oauth/target`](zammad-package/app/controllers/api/v1/wasalx_mailbox_oauth_targets_controller.rb) over HTTPS with the bound runtime API token. Sign the purpose `wasalx.mailbox-oauth-target.v1`, `POST`, exact path, Unix timestamp in seconds and raw JSON bytes joined by LF using HMAC-SHA256 and the current service JWT secret. Send the timestamp and lowercase hex digest in `X-Wasalx-Timestamp` and `X-Wasalx-Signature`. The workspace window allows 30 seconds past and 5 seconds future.

Send only `purpose`, `tenant_id`, `instance_id`, `actor` (portal `user_id`, decimal string `native_user_id`, integer `revision`), decimal string `mailbox_id` and `protocol` (`imap` or `smtp`). The [contract](tests/zammad-mailbox-oauth-target-contract.rb) requires an active owner with current native management rights and a verified, active sender. The response contains only the driver binding, applied actor and managed team with its `TEAM_SHOW` version. Never log or cache either body. This read cannot verify or activate a draft or release credentials.

## Portal inbox compatibility

[`CONVERSATION_LIST`](zammad-package/lib/wasalx/portal_conversations.rb) accepts an optional `channel` key matching `^[A-Z][A-Z0-9_]{0,63}$`. Omit it for all channels. It intersects with `kind` and the other filters before pagination and open-view counts. Keep the same filters when following a cursor.

Rows include `channel` when known. Explicit `wasalx_channel` keys are trimmed and uppercased. Legacy WhatsApp cases and authorized group chats use `WHATSAPP`, and native email cases use `EMAIL`. A generic handoff keeps `kind: "other"` even when its first article is email. Unknown or malformed channel metadata is omitted. Upgrade the add-on before sending the new filter because older packages reject unknown keys.

## Private WhatsApp ratings

Upgrade the platform API and delivery workers to the [rating v1 contract](https://github.com/WasalX/wasalx-platform/blob/main/docs/portal-operations.md#customer-rating-delivery), including terminal-only `rating_invalidated` support, first. An older API could ignore this flag and send an invalidated question. Pause new rating questions and verify that previously committed survey articles and native intents have settled before replacing the add-on. Restart all help desk workers together after applying the additive migration. Follow the same pause and drain order before a rollback. Older workers cannot enforce the window.

Pending closes use the original UTC transition in the close key. A missing or invalid preview deadline skips the question. The rating row stores the destination digest and original millisecond deadline with the article ID, never a new deadline based on job time. Existing committed questions without proof fail closed. A ticket erasure removes the row, and exports omit these delivery fields.

Rating articles use their existing sender field for the sanitized agent name. Retries keep that name even after a profile change and use current access permissions. Older questions with a previous attempt and conflicting sender evidence fail closed. No additional copy of the name is stored in the rating row or article preferences.

The platform checks the customer window at admission and dispatch. For a reserved question the rating row also retains the original connection, chat, actor and intent IDs. Reopening, changing closed states or changing recipients invalidates the question inside the native update. Communication sends the original reservation with top-level `rating_invalidated: true` for a terminal receipt, even if a later update supersedes the reopen. Retries keep the original article key and recover an existing receipt if admission already won. An accepted send cannot be recalled. Ordinary replies omit both rating fields.

## Releases and DEV promotion

Raise `version` in [package-source.json](zammad-package/package-source.json) whenever packaged files change, so one version never has two digests.

Use [release categories](.github/release.yml) to organize changelog labels. The platform pins the add-on commit and package digest in `zammad-addon.json` and manages DEV promotion, release candidates, and rollbacks.

## Native reply compatibility

The article callback checks the locked ticket destination before accepting a reply. Neutral routes carry `channel`, `conversation_id`, `message_id` and `native_group_id` from the ticket. A nonblank `group_id` must match the conversation. Legacy WhatsApp replies still require their group or direct chat ID. The preflight endpoint must return `available: true` and a boolean `keep_open`.

Neutral direct replies require `direct_text_reply: true` and `keep_open: false` from the platform. Older platforms without this proof cannot admit them. Only plain text without media or quotes is eligible. On preflight and delivery the add-on verifies current agent update access and signs only the native ticket group without admin privileges. Moving the ticket to another group blocks delivery even when the agent can update both groups.

Queued replies preserve the original message context. A changed ticket, connection, group or neutral conversation prevents delivery. Older queued agent replies without a saved ticket, connection and chat binding fail terminally without contacting WasalX. A WhatsApp survey can use independent proof from its rating record. Invalidated surveys settle only against their original reservation. Check the recipient and delivery history before composing a new reply. Already accepted replies retain their delivery receipt.

## Deviations

| Rule                             | Exception and reason                                                                                                                                                                                                                                                                               | Review by  |
| -------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------- |
| Format and lint run in `ci-gate` | They run only through the local pre-commit hooks, on changed files. Prettier, Oxlint and Stylelint pass on every checked file, but about 2,500 RuboCop findings remain, and fixing them changes the shipped package. Clean them together with a package version change, then add the checks to CI. | 2027-03-31 |
