# WasalX Zammad add-on delivery

This repository builds and tests the AGPL-3.0-only WasalX Zammad add-on package. The platform repository ([WasalX/wasalx-platform](https://github.com/WasalX/wasalx-platform)) owns deployments and releases.

## Branching and merging

- Open focused pull requests against `main` and squash-merge when `ci-gate` is green.
- Keep commits and PRs clean, minimal, and free of secrets or private environment details (this repository is public).
- Follow the Anti-Over-Engineering rule in [AGENTS.md](AGENTS.md): keep workflows and tooling simple and focused on real product build, test, and security checks.

## CI

[CI](.github/workflows/ci.yml) runs on pull requests, pushes to `main`, daily schedule, and manual dispatch:

- **`checks`**: installs pinned Node/pnpm dependencies and Ruby (`ruby-minitest`), verifies copyright headers (`scripts/check-copyright-headers.mjs`), builds the `.zpm` package (`pnpm run zammad:package`), checks `build/zammad` for unexpected changes, runs package and Ruby contract tests (`pnpm run test:package` plus standalone Ruby contracts), and runs sidebar typecheck and Vitest component tests (`pnpm run typecheck` and `pnpm run test:components`).
- **`codeql`** and **`code-scanning-gate`**: run [CodeQL](.github/workflows/codeql.yml) across Ruby, JavaScript/TypeScript, and GitHub Actions on `main` pushes, daily schedules, and manual dispatches, and fail scheduled/dispatched runs if open blocking alerts exist (`scripts/check-code-scanning.sh`).
- **`ci-gate`**: required status check on `main` verifying that `checks` (and CodeQL where applicable) succeeded.

## Source checks

Local formatting and linting are configured via `.pre-commit-config.yaml`, `.prettierrc.json`, `.stylelintrc.json`, and `.rubocop.yml`:

- `pnpm run format <paths>` / `pnpm run format:check <paths>` for Prettier
- `pnpm exec oxlint --deny-warnings <paths>` for JS/TS/Vue
- `pnpm exec stylelint <paths>` for CSS/Vue styles
- `pre-commit run --files <paths>` for all configured hooks including RuboCop

## Releases and DEV promotion

Use [release categories](.github/release.yml) to organize changelog labels. The platform pins the add-on commit and package digest in `zammad-addon.json` and manages DEV promotion, release candidates, and rollbacks.
