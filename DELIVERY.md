# WasalX Zammad add-on delivery

This repository builds and tests the AGPL-3.0-only WasalX Zammad add-on. The platform repository owns deployment, environment promotion, and release timing.

## Branching and pull requests

- Use a short-lived branch from `main` and open one focused pull request.
- Use the [pull request template](.github/pull_request_template.md). Include `Closes #N`, `Refs #N`, or `No issue: <reason>`.
- Sync with `origin/main` before opening the pull request and resolve conflicts before review.
- Squash-merge to `main` only after the required `ci-gate` check is green. Keep the branch free of secrets and unrelated generated output.
- If `main` turns red, revert through a pull request and then land a forward fix with a regression test.

## CI

[CI](.github/workflows/ci.yml) runs on pull requests, pushes to `main`, the daily schedule, and manual dispatch. It installs locked dependencies, checks source headers, builds the package, verifies generated output, runs package and Ruby contract tests, and checks the sidebar with TypeScript and component tests. CodeQL runs from the same workflow for pushes and scheduled or manual qualification. The `ci-gate` job reports the required result.

The repository keeps the existing two-workflow layout. Do not add a second path for the same check or change workflow architecture in a product or documentation-only pull request.

## Source checks

- `pnpm run format:check <paths>` checks Prettier formatting.
- `pnpm exec oxlint --deny-warnings <paths>` checks JavaScript, TypeScript, and Vue files.
- `pnpm exec stylelint <paths>` checks CSS and Vue styles.
- `pre-commit run --files <paths>` runs the configured JavaScript, TypeScript, Vue, CSS, and Ruby hooks.
- `pnpm run zammad:package` rebuilds the package and its manifest from [zammad-package/package-source.json](zammad-package/package-source.json).

Run the smallest affected checks locally, then rely on CI for the complete matrix. Never hide a failure with a skip, retry, quarantine, or widened timeout.

## Package and release boundary

The package builder owns the archive and manifest. Review source under `zammad-package/` and do not hand-edit generated package output. The platform pins the add-on commit and package digest in its own release configuration. Changes to deployment, promotion, or production release timing belong in the platform repository and require the owner decisions described there.

## Migrations and compatibility

Add migrations under `zammad-package/db/addon/` with a new consecutive timestamp. Applied migrations are immutable. Keep upgrades compatible with the prior package until the consuming code no longer uses the old shape. Run the package and Ruby contract checks for migration or extension-point changes.

## Deviations

This add-on has no project-specific deviation from the engineering standard. When a deliberate exception is required, record its reason and review date here in the same pull request that introduces it.
