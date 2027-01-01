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

## Portal inbox compatibility

[`CONVERSATION_LIST`](zammad-package/lib/wasalx/portal_conversations.rb) accepts an optional `channel` key matching `^[A-Z][A-Z0-9_]{0,63}$`. Omit it for all channels. It intersects with `kind` and the other filters before pagination and open-view counts. Keep the same filters when following a cursor.

Rows include `channel` when known. Explicit `wasalx_channel` keys are trimmed and uppercased. Legacy WhatsApp cases and authorized group chats use `WHATSAPP`, and native email cases use `EMAIL`. A generic handoff keeps `kind: "other"` even when its first article is email. Unknown or malformed channel metadata is omitted. Upgrade the add-on before sending the new filter because older packages reject unknown keys.

## Releases and DEV promotion

Raise `version` in [package-source.json](zammad-package/package-source.json) whenever packaged files change, so one version never has two digests.

Use [release categories](.github/release.yml) to organize changelog labels. The platform pins the add-on commit and package digest in `zammad-addon.json` and manages DEV promotion, release candidates, and rollbacks.

## Native reply compatibility

The article callback checks the locked ticket destination before accepting a reply. Neutral routes carry both `channel` and `conversation_id`. A nonblank `group_id` must match the conversation. Legacy WhatsApp replies still require their group or direct chat ID. The preflight endpoint must return `available: true` and a boolean `keep_open`.

Queued replies preserve the original message context. A changed ticket, connection, group or neutral conversation prevents delivery. Older queued replies without a saved ticket, connection and chat binding fail terminally without contacting WasalX. Check the recipient and delivery history before composing a new reply. Already accepted replies retain their delivery receipt.

## Deviations

| Rule                             | Exception and reason                                                                                                                                                                                                                                                                               | Review by  |
| -------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------- |
| Format and lint run in `ci-gate` | They run only through the local pre-commit hooks, on changed files. Prettier, Oxlint and Stylelint pass on every checked file, but about 2,500 RuboCop findings remain, and fixing them changes the shipped package. Clean them together with a package version change, then add the checks to CI. | 2027-03-31 |
