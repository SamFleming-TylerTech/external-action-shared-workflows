#!/usr/bin/env node
// Tests for scripts/sync-upstream/sync-stalled-issue.js with a mocked GitHub client.
// Usage: node tests/test_sync_stalled_issue.js   (no npm dependencies)
'use strict';

const path = require('path');
const assert = require('assert');

const script = require(path.join(__dirname, '..', 'scripts', 'sync-upstream', 'sync-stalled-issue.js'));

const UP = 'a'.repeat(40);
const TRACK = 'b'.repeat(40);
const NOW = new Date('2026-12-07T12:00:00Z');
const RUN_URL = 'https://github.com/acme-org/widget-fork/actions/runs/123';

let passCount = 0;
let failCount = 0;

function httpError(status, message) {
  const err = new Error(message || `HTTP ${status}`);
  err.status = status;
  return err;
}

// Mock github client: records every call; `writes` lists only mutating calls.
function mockGithub({ openIssues = [], labelExists = true, createLabelStatus = 201 } = {}) {
  const calls = [];
  const rec = (name, args) => calls.push({ name, args });
  const github = {
    rest: {
      issues: {
        listForRepo: async (args) => { rec('listForRepo', args); return { data: openIssues }; },
        create: async (args) => { rec('create', args); return { data: { number: 101 } }; },
        update: async (args) => { rec('update', args); return { data: {} }; },
        createComment: async (args) => { rec('createComment', args); return { data: {} }; },
        getLabel: async (args) => {
          rec('getLabel', args);
          if (!labelExists) throw httpError(404, 'Not Found');
          return { data: { name: args.name } };
        },
        createLabel: async (args) => {
          rec('createLabel', args);
          if (createLabelStatus !== 201) throw httpError(createLabelStatus, 'Validation Failed: already_exists');
          return { data: { name: args.name } };
        },
      },
    },
  };
  const writes = () => calls.filter((c) => !['listForRepo', 'getLabel'].includes(c.name));
  const named = (n) => calls.filter((c) => c.name === n);
  return { github, calls, writes, named };
}

function mockCore() {
  const logs = [];
  return {
    logs,
    info: (m) => logs.push(['info', m]),
    warning: (m) => logs.push(['warning', m]),
    error: (m) => logs.push(['error', m]),
    setFailed: (m) => logs.push(['setFailed', m]),
  };
}

const context = { repo: { owner: 'acme-org', repo: 'widget-fork' } };

function env(overrides = {}) {
  return Object.assign({
    JOB_STATUS: 'failure',
    SYNC_REASON: 'divergence',
    TRACKING_SHA: TRACK,
    UPSTREAM_SHA: UP,
    COMMITS_BEHIND: '5',
    OLDEST_UNSYNCED_DATE: '2026-12-01T12:00:00Z',
    NEEDS_PR: '',
    PR_NUMBER: '',
    RUN_URL,
    UPSTREAM_OWNER: 'acme',
    UPSTREAM_REPO: 'widget',
    DEFAULT_BRANCH: 'main',
  }, overrides);
}

const BOT_USER = { login: 'github-actions[bot]', type: 'Bot' };

function stallIssue(reason, number = 7, overrides = {}) {
  return Object.assign({
    number,
    title: script.TITLE,
    body: `<!-- sync-stalled-reason: ${reason} -->\n## Upstream sync stalled\n...`,
    labels: [{ name: 'sync-stalled' }],
    user: BOT_USER,
  }, overrides);
}

// Impostors: labelled sync-stalled but not opened by the Actions bot with our title.
const IMPOSTORS = [
  ['human author', stallIssue('push', 4, { user: { login: 'triage-user', type: 'User' } })],
  ['other bot', stallIssue('push', 5, { user: { login: 'dependabot[bot]', type: 'Bot' } })],
  ['bot login but User type', stallIssue('push', 6, { user: { login: 'github-actions[bot]', type: 'User' } })],
  ['different title', stallIssue('push', 8, { title: 'Please fix the build' })],
  ['missing user', stallIssue('push', 9, { user: null })],
];

async function run(mock, envValues) {
  const core = mockCore();
  const result = await script({ github: mock.github, context, core, now: NOW, env: envValues });
  return { result, core };
}

async function test(name, fn) {
  try {
    await fn();
    console.log(`PASS: ${name}`);
    passCount += 1;
  } catch (err) {
    console.log(`FAIL: ${name} (${err && err.message})`);
    failCount += 1;
  }
}

(async () => {
  await test('failure with no open issue creates one', async () => {
    const m = mockGithub();
    const { result } = await run(m, env());
    assert.strictEqual(result.action, 'created');
    const list = m.named('listForRepo');
    assert.strictEqual(list.length, 1);
    assert.deepStrictEqual(
      { owner: list[0].args.owner, repo: list[0].args.repo, state: list[0].args.state, labels: list[0].args.labels, creator: list[0].args.creator },
      { owner: 'acme-org', repo: 'widget-fork', state: 'open', labels: 'sync-stalled', creator: 'github-actions[bot]' });
    const created = m.named('create');
    assert.strictEqual(created.length, 1);
    const args = created[0].args;
    assert.strictEqual(args.title, '[Action Required] Upstream sync stalled');
    assert.deepStrictEqual(args.labels, ['upstream-sync', 'sync-stalled']);
    assert.strictEqual(m.named('createComment').length, 0);
    assert.strictEqual(m.named('update').length, 0);
  });

  await test('created issue body has reason, guidance, SHAs, behind, waiting, run link, updated-at', async () => {
    const m = mockGithub();
    await run(m, env({ PR_NUMBER: '' }));
    const body = m.named('create')[0].args.body;
    const must = [
      '<!-- sync-stalled-reason: divergence -->',
      '**Reason:** Upstream diverged from upstream-tracking (fast-forward failed) (`divergence`)',
      script.REASONS.divergence.guidance,
      `| Tracking HEAD (\`upstream-tracking\`) | \`${TRACK}\` |`,
      `| Upstream HEAD | \`${UP}\` |`,
      '| Commits behind upstream | 5 |',
      '| Upstream changes waiting | 6 days (oldest unsynced commit 2026-12-01T12:00:00.000Z) |',
      '| Sync PR | none |',
      `| Latest run | [link](${RUN_URL}) |`,
      '_Updated at 2026-12-07T12:00:00.000Z.',
      '`acme/widget@main`',
    ];
    for (const s of must) assert.ok(body.includes(s), `body missing: ${s}\n---\n${body}`);
  });

  await test('failure with an open issue and the same reason updates the body only, no comment', async () => {
    const m = mockGithub({ openIssues: [stallIssue('divergence')] });
    const { result } = await run(m, env());
    assert.strictEqual(result.action, 'updated');
    assert.strictEqual(m.named('create').length, 0);
    assert.strictEqual(m.named('createComment').length, 0);
    const upd = m.named('update');
    assert.strictEqual(upd.length, 1);
    assert.strictEqual(upd[0].args.issue_number, 7);
    assert.ok(upd[0].args.body.includes('<!-- sync-stalled-reason: divergence -->'));
    assert.strictEqual(upd[0].args.state, undefined);
  });

  await test('a reason change updates the body and adds one comment', async () => {
    const m = mockGithub({ openIssues: [stallIssue('push')] });
    const { result } = await run(m, env({ SYNC_REASON: 'baseline' }));
    assert.strictEqual(result.action, 'updated-reason-changed');
    assert.strictEqual(m.named('create').length, 0);
    const upd = m.named('update');
    assert.strictEqual(upd.length, 1);
    assert.ok(upd[0].args.body.includes('<!-- sync-stalled-reason: baseline -->'));
    const comments = m.named('createComment');
    assert.strictEqual(comments.length, 1);
    assert.strictEqual(comments[0].args.issue_number, 7);
    assert.ok(comments[0].args.body.includes('from `push` to `baseline`'), comments[0].args.body);
    assert.ok(comments[0].args.body.includes(RUN_URL));
  });

  await test('never opens a second issue; uses the oldest open stall issue', async () => {
    const m = mockGithub({ openIssues: [stallIssue('push', 12), stallIssue('push', 9)] });
    await run(m, env({ SYNC_REASON: 'push' }));
    assert.strictEqual(m.named('create').length, 0);
    assert.strictEqual(m.named('update')[0].args.issue_number, 9);
  });

  for (const [label, impostor] of IMPOSTORS) {
    await test(`impostor (${label}) is ignored on failure: a new issue is created, impostor untouched`, async () => {
      const m = mockGithub({ openIssues: [impostor] });
      const { result } = await run(m, env());
      assert.strictEqual(result.action, 'created');
      assert.strictEqual(m.named('create').length, 1);
      for (const c of m.calls) {
        assert.notStrictEqual(c.args && c.args.issue_number, impostor.number, `${c.name} touched impostor #${impostor.number}`);
      }
    });
    await test(`impostor (${label}) is never closed on recovery`, async () => {
      const m = mockGithub({ openIssues: [impostor] });
      const { result } = await run(m, env({ JOB_STATUS: 'success', SYNC_REASON: '', TRACKING_SHA: UP, NEEDS_PR: 'false' }));
      assert.strictEqual(result.action, 'none');
      assert.deepStrictEqual(m.writes(), []);
    });
  }

  await test('own issue is used even when an impostor is older', async () => {
    const m = mockGithub({ openIssues: [IMPOSTORS[0][1], stallIssue('divergence', 20)] });
    const { result } = await run(m, env({ JOB_STATUS: 'success', SYNC_REASON: '', TRACKING_SHA: UP, NEEDS_PR: 'false' }));
    assert.strictEqual(result.action, 'closed');
    assert.ok(m.writes().every((c) => c.args.issue_number === 20), JSON.stringify(m.writes()));
  });

  await test('fetch reason: body carries fetch guidance (deleted/renamed/private, verify first)', async () => {
    const m = mockGithub();
    await run(m, env({ SYNC_REASON: 'fetch', TRACKING_SHA: '', UPSTREAM_SHA: '' }));
    const body = m.named('create')[0].args.body;
    assert.ok(body.includes('<!-- sync-stalled-reason: fetch -->'), body);
    assert.ok(body.includes('**Reason:** Fetching the upstream default branch failed (`fetch`)'), body);
    for (const s of ['deleted', 'renamed', 'private', 'name squatting', 'Verify']) {
      assert.ok(body.includes(s), `fetch guidance missing '${s}'`);
    }
  });

  await test('divergence guidance mentions non-upstream commits on upstream-tracking', async () => {
    assert.ok(/carries commits that are not from upstream/.test(script.REASONS.divergence.guidance));
    assert.ok(/upstream rewrote its/.test(script.REASONS.divergence.guidance));
  });

  await test('reason list is fetch, identity, baseline, divergence, tampering, push, other', async () => {
    assert.deepStrictEqual(Object.keys(script.REASONS),
      ['fetch', 'identity', 'baseline', 'divergence', 'tampering', 'push', 'other']);
  });

  await test('pull requests returned by listForRepo are ignored', async () => {
    const pr = Object.assign(stallIssue('push', 3), { pull_request: { url: 'x' } });
    const m = mockGithub({ openIssues: [pr] });
    const { result } = await run(m, env());
    assert.strictEqual(result.action, 'created');
  });

  await test('success, caught up and no PR needed closes the issue with a comment', async () => {
    const m = mockGithub({ openIssues: [stallIssue('divergence')] });
    const { result } = await run(m, env({
      JOB_STATUS: 'success', SYNC_REASON: '', TRACKING_SHA: UP, COMMITS_BEHIND: '0',
      OLDEST_UNSYNCED_DATE: '', NEEDS_PR: 'false',
    }));
    assert.strictEqual(result.action, 'closed');
    const comments = m.named('createComment');
    assert.strictEqual(comments.length, 1);
    assert.ok(comments[0].args.body.includes(RUN_URL), comments[0].args.body);
    assert.ok(comments[0].args.body.includes('recovered'));
    const upd = m.named('update');
    assert.strictEqual(upd.length, 1);
    assert.strictEqual(upd[0].args.state, 'closed');
    assert.strictEqual(upd[0].args.issue_number, 7);
    const order = m.calls.map((c) => c.name).filter((n) => n === 'createComment' || n === 'update');
    assert.deepStrictEqual(order, ['createComment', 'update']);
  });

  await test('success, caught up, needs_pr with an open PR closes the issue', async () => {
    const m = mockGithub({ openIssues: [stallIssue('push')] });
    const { result } = await run(m, env({
      JOB_STATUS: 'success', SYNC_REASON: '', TRACKING_SHA: UP, NEEDS_PR: 'true', PR_NUMBER: '55',
    }));
    assert.strictEqual(result.action, 'closed');
    assert.ok(m.named('createComment')[0].args.body.includes('#55'));
  });

  await test('success but needs_pr with no PR does not close', async () => {
    const m = mockGithub({ openIssues: [stallIssue('push')] });
    const { result, core } = await run(m, env({
      JOB_STATUS: 'success', SYNC_REASON: '', TRACKING_SHA: UP, NEEDS_PR: 'true', PR_NUMBER: '',
    }));
    assert.strictEqual(result.action, 'none');
    assert.deepStrictEqual(m.writes(), []);
    assert.ok(core.logs.some(([lvl, msg]) => lvl === 'warning' && msg.includes('not closing')));
  });

  await test('success with unknown needs_pr and no PR does not close', async () => {
    const m = mockGithub({ openIssues: [stallIssue('push')] });
    const { result } = await run(m, env({ JOB_STATUS: 'success', SYNC_REASON: '', TRACKING_SHA: UP, NEEDS_PR: '' }));
    assert.strictEqual(result.action, 'none');
    assert.deepStrictEqual(m.writes(), []);
  });

  await test('success with nothing open makes no API writes', async () => {
    const m = mockGithub();
    const { result } = await run(m, env({
      JOB_STATUS: 'success', SYNC_REASON: '', TRACKING_SHA: UP, COMMITS_BEHIND: '0', NEEDS_PR: 'false',
    }));
    assert.strictEqual(result.action, 'none');
    assert.deepStrictEqual(m.writes(), []);
    assert.strictEqual(m.named('getLabel').length, 0);
  });

  await test('success but upstream-tracking behind upstream is treated as stalled (reason other)', async () => {
    const m = mockGithub();
    const { result } = await run(m, env({ JOB_STATUS: 'success', SYNC_REASON: '', NEEDS_PR: 'false' }));
    assert.strictEqual(result.action, 'created');
    assert.ok(m.named('create')[0].args.body.includes('<!-- sync-stalled-reason: other -->'));
  });

  await test('missing label is created before the issue', async () => {
    const m = mockGithub({ labelExists: false });
    const { result } = await run(m, env());
    assert.strictEqual(result.action, 'created');
    const labels = m.named('createLabel');
    assert.strictEqual(labels.length, 1);
    assert.strictEqual(labels[0].args.name, 'sync-stalled');
    const order = m.calls.map((c) => c.name);
    assert.ok(order.indexOf('createLabel') < order.indexOf('create'), order.join(','));
  });

  await test('label creation race (422 already exists) is tolerated', async () => {
    const m = mockGithub({ labelExists: false, createLabelStatus: 422 });
    const { result } = await run(m, env());
    assert.strictEqual(result.action, 'created');
    assert.strictEqual(m.named('create').length, 1);
  });

  await test('other label errors are not swallowed', async () => {
    const m = mockGithub({ labelExists: false, createLabelStatus: 403 });
    await assert.rejects(() => run(m, env()), /already_exists|403/);
    assert.strictEqual(m.named('create').length, 0);
  });

  await test('missing PR number and missing numbers are handled cleanly', async () => {
    const m = mockGithub();
    await run(m, env({
      SYNC_REASON: 'identity', TRACKING_SHA: '', UPSTREAM_SHA: '', COMMITS_BEHIND: '',
      OLDEST_UNSYNCED_DATE: '', PR_NUMBER: undefined, RUN_URL: '',
    }));
    const body = m.named('create')[0].args.body;
    for (const s of ['| Tracking HEAD (`upstream-tracking`) | unknown |', '| Upstream HEAD | unknown |',
      '| Commits behind upstream | unknown |', '| Upstream changes waiting | unknown |',
      '| Sync PR | none |', '| Latest run | unknown |']) {
      assert.ok(body.includes(s), `body missing: ${s}\n${body}`);
    }
    assert.ok(!/undefined|NaN|null/.test(body), body);
  });

  await test('unknown reason or job status falls back to other; cancelled makes no calls', async () => {
    const m = mockGithub();
    await run(m, env({ SYNC_REASON: 'evil`reason', JOB_STATUS: 'failure' }));
    assert.ok(m.named('create')[0].args.body.includes('<!-- sync-stalled-reason: other -->'));
    const m2 = mockGithub({ openIssues: [stallIssue('push')] });
    const { result } = await run(m2, env({ JOB_STATUS: 'cancelled' }));
    assert.strictEqual(result.action, 'none');
    assert.strictEqual(m2.calls.length, 0);
  });

  await test('untrusted values are validated before reaching the issue text', async () => {
    const m = mockGithub();
    await run(m, env({
      TRACKING_SHA: 'x`; rm -rf /', UPSTREAM_SHA: UP.toUpperCase(), COMMITS_BEHIND: '5; echo',
      PR_NUMBER: '7 && curl evil', RUN_URL: 'javascript:alert(1)', UPSTREAM_OWNER: 'acme`$(id)`',
      DEFAULT_BRANCH: 'main`$(id)`', OLDEST_UNSYNCED_DATE: '$(date)',
    }));
    const body = m.named('create')[0].args.body;
    for (const bad of ['rm -rf', 'echo', 'curl', 'javascript:', '$(id)', '$(date)']) {
      assert.ok(!body.includes(bad), `body contains ${bad}`);
    }
  });

  await test('reads inputs from process.env by default', async () => {
    const saved = Object.assign({}, process.env);
    Object.assign(process.env, env({ SYNC_REASON: 'tampering' }));
    try {
      const m = mockGithub();
      await script({ github: m.github, context, core: mockCore(), now: NOW });
      assert.ok(m.named('create')[0].args.body.includes('<!-- sync-stalled-reason: tampering -->'));
    } finally {
      for (const k of Object.keys(process.env)) if (!(k in saved)) delete process.env[k];
      Object.assign(process.env, saved);
    }
  });

  console.log('');
  console.log(`Summary: ${passCount} passed, ${failCount} failed`);
  process.exit(failCount === 0 ? 0 : 1);
})().catch((err) => {
  console.log(`FAIL: unexpected error (${err && err.stack})`);
  process.exit(1);
});
