# WasalX Zammad add-on agent instructions

## Project facts

- Repository: [WasalX/wasalx-zammad-addon](https://github.com/WasalX/wasalx-zammad-addon) (`main` branch, public, AGPL-3.0-only).
- Primary repo: [WasalX/wasalx-platform](https://github.com/WasalX/wasalx-platform), which pins this package by commit and digest.
- Environments: ci (the platform owns deployment and release environments).
- See the [add-on milestones](https://github.com/WasalX/wasalx-zammad-addon/milestones) for release planning. Plans, decisions and status stay on GitHub, not in repo files.
- Docs: [DELIVERY.md](DELIVERY.md) for checks and releases, [DESIGN.md](DESIGN.md) for package UI, [SECURITY.md](SECURITY.md) to report vulnerabilities privately.
- If these instructions disagree with code or configuration, the code wins and this file is fixed in the same PR.

## Architecture and hard limits

- **Zammad core stays untouched:** Extend Zammad only with package-owned files in [zammad-package](zammad-package/) at extension points that exist in the version pinned in [zammad-upstream.json](zammad-upstream.json). Never patch, copy over or ship a core file.
- **Thin add-on:** Routing, automation, provider and tenant rules live in the platform. Never branch on a customer, tenant or host name here.
- **Fail closed:** Authenticate, then authorize against the ticket or group on the server for every request. Refuse when identity, scope or an upstream answer is uncertain.
- **Append-only migrations:** Add a new timestamped file in [zammad-package/db/addon/wasalx](zammad-package/db/addon/wasalx/). Never edit, rename or delete a landed one, and keep the previous package version working against the new schema.
- **Jobs and outbound calls:** Keep jobs and handlers idempotent, give every outbound call a finite timeout and bounded retries, and paginate lists that can grow.
- **One version per package content:** Any change to packaged files raises `version` in [package-source.json](zammad-package/package-source.json). Never hand-edit [build/zammad](build/zammad/) (build output and older packages for upgrade tests) or [historical-source](historical-source/).
- **Public repository:** Never commit secrets, private hosts or IPs, or real personal or customer data. Use synthetic fixtures, and log records by ID only.

## Working rules

- Search for an existing helper, extension point, translation or test before adding one. Make the smallest correct change and delete obsolete code.
- Fix root causes. Ship every behavior change with a test that fails without it, and never skip, retry or weaken a test to go green.
- Keep English and Arabic (RTL) equal in every UI change.
- Do not add agent hooks, `git`/`gh` wrappers or process-policing checks without an explicit owner request.

## Critical paths

A PR needs one independent full-diff review before merging only when it touches production configuration or data, secrets or credentials, exposure or loss of real data (including authorization and migrations), public disclosure, hosts or network access, or repository settings, CI and release gates. Every other PR merges on green `ci-gate`.

## Build and checks

- Use Node.js matching [CI](.github/workflows/ci.yml) and the pinned pnpm version in [package.json](package.json): `corepack enable && pnpm install --frozen-lockfile`.
- `pnpm run zammad:package` builds the `.zpm` and manifest into `build/zammad`. Run it before `pnpm run test:package`.
- `pnpm run test:package` runs the package harness and most Ruby contracts. CI separately runs `portal-delegation-test.rb`, `portal-mail-delivery-contract.rb`, and `zammad-redis-tls.test.rb`. It needs Ruby and the fetched contracts listed in [DELIVERY.md](DELIVERY.md#source-checks).
- `pnpm run typecheck` and `pnpm run test:components` check the sidebar and Groups UI.
- `pnpm run format <paths>` formats JS/TS/Vue/CSS. See [DELIVERY.md](DELIVERY.md#source-checks) for linting.
