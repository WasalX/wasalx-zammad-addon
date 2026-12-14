# WasalX Zammad add-on agent instructions

## Project facts

- Repository [WasalX/wasalx-zammad-addon](https://github.com/WasalX/wasalx-zammad-addon). The main branch is `main`.
- Other repos: [WasalX/wasalx-platform](https://github.com/WasalX/wasalx-platform) (primary)
- Environments: ci (the platform owns deployment and release environments).
- The private [WasalX project board](https://github.com/orgs/WasalX/projects/1) holds the project brief.
- See the [add-on milestones](https://github.com/WasalX/wasalx-zammad-addon/milestones) for the current release plan. Each ships with its matching platform tag.
- Lead threads are WasalX Master, WasalX Delivery, WasalX QA, and WasalX Design.
- UI project: yes. The sidebar and package UI follow the shared [DESIGN.md](https://github.com/WasalX/wasalx-platform/blob/main/DESIGN.md) UI contract and [WasalX design tokens](https://github.com/WasalX/wasalx-platform/blob/main/app/design-system/tokens.css).
- Follow the [platform agent instructions](https://github.com/WasalX/wasalx-platform/blob/main/AGENTS.md) and [platform delivery rules](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md) for shared rules.
- Follow the [security policy](SECURITY.md) to report vulnerabilities privately.
- If these instructions disagree with code or configuration, the code wins and this file is fixed in the same PR.

## Critical paths

Critical changes require one independent review under the [delivery merge rules](DELIVERY.md#branching-and-merging) and [platform merge rules](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#branching-and-merging). [.github/critical-paths.json](.github/critical-paths.json) is the single source mapping the six critical classes to files: production configuration and deploys; secrets and credentials; real people's or customer data (migrations, deletion, retention, permissions, audit logs, and server-side API or outbound exposure — the server is the exposure boundary); making anything public; production hosts, VMs, and outside-access rules; and repo settings, branch protection, and release gates (workflows, required checks, non-dependency `package.json` changes, and deleting, skipping, or weakening tests). Review is also required for unlisted changes in a critical class.

Changes outside the six critical classes merge on green required CI without review, including docs, UI, formatter and linter configuration, added or changed tests that preserve coverage, routine dependency and lockfile updates, and refactors.

## Build and checks

- Use the Node.js version set in [CI](.github/workflows/ci.yml) and the pnpm version pinned in [package.json](package.json). Run `corepack enable` and `pnpm install --frozen-lockfile`.
- Run `pnpm run zammad:package` to build the [package definition](zammad-package/package-source.json) and its sources into a `.zpm` and manifest under [build/zammad](build/zammad/). Older source snapshots are organized by package version under [historical-source](historical-source/).
- The add-on release is the package build pinned by the platform in [zammad-addon.json](https://github.com/WasalX/wasalx-platform/blob/main/zammad-addon.json).
- Run `pnpm run test:package` for package tests, `pnpm run test:components` for sidebar component tests, and `pnpm run check:changed` to run the suites affected by local changes using the Tier 1 selector. CI supplies Ruby and the pinned platform contract files.
- Run `pnpm run format <paths>` to format JavaScript, TypeScript, Vue, or CSS. Run `pre-commit run --files <paths>` for the [source checks](DELIVERY.md#source-checks), including Ruby lint and layout.
- CI lints its workflows with a checksum-verified [actionlint release](https://github.com/kjanat/actionlint/releases).
- The current package and manifest are generated during CI. On every run, CI rejects changes to tracked artifacts and unexpected untracked files under `build/zammad`, checks test ownership, and runs the sidebar TypeScript typecheck. On pull requests, [Tier 1 selection](DELIVERY.md#cicd-tiers) runs only the affected heavy suites (package tests, standalone Ruby contracts, and sidebar component tests) and skips all three for inert documentation edits; `main` pushes, schedules, and manual dispatches run all suites.
