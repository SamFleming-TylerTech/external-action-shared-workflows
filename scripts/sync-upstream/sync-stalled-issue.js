// Maintain a single de-duplicated "sync stalled" issue per fork.
// Invoked through actions/github-script as the last step of the sync job.
//
// Inputs via env (all optional; missing values are handled):
//   JOB_STATUS            job.status (success|failure|cancelled)
//   SYNC_REASON           fetch|identity|baseline|divergence|tampering|push|other
//   TRACKING_SHA, UPSTREAM_SHA, COMMITS_BEHIND, OLDEST_UNSYNCED_DATE
//                         from the collect-sync-status step
//   NEEDS_PR              'true'|'false' from the needs-pr step
//   PR_NUMBER             open sync PR number, if any
//   RUN_URL               link to this workflow run
//   UPSTREAM_OWNER, UPSTREAM_REPO, DEFAULT_BRANCH
//
// Behaviour:
//   - job failed, or succeeded without upstream-tracking reaching upstream HEAD:
//     create the issue if none is open, else update its body; comment only
//     when the reason changes. Never opens a second issue.
//   - job succeeded, upstream-tracking HEAD == upstream HEAD, and either no PR
//     is needed or an open sync PR exists: close any open stall issue with a
//     comment linking the run.
//   - otherwise (cancelled, or caught up but changes wait without a PR): no writes.
// Only an open issue labelled sync-stalled, titled TITLE and opened by the
// Actions bot counts as "the" stall issue; other sync-stalled-labelled issues
// (e.g. one a triage user labelled) are never updated or closed.
// All text goes through the GitHub API only; nothing reaches a shell.

const LABEL = 'sync-stalled';
const LABELS = ['upstream-sync', LABEL];
const TITLE = '[Action Required] Upstream sync stalled';
const REASON_MARKER_RE = /<!-- sync-stalled-reason: ([a-z]+) -->/;

// Author of issues created with the default GITHUB_TOKEN (the stall-issue step
// passes no github-token). If that step ever switches to a GitHub App token,
// change this to '<app-slug>[bot]' at the same time, or de-duplication breaks.
const BOT_LOGIN = 'github-actions[bot]';

const REASONS = {
  fetch: {
    summary: 'Fetching the upstream default branch failed',
    guidance: [
      'The upstream repository or its default branch could not be fetched. Upstream may have been',
      'deleted, renamed, transferred or made private, which can be a precursor to name squatting.',
      'Verify what happened to the upstream repository before re-pointing the fork, the caller',
      'workflow inputs or `FORK_MANIFEST.json` at anything; a transient network error clears on the next run.',
    ].join(' '),
  },
  identity: {
    summary: 'Upstream repository identity check failed',
    guidance: [
      'The upstream repository could not be verified against `FORK_MANIFEST.json` on the default branch',
      '(missing or invalid manifest or sync baseline, upstream renamed/deleted, or its repository ID changed).',
      'A changed repository ID may mean the upstream was deleted and re-created (name squatting).',
      'Do not update `upstream.repo_id` until you have confirmed the new repository is legitimate.',
    ].join(' '),
  },
  baseline: {
    summary: 'upstream-tracking left the sync baseline history',
    guidance: [
      'The commit in `FORK_MANIFEST.json` `sync.baseline_sha` was not found, or `upstream-tracking`',
      'is no longer on its history line. Upstream may have rewritten its history (force-push), the',
      '`upstream-tracking` branch may have been replaced or rewound, or the manifest baseline is wrong.',
      'Investigate before changing the baseline; a history rewrite upstream needs a security review.',
    ].join(' '),
  },
  divergence: {
    summary: 'Upstream diverged from upstream-tracking (fast-forward failed)',
    guidance: [
      '`upstream-tracking` cannot be fast-forwarded to the upstream HEAD. Either upstream rewrote its',
      'history (force-push or rebase), or `upstream-tracking` carries commits that are not from upstream',
      '(someone pushed to it). Review both the upstream history and the extra commits on',
      '`upstream-tracking` for signs of tampering before resolving; the branch should only move by fast-forward.',
    ].join(' '),
  },
  tampering: {
    summary: 'upstream-tracking contains commits that are not in upstream',
    guidance: [
      'After the merge, `upstream-tracking` HEAD did not equal the upstream HEAD, so the branch carries',
      'commits that did not come from upstream. Treat this as possible tampering: review who pushed to',
      '`upstream-tracking` and what the extra commits contain.',
    ].join(' '),
  },
  push: {
    summary: 'Pushing upstream-tracking failed',
    guidance: [
      'The fast-forward succeeded locally but could not be pushed. Check the branch protection on',
      '`upstream-tracking` and the workflow token permissions (`contents: write`), then re-run the workflow.',
    ].join(' '),
  },
  other: {
    summary: 'The sync job failed or did not advance',
    guidance: 'See the linked run log for the failing step, fix the cause and re-run the workflow.',
  },
};

const SHA_RE = /^[0-9a-f]{40}$/;
const NAME_RE = /^[A-Za-z0-9._-]+$/;

function clean(value) {
  return typeof value === 'string' ? value.trim() : '';
}

function sha(value) {
  const v = clean(value);
  return SHA_RE.test(v) ? v : '';
}

function count(value) {
  const v = clean(value);
  return /^[0-9]+$/.test(v) ? Number(v) : null;
}

function prNumber(value) {
  const v = clean(value);
  return /^[1-9][0-9]*$/.test(v) ? Number(v) : null;
}

function runUrl(value) {
  const v = clean(value);
  return /^https:\/\/[A-Za-z0-9.-]+(:[0-9]+)?\/[A-Za-z0-9._~\/-]+$/.test(v) ? v : '';
}

function name(value) {
  const v = clean(value);
  return NAME_RE.test(v) ? v : '';
}

function branch(value) {
  const v = clean(value);
  return /^[A-Za-z0-9._\/-]+$/.test(v) ? v : '';
}

function waiting(dateValue, now) {
  const v = clean(dateValue);
  if (!/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}(\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})$/.test(v)) return null;
  const then = Date.parse(v);
  if (Number.isNaN(then)) return null;
  const ms = Math.max(0, now.getTime() - then);
  const days = Math.floor(ms / 86400000);
  const hours = Math.floor((ms % 86400000) / 3600000);
  const span = days > 0 ? `${days} day${days === 1 ? '' : 's'}` : `${hours} hour${hours === 1 ? '' : 's'}`;
  return { date: new Date(then).toISOString(), span };
}

function readInputs(env) {
  const jobStatus = clean(env.JOB_STATUS).toLowerCase();
  let reason = clean(env.SYNC_REASON).toLowerCase();
  if (!Object.prototype.hasOwnProperty.call(REASONS, reason)) reason = '';
  return {
    jobStatus,
    reason,
    trackingSha: sha(env.TRACKING_SHA),
    upstreamSha: sha(env.UPSTREAM_SHA),
    commitsBehind: count(env.COMMITS_BEHIND),
    oldestDate: clean(env.OLDEST_UNSYNCED_DATE),
    needsPr: clean(env.NEEDS_PR).toLowerCase(),
    prNumber: prNumber(env.PR_NUMBER),
    runUrl: runUrl(env.RUN_URL),
    upstreamOwner: name(env.UPSTREAM_OWNER),
    upstreamRepo: name(env.UPSTREAM_REPO),
    defaultBranch: branch(env.DEFAULT_BRANCH),
  };
}

function runLink(inputs) {
  return inputs.runUrl ? `[workflow run](${inputs.runUrl})` : 'the latest workflow run';
}

function buildBody(inputs, reason, now) {
  const info = REASONS[reason];
  const upstream = inputs.upstreamOwner && inputs.upstreamRepo
    ? `\`${inputs.upstreamOwner}/${inputs.upstreamRepo}${inputs.defaultBranch ? `@${inputs.defaultBranch}` : ''}\``
    : 'upstream';
  const wait = waiting(inputs.oldestDate, now);
  const code = (v) => (v ? `\`${v}\`` : 'unknown');
  return [
    `<!-- sync-stalled-reason: ${reason} -->`,
    '## Upstream sync stalled',
    '',
    `The upstream sync of \`upstream-tracking\` from ${upstream} is not progressing.`,
    '',
    `**Reason:** ${info.summary} (\`${reason}\`)`,
    '',
    info.guidance,
    '',
    '| | |',
    '|---|---|',
    `| Tracking HEAD (\`upstream-tracking\`) | ${code(inputs.trackingSha)} |`,
    `| Upstream HEAD | ${code(inputs.upstreamSha)} |`,
    `| Commits behind upstream | ${inputs.commitsBehind === null ? 'unknown' : inputs.commitsBehind} |`,
    `| Upstream changes waiting | ${wait ? `${wait.span} (oldest unsynced commit ${wait.date})` : (inputs.commitsBehind === 0 ? 'none' : 'unknown')} |`,
    `| Sync PR | ${inputs.prNumber ? `#${inputs.prNumber}` : 'none'} |`,
    `| Latest run | ${inputs.runUrl ? `[link](${inputs.runUrl})` : 'unknown'} |`,
    '',
    `_Updated at ${now.toISOString()}. This issue is updated by each sync run and closes automatically once the sync catches up._`,
  ].join('\n');
}

// isOwnStallIssue: the label alone is not enough (any triage user can add it);
// the issue must also carry our exact title and have been opened by the Actions bot.
function isOwnStallIssue(issue) {
  return Boolean(issue)
    && !issue.pull_request
    && issue.title === TITLE
    && Boolean(issue.user)
    && issue.user.type === 'Bot'
    && issue.user.login === BOT_LOGIN;
}

async function ensureLabel(github, owner, repo, core) {
  try {
    await github.rest.issues.getLabel({ owner, repo, name: LABEL });
    return;
  } catch (err) {
    if (err && err.status !== 404) throw err;
  }
  try {
    await github.rest.issues.createLabel({
      owner,
      repo,
      name: LABEL,
      color: 'b60205',
      description: 'Upstream sync is stalled and needs attention',
    });
    core.info(`Created label '${LABEL}'.`);
  } catch (err) {
    // 422: created concurrently by another run.
    if (!(err && err.status === 422)) throw err;
    core.info(`Label '${LABEL}' already exists.`);
  }
}

module.exports = async ({ github, context, core, now: nowOverride, env: envOverride }) => {
  const env = envOverride || process.env;
  const now = nowOverride instanceof Date ? nowOverride : new Date();
  const { owner, repo } = context.repo;
  const inputs = readInputs(env);

  if (inputs.jobStatus === 'cancelled') {
    core.info('Job was cancelled; leaving the sync-stalled issue unchanged.');
    return { action: 'none' };
  }

  const failed = inputs.jobStatus !== 'success';
  const bothKnown = Boolean(inputs.trackingSha && inputs.upstreamSha);
  const caughtUp = bothKnown && inputs.trackingSha === inputs.upstreamSha;
  const notAdvanced = bothKnown && !caughtUp;
  const stalled = failed || notAdvanced;

  const { data: openIssues } = await github.rest.issues.listForRepo({
    owner,
    repo,
    state: 'open',
    labels: LABEL,
    // Server-side filter so impostors can't push our issue off the first page;
    // isOwnStallIssue below still checks title and author.
    creator: BOT_LOGIN,
    per_page: 100,
  });
  const existing = (openIssues || [])
    .filter((issue) => isOwnStallIssue(issue))
    .sort((a, b) => a.number - b.number)[0];

  if (stalled) {
    const reason = inputs.reason || 'other';
    const body = buildBody(inputs, reason, now);
    if (!existing) {
      await ensureLabel(github, owner, repo, core);
      const { data: created } = await github.rest.issues.create({
        owner,
        repo,
        title: TITLE,
        labels: LABELS,
        body,
      });
      core.warning(`Upstream sync stalled (${reason}); opened issue #${created && created.number}.`);
      return { action: 'created', reason, number: created && created.number };
    }
    const match = REASON_MARKER_RE.exec(existing.body || '');
    const previous = match ? match[1] : '';
    await github.rest.issues.update({ owner, repo, issue_number: existing.number, body });
    if (previous !== reason) {
      await github.rest.issues.createComment({
        owner,
        repo,
        issue_number: existing.number,
        body: `Sync stall reason changed from \`${previous || 'unknown'}\` to \`${reason}\`: ${REASONS[reason].summary}. See ${runLink(inputs)}.`,
      });
      core.warning(`Upstream sync still stalled; reason changed to ${reason} (issue #${existing.number}).`);
      return { action: 'updated-reason-changed', reason, number: existing.number };
    }
    core.warning(`Upstream sync still stalled (${reason}); updated issue #${existing.number}.`);
    return { action: 'updated', reason, number: existing.number };
  }

  const prCovered = inputs.needsPr === 'false' || inputs.prNumber !== null;
  if (caughtUp && prCovered) {
    if (!existing) {
      core.info('Sync is healthy and no sync-stalled issue is open.');
      return { action: 'none' };
    }
    await github.rest.issues.createComment({
      owner,
      repo,
      issue_number: existing.number,
      body: `Upstream sync recovered: \`upstream-tracking\` is at upstream HEAD${inputs.upstreamSha ? ` \`${inputs.upstreamSha}\`` : ''}${inputs.prNumber ? ` (sync PR #${inputs.prNumber})` : ''}. Closing. See ${runLink(inputs)}.`,
    });
    await github.rest.issues.update({
      owner,
      repo,
      issue_number: existing.number,
      state: 'closed',
      state_reason: 'completed',
    });
    core.info(`Sync recovered; closed issue #${existing.number}.`);
    return { action: 'closed', number: existing.number };
  }

  if (caughtUp) {
    core.warning('upstream-tracking is caught up, but its changes are not on the default branch and no sync PR is open; not closing the sync-stalled issue.');
  } else {
    core.info('Sync status is incomplete; leaving the sync-stalled issue unchanged.');
  }
  return { action: 'none' };
};

module.exports.REASONS = REASONS;
module.exports.TITLE = TITLE;
module.exports.LABEL = LABEL;
module.exports.BOT_LOGIN = BOT_LOGIN;
