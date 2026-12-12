# WasalX Zammad add-on delivery

Follows engineering standard r55.

WasalX Delivery owns the add-on merge gate, CI and rollback. The platform owns deployment and release. Follow the [shared WasalX delivery rules](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md).

## Branching and merging

Follow the [shared WasalX merge rules](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#branching-and-merging) for add-on pull requests.

Write a specific, imperative PR title of at most 70 characters. Tier 1 checks the title for its length, leading or trailing status tags, and dates, and requires the fields in the [PR template](.github/pull_request_template.md). Field labels may use Markdown headings, list markers, or emphasis, and values may span multiple lines. Edits rerun the check. Dependabot and Renovate PRs are exempt from the format check.

On pull requests, `ci-gate` reads the verifier and [critical paths](.github/critical-paths.json) from the base commit. Critical changes — including non-dependency `package.json` changes, formatter and linter configuration, and weakened tests — need one independent full-diff review. Routine dependency and lockfile updates merge on green required CI and `dependency-review`. A reviewer posts `VERDICT: GO <sha>` or `VERDICT: NO_GO <sha>` with the full reviewed PR head SHA. After a GO, rerun the failed `ci-gate` job to read the new comment. Workflow changes require the manual exact-head GO check before enabling auto-merge.

Step 6 removed the `merge_queue` and `code_scanning` rules from ruleset `27442206`, leaving `ci-gate` as the sole required PR status check. [Three-tier migration #1134](https://github.com/WasalX/wasalx-platform/issues/1134)

The `checks` job exercises the checked-in verifier through the gate step using fixture responses for pull requests and merge groups. It compares the add-on verifier's Python syntax tree with the platform copy at the commit pinned in the [CI workflow](.github/workflows/ci.yml). Formatting differences pass. Update the verifier and pin together in a reviewed PR when platform logic changes.

## CI/CD tiers

| Tier | Workflow and coverage |
|---|---|
| Tier 1 PR gate | [CI](.github/workflows/ci.yml) always runs the fail-closed `ci-gate` on PRs. It requires source and workflow lint, package and Ruby contract tests, sidebar tests and typechecking, plus dependency review and an exact-head verdict where applicable. Source hooks use the changed files. The selector below chooses the affected package, standalone Ruby and sidebar suites. |
| Tier 2 main fast guard | [Tier 2 fast guard](.github/workflows/main-fast.yml) builds the package, typechecks the sidebar and runs the sidebar component integration tests on each push to `main`. The latest push replaces an older run. |
| Tier 3 full-suite schedule | [CI](.github/workflows/ci.yml) runs the Tier 1 `checks` job and all four [CodeQL](.github/workflows/codeql.yml) languages every day on `main`. After CodeQL succeeds, `code-scanning-gate` checks every page of open alerts and blocks alerts with high or critical security severity or with error severity. Tier 3 `ci-gate` requires both jobs to succeed. Use **Run workflow** on `main` to run the same suite on demand. The gate rejects dispatches on other refs. Platform-owned browser, end-to-end and installed-package compatibility coverage is tracked in the [platform CI/CD tiers](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#cicd-tiers). |

[Tier 1 selection](.github/actions/ci-selection.py) uses the GitHub PR merge checkout after verifying its base and head parents against the event. Frontend source changes select the package and sidebar suites. Backend Ruby changes select the package and standalone Ruby suites. A change to a standalone contract, sidebar test, package test or delivery instructions selects its owning suite. Changes across suites combine their selections.

Only ordinary modifications to mapped files can narrow CI. Workflow and action changes, test infrastructure, shared configuration, manifests and lockfiles, structural changes, unmapped paths, empty diffs and unreadable inputs select the full suite. Main pushes, schedules and dispatches run the full suites. Package build and artifact checks, test ownership, sidebar typecheck and the existing CI gate checks run independently of suite selection. CI downloads the pinned platform contracts only when the package suite is selected.

The hosted privacy deny check is tracked in [Add-on CI #136](https://github.com/WasalX/wasalx-zammad-addon/issues/136). The publishing App screens public changes before publication with the private deny list. Hosted CI may use public patterns and check the opener while keeping the private list outside Actions.

## Releases

Use the [release label categories](.github/release.yml) to organize changes. Publish a GitHub Release for each milestone with **Highlights**, **Added**, **Fixed**, **Breaking & Upgrade Notes**, **Security**, and **Milestone & Full Diff**. Use the milestone goal for highlights, the PR changelog lines for changes, and the milestone and compare links for the full diff. Omit empty optional sections.

## DEV promotion

The platform packages the pinned add-on commit and package digest from [zammad-addon.json](https://github.com/WasalX/wasalx-platform/blob/main/zammad-addon.json). The [platform deploy gates](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#deploys) require a green Tier 3 run and clear high and critical CodeQL findings for that exact add-on commit before DEV promotion or use in a release candidate. Keep the last good deployment when qualification fails.

## Revert-first runbook

1. For a red Tier 2 or Tier 3 run, capture its job, failing test and SHA. Bisect from the last green SHA, including commits whose fast-guard runs were superseded.
2. Revert the breaking commit via a Tier 1 PR. Aim to land the revert within 15 minutes.
3. File a Bug with the failing test and run link. Verify the affected tier goes green on `main`, then land the forward fix with a regression test. Preserve test coverage through the revert and fix.

## Source checks

The `checks` job runs the [source hooks](.pre-commit-config.yaml) for added and modified source files. Prettier checks JavaScript, TypeScript, Vue, and CSS. Oxlint lints JavaScript, TypeScript, and Vue. Stylelint lints standalone CSS and Vue style blocks. Ruff formats and lints Python with the same pinned hooks and default rules as the platform. RuboCop checks the Ruby Layout, Lint, and Security departments. The source hooks exclude historical snapshots, package artifacts, the upstream Zammad fixtures listed in [THIRD-PARTY-NOTICES](THIRD-PARTY-NOTICES), and the source-style proof fixtures. CI proves each hook accepts a good fixture and rejects a bad one. On PRs, `pr-checks` runs dependency review. The required `ci-gate` waits for `checks` and requires a successful dependency review. The independent `source-style-report` job counts how many existing files each source hook flags.

Run `pre-commit run --files <paths>` to check selected files locally. Use `ruff format <paths>` to format Python. Use `pre-commit run ruby-format --hook-stage manual --files <paths>` to format Ruby. If package sources change, rebuild the package using the [build commands](AGENTS.md#build-and-checks).

The PR run requires an allowed opener in the `checks` job. The repository Actions variable `PR_OPENER_ALLOWLIST` accepts comma- or whitespace-separated logins and defaults to the publishing App and `dependabot[bot]`.

## CI caching and concurrency

Both workflows use the same [Node and pnpm setup](.github/actions/ci-pnpm/action.yml) and restore the pnpm store before a frozen install. The [CI workflow](.github/workflows/ci.yml) saves the store on a main push when the exact key is missing. A newer CI run supersedes an older run on the same PR. Main CI, scheduled and dispatch runs each have their own group.

The PR checks summary identifies exact pnpm store and source-hook cache hits, pnpm fallback hits, and misses. Measure the greater-than-95% target against completed lookups for each applicable cache. Count restored fallback keys separately from exact hits. The historical run summary contains restore invocations, so exact hit rates remain unmeasured.

Add-on jobs wait in GitHub Actions' hosted-runner queue. GitHub's account concurrency limit controls how many jobs run at once. [Runner capacity decision #952](https://github.com/WasalX/wasalx-platform/issues/952#issuecomment-7373015044)

The [job timing sample](.github/ci-timings.json) records dependency review separately. The previous combined job provides an upper bound for the source-style report until enough separate job results are available. Both jobs keep their original step limits. The review gate bounds each GitHub API read, including one retry with backoff, inside the verifier's deadline.

The first-attempt [active job sample](.github/ci-timings.json) measures from each job's start to its completion and excludes cancelled and skipped jobs. Under the engineering standard's cap formula, `checks` fits its current limit. `pr-checks`, `ci-gate` and the Tier 2 fast guard are above their measured caps. Aligning the workflow limits with the dependency review step and exact-head verifier API budgets is tracked in [Add-on CI #136](https://github.com/WasalX/wasalx-zammad-addon/issues/136).

The [CodeQL timing sample](.github/ci-timings.json) records active job time from
first-attempt CI matrices on PRs and main pushes before the Step 6 cutover.
It counts successful scans even when another job fails and excludes skipped,
unassigned, and cancelled scans. The analysis limit adds 25% to the slowest
language's nearest-rank p95 in seconds before rounding up to a whole minute.

The recorded add-on PR feedback p95 exceeded the target. [CI speed #511](https://github.com/WasalX/wasalx-platform/issues/511)

The add-on timing sample does not yet capture when PR heads become mergeable. [Add-on CI #136](https://github.com/WasalX/wasalx-zammad-addon/issues/136)

## Deviations

No approved deviations.
