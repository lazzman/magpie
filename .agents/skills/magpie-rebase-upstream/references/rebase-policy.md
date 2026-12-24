# Magpie rebase policy

## Decision record

| Item | Decision | Source |
| --- | --- | --- |
| Repository | /Users/lazzman/Downloads/magpie/magpie-core | Inspected checkout |
| Runtime kernel | v1.5.0 Standard Bash kernel (policy.env + rebase_upstream.sh + check_ignored_paths.py + precheck_upstream.sh, --path-format=absolute + smart --drop-commit/--edit-commit/resume --expected-commits) | User authorized Option C upgrade (2026-12-24) |
| Upstream | origin/main (https://github.com/yetone/magpie.git) | Inherited user confirmation |
| Target branch | main | Inherited user confirmation |
| Publish destination | personal/main (https://github.com/lazzman/magpie.git), PUBLISH_MODE=auto-lease | Inherited user confirmation |
| Duplicate commits | DUPLICATE_POLICY=drop-verified (batch --drop-commit for verified full-coverage commits, dependency clusters, or full absorption to 0 commits) | User explicitly authorized v1.5.0 smart strategy (2026-12-24) |
| Conflict handling | CONFLICT_POLICY=semantic-verified (exit 20 for RESULT=CONFLICT and --edit-commit RESULT=PAUSED; semantic merge, partial-coverage pruning, dependency migration, proactive regression test creation, resume --expected-commits; stop on mutually exclusive product choices, unknown binary/submodule conflicts, or persistent test failures) | User explicitly authorized v1.5.0 smart strategy (2026-12-24) |
| Branch / worktree | WORKTREE_STRATEGY=stop-on-other-branch, DIRTY_WORKTREE_POLICY=skip (do not switch branches/create worktrees; skip cleanly without stealing WIP when active dirty edits exist on main) | User confirmation (synced v1.4.1 patch) |
| Protected skill paths | Skill root auto-detected + .claude/skills/magpie-rebase-upstream (untracked self-protection; tracked edits go through normal stash) | Standard kernel contract |
| Validation | Clean-REBASED_HEAD git diff --check + git fsck + 15 fixed Magpie checks in scripts/run_magpie_tests.sh | Inherited + expanded to cover all 4 personal-release scripts |
| Git configuration | Do not modify local or global Git config | Safe default (unchanged) |
| Schedule | Cindy native scheduler ID c3ff23df-40e1-4f90-b5aa-49a0f60905b6 (0 */6 * * * Asia/Shanghai), updated in place (includes personal Release publish via scripts/personal-release-local.mjs on clean PUBLISHED=yes runs) | User authorized in-place update (2026-12-24) |
| Notification | silentWhenIdle=true, desktop enabled, Feishu disabled; notify on changes, push results, or blockers | Inherited user confirmation |

## Client native automation capability probe (Cindy, 2026-12-23)

| Capability | Status | Applied configuration |
| --- | --- | --- |
| Native scheduler (cindy_scheduler) | supported | Existing schedule c3ff23df-40e1-4f90-b5aa-49a0f60905b6 updated in place (never duplicated) |
| Pre-check hook (schedule_set_pre_run_hook) | supported | Node ESM wrapper scripts/schedule-checks/magpie-main-magpie-rebase-upstream.mjs delegating to scripts/precheck_upstream.sh --trigger-code 0 --skip-code 2 --pending-state once, timeoutMs: 180000 |
| Fixed working directory & worktree toggle | supported | workingDir=/Users/lazzman/Downloads/magpie/magpie-core, useWorktree=false (per user policy) |
| Idle silence & targeted notification | supported | silentWhenIdle=true, schedule_notify_current_run on real sync/blocker, desktop notify on |
| Read-back verification (schedule_get) | supported | Verified after in-place update |

## Fixed validation suite (15 commands in scripts/run_magpie_tests.sh)

Executed automatically by rebase_upstream.sh on a clean REBASED_HEAD before any publication or stash restoration. Any go test producing [no tests to run] fails closed:

1. go test -tags nogui ./internal/gateway -run 'TestGroupFirst(Token|VisibleText)|TestVisibleTextEventAcrossProtocols' -count=1
2. go test -tags nogui ./internal/provider -run 'TestGroupDefaults' -count=1
3. go test -tags nogui ./internal/cli -run 'TestGroupAddSetRemove|TestUpdateMirrorSays' -count=1
4. go test -tags nogui ./internal/update -count=1
5. go test -tags nogui ./internal/gui -run 'TestWhatsNewTellsFailureFromNone' -count=1
6. node --check internal/gui/assets/plugins/routing/client.js
7. node --check internal/gui/assets/plugins/routing/i18n.js
8. node --check internal/gui/assets/updatesource.js
9. node --check scripts/mirror-personal-release.mjs
10. node --check scripts/personal-release-sign.mjs
11. node --check scripts/personal-release-notes.mjs
12. node --check scripts/personal-release-local.mjs
13. node --test internal/gui/tests/group-first-token.test.cjs
14. node --test internal/gui/tests/settings-update-source.test.cjs internal/gui/tests/update-mirror.test.cjs
15. node --test internal/gui/tests/i18n-keys.test.cjs internal/gui/tests/i18n-en-no-cjk.test.cjs

## Safe execution & recovery sequence

- State & lock location: .git/magpie-rebase.state/ and .git/magpie-rebase.lock/ (under Git common dir, outside tracked files).
- Execution order:
  1. Verify tool versions (Git >= 2.38, Python >= 3.9), repository root, target branch main, clean Git operation state, and normalized remote URLs (explicitly forbidding publish == upstream).
  2. Restricted fetch (--no-prune --no-prune-tags --no-tags --no-recurse-submodules --refmap=) for origin/main and personal/main; freeze UPSTREAM_COMMIT and EXPECTED_REMOTE_OID.
  3. Verify EXPECTED_REMOTE_OID is an ancestor of ORIGINAL_HEAD, no merge commits exist in replay range, no ignored-path collisions (check_ignored_paths.py), and no untracked protected-skill collisions.
  4. Under DIRTY_WORKTREE_POLICY=skip, skip cleanly (RESULT=SKIPPED, REASON=dirty-worktree-skip) when active non-protected dirty edits or dirty submodules exist on main instead of stealing active dev WIP; if stash mode is explicitly enabled, refuse dirty submodules and push a tracked stash excluding only untracked protected skill paths.
  5. Linear rebase with --merge --no-fork-point --no-autosquash --no-autostash --no-update-refs --keep-empty --reapply-cherry-picks --empty=keep (or controlled GIT_SEQUENCE_EDITOR with exact --drop-commit / --edit-commit matching when invoked in smart mode).
  6. On conflict (exit 20, RESULT=CONFLICT) or --edit-commit stop (exit 20, RESULT=PAUSED, REASON=rebase-edit-pause): persist state.env and stop. After completing semantic conflict resolution, partial-coverage pruning, or dependency migration and adding any missing regression tests, run git commit --amend --no-edit (at edit stops) and git -c rerere.enabled=false -c rerere.autoupdate=false rebase --continue, inspect git range-diff, then run scripts/rebase_upstream.sh resume [--expected-commits <N>].
  7. Validate on clean REBASED_HEAD (Git integrity + 15 Magpie checks + any newly added regression tests), re-verify HEAD unchanged and worktree still clean after validation (blocking concurrent mutation before publish), publish via --force-with-lease=refs/heads/main:<frozen-OID> --no-follow-tags --no-recurse-submodules, mark PUBLISHED=yes, then restore stash by frozen STASH_COMMIT with git stash apply --index if applicable.
- Manual recovery commands:
  - Inspect state: scripts/rebase_upstream.sh status
  - Resume after conflict, edit stop, or clean amend fix: scripts/rebase_upstream.sh resume [--expected-commits <N>]
  - Abandon publish and safely restore stashed WIP: scripts/rebase_upstream.sh restore-stash
  - Abort an unresolvable rebase manually (only after user review): git rebase --abort followed by checking git stash list and applying the frozen STASH_COMMIT with git stash apply --index <STASH_COMMIT>.

## Pre-check hook semantics (precheck_upstream.sh + Cindy preRunHook)

- up-to-date (local main contains origin/main and equals personal/main): exit 2 + CINDY_PRECHECK_OK (zero-token silent skip).
- dirty-worktree-skip (main has active non-protected uncommitted edits or dirty submodules under DIRTY_WORKTREE_POLICY=skip): exit 2 + CINDY_PRECHECK_OK (zero-token silent skip; never steals active dev WIP).
- already-running (active mutex lock exists): exit 2 (skip overlapping run without false alarm).
- pending-resume-state (--pending-state once): first tick exits 0 to wake Agent and notify user; subsequent ticks exit 2 (pending-resume-already-notified) to prevent repeated token burn until cleared.
- upstream-ahead / publish-needed: exit 0 + CINDY_PRECHECK_OK (wake Agent to run sync).
- Fetch failure, remote URL mismatch, branch mismatch, detached HEAD, remote-history-review, or unexpected error: exit 0 without CINDY_PRECHECK_OK so Agent wakes and reports the blocker (never silently swallowed).

## Native schedule management

- Schedule ID: c3ff23df-40e1-4f90-b5aa-49a0f60905b6 (Magpie main 上游同步 · magpie-rebase-upstream)
- To inspect, pause, resume, update, or remove this schedule, ask Cindy to operate on that ID using schedule_get, schedule_list_runs, schedule_pause, schedule_resume, schedule_update, or schedule_delete. Do not replace it with OS cron/launchd or duplicate the schedule.

## Smart deduplication, partial-coverage & dependency migration

Under DUPLICATE_POLICY=drop-verified and CONFLICT_POLICY=semantic-verified:

- Never rely solely on git patch-id, commit message, author, or file overlap. Verify user-visible behavior and contracts against upstream commits before classifying local commits in origin/main..HEAD.
- Full coverage (single commit, dependency cluster, or full absorption to 0 commits): pass repeatable --drop-commit <40-hex-sha> to the single rebase_upstream.sh run invocation.
- Partial coverage (even without text conflict) or downstream dependent commits: pass --edit-commit <40-hex-sha> (or combine --drop-commit <A> --edit-commit <B>) so the executor pauses at exit 20 (RESULT=PAUSED, REASON=rebase-edit-pause) for pruning, interface migration, and proactive regression test additions.
- Stop and escalate to the user only for mutually exclusive product/architecture decisions, unknown binary/submodule conflicts, or tests that still fail after repair. Always verify git range-diff before passing --expected-commits <N> to resume.

## Post-publish personal Release (scheduled automation)

When the Cindy scheduled job finishes run/resume with RESULT=SUCCESS, PUBLISHED=yes, REASON not in (already-current, dirty-worktree-skip), and a clean git status --porcelain, it runs node scripts/personal-release-local.mjs (without --allow-dirty) to sign and publish a personal Release to lazzman/magpie-releases while leaving /Applications/magpie.app untouched for in-app update confirmation. Failures in personal-release-local.mjs never roll back or alter the pushed Git state.

## Upgrade rollback baseline (2026-12-24, pre-v1.5.0 HEAD a80bf05a162759ca7c4a96dff9e47dfb82778d49)

All upgraded files are tracked in Git at commit a80bf05a. To roll back to the v1.4.1 kernel and conservative/mechanical policy before committing:

- Restore tracked files: git -C /Users/lazzman/Downloads/magpie/magpie-core checkout -- .agents/skills/magpie-rebase-upstream
- Restore the previous schedule prompt on Cindy schedule ID c3ff23df-40e1-4f90-b5aa-49a0f60905b6 (prior scheduleRevision 27).

Pre-upgrade SHA-256 snapshot (2026-12-24, HEAD a80bf05a):

- SKILL.md: de34309d243700a69008537b119ef56aa1304ad5d7ec6323ebdf8e3d8b603fd1
- references/rebase-policy.md: 7678c95f9c488311c9887f7f61627ab804ebfd2f376ea0a0e2560cc1ae387f30
- scripts/policy.env: 6f13e147078ecfc5ddc0c5b74e4d0ee674ffd38727e182b3e6766bdd2722a6f9
- scripts/rebase_upstream.sh: cfb4066f6e46d4329ec1335f1c0121ed415fd878d1e5f250b1c622413ade1e89
- scripts/precheck_upstream.sh: 32466c71490bf85c15ce084de49dd41c82da31f17cc73628becd1e196d0d495d
- scripts/check_ignored_paths.py: 69e6b57f9c3d3e70f54bbe27b677518530ddcd0bafdb552d8ddc51af4f7929d4
- scripts/run_magpie_tests.sh: 862b6cd02e2256efac21e2c16360fbaeb9a20eebc5ac8b2fb5e58ef2524de614
- scripts/test_rebase_upstream.sh: 0dceaac3d8a5ae936fd27352220cc3059a82302fc18fe9f8b66cff36e704fc7e
- scripts/schedule-checks/magpie-main-magpie-rebase-upstream.mjs: ea375809ec4ab810f3ea2445b2d83da27c97cb478a71ba062e0e98d363e95c8a

### Previous migration rollback baseline (2026-12-23, pre-migration HEAD c07e7dea413e0347d698f6bd09075bba7ed5698a)

All migrated files are tracked in Git at commit c07e7dea. To roll back to the previous Python runtime before committing:

- Restore tracked files: git -C /Users/lazzman/Downloads/magpie/magpie-core checkout -- .agents/skills/magpie-rebase-upstream scripts/schedule-checks/magpie-main-magpie-rebase-upstream.mjs
- Remove newly added files: .agents/skills/magpie-rebase-upstream/scripts/policy.env, precheck_upstream.sh, run_magpie_tests.sh

Pre-migration SHA-256 snapshot:

- SKILL.md: b7361125861bb9d2454e254135939445aa9658eb4e5e69220f554fc87c1e66af
- references/rebase-policy.md: 1e6982f192c06fa77f393ffa64ea0f0ee274f14815ce39455101a8ef1d4b6b77
- references/rebase-target.json: 99341e7b441917f01d4b319d08e09969f0c3c259d245b7c86a1e6cde65c8c464
- references/scheduler-deployment.md: d229a2116b39910cc8fd59a329bf07d651c4bd48af775b6b9a1d7e299d899507
- references/validation-report.md: 3edbfce9a3ac535d290cec300007dc51d7e8f4de8038b3acafa48921b57268c1
- scripts/check_ignored_paths.py: 488216766372e98ff1fcf78daad87ad0f2fb4f1c0494b0d617eeed9236b10975
- scripts/rebase_upstream.py: 596b82fc6a3feb1be13848ef92a8da43f7788d367974f633aa1bfa9d0eddb7cb
- scripts/rebase_upstream.sh: 1aa6202165af16fac34ef102a053063b2245e685d293403ba259fe392fb99c35
- scripts/test_rebase_upstream.py: 9e628857dd9bf8bd1b66f16e03c356538f7359a16b6751ad689b560ff6dde51d
- scripts/test_rebase_upstream.sh: 6048ad1f9c94925190cbe83d1c7b1f1a646076ff69c03c150e7f1e27eb35e210
- scripts/schedule-checks/magpie-main-magpie-rebase-upstream.mjs: 29621419e27f0421b5fcf2bffe49b42f18d06c4b2bbd3bd421a3886c167a781f

## Verification scope & boundaries

- Verified locally on macOS (Git 2.56.0, Python 3.14.4, Bash 3.2.57):
  - All 33 isolated regression scenarios in scripts/test_rebase_upstream.sh (29 v1.5.0 standard kernel & smart-merge contracts + 4 Magpie policy.env / run_magpie_tests.sh / preRunHook wrapper contracts) using temporary repositories and bare remotes only.
  - Read-only scripts/rebase_upstream.sh preflight and status on the real magpie-core checkout without mutating HEAD, worktree, stashes, or Git config.
  - Skill structure validation via quick_validate.py and syntax checks (bash -n, python3 -m py_compile, node --check).
- Not claimed as verified by isolated skill tests:
  - Live remote push or real rebase execution against GitHub during migration.
  - Semantic/business conflict resolution or Windows/Linux execution.

## Changing policy

Change remote identity, target branch, duplicate handling, conflict handling, worktree strategy (such as enabling isolated), automatic publication, validation commands, or schedule frequency only after explicit user confirmation. Update scripts/policy.env, scripts/run_magpie_tests.sh, references/rebase-policy.md, SKILL.md, scripts/test_rebase_upstream.sh, and the Cindy schedule (c3ff23df-40e1-4f90-b5aa-49a0f60905b6) together.
