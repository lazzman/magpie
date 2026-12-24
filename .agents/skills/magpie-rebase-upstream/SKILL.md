---
name: magpie-rebase-upstream
description: Rebase this Magpie checkout's main branch onto origin/main using the v1.5.0 standard safe Bash kernel with smart deduplication, partial-coverage pruning, dependency migration, semantic conflict resolution with proactive regression testing, clean-REBASED_HEAD validation across all 15 Magpie checks, and frozen-lease publish only to personal/main.
metadata:
  short-description: Safely sync Magpie main with its upstream
  version: "2.1.0"
---

# Magpie upstream rebase

Use this skill only when asked to synchronize this checkout's local main branch with the official upstream. It does not authorize running a scheduled sync immediately, switching branches, creating worktrees, changing another branch, or modifying local/global Git configuration.

## Fixed project identity

- Repository: /Users/lazzman/Downloads/magpie/magpie-core
- Rebase base: origin/main at https://github.com/yetone/magpie.git
- Local target: main (WORKTREE_STRATEGY=stop-on-other-branch, DIRTY_WORKTREE_POLICY=skip)
- Authorized publish destination: personal/main at https://github.com/lazzman/magpie.git (PUBLISH_MODE=auto-lease)
- Duplicate commits: DUPLICATE_POLICY=drop-verified (batch --drop-commit <40-hex-sha> for verified full-coverage commits or dependency clusters, including full absorption to 0 local commits; never use git rebase --onto)
- Conflict & adaptation handling: CONFLICT_POLICY=semantic-verified (use --edit-commit <40-hex-sha> for partial coverage or dependency migration and resolve semantic conflicts while preserving non-redundant local behavior; proactively add missing regression tests and verify; stop only on mutually exclusive product/API decisions, unknown binary/submodule conflicts, or persistent test failure)
- Never publish to origin, tags, or submodules; never modify Git configuration.

Before any operation, read [references/rebase-policy.md](references/rebase-policy.md) and `scripts/policy.env`. Stop if the checkout, branch, remote URLs, tool versions (Git 2.38+, Python 3.9+), or operation state do not match. If main is not the checked-out branch, report the blocker and do not switch branches or create a worktree.

## Executable entry points

- scripts/rebase_upstream.sh preflight: strictly read-only check of identity, tool versions, branch, remotes, lock (exit 22 already-running), and pending state (pending-resume-state) with no fetch, no stash, no rebase, and no push.
- scripts/rebase_upstream.sh status: inspect persisted state and lock without mutating the repo.
- scripts/rebase_upstream.sh run [--drop-commit <40-hex-sha>]... [--edit-commit <40-hex-sha>]...: full protected sync flow — skips cleanly (RESULT=SKIPPED, REASON=dirty-worktree-skip) when active non-protected dirty WIP or dirty submodules exist under DIRTY_WORKTREE_POLICY=skip; otherwise performs restricted fetch of origin/main and personal/main, freezes OIDs, runs pre-stash remote ancestry gate, ignored-path and protected-skill collision checks, controlled linear rebase with exact --drop-commit / --edit-commit matching, clean-REBASED_HEAD validation (git diff --check, git fsck, all 15 checks via scripts/run_magpie_tests.sh, plus post-validation unchanged-HEAD and clean-worktree re-check), frozen --force-with-lease publish to personal/main, then safe stash restoration if applicable.
- scripts/check_ignored_paths.py: ignored-path and folded-directory collision checker invoked by `scripts/rebase_upstream.sh` before stash/rebase.
- scripts/rebase_upstream.sh resume [--expected-commits <N>]: continue after resolving a conflict or finishing --edit-commit stops (git rebase --continue) or fixing a validation failure on a clean REBASED_HEAD; pass --expected-commits <N> after verifying git range-diff if empty-commit absorption or an added regression-test commit changed the replayed commit count; validates, publishes (if not already marked PUBLISHED=yes), restores stash, and clears state.
- scripts/rebase_upstream.sh restore-stash: safely restore the run's saved stash and clear persisted state when abandoning publication after a validation or publish failure.
- scripts/precheck_upstream.sh: read-only + restricted-fetch pre-check for Cindy native preRunHook (wrapped by scripts/schedule-checks/magpie-main-magpie-rebase-upstream.mjs with --trigger-code 0 --skip-code 2 --pending-state once).

## Run the workflow

1. Start with scripts/rebase_upstream.sh preflight (or status if a prior run left pending state). Stop immediately if main is not checked out, a lock or unfinished state exists, or remote URLs do not match.
2. Smart pre-run analysis (once upstream commits are known, e.g., after precheck or inspecting origin/main..HEAD):
   - Review all local commits in origin/main..HEAD against upstream changes (never rely solely on git patch-id, commit messages, or file overlap).
   - Classify each local commit into one of three groups and invoke a single scripts/rebase_upstream.sh run:
     - Fully covered (including dependency clusters or full absorption to 0 commits): pass repeatable --drop-commit <40-hex-sha>.
     - Partially covered (even without text conflict) or downstream of a dropped/changed dependency: pass --edit-commit <40-hex-sha> (combine --drop-commit <A> --edit-commit <B> when migrating B onto upstream's replacement for A).
     - Uniquely local and unaffected: replay as-is.
   - For a local-only rebase without pushing, pass a temporary policy override (REBASE_POLICY_FILE) with PUBLISH_MODE="never" — do not edit policy.env permanently without user approval.
3. Pause & conflict handling (exit code 20: RESULT=PAUSED / REASON=rebase-edit-pause or RESULT=CONFLICT / REASON=rebase-conflict):
   - The script persists frozen OIDs, DROP_COMMITS, EDIT_COMMITS, commit count, and stash baseline under .git/magpie-rebase.state/ and keeps the rebase paused.
   - At each stop: prune redundant code, migrate dependent callers onto upstream interfaces, or resolve semantic conflicts while preserving non-redundant local behavior. If affected behavior lacks automated test coverage, proactively write and run focused regression tests (inside the amended commit or a dedicated regression-test commit).
   - Stage only intended files, run git commit --amend --no-edit (for --edit-commit stops) and git -c rerere.enabled=false -c rerere.autoupdate=false rebase --continue (repeating across any remaining stops), then inspect git range-diff and run scripts/rebase_upstream.sh resume (passing --expected-commits <N> if empty-commit absorption or an added test commit changed the commit count).
   - Never choose an entire file with --ours/--theirs, never use git rebase --skip, never use git rebase --onto, and never silently --abort.
   - Stop with rebase and stash intact and hand off to the user only when facing mutually exclusive product/architecture decisions, unknown binary/submodule conflicts, or tests that still fail after diagnosis and repair.
4. Validation & publication:
   - rebase_upstream.sh validates on a clean REBASED_HEAD (before restoring any stashed WIP) using git diff --check, git fsck, and all 15 commands in scripts/run_magpie_tests.sh (covering both routing first-token and personal Release mirror customizations, failing closed if any go test outputs [no tests to run]).
   - If local commits or newly adapted code touch modules outside the 15 fixed checks, run focused extra tests for those modules as well; never skip required tests or install missing dependencies without permission.
   - Only after all checks pass does rebase_upstream.sh publish to the single verified personal URL with --force-with-lease=refs/heads/main:<frozen-OID>, --no-follow-tags, and --no-recurse-submodules, then persist PUBLISHED=yes before restoring and verifying the stash.
   - A rejected lease is final for that run: never refresh EXPECTED_REMOTE_OID or retry.
5. Post-publish personal Release (scheduled automation only):
   - Only when run or resume finishes with RESULT=SUCCESS, PUBLISHED=yes, REASON not in (already-current, dirty-worktree-skip), and git status --porcelain is empty, the scheduled job runs node scripts/personal-release-local.mjs (without --allow-dirty) to publish a signed personal Release to lazzman/magpie-releases, without overwriting or restarting /Applications/magpie.app.

## Stop and recover

- Never use git reset --hard, git clean -fd, git rebase --skip, ordinary --force push, --autostash, stash --all, or an unbounded git fetch.
- Stop on fetch failure, detached HEAD, non-main branch, active rebase/merge/cherry-pick, changed/multiple remote URLs, unintegrated personal/main history (remote-history-review), merge in replay range, ignored-path collision, protected-skill overlap, commit-count mismatch, validation failure, stash reference shift, or lease rejection.
- Preserve structured RESULT, PHASE, REASON, ORIGINAL_HEAD, REBASED_HEAD, UPSTREAM, STASH_REF, STASH_COMMIT, and STASH_STATE in every report.
- If a previous run left a lock (.git/magpie-rebase.lock), verify no process is active and inspect Git state before clearing only a confirmed stale lock.
- Never run the live sync or schedule as a test; run scripts/test_rebase_upstream.sh which uses only isolated temporary repositories and bare remotes.
