# WasalX Zammad add-on delivery

Follows engineering standard r59.

WasalX Delivery owns the add-on merge gate, CI and rollback. The platform owns deployment and release. Follow the [shared WasalX delivery rules](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md).

## Branching and merging

Follow the [shared WasalX merge rules](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#branching-and-merging) for add-on pull requests.

Write a specific, imperative PR title of at most 70 characters. Tier 1 checks the title for its length, leading or trailing status tags, and dates, and requires the fields in the [PR template](.github/pull_request_template.md). Field labels may use Markdown headings, list markers, or emphasis, and values may span multiple lines. Edits rerun the check. Dependabot and Renovate PRs are exempt from the format check.

On pull requests, `ci-gate` reads the verifier and [critical paths](.github/critical-paths.json) from the base commit. The deterministic pre-gate requires one independent full-diff review only when the PR touches one of the six critical classes (production, secrets/credentials, server-side personal/customer data exposure, making anything public, production hosts/outside-access rules, and repo settings/release gates including non-dependency `package.json` edits and weakened tests). Routine UI, docs, formatter/linter config, refactors, added tests, and dependency/lockfile updates merge on green required CI without review.

A reviewer lists every finding at once, separating `P0-Blocker` from non-blocking `P1/P2` notes; only `P0-Blocker` triggers `VERDICT: NO_GO <sha>`. Re-checks after `NO_GO` are scope-locked to listed blockers and changed lines; after 3 `NO_GO` rounds or 2 consecutive rounds repeating the same blocker, escalate once to WasalX Master. A `VERDICT: GO <sha>` carries forward across pushes that leave all reviewed critical files byte-identical (blob-SHA carryover). After a new GO naming the current head is posted, trigger one `--failed` rerun of `ci-gate` via the org's App helper (`app-run.py --org WasalX --repo wasalx-zammad-addon --permissions actions=write gh run rerun <run-id> --failed`). Workflow changes require the manual exact-head GO check before enabling auto-merge.

Step 6 removed the `merge_queue` and `code_scanning` rules from ruleset `27442206`, leaving `ci-gate` as the sole required PR status check. [Three-tier migration #1134](https://github.com/WasalX/wasalx-platform/issues/1134)

The `checks` job exercises the checked-in verifier through the gate step using fixture responses for pull requests. It compares the add-on verifier's Python syntax tree with the platform copy at the commit pinned in the [CI workflow](.github/workflows/ci.yml). Formatting differences pass. Update the verifier and pin together in a reviewed PR when platform logic changes.

## CI/CD tiers

| Tier | Workflow and coverage |
|---|---|
| Tier 1 PR gate | [CI](.github/workflows/ci.yml) always runs the fail-closed `ci-gate` on PRs. Static checks, PR format, workflow lint, test ownership, package build, and sidebar typecheck always run; the selector skips unaffected heavy package, standalone Ruby, and sidebar suites on PRs. |
| Tier 2 main fast guard | [Tier 2 fast guard](.github/workflows/main-fast.yml) builds the package, typechecks the sidebar and runs the sidebar component integration tests on each push to `main`. The latest push replaces an older run. |
| Tier 3 full-suite schedule | [CI](.github/workflows/ci.yml) runs the Tier 1 `checks` job and all four [CodeQL](.github/workflows/codeql.yml) languages every day on `main`. After CodeQL succeeds, `code-scanning-gate` checks every page of open alerts and blocks alerts with high or critical security severity or with error severity. Tier 3 `ci-gate` requires both jobs to succeed. Use **Run workflow** on `main` to run the same suite on demand. The gate rejects dispatches on other refs. Never run the full suite twice on an identical merged release tree. Platform-owned browser, end-to-end and installed-package compatibility coverage is tracked in the [platform CI/CD tiers](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#cicd-tiers). |

[Tier 1 selection](.github/actions/ci-selection.py) uses git-native change detection (`fetch-depth: 2`, `git diff --no-renames HEAD^1 HEAD`) after verifying its base and head parents against the event. Inert documentation modifications skip heavy suites. Frontend source changes select the package and sidebar suites. Backend Ruby changes select the package and standalone Ruby suites. Standalone contracts, sidebar tests, and explicit `EXTRA_OWNERS` entries select their owning suites. Changes across suites combine their selections. The `<1s` selector unit test ([tests/test_ci_selection.py](tests/test_ci_selection.py)) verifies inert doc skips, affected-module + dependent selection, fail-open global/unknown triggers, zero orphan test files, and 100% suite coverage.

Only ordinary modifications to mapped files can narrow CI. Workflow and action changes, test infrastructure, shared configuration, manifests and lockfiles, structural changes, unmapped paths, empty diffs and unreadable inputs fail open to the full suite. Main pushes, schedules and dispatches run the full suites. Package build and artifact checks, test ownership, sidebar typecheck and the existing CI gate checks run independently of suite selection. CI restores pinned platform contracts only when the package suite is selected.

The hosted privacy deny check is tracked in [Add-on CI #136](https://github.com/WasalX/wasalx-zammad-addon/issues/136). The publishing App screens public changes before publication with the private deny list. Hosted CI may use public patterns and check the opener while keeping the private list outside Actions.

## Releases and urgent fixes

Use the [release label categories](.github/release.yml) to organize changes. Publish one GitHub Release per milestone with **Highlights**, **Added**, **Fixed**, **Breaking & Upgrade Notes**, **Security**, and **Milestone & Full Diff**. Omit empty optional sections.

Release-candidate and release tags promote the attested package digest already built for that commit without rebuilding. For urgent production fixes, roll-forward from `main` behind feature flags is the default fast path whenever trunk is shippable. Use a release branch only as a fallback when `main` cannot safely ship; before creating a missing release branch, automated release readiness verifies the allowed dedicated release-branch identity and confirms the target SHA equals the shipped tag commit.

## DEV promotion

The platform packages the pinned add-on commit and package digest from [zammad-addon.json](https://github.com/WasalX/wasalx-platform/blob/main/zammad-addon.json). The [platform deploy gates](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#deploys) require a green Tier 3 run and clear high and critical CodeQL findings for that exact add-on commit before DEV promotion or use in a release candidate. Keep the last good deployment when qualification fails.

## Revert-first runbook

1. For a red Tier 2 or Tier 3 run, capture its job, failing test and SHA. Bisect from the last green SHA, including commits whose fast-guard runs were superseded.
2. Revert the breaking commit via a Tier 1 PR. Aim to land the revert within 15 minutes.
3. File a Bug with the failing test and run link. Verify the affected tier goes green on `main`, then land the forward fix with a regression test. Preserve test coverage through the revert and fix.
4. **Selection Escape:** When bisect finds Tier 1 skipped the failing check on the breaking PR, the fix PR adds the narrowest missing edge to `EXTRA_OWNERS` in [.github/actions/ci-selection.py](.github/actions/ci-selection.py) and locks a regression case in [tests/test_ci_selection.py](tests/test_ci_selection.py).

## Source checks

The `checks` job runs the [source hooks](.pre-commit-config.yaml) for added and modified source files. Prettier checks JavaScript, TypeScript, Vue, and CSS. Oxlint lints JavaScript, TypeScript, and Vue. Stylelint lints standalone CSS and Vue style blocks. Ruff formats and lints Python with the same pinned hooks and default rules as the platform. RuboCop checks the Ruby Layout, Lint, and Security departments. The source hooks exclude historical snapshots, package artifacts, the upstream Zammad fixtures listed in [THIRD-PARTY-NOTICES](THIRD-PARTY-NOTICES), and the source-style proof fixtures. CI proves each hook accepts a good fixture and rejects a bad one. On PRs, `pr-checks` runs dependency review. The required `ci-gate` waits for `checks` and requires a successful dependency review. The independent `source-style-report` job counts how many existing files each source hook flags.

Run `pre-commit run --files <paths>` to check selected files locally. Use `ruff format <paths>` to format Python. Use `pre-commit run ruby-format --hook-stage manual --files <paths>` to format Ruby. If package sources change, rebuild the package using the [build commands](AGENTS.md#build-and-checks).

The PR run requires an allowed opener in the `checks` job. The repository Actions variable `PR_OPENER_ALLOWLIST` accepts comma- or whitespace-separated logins and defaults to the publishing App and `dependabot[bot]`.

## CI caching and concurrency

Both workflows use the same [Node and pnpm setup](.github/actions/ci-pnpm/action.yml) and restore the pnpm store before a frozen install. The [CI workflow](.github/workflows/ci.yml) caches `actionlint`, the pnpm store, source hooks, and pinned platform test contracts with main-only writes and PR read-only restores (skipping network downloads on cache hit), and overlaps `apt-get install -y ruby ruby-minitest` in the background during `ci-pnpm` restore. A newer CI run supersedes an older run on the same PR. Main CI, scheduled and dispatch runs each have their own group.

The PR checks summary identifies exact `actionlint`, pnpm store, and source-hook cache hits, pnpm fallback hits, and misses. Measure the greater-than-95% target against completed lookups for each applicable cache. Count restored fallback keys separately from exact hits.

Add-on jobs wait in GitHub Actions' hosted-runner queue. GitHub's account concurrency limit controls how many jobs run at once. [Runner capacity decision #952](https://github.com/WasalX/wasalx-platform/issues/952#issuecomment-7373015044)

The refreshed [job timing sample](.github/ci-timings.json) records first-attempt active job durations for `ci.yml`, `codeql.yml`, `code-scanning-gate`, and `main-fast.yml`. Every job sets `timeout-minutes` to `max(3 min, ceil(p95 * 1.5))`, eliminating under-floor `2m` limits and over-cap `ci-gate` limits.

## Deviations

No approved deviations.
