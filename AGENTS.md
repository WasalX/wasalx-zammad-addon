# WasalX Zammad add-on agent instructions

## Project facts

- Repository: [WasalX/wasalx-zammad-addon](https://github.com/WasalX/wasalx-zammad-addon) (`main` branch, public, AGPL-3.0-only).
- Primary repo: [WasalX/wasalx-platform](https://github.com/WasalX/wasalx-platform).
- Environments: ci (the platform owns deployment and release environments).
- See the [add-on milestones](https://github.com/WasalX/wasalx-zammad-addon/milestones) for release planning.
- UI project: yes. Sidebar and package UI follow the shared [DESIGN.md](https://github.com/WasalX/wasalx-platform/blob/main/DESIGN.md) contract and [WasalX design tokens](https://github.com/WasalX/wasalx-platform/blob/main/app/design-system/tokens.css).
- Follow [SECURITY.md](SECURITY.md) to report vulnerabilities privately.
- If these instructions disagree with code or configuration, the code wins and this file is fixed in the same PR.

## Anti-Over-Engineering

- Keep code, scripts, and CI workflows lean and directly tied to building, testing, and shipping the Zammad add-on.
- Do not add speculative governance frameworks, custom evidence/timing/lane machinery, or meta-tests that only validate CI ceremony.
- Prefer standard GitHub Actions steps, minimal scripts, and the smallest correct change.

## Critical paths

Changes affecting production behavior, secrets/credentials, personal or customer data exposure, public disclosure, or CI/release gates warrant careful review before merging. Never commit private host details, secrets, IPs, or personal data to this public repository.

## Build and checks

- Use Node.js matching [CI](.github/workflows/ci.yml) and the pinned pnpm version in [package.json](package.json): `corepack enable && pnpm install --frozen-lockfile`.
- Run `pnpm run zammad:package` to build [zammad-package/package-source.json](zammad-package/package-source.json) into `.zpm` and manifest files under [build/zammad](build/zammad/). Historical snapshots live under [historical-source](historical-source/).
- Run `pnpm run test:package` for package and Ruby contract tests, `pnpm run typecheck` for sidebar TypeScript checks, and `pnpm run test:components` for sidebar component tests.
- Run `pnpm run format <paths>` to format JS/TS/Vue/CSS, and see [DELIVERY.md](DELIVERY.md#source-checks) for linting and CI details.
