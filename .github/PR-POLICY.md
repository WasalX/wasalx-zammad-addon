# PR label hygiene and lane policy

`WasalX/wasalx-zammad-addon` calls the shared reusable PR and lane policy workflows
from `OpsTechs3-Platform/ci-workflows` pinned at commit
`9e616d77d46c157c2baa8de39f69f909fae26f43`, using the repository token on
GitHub-hosted runners and zero `pull_request_target` triggers.

1. [Sync preset labels](workflows/label-sync.yml) runs daily and on manual
   dispatch with `issues: write`. It reads the preset label catalog directly
   from `OpsTechs3-Platform/ci-workflows`, creates and updates preset labels,
   and reports extra repository labels without deleting them.
2. [PR hygiene report](workflows/pr-hygiene-report.yml) runs on `pull_request`
   with strictly read-only permissions (`contents: read`,
   `pull-requests: read`), using trusted default-branch settings and
   `.gitattributes` generated-file rules. It reads changed paths and reports
   missing, stale, and unknown labels without editing the PR. Every matching
   lane counts, including both sides of a rename, with `*` supplying the
   fallback.
3. On pushes to `main` and hourly, [PR hygiene](workflows/pr-hygiene.yml) runs
   the conflict scan with `pull-requests: write`. It adds `needs-rebase` on
   confirmed conflicts, removes it on confirmed clean merges, and leaves unknown
   states alone. Open drafts are included. Only authors declare `preview`,
   `context-increase`, and `ci-budget-increase`.

Active lanes and path globs live in [CI settings](ci-settings.json), with
`"dispatch_pr_workflow": false` so CI runs natively on `pull_request` and the
lane writer never dispatches `ci.yml` on PR branches. Rollout binding lives in
[lane state](lane-state.json).

## Rollout

1. Ship the caller workflows with `{"comment_id": null}` in
   `.github/lane-state.json`, leaving lane enforcement inactive until binding.
   Run [Sync preset labels](workflows/label-sync.yml) on `main`.
2. Dispatch [Reconcile PR lanes](workflows/lane-writer.yml) on `main` with
   `migration=dry-run` and inspect the proposed lane and size labels.
3. Dispatch `migration=apply` with the merged rollout PR number in `rollout_pr`.
   This reconciles labels on open PRs, verifies them against changed files, and
   posts the frozen snapshot comment and inactive writer state comment on the
   merged rollout PR.
4. Review the snapshot against the apply log and commit the printed JSON binding
   in `.github/lane-state.json` through a reviewed PR. Binding alone leaves
   enforcement off.
5. Dispatch `migration=activate` on `main`. The serialized writer verifies the
   merged rollout PR, comment ownership, association, and digest, repeats
   readback, and activates the ledger. Revert the binding in
   `.github/lane-state.json` through a reviewed PR to disable enforcement.

## Events and permissions

- [Reconcile PR lanes](workflows/lane-writer.yml) uses default-branch code,
  settings, and generated-file attributes on `push` to `main`, hourly schedules,
  and manual migration dispatches. It never uses `pull_request_target` and never
  checks out untrusted PR code.
- [Promote waiting drafts](workflows/promote.yml) runs on `pull_request`
  (`closed`, `converted_to_draft`) and every 15 minutes. A read-only job bundles
  trusted default-branch policy before the writer job advances waiting drafts.
- Both writer workflows serialize lane changes inside the reusable workflows
  under `pr-lane-writer-${{ github.repository }}` with `cancel-in-progress: false`,
  independent of `ci.yml` and `main-fast.yml`.
- Each ready PR counts in every lane it touches up to `lane_cap` (default `3`).
  Excess ready PRs are parked as drafts with `lane-full` and promoted when a
  slot opens without dispatching `ci.yml` on PR branches.
