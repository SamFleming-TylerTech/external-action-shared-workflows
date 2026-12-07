# External Action Shared Workflows

Reusable GitHub Actions workflows for managing forked third-party GitHub Actions with automated upstream sync, tag monitoring, and security scanning.

## Overview

When you fork a third-party GitHub Action to pin it for supply chain security, you need to keep it in sync with upstream while reviewing changes before they reach your workflows. These reusable workflows automate that process.

Each fork contains thin caller workflows (~20 lines) that reference these reusable workflows via `workflow_call`. Centralized maintenance means bug fixes and detection improvements propagate to all forks automatically via the floating `@v1` tag.

Forks are bootstrapped by [`fork-action.sh`](https://github.com/tyler-technologies-oss/external-action-setup/blob/main/fork-action.sh), which creates the caller workflows, branch structure, and manifest.

## Workflows

### sync-upstream.yml

Syncs the fork's `upstream-tracking` branch with the upstream repository's default branch.

**Inputs:**

| Input | Type | Required | Description |
|-------|------|----------|-------------|
| `upstream_owner` | string | yes | Owner of the upstream repository |
| `upstream_repo` | string | yes | Name of the upstream repository |
| `default_branch` | string | yes | Default branch of the upstream repository |
| `force` | boolean | no | Force sync even if already up to date (default: false) |

**What it does:**
- Checks out the fork's `upstream-tracking` branch (a pure upstream mirror that only moves by fast-forward)
- Verifies upstream repo identity against `repo_id` stored in `FORK_MANIFEST.json` on the fork's default branch (detects name squatting / repo transfer attacks)
- Fetches the upstream default branch and attempts a fast-forward merge
- Checks `upstream-tracking` against the manifest's fixed sync baseline, `sync.baseline_sha` (schema 1.3; legacy `sync.last_synced_sha` is read as a fallback, and a manifest with neither fails). Before the merge, the baseline commit must exist and be on one history line with `upstream-tracking` (either may be ahead, so forks created with `--existing` pass). After the merge, the baseline must be an ancestor of `upstream-tracking`. The workflow never writes the manifest. Sync progress is `upstream-tracking` HEAD itself.
- Creates a PR from `upstream-tracking` to the fork's default branch whenever its HEAD has not been merged yet, with diff stats, security-relevant file list, and review checklist. "Merged" means the default branch contains `upstream-tracking` HEAD, or (for rebase and squash merges, which rewrite SHAs) a merged sync PR has exactly that head SHA. If that PR lookup fails, the run warns and opens a PR anyway. An existing open sync PR is reused, so a run that pushed but failed before opening the PR is recovered by the next run.
- Adds `security-alert` label when security-relevant files are changed (action.yml, Dockerfile, package.json, shell scripts, dist/)
- **Sync PRs must be merged with "Create a merge commit".** A squash or rebase merge rewrites the upstream commits, so the default branch never contains `upstream-tracking`'s commits. Every later sync PR then re-shows all previously merged upstream commits in its diff, security-relevant file list and labels, and merging it replays them. The fork must therefore allow merge commits: `fork-action.sh` enables this for new forks, but existing rebase-only or squash-only forks need a repo admin to enable it. (A squash or rebase merge done anyway is still detected by head SHA, so the next run does not immediately re-open a PR for the same HEAD; the later PRs are still wrong.) The PR body states this at the top and in its checklist.
- Closing a sync PR without merging does not decline the sync: the next run opens a fresh PR for the same `upstream-tracking` HEAD. To hold off a sync, leave the PR open (or label it) and review it there.
- Keeps a single `[Action Required] Upstream sync stalled` issue (labels `upstream-sync`, `sync-stalled`) when the job fails or the sync can't advance. The reason can be fetch (the upstream branch could not be fetched: upstream may have been deleted, renamed or made private, possibly a name-squatting precursor, so verify before re-pointing anything), identity, baseline, divergence, tampering, push, or other. Later runs update that issue's body and comment only when the reason changes. Only an issue with that title opened by `github-actions[bot]` counts; other issues carrying the `sync-stalled` label are never updated or closed. Once `upstream-tracking` matches upstream HEAD and its changes are merged or in an open sync PR, the issue closes itself with a comment.
- Writes a job summary: upstream HEAD, tracking HEAD, commits behind, whether the changes are merged into the default branch or awaiting review, and the result
- The status and stall-issue steps run only if the reusable-workflow identity guard and the shared-scripts checkout succeeded, so they only ever run trusted scripts. If the fork checkout, the guard or the scripts checkout fails, the run fails with no job summary and no stall issue; watch for failed runs as well as issues. The stall-issue step deliberately has no `continue-on-error`: if the alert cannot be written (API or permission error), the run fails loudly instead of going green.

Callers need `contents: write`, `pull-requests: write` and `issues: write` (the caller example below already grants them; `issues: write` also covers creating the `sync-stalled` label).

**Outputs:**

| Output | Description |
|--------|-------------|
| `pr_created` | Whether a sync PR was created or already exists |
| `pr_number` | PR number |
| `in_sync` | Whether the fork is already up to date |
| `merge_success` | Whether fast-forward merge succeeded |
| `has_security_changes` | Whether security-relevant files were changed |
| `needs_pr` | Whether `upstream-tracking` HEAD still needs a sync PR (not merged by any merge method) |

### sync-tags.yml

Monitors upstream tags for new releases, mutations (supply chain risk), and deletions.

**Inputs:**

| Input | Type | Required | Description |
|-------|------|----------|-------------|
| `upstream_owner` | string | yes | Owner of the upstream repository |
| `upstream_repo` | string | yes | Name of the upstream repository |

**What it does:**
- Compares upstream and fork tags using dereferenced commit SHAs (handles annotated vs lightweight tag differences)
- Sanitizes tag names via allowlist (`a-zA-Z0-9._+-`) to prevent injection
- Creates issues for new upstream releases with security review checklists
- Creates security alerts for tag mutations (upstream tag now points to different commit)
- Detects drift between fork tags and `pinned_tags` in `FORK_MANIFEST.json`
- Creates notices for tag deletions (upstream removed a tag)

### security-scan.yml

Runs security analysis on sync PRs, triggered via `workflow_run` after Sync Upstream completes.

**Inputs:**

| Input | Type | Required | Description |
|-------|------|----------|-------------|
| `default_branch` | string | yes | Default branch of the fork |

**What it does:**
- Dependency review (fails on high severity)
- CodeQL analysis (JavaScript/TypeScript repos only; informational, excluded from aggregate status)
- Composite action analysis -- detects changes to `action.yml` refs, `using` field modifications, unpinned action references, and modified `run` steps; creates security alert issues for significant findings
- Diff summary with risk assessment posted as PR comment

## Usage

### Caller workflow examples

**sync-upstream.yml** (in your fork):
```yaml
name: Sync Upstream
on:
  schedule:
    - cron: '0 6 * * 1'
  workflow_dispatch:
    inputs:
      force:
        description: 'Force sync even if already up to date'
        required: false
        type: boolean
        default: false

permissions:
  contents: write
  pull-requests: write
  issues: write

concurrency:
  group: sync-upstream
  cancel-in-progress: false

jobs:
  sync:
    uses: tyler-technologies-oss/external-action-shared-workflows/.github/workflows/sync-upstream.yml@v1
    with:
      upstream_owner: original-owner
      upstream_repo: original-repo
      default_branch: main
      force: ${{ inputs.force == true }}
```

**sync-tags.yml** (in your fork):
```yaml
name: Sync Tags
on:
  schedule:
    - cron: '0 6 * * 3'
  workflow_dispatch:

permissions:
  contents: read
  issues: write

concurrency:
  group: sync-tags
  cancel-in-progress: false

jobs:
  check-tags:
    uses: tyler-technologies-oss/external-action-shared-workflows/.github/workflows/sync-tags.yml@v1
    with:
      upstream_owner: original-owner
      upstream_repo: original-repo
```

**security-scan.yml** (in your fork):
```yaml
name: Security Scan
on:
  workflow_run:
    workflows: ["Sync Upstream"]
    types: [completed]

permissions:
  contents: read
  pull-requests: write
  statuses: write
  checks: write
  issues: write
  security-events: write

concurrency:
  group: security-scan
  cancel-in-progress: false

jobs:
  scan:
    if: github.event.workflow_run.conclusion == 'success'
    uses: tyler-technologies-oss/external-action-shared-workflows/.github/workflows/security-scan.yml@v1
    with:
      default_branch: main
```

## Versioning

This repo uses semantic versioning with a floating major version tag:

| Change Type | Example | Version Bump | Fork Action |
|---|---|---|---|
| Bug fix | Fix SHA comparison | `v1.x.y` patch | None -- auto-propagates via `@v1` |
| New optional input | Add `dry_run` | `v1.x.0` minor | None -- auto-propagates |
| Remove/rename input | Rename `force` | `v2.0.0` major | Update callers, re-run fork-action.sh |

### Releasing a non-breaking update

```bash
git tag -a v1.1.0 -m "Improved tag mutation detection"
git tag -f v1 -m "Latest v1.x release"
git push origin v1.1.0 && git push origin v1 --force
```

## Known Limitations

### CodeQL is limited to JavaScript/TypeScript forks

CodeQL analysis in the security scan only runs on forked actions that contain JavaScript or TypeScript code. Actions written in other languages (Go, Bash, Docker) still receive dependency review, composite action analysis, and diff summary checks, but no static analysis. CodeQL results are informational only and excluded from the aggregate security-scan status.

### Concurrency blocks must be in callers only

GitHub Actions rejects workflows when both the caller and the reusable workflow define `concurrency` blocks. All `concurrency` configuration belongs in the caller workflows, not in the reusable templates.

### Reusable workflow job names are prefixed

When called from a caller, job names are prefixed with the caller's job name. For example, if the caller job is named `scan` and the reusable workflow has a job `dependency-review`, the check name becomes `scan / dependency-review`. Branch protection rules must use the prefixed names.
