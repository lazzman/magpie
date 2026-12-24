import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { join } from 'node:path';

const expectedRoot = process.env.MAGPIE_EXPECTED_ROOT || '/Users/lazzman/Downloads/magpie/magpie-core';
const precheckScript =
  process.env.MAGPIE_PRECHECK_SCRIPT ||
  join(expectedRoot, '.agents/skills/magpie-rebase-upstream/scripts/precheck_upstream.sh');
const cwd = process.cwd();

function failClosed(message) {
  console.error('[pre-run] ' + message);
  process.exit(1);
}

if (cwd !== expectedRoot) {
  failClosed('workingDir mismatch: ' + cwd + ' (expected ' + expectedRoot + ')');
}
if (!existsSync(precheckScript)) {
  failClosed('precheck script missing: ' + precheckScript);
}

const result = spawnSync(
  'bash',
  [
    precheckScript,
    '--repo',
    expectedRoot,
    '--trigger-code',
    '0',
    '--skip-code',
    '2',
    '--pending-state',
    'once',
  ],
  { cwd, encoding: 'utf8' },
);

if (result.error) {
  failClosed('failed to execute precheck_upstream.sh: ' + result.error.message);
}

const kv = {};
for (const line of String(result.stdout || '').split(/\r?\n/)) {
  const idx = line.indexOf('=');
  if (idx > 0) {
    kv[line.slice(0, idx).trim()] = line.slice(idx + 1).trim();
  }
}

const reason = kv.REASON || 'unknown';
const phase = kv.PHASE || 'preflight';
const summary =
  '[pre-run] rc=' +
  result.status +
  ' phase=' +
  phase +
  ' reason=' +
  reason +
  (kv.LOCAL_HEAD ? ' local=' + kv.LOCAL_HEAD.slice(0, 12) : '') +
  (kv.UPSTREAM_COMMIT ? ' upstream=' + kv.UPSTREAM_COMMIT.slice(0, 12) : '') +
  (kv.REMOTE_HEAD ? ' remote=' + kv.REMOTE_HEAD.slice(0, 12) : '') +
  (kv.DETAIL ? ' detail=' + kv.DETAIL : '');
console.error(summary);

if (result.stderr && result.stderr.trim()) {
  console.error(result.stderr.trim());
}

const healthyReasons = new Set(['up-to-date', 'upstream-ahead', 'publish-needed', 'dirty-worktree-skip']);
if (result.status === 0 || result.status === 2) {
  if (healthyReasons.has(reason)) {
    console.log('CINDY_PRECHECK_OK');
  }
  process.exit(result.status);
}

failClosed('unexpected precheck exit code: ' + result.status);
