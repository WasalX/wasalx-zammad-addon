# WasalX Zammad add-on delivery

Follows engineering standard v1.20.

Follow the [shared WasalX merge rules](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#branching-and-merging) for add-on pull requests.

On pull requests and merge groups, `ci-gate` reads the verifier and [risk paths](.github/critical-paths.json) from the base commit. A reviewer posts `VERDICT: GO <sha>` or `VERDICT: NO_GO <sha>` with the full reviewed PR head SHA. After a GO, rerun the failed `ci-gate` job to read the new comment. Changes to workflow files, including the first installation of this gate, require the manual head-verdict check described in the shared merge rules.

The `checks` job exercises the checked-in verifier through the gate step using fixture responses for pull requests and merge groups. It compares the add-on verifier's Python syntax tree with the platform copy at the commit pinned in the [CI workflow](.github/workflows/ci.yml). Formatting differences pass. Update the verifier and pin together in a reviewed PR when platform logic changes.

## Source checks

The `checks` job runs the [source hooks](.pre-commit-config.yaml) for added and modified source files. Prettier checks JavaScript, TypeScript, Vue, and CSS. Oxlint lints JavaScript, TypeScript, and Vue. Stylelint lints standalone CSS and Vue style blocks. Ruff formats and lints Python with the same pinned hooks and default rules as the platform. RuboCop checks the Ruby Layout, Lint, and Security departments. The source hooks exclude historical snapshots, package artifacts, the upstream Zammad fixtures listed in [THIRD-PARTY-NOTICES](THIRD-PARTY-NOTICES), and the source-style proof fixtures. CI proves each hook accepts a good fixture and rejects a bad one. On PRs, `pr-checks` runs dependency review and the advisory report that counts how many existing files each source hook flags. The required `ci-gate` waits for both jobs and requires a successful dependency-review step on PRs.

Run `pre-commit run --files <paths>` to check selected files locally. Use `ruff format <paths>` to format Python. Use `pre-commit run ruby-format --hook-stage manual --files <paths>` to format Ruby. If package sources change, rebuild the package using the [build commands](AGENTS.md#build-and-checks).

The PR run requires an allowed opener in the `checks` job. The repository Actions variable `PR_OPENER_ALLOWLIST` accepts comma- or whitespace-separated logins and defaults to the publishing App and `dependabot[bot]`. The merge-queue run skips the opener check because the PR run covers it.

## Nightly checks

[CI](.github/workflows/ci.yml) runs the full add-on package, Ruby contract and component suites on `main` every night. The gate also requires workflow lint, source checks and component typechecking. The nightly and manual runs check changed-source style against the previous commit. To replace a missed scheduled run, use **Run workflow** on `main`.

## CI caching and concurrency

The [CI workflow](.github/workflows/ci.yml) restores the pnpm store before installing PR dependencies. A main push saves the store when the exact key is missing. A newer run cancels an older run for the same PR. Main and merge-queue runs have independent concurrency groups.

The add-on's two job slots follow the [WasalX hosted job cap](https://github.com/WasalX/wasalx-platform/blob/main/DELIVERY.md#hosted-job-cap), including the queue overflow and daily measurement rules. On PRs, `checks` and `pr-checks` each use one slot. The gate runs on the checks slot after both jobs finish.

The [job timing sample](.github/ci-timings.json) covers first-attempt PR, main-push, and merge-queue runs on the combined layout. The advisory source-style report has its own timeout. The job reserves time for dependency review, cold setup and the full report budget. The review gate bounds each GitHub API read, including one retry with backoff, inside the verifier's deadline.

[CodeQL](.github/workflows/codeql.yml) queues Ruby and JavaScript/TypeScript on slot 01 and Actions and Python on slot 02. PR and main-push CI call CodeQL after `ci-gate` finishes, including when the gate fails. The Sunday nightly also calls CodeQL from [CI](.github/workflows/ci.yml), so all three events upload under the same CodeQL configuration per language. Scans from other runs can still hold either slot. CodeQL uses the default query suite. A PR can change its own CodeQL workflow, so changes under `.github/workflows/**` require an exact-head reviewer GO.

The [CodeQL timing sample](.github/ci-timings.json) records active job time from
first-attempt CI matrices on PRs and main pushes. It counts successful scans
even when another job fails and excludes skipped, unassigned, and cancelled
scans. The analysis limit adds 25% to the slowest language's nearest-rank p95
in seconds before rounding up to a whole minute.

## Deviations

| Rule | Reason | Review date |
|---|---|---|
| Engineering standard §4 job timeout formula | Keep the existing 5-minute caps for `pr-checks` and `ci-gate`. PR checks can use 247 s across the two step limits, the measured cold setup with margin, and cleanup. The gate can use 240 s across two shell and ten verifier reads before setup and processing. All seven PR gates in the combined-layout sample failed before completing a successful review. [Combined timing evidence](https://github.com/WasalX/wasalx-zammad-addon/pull/107#issuecomment-7344999836) | 2026-12-08 |
| Engineering standard §4 PR feedback p95 | Run creation to gate result was 259 s at p95 across 77 first-attempt PR runs and 614 s on the current layout (17 runs). In the slowest run, `checks` and `ci-gate` waited 256 s and 287 s for hosted runners. Both dependency caches hit. [Slowest run](https://github.com/WasalX/wasalx-zammad-addon/actions/runs/45861568621) | 2026-12-08 |
| Engineering standard §4 PR time to mergeable | The 25 November 2026 sample measures job phases. It has incomplete PR trigger coverage, lacks CodeQL completion timestamps, and cannot verify historical ruleset applicability. [Measurement and coverage](https://github.com/WasalX/wasalx-zammad-addon/issues/18#issuecomment-7154796227) | 2026-12-08 |
