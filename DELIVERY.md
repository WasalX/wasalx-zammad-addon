# WasalX Zammad add-on delivery

Follows engineering standard v1.29.49.

WasalX Delivery owns the add-on merge gate, CI and rollback. The platform owns deployment and release. Follow the [shared WasalX delivery rules](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md).

## Branching and merging

Follow the [shared WasalX merge rules](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#branching-and-merging) for add-on pull requests.

On pull requests and merge groups, `ci-gate` reads the verifier and [risk paths](.github/critical-paths.json) from the base commit. Critical changes need one independent full-diff review. A reviewer posts `VERDICT: GO <sha>` or `VERDICT: NO_GO <sha>` with the full reviewed PR head SHA. After a GO, rerun the failed `ci-gate` job to read the new comment. Workflow changes require the manual exact-head GO check before enabling auto-merge.

Until the merge-queue rule is removed, `ci-gate` also qualifies merge groups and the active CodeQL branch rule remains in force. Delivery verifies all three tiers and PR privacy before removing the queue and superseded requirements in a reviewed settings change. [Three-tier migration #1134](https://github.com/WasalX/wasalx-platform/issues/1134)

The `checks` job exercises the checked-in verifier through the gate step using fixture responses for pull requests and merge groups. It compares the add-on verifier's Python syntax tree with the platform copy at the commit pinned in the [CI workflow](.github/workflows/ci.yml). Formatting differences pass. Update the verifier and pin together in a reviewed PR when platform logic changes.

## CI/CD tiers

| Tier | Workflow and coverage |
|---|---|
| Tier 1 PR gate | [CI](.github/workflows/ci.yml) always runs the fail-closed `ci-gate` on PRs and merge groups. It requires source and workflow lint, package and Ruby contract tests, sidebar tests and typechecking, plus dependency review on PRs and an exact-head verdict where applicable. Source hooks use the changed files. The package, Ruby and sidebar suites run in full, including on workflow changes. |
| Tier 2 main fast guard | [Tier 2 fast guard](.github/workflows/main-fast.yml) builds the package, typechecks the sidebar and runs the sidebar component integration tests on each push to `main`. The latest push replaces an older run. |
| Tier 3 full-suite schedule | [CI](.github/workflows/ci.yml) runs the Tier 1 `checks` job and all four [CodeQL](.github/workflows/codeql.yml) languages every day on `main`. Use **Run workflow** on `main` to run the same suite on demand. The gate rejects dispatches on other refs. Platform-owned browser, end-to-end and installed-package compatibility coverage is tracked in the [platform CI/CD tiers](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#cicd-tiers). |

During the transition, PR and main-push CI retain their existing tests and CodeQL scans. The add-on's scheduled runs move full CodeQL from weekly to daily alongside the existing nightly package, Ruby and component suites. See the [job timing sample](.github/ci-timings.json) and [deviations](#deviations).

## DEV promotion

The platform packages the pinned add-on commit and package digest from [zammad-addon.json](https://github.com/WasalX/wasalx-platform/blob/main/zammad-addon.json). Qualify that exact add-on commit with a green Tier 3 run and clear high and critical CodeQL findings before promoting the platform's last known good revision to DEV or using it for a release candidate. The [platform deploy gates](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#deploys) own promotion and rollback. Keep the last good deployment when qualification fails. The remaining promotion work is recorded in [Deviations](#deviations).

## Revert-first runbook

1. For a red Tier 2 or Tier 3 run, capture its job, failing test and SHA. Bisect from the last green SHA, including commits whose fast-guard runs were superseded.
2. Revert the breaking commit via a Tier 1 PR. Aim to land the revert within 15 minutes.
3. File a Bug with the failing test and run link. Verify the affected tier goes green on `main`, then land the forward fix with a regression test. Preserve test coverage through the revert and fix.

## Source checks

The `checks` job runs the [source hooks](.pre-commit-config.yaml) for added and modified source files. Prettier checks JavaScript, TypeScript, Vue, and CSS. Oxlint lints JavaScript, TypeScript, and Vue. Stylelint lints standalone CSS and Vue style blocks. Ruff formats and lints Python with the same pinned hooks and default rules as the platform. RuboCop checks the Ruby Layout, Lint, and Security departments. The source hooks exclude historical snapshots, package artifacts, the upstream Zammad fixtures listed in [THIRD-PARTY-NOTICES](THIRD-PARTY-NOTICES), and the source-style proof fixtures. CI proves each hook accepts a good fixture and rejects a bad one. On PRs, `pr-checks` runs dependency review. The required `ci-gate` waits for `checks` and requires a successful dependency review. The independent `source-style-report` job counts how many existing files each source hook flags.

Run `pre-commit run --files <paths>` to check selected files locally. Use `ruff format <paths>` to format Python. Use `pre-commit run ruby-format --hook-stage manual --files <paths>` to format Ruby. If package sources change, rebuild the package using the [build commands](AGENTS.md#build-and-checks).

The PR run requires an allowed opener in the `checks` job. The repository Actions variable `PR_OPENER_ALLOWLIST` accepts comma- or whitespace-separated logins and defaults to the publishing App and `dependabot[bot]`. The merge-queue run skips the opener check because the PR run covers it.

## CI caching and concurrency

Both workflows use the same [Node and pnpm setup](.github/actions/ci-pnpm/action.yml) and restore the pnpm store before a frozen install. The [CI workflow](.github/workflows/ci.yml) saves the store on a main push when the exact key is missing. A newer CI run supersedes an older run on the same PR. Main CI, merge-queue, scheduled and dispatch runs each have their own group.

Add-on jobs wait in GitHub Actions' hosted-runner queue. GitHub's account concurrency limit controls how many jobs run at once. [Runner capacity decision #952](https://github.com/WasalX/wasalx-platform/issues/952#issuecomment-7373015044)

The [job timing sample](.github/ci-timings.json) records dependency review separately. The previous combined job provides an upper bound for the source-style report until enough separate job results are available. Both jobs keep their original step limits. The review gate bounds each GitHub API read, including one retry with backoff, inside the verifier's deadline.

[CodeQL](.github/workflows/codeql.yml) scans Ruby, JavaScript/TypeScript, Actions and Python. Its caller starts after `ci-gate` finishes, including when the gate fails. PR, main-push, scheduled and main-dispatch scans use the same configuration per language and the default query suite.

The [CodeQL timing sample](.github/ci-timings.json) records active job time from
first-attempt CI matrices on PRs and main pushes. It counts successful scans
even when another job fails and excludes skipped, unassigned, and cancelled
scans. The analysis limit adds 25% to the slowest language's nearest-rank p95
in seconds before rounding up to a whole minute.

## Deviations

| Rule | Reason | Review date |
|---|---|---|
| Protected merge: GitHub merge queue | The active queue stays through verification of all three tiers and PR privacy. Delivery removes it in the reviewed settings change in [step 6 of #1134](https://github.com/WasalX/wasalx-platform/issues/1134). | 2026-12-14 |
| Tier 1 PR gate: CodeQL branch rule | The active rule requires CodeQL alongside `ci-gate`. PR and main-push CI retain the scans until the Tier 3 promotion gate and [settings cutover](https://github.com/WasalX/wasalx-platform/issues/1134) are verified. | 2026-12-14 |
| Tier 1 selection and CI privacy deny | The add-on runs all package, Ruby and sidebar tests for each PR. The App screens pushes and PR text before publication. Affected-test selection and the CI privacy deny gate are part of the [three-tier migration](https://github.com/WasalX/wasalx-platform/issues/1134). | 2026-12-14 |
| DEV promotion from the exact Tier 3 SHA | The platform currently pulls green main publications. [Platform DEV promotion #166](https://github.com/WasalX/wasalx-platform/issues/166) and [Tier 3 migration #1134](https://github.com/WasalX/wasalx-platform/issues/1134) track enforcing exact-SHA qualification and the CodeQL severity gate before promotion. | 2026-12-14 |
| Engineering standard §4 job timeout formula | The 2-minute `pr-checks` cap leaves job setup and cleanup time around the existing 1-minute dependency review step. The 5-minute gate can use 240 s across two shell reads and ten verifier reads before setup and processing. All seven PR gates in the combined sample failed before completing a successful review. [Combined timing evidence](https://github.com/WasalX/wasalx-zammad-addon/pull/107#issuecomment-7344999836) | 2026-12-08 |
| Job limits: Tier 2 sample | The fast guard starts with the 2-minute limit from the broader `checks` job, whose measured p95 is 1.2833 minutes. Use the [job timing sample](.github/ci-timings.json) for the baseline and collect Tier 2 measurements after it starts on main. | 2026-12-14 |
| Engineering standard §4 PR feedback p95 | Run creation to gate result was 259 s at p95 across 77 first-attempt PR runs and 614 s on the current layout (17 runs). In the slowest run, `checks` and `ci-gate` waited 256 s and 287 s for hosted runners. Both dependency caches hit. [Slowest run](https://github.com/WasalX/wasalx-zammad-addon/actions/runs/45861568621) | 2026-12-08 |
| Engineering standard §4 PR time to mergeable | The 25 November 2026 sample measures job phases. It has incomplete PR trigger coverage, lacks CodeQL completion timestamps, and cannot verify historical ruleset applicability. [Measurement and coverage](https://github.com/WasalX/wasalx-zammad-addon/issues/18#issuecomment-7154796227) | 2026-12-08 |
