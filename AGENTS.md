# WasalX Zammad add-on agent instructions

## Project facts

- Repository: [WasalX/wasalx-zammad-addon](https://github.com/WasalX/wasalx-zammad-addon), with `main` as the trunk branch. The repository is public and licensed AGPL-3.0-only.
- The primary application repository is [WasalX/wasalx-platform](https://github.com/WasalX/wasalx-platform). The platform owns deployment and release environments. This repository builds the package consumed by the platform.
- Environments: ci. The platform owns deployment and release environments. Use synthetic fixtures and local test services only.
- Read [DELIVERY.md](DELIVERY.md), [DESIGN.md](DESIGN.md), and [SECURITY.md](SECURITY.md) before changing the matching area.
- If these instructions disagree with code or configuration, the code wins and this file is fixed in the same PR.

## Product and architecture

- WasalX extends Zammad through package-owned code and verified extension points. Never edit Zammad core or copy core files into the package.
- Keep provider and tenant behavior in the package contracts and configuration. Do not hard-code one customer, host, provider, or deployment.
- Package source lives under [zammad-package](zammad-package/). The package builder is the source of truth for generated files under `build/zammad`.
- Keep English and Arabic first-class. RTL layouts, translated user-facing text, and accessible names are required for new or changed UI.
- Enforce authorization at the server boundary, fail closed when identity or an upstream result is uncertain, and keep logs free of personal data and secrets.

## Engineering rules

- Search for existing helpers, extension points, tests, and configuration before creating new ones.
- Keep migrations under [zammad-package/db/addon](zammad-package/db/addon/) append-only. Never edit an applied migration or use a destructive shortcut.
- Make jobs and inbound handlers idempotent. Give outbound requests finite timeouts and bounded retries with backoff.
- Keep lists paginated where they can grow. Validate untrusted input at the boundary and return safe, actionable errors.
- Do not commit credentials, private hosts, personal data, customer data, generated secrets, or real operational records.
- Never skip, quarantine, weaken, or retry a failing test to make a check pass. Add a regression test for every behavior change.
- Do not add process-policing hooks, custom publication wrappers, or repository trackers. Keep lasting planning and decisions in GitHub issues and pull requests.

## Critical paths

Changes involving credentials, authorization, personal or customer data, public disclosure, production configuration, or CI and release checks need a careful full-diff review. Keep the review focused on safety, compatibility, and the changed contract. Never commit private host details, secrets, IP addresses, or personal data to this public repository.

## Build and checks

Use the Node.js version and pnpm version declared by [CI](.github/workflows/ci.yml) and [package.json](package.json).

```sh
corepack enable
pnpm install --frozen-lockfile
pnpm run zammad:package
pnpm run test:package
pnpm run typecheck
pnpm run test:components
```

Run `pnpm run format:check <paths>` for Prettier and use the configured pre-commit hooks for Oxlint, Stylelint, and RuboCop. The CI workflow also runs the standalone Ruby contracts and checks that generated package output has no unexpected changes.

## Delivery

- Make one focused branch and pull request against `main` using [.github/pull_request_template.md](.github/pull_request_template.md).
- Explain the issue link or use `No issue: <reason>` when the change is a small standalone fix.
- Sync with `origin/main` before opening the pull request. Keep generated artifacts and secrets out of commits.
- Do not change CI workflow architecture as part of an unrelated add-on change.
