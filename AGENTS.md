# WasalX Zammad add-on agent instructions

## Project facts

- Repository [WasalX/wasalx-zammad-addon](https://github.com/WasalX/wasalx-zammad-addon). The main branch is `main`.
- Other repos: [WasalX/wasalx-platform](https://github.com/WasalX/wasalx-platform) (primary)
- The private [WasalX project board](https://github.com/orgs/WasalX/projects/1) holds the project brief.
- See the [add-on milestones](https://github.com/WasalX/wasalx-zammad-addon/milestones) for the current release plan. Each ships with its matching platform tag.
- Lead threads are WasalX Master, WasalX Delivery, WasalX QA, and WasalX Design.
- UI project: yes. The sidebar and package UI follow the shared [DESIGN.md](https://github.com/WasalX/wasalx-platform/blob/main/DESIGN.md) UI contract and [WasalX design tokens](https://github.com/WasalX/wasalx-platform/blob/main/app/design-system/tokens.css).
- Follow the [platform agent instructions](https://github.com/WasalX/wasalx-platform/blob/main/AGENTS.md) and [platform delivery rules](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md) for shared rules.
- Follow the [security policy](SECURITY.md) to report vulnerabilities privately.
- If these instructions disagree with code or configuration, the code wins and this file is fixed in the same PR.

## Critical paths

Critical changes require one independent review under the [platform merge rules](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#branching-and-merging). The [CI critical-path list](.github/critical-paths.json) maps these classes to files. Review is also required for changes in a critical class outside the listed paths.

- **Migrations, deletion, and retention** include `zammad-package/db/addon/wasalx/` and privacy, upload cleanup, and expiry code.
- **Sign-in, authorization, tenant isolation, and secrets** include session, membership, service identity, delegation, credential handling, routes, and API controllers. The server is the exposure boundary for real data. Review changes to who can access real data and what the server returns or sends.
- **Outbound safety** includes message and mail routing, delivery, and TLS safeguards in `zammad-package/`.
- **Merge gates** include repo settings, workflows, the review verifier and policy, source and test gates and their fixtures, formatter and linter configuration, and `pnpm-workspace.yaml`. Deleting, skipping, or weakening a test requires critical review. Every `package.json` change requires review, including dependency bumps, because the file controls source checks.
- **Production configuration and deploys** include `infra/docker/full/zammad/`, `scripts/build-zammad-package.mjs`, `zammad-package/package-source.json`, `build/zammad/*.zpm`, `zammad-package/compatibility-artifacts.json`, and `historical-source/**`.

Changes outside the critical classes and listed paths merge on green required CI. Examples include docs, UI that only displays fields already returned by the API, tests that preserve or improve coverage, lockfile-only updates, and refactors.

## Build and checks

- Use the Node.js version set in [CI](.github/workflows/ci.yml) and the pnpm version pinned in [package.json](package.json). Run `corepack enable` and `pnpm install --frozen-lockfile`.
- Run `pnpm run zammad:package` to build the [package definition](zammad-package/package-source.json) and its sources into a `.zpm` and manifest under [build/zammad](build/zammad/). Older source snapshots are organized by package version under [historical-source](historical-source/).
- The add-on release is the package build pinned by the platform in [zammad-addon.json](https://github.com/WasalX/wasalx-platform/blob/main/zammad-addon.json).
- Run `pnpm run test:package` for package tests and `pnpm run test:components` for sidebar component tests. CI supplies Ruby and the pinned platform contract files.
- Run `pnpm run format <paths>` to format JavaScript, TypeScript, Vue, or CSS. Run `pre-commit run --files <paths>` for the [source checks](DELIVERY.md#source-checks), including Ruby lint and layout.
- CI lints its workflows with a checksum-verified [actionlint release](https://github.com/kjanat/actionlint/releases).
- The current package and manifest are generated during CI. CI rejects changes to tracked artifacts and unexpected untracked files under `build/zammad`, then runs the package tests, standalone Ruby contracts, sidebar component tests, and sidebar TypeScript typecheck.
