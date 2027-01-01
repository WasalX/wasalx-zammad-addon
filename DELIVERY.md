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

The [IMAP](zammad-package/app/models/wasalx/mailbox_oauth_imap.rb) and [SMTP](zammad-package/app/models/wasalx/mailbox_oauth_smtp.rb) drivers are server-only subclasses. They have no registered channel adapter, broker endpoint or activation path. Password mailboxes and their verification jobs continue using the existing drivers. Do not provision these adapter names on a live channel.

For an inactive OAuth draft, send `MAILBOX_CREATE` with an `operation_id` UUID and exactly `config.email`, `config.name`, `config.team_id` and `config.oauth_provider` (`google_workspace` or `microsoft_365`). Omit `credentials`. The caller needs both email and group administration and an active team. The add-on chooses both transports, checks the host allowlist and preserves the selected sender. Creation grants no access, starts no verification and cannot convert an existing mailbox.

A sender alias cannot reuse the same IMAP account and folder across password and OAuth mailboxes. Duplicate checks ignore case for provider logins and the default `INBOX`. Other folders retain their case. Reusing a saved password still requires the exact username on the same host.

`MAILBOX_SHOW` and `MAILBOX_LIST` expose a top-level `oauth_provider` only for an exact allowed profile with a single active address and an active team. The mailbox is read-only, both password flags are false and the standard version binds the address, team, sender and options. A missing marker means the caller must refuse OAuth setup. See the [synthetic storage contract](tests/zammad-mailbox-storage-contract.rb).

A trusted caller must supply an authorized channel and an in-process callable. [MailboxOauth](zammad-package/app/models/wasalx/mailbox_oauth.rb) defines the Ruby contract. It binds the tenant, instance, mailbox, team, configuration version, address, provider and protocol, and rechecks the active verified team sender before and after obtaining a grant. Its version includes the selected sender, so any future activation must account for changes to that selection. The callable must independently verify the current grant, directory, account, client and protocol permissions. It returns only the exact binding, a transient access token and its UTC Unix millisecond expiry.

The callable defines no HTTP API. Connecting a broker requires authenticated, request-bound service authorization and verified HTTPS. The general control client also permits HTTP, which is unsuitable for token delivery. Keep native `options.auth`, passwords and refresh tokens out of this configuration. Both destinations must pass `WASALX_MAIL_ALLOWED_HOSTS` and the fixed [Google Workspace](https://support.google.com/a/answer/9003945) or [Microsoft 365](https://learn.microsoft.com/en-us/exchange/clients-and-mobile-in-exchange-online/pop3-and-imap4/pop3-and-imap4) transport profile. The drivers use verified TLS on IMAP 993 and mandatory STARTTLS on SMTP 587.

## Portal inbox compatibility

[`CONVERSATION_LIST`](zammad-package/lib/wasalx/portal_conversations.rb) accepts an optional `channel` key matching `^[A-Z][A-Z0-9_]{0,63}$`. Omit it for all channels. It intersects with `kind` and the other filters before pagination and open-view counts. Keep the same filters when following a cursor.

Rows include `channel` when known. Explicit `wasalx_channel` keys are trimmed and uppercased. Legacy WhatsApp cases and authorized group chats use `WHATSAPP`, and native email cases use `EMAIL`. A generic handoff keeps `kind: "other"` even when its first article is email. Unknown or malformed channel metadata is omitted. Upgrade the add-on before sending the new filter because older packages reject unknown keys.

## Private WhatsApp ratings

Upgrade the platform API and delivery workers to the [rating v1 contract](https://github.com/WasalX/wasalx-platform/blob/main/docs/portal-operations.md#customer-rating-delivery), including terminal-only `rating_invalidated` support, first. An older API could ignore this flag and send an invalidated question. Pause new rating questions and verify that previously committed survey articles and native intents have settled before replacing the add-on. Restart all help desk workers together after applying the additive migration. Follow the same pause and drain order before a rollback. Older workers cannot enforce the window.

Pending closes use the original UTC transition in the close key. A missing or invalid preview deadline skips the question. The rating row stores the destination digest and original millisecond deadline with the article ID, never a new deadline based on job time. Existing committed questions without proof fail closed. A ticket erasure removes the row, and exports omit these delivery fields.

The platform checks the customer window at admission and dispatch. For a reserved question the rating row also retains the original connection, chat, actor and intent IDs. Reopening, changing closed states or changing recipients invalidates the question inside the native update. Communication sends the original reservation with top-level `rating_invalidated: true` for a terminal receipt, even if a later update supersedes the reopen. Retries keep the original article key and recover an existing receipt if admission already won. An accepted send cannot be recalled. Ordinary replies omit both rating fields.

## Releases and DEV promotion

Raise `version` in [package-source.json](zammad-package/package-source.json) whenever packaged files change, so one version never has two digests.

Use [release categories](.github/release.yml) to organize changelog labels. The platform pins the add-on commit and package digest in `zammad-addon.json` and manages DEV promotion, release candidates, and rollbacks.

## Deviations

| Rule                             | Exception and reason                                                                                                                                                                                                                                                                               | Review by  |
| -------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------- |
| Format and lint run in `ci-gate` | They run only through the local pre-commit hooks, on changed files. Prettier, Oxlint and Stylelint pass on every checked file, but about 2,500 RuboCop findings remain, and fixing them changes the shipped package. Clean them together with a package version change, then add the checks to CI. | 2027-03-31 |
