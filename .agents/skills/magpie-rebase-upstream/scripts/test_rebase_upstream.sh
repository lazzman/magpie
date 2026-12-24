#!/usr/bin/env bash
# 项目级上游 Rebase 隔离回归测试模板
# 仅在临时目录创建模拟仓库与本地裸远程，绝不触碰真实项目 .git、真实远程或系统配置。

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PYTHON_BIN="${PYTHON_BIN:-python3}"

exec "$PYTHON_BIN" -B - "$SCRIPT_DIR" "$@" <<'PY'
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT_DIR = Path(sys.argv[1]).resolve()
REBASE_SCRIPT = SCRIPT_DIR / "rebase_upstream.sh"
PRECHECK_SCRIPT = SCRIPT_DIR / "precheck_upstream.sh"
IGNORED_CHECK = SCRIPT_DIR / "check_ignored_paths.py"
POLICY_IN_DIR = SCRIPT_DIR / "policy.env"
GIT = shutil.which("git")
BASH = shutil.which("bash")


def detect_slug() -> str:
    if POLICY_IN_DIR.is_file():
        m = re.search(r'^PROJECT_SLUG=["\']?([A-Za-z0-9._-]+)["\']?$', POLICY_IN_DIR.read_text(encoding="utf-8"), re.M)
        if m and "__" not in m.group(1):
            return m.group(1)
    return "isolated-fixture"


TEST_SLUG = detect_slug()


def parse_kv(output: str) -> dict:
    data = {}
    for line in output.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            data[k.strip()] = v.strip()
    return data


class ProjectRebaseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not GIT or not BASH:
            raise RuntimeError("需要可用的 Git 与 Bash")
        if not REBASE_SCRIPT.is_file() or not IGNORED_CHECK.is_file():
            raise RuntimeError("缺少同目录执行器 rebase_upstream.sh 或 check_ignored_paths.py")

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="project-rebase-test-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.hooks = self.root / "empty-hooks"
        self.hooks.mkdir()
        self.template = self.root / "empty-template"
        self.template.mkdir()
        self.env = {
            k: v for k, v in os.environ.items()
            if not k.startswith("GIT_")
            and k not in {"BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "CDPATH"}
        }
        self.env.update({
            "HOME": str(self.root),
            "XDG_CONFIG_HOME": str(self.root / "xdg"),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ALLOW_PROTOCOL": "file",
            "GIT_AUTHOR_NAME": "Test User",
            "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Test User",
            "GIT_COMMITTER_EMAIL": "test@example.invalid",
            "GIT_EDITOR": "true",
            "LC_ALL": "C",
        })
        cfg = {
            "core.hooksPath": str(self.hooks),
            "commit.gpgSign": "false",
            "tag.gpgSign": "false",
            "core.autocrlf": "false",
            "stash.index": "false",
        }
        self.env["GIT_CONFIG_COUNT"] = str(len(cfg))
        for idx, (k, v) in enumerate(cfg.items()):
            self.env[f"GIT_CONFIG_KEY_{idx}"] = k
            self.env[f"GIT_CONFIG_VALUE_{idx}"] = v

    def run_cmd(self, cwd, args, extra_env=None, required=True):
        res = subprocess.run(
            args, cwd=cwd, env={**self.env, **(extra_env or {})},
            text=True, encoding="utf-8", capture_output=True, timeout=30,
        )
        if required and res.returncode != 0:
            self.fail(f"命令失败 {args}: rc={res.returncode}\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
        return res

    def git(self, repo, *args, required=True):
        return self.run_cmd(repo, [GIT, *args], required=required)

    def git_out(self, repo, *args):
        return self.git(repo, *args).stdout.rstrip("\n")

    def init_repo(self, name, bare=False):
        path = self.root / name
        args = ["init", "--quiet", "--initial-branch=main", f"--template={self.template}"]
        if bare:
            args.append("--bare")
        self.git(self.root, *args, str(path))
        return path

    def write_file(self, repo, rel, content):
        p = repo / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(content.encode("utf-8") if isinstance(content, str) else content)

    def commit(self, repo, msg, files=None):
        for rel, content in (files or {}).items():
            self.write_file(repo, rel, content)
        if files:
            self.git(repo, "add", "--", *files.keys())
        self.git(repo, "commit", "--quiet", "--allow-empty", "-m", msg)
        return self.git_out(repo, "rev-parse", "HEAD")

    def snapshot(self, repo):
        return {
            "head": self.git_out(repo, "rev-parse", "HEAD"),
            "status": self.git_out(repo, "status", "--porcelain=v1", "-z"),
            "index": self.git_out(repo, "diff", "--cached", "--binary"),
            "worktree": self.git_out(repo, "diff", "--binary"),
            "stash": self.git_out(repo, "stash", "list", "--format=%H"),
            "config": self.git_out(repo, "config", "--local", "--list"),
        }

    def all_refs(self, repo):
        return self.git_out(repo, "for-each-ref", "--format=%(refname) %(objectname)")

    def write_policy(self, name, **overrides):
        values = {
            "PROJECT_SLUG": TEST_SLUG,
            "MIN_GIT_VERSION": "2.38.0",
            "UPSTREAM_REMOTE": "upstream",
            "UPSTREAM_URL": str(self.upstream_bare),
            "UPSTREAM_BRANCH": "main",
            "TARGET_BRANCH": "main",
            "DUPLICATE_POLICY": "preserve",
            "CONFLICT_POLICY": "stop",
            "WORKTREE_STRATEGY": "stop-on-other-branch",
            "PUBLISH_MODE": "never",
            "PUBLISH_REMOTE": "",
            "PUBLISH_URL": "",
            "PUBLISH_BRANCH": "",
            "PROJECT_TEST_CMD": "",
        }
        values.update(overrides)
        policy_path = self.root / f"{name}.policy.env"
        lines = [f'{k}="{v}"' for k, v in values.items()]
        policy_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
        return policy_path

    def run_script(self, cwd, policy_path, *args):
        return self.run_cmd(
            cwd, [BASH, str(REBASE_SCRIPT), *args],
            extra_env={"REBASE_POLICY_FILE": str(policy_path)}, required=False,
        )

    def run_precheck(self, cwd, policy_path, *args):
        return self.run_cmd(
            cwd, [BASH, str(PRECHECK_SCRIPT), *args],
            extra_env={"REBASE_POLICY_FILE": str(policy_path)}, required=False,
        )

    def make_fixture(self, name="work"):
        self.upstream_bare = self.init_repo(f"{name}-upstream.git", bare=True)
        self.origin_bare = self.init_repo(f"{name}-origin.git", bare=True)
        seed = self.init_repo(f"{name}-seed")
        self.commit(seed, "base", {".gitignore": "*.env\nnode_modules/\n", "base.txt": "line1\nline2\nline3\n"})
        self.git(seed, "remote", "add", "upstream", str(self.upstream_bare))
        self.git(seed, "remote", "add", "origin", str(self.origin_bare))
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.git(seed, "push", "--quiet", "origin", "HEAD:refs/heads/main")

        work = self.root / name
        self.git(self.root, "clone", "--quiet", f"--template={self.template}", str(self.origin_bare), str(work))
        self.git(work, "remote", "add", "upstream", str(self.upstream_bare))
        return work, seed

    def test_preflight_is_strictly_readonly_and_supports_repo_flag(self):
        work, seed = self.make_fixture("preflight")
        self.commit(seed, "upstream advance", {"up.txt": "up\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        policy = self.write_policy("preflight")
        before = self.snapshot(work)
        refs_before = self.all_refs(work)
        # 从仓库外通过 --repo 调用
        res = self.run_script(self.root, policy, "preflight", "--repo", str(work))
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(parse_kv(res.stdout)["RESULT"], "SUCCESS")
        self.assertEqual(self.snapshot(work), before)
        self.assertEqual(self.all_refs(work), refs_before)

    def test_placeholder_policy_is_rejected(self):
        work, _ = self.make_fixture("placeholder")
        policy = self.write_policy("placeholder", PROJECT_SLUG="__PROJECT_SLUG__")
        res = self.run_script(work, policy, "preflight")
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual(parse_kv(res.stdout)["REASON"], "unconfigured-policy-placeholder")

    def test_preserve_replay_with_partial_stash_and_upstream_non_overlapping_edit(self):
        work, seed = self.make_fixture("preserve")
        lines = [f"line{i}\n" for i in range(1, 25)]
        self.commit(seed, "add shared", {"shared.txt": "".join(lines)})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.git(work, "pull", "--quiet", "--ff-only", "upstream", "main")

        self.commit(work, "dup patch", {"dup.txt": "same\n"})
        self.commit(work, "originally empty")
        self.commit(work, "local feature", {"local.txt": "keep\n"})
        self.commit(seed, "upstream dup", {"dup.txt": "same\n"})
        # 上游修改 shared.txt 第 1 行（非重叠行）以验证归一化基线核验
        up_lines = ["upstream-header\n", *lines]
        up_tip = self.commit(seed, "upstream edits top", {"shared.txt": "".join(up_lines)})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")

        # 既有 stash
        self.write_file(work, "base.txt", "older stash\n")
        self.git(work, "stash", "push", "--quiet", "-m", "existing")
        older_stash = self.git_out(work, "rev-parse", "stash@{0}")

        # 同一文件部分暂存 + 部分未暂存 + 未跟踪二进制
        staged_lines = list(lines)
        staged_lines[10] = "line11-staged\n"
        self.write_file(work, "shared.txt", "".join(staged_lines))
        self.git(work, "add", "shared.txt")
        unstaged_lines = list(staged_lines)
        unstaged_lines[22] = "line23-unstaged\n"
        self.write_file(work, "shared.txt", "".join(unstaged_lines))
        self.write_file(work, "notes.tmp", b"\x00binary\n")
        origin_before = self.all_refs(self.origin_bare)

        policy = self.write_policy("preserve")
        res = self.run_script(work, policy, "run")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        kv = parse_kv(res.stdout)
        self.assertEqual(kv["RESULT"], "SUCCESS")
        self.assertEqual(kv["STASH_STATE"], "restored")

        replayed = self.git_out(work, "rev-list", f"{up_tip}..HEAD").splitlines()
        self.assertEqual(len(replayed), 3)
        self.assertIn("upstream-header\n", (work / "shared.txt").read_text())
        self.assertIn("line11-staged\n", self.git_out(work, "diff", "--cached"))
        self.assertIn("line23-unstaged\n", self.git_out(work, "diff"))
        self.assertEqual((work / "notes.tmp").read_bytes(), b"\x00binary\n")
        self.assertEqual(self.git_out(work, "stash", "list", "--format=%H").splitlines(), [older_stash])
        self.assertEqual(self.all_refs(self.origin_bare), origin_before)

    def test_noop_dirty_worktree_does_not_rewrite_or_stash(self):
        work, _ = self.make_fixture("noop")
        self.commit(work, "local only", {"local.txt": "x\n"})
        self.write_file(work, "local.txt", "dirty wip   \n")
        before = self.snapshot(work)
        policy = self.write_policy("noop")
        res = self.run_script(work, policy, "run")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        kv = parse_kv(res.stdout)
        self.assertEqual(kv["REASON"], "already-current")
        self.assertEqual(kv["STASH_STATE"], "none")
        self.assertEqual(self.snapshot(work), before)

    def test_dirty_submodule_does_not_hijack_existing_stash(self):
        work, seed = self.make_fixture("submod")
        sub_bare = self.init_repo("submod-module-bare.git", bare=True)
        sub_seed = self.init_repo("submod-module-seed")
        self.commit(sub_seed, "sub init", {"sub.txt": "v1\n"})
        self.git(sub_seed, "remote", "add", "origin", str(sub_bare))
        self.git(sub_seed, "push", "--quiet", "origin", "HEAD:refs/heads/main")
        self.git(work, "submodule", "add", "--quiet", str(sub_bare), "sub")
        self.commit(work, "add submodule")
        self.commit(seed, "upstream advance", {"up.txt": "u\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")

        # 既有 stash
        self.write_file(work, "base.txt", "VALUABLE EXISTING STASH\n")
        self.git(work, "stash", "push", "--quiet", "-m", "valuable")
        existing_stash = self.git_out(work, "rev-parse", "stash@{0}")

        # 仅在子模块内部制造脏改动
        self.write_file(work / "sub", "sub.txt", "dirty submodule\n")
        policy = self.write_policy("submod")
        res = self.run_script(work, policy, "run")
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual(parse_kv(res.stdout)["REASON"], "dirty-submodule")
        self.assertEqual(self.git_out(work, "stash", "list", "--format=%H").splitlines(), [existing_stash])
        self.assertEqual((work / "base.txt").read_text(), "line1\nline2\nline3\n")

    def test_ignored_collision_stops_before_stash_and_exposes_detail(self):
        work, seed = self.make_fixture("ignored")
        self.commit(work, "local", {"local.txt": "ok\n"})
        self.write_file(seed, "secret.env", "upstream\n")
        self.git(seed, "add", "-f", "secret.env")
        self.commit(seed, "upstream tracks secret")
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.write_file(work, "secret.env", "local private\n")
        self.write_file(work, "local.txt", "dirty\n")
        before = self.snapshot(work)

        policy = self.write_policy("ignored")
        res = self.run_script(work, policy, "run")
        self.assertNotEqual(res.returncode, 0)
        kv = parse_kv(res.stdout)
        self.assertEqual(kv["REASON"], "ignored-path-collision")
        self.assertIn("secret.env", kv.get("DETAIL_JSON", ""))
        self.assertEqual(self.snapshot(work), before)
        self.assertEqual((work / "secret.env").read_text(), "local private\n")

    def test_unrelated_root_move_with_node_modules_does_not_false_block(self):
        work, seed = self.make_fixture("rootmove")
        self.commit(seed, "add doc", {"docs/guide.md": "guide\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.git(work, "pull", "--quiet", "--ff-only", "upstream", "main")
        self.commit(work, "local feature", {"src/app.py": "print(1)\n"})
        self.git(seed, "mv", "docs/guide.md", "GUIDE.md")
        self.commit(seed, "move guide to root")
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.write_file(work, "node_modules/pkg/index.js", "module.exports = 1;\n")

        policy = self.write_policy("rootmove")
        res = self.run_script(work, policy, "run")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual((work / "node_modules/pkg/index.js").read_text(), "module.exports = 1;\n")
        self.assertTrue((work / "GUIDE.md").is_file())

    def test_conflict_pauses_with_20_and_resume_restores_shifted_stash(self):
        work, seed = self.make_fixture("conflict")
        lines = [f"row{i}\n" for i in range(1, 22)]
        self.commit(seed, "add shared", {"shared.txt": "".join(lines)})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.git(work, "pull", "--quiet", "--ff-only", "upstream", "main")

        self.commit(work, "local conflict", {"base.txt": "local-v1\nline2\nline3\n"})
        self.commit(seed, "upstream conflict+shared", {
            "base.txt": "upstream-v1\nline2\nline3\n",
            "shared.txt": "upstream-top\n" + "".join(lines),
        })
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        edited = list(lines)
        edited[19] = "row20-local-wip\n"
        self.write_file(work, "shared.txt", "".join(edited))
        self.write_file(work, "untracked.txt", "keep-me\n")

        policy = self.write_policy("conflict")
        res = self.run_script(work, policy, "run")
        self.assertEqual(res.returncode, 20, res.stdout + res.stderr)
        kv = parse_kv(res.stdout)
        self.assertEqual(kv["RESULT"], "CONFLICT")
        self.assertEqual(kv["STASH_STATE"], "pending")

        self.write_file(work, "base.txt", "merged-v1\nline2\nline3\n")
        self.git(work, "add", "base.txt")
        self.git(work, "rebase", "--continue")

        res2 = self.run_script(work, policy, "resume")
        self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
        kv2 = parse_kv(res2.stdout)
        self.assertEqual(kv2["RESULT"], "SUCCESS")
        self.assertEqual(kv2["STASH_STATE"], "restored")
        self.assertIn("upstream-top\n", (work / "shared.txt").read_text())
        self.assertIn("row20-local-wip\n", (work / "shared.txt").read_text())
        self.assertEqual((work / "untracked.txt").read_text(), "keep-me\n")
        self.assertEqual(self.git_out(work, "stash", "list"), "")

    def test_validation_runs_on_clean_head_and_failure_preserves_stash_without_deadlock(self):
        work, seed = self.make_fixture("cleanval")
        self.commit(work, "broken commit", {"flag.txt": "BROKEN\n"})
        self.git(work, "push", "--quiet", "origin", "HEAD:refs/heads/main")
        self.commit(seed, "upstream advance", {"up.txt": "u1\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        # 未提交 WIP 将 flag.txt 改为 PASS；但 HEAD 本身仍是 BROKEN，测试必须失败且不得发布
        self.write_file(work, "flag.txt", "PASS\n")
        origin_before = self.all_refs(self.origin_bare)

        policy = self.write_policy(
            "cleanval", PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="origin", PUBLISH_URL=str(self.origin_bare), PUBLISH_BRANCH="main",
            PROJECT_TEST_CMD="grep -qx PASS flag.txt",
        )
        res = self.run_script(work, policy, "run")
        self.assertNotEqual(res.returncode, 0)
        kv = parse_kv(res.stdout)
        self.assertEqual(kv["PHASE"], "validate")
        self.assertEqual(kv["REASON"], "project-tests-failed")
        self.assertEqual(kv["STASH_STATE"], "pending")
        self.assertEqual(self.all_refs(self.origin_bare), origin_before)

        # 通过 restore-stash 安全恢复 WIP 并清理状态机，无死锁
        res2 = self.run_script(work, policy, "restore-stash")
        self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
        self.assertEqual((work / "flag.txt").read_text(), "PASS\n")
        self.assertEqual(self.git_out(work, "stash", "list"), "")
        st = parse_kv(self.run_script(work, policy, "status").stdout)
        self.assertEqual(st["RESUME_STATE"], "none")

    def test_dirty_resume_and_unsafe_restore_stash_are_blocked(self):
        work, seed = self.make_fixture("dirtyresume")
        self.commit(work, "broken commit", {"flag.txt": "BROKEN\n"})
        self.git(work, "push", "--quiet", "origin", "HEAD:refs/heads/main")
        self.commit(seed, "upstream advance", {"up.txt": "u1\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.write_file(work, "wip.txt", "keep\n")
        origin_before = self.all_refs(self.origin_bare)

        policy = self.write_policy(
            "dirtyresume", PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="origin", PUBLISH_URL=str(self.origin_bare), PUBLISH_BRANCH="main",
            PROJECT_TEST_CMD="grep -qx PASS flag.txt",
        )
        res = self.run_script(work, policy, "run")
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual(parse_kv(res.stdout)["REASON"], "project-tests-failed")

        # 试图在工作区直接修改 flag.txt=PASS（不 commit）骗过 resume
        self.write_file(work, "flag.txt", "PASS\n")
        res_dirty = self.run_script(work, policy, "resume")
        self.assertNotEqual(res_dirty.returncode, 0)
        self.assertEqual(parse_kv(res_dirty.stdout)["REASON"], "dirty-worktree-on-resume")
        self.assertEqual(self.all_refs(self.origin_bare), origin_before)

        # 脏工作区调用 restore-stash 必须拒绝
        res_rs_dirty = self.run_script(work, policy, "restore-stash")
        self.assertNotEqual(res_rs_dirty.returncode, 0)
        self.assertEqual(parse_kv(res_rs_dirty.stdout)["REASON"], "dirty-worktree-on-restore-stash")

        # 清理未提交改动并切到其他分支调用 restore-stash 必须拒绝
        self.git(work, "checkout", "--", "flag.txt")
        self.git(work, "checkout", "-q", "-b", "other-branch")
        res_rs_branch = self.run_script(work, policy, "restore-stash")
        self.assertNotEqual(res_rs_branch.returncode, 0)
        self.assertEqual(parse_kv(res_rs_branch.stdout)["REASON"], "restore-stash-branch-mismatch")

        # 切回原分支干净工作区执行 restore-stash 正常恢复
        self.git(work, "checkout", "-q", "main")
        res_rs_ok = self.run_script(work, policy, "restore-stash")
        self.assertEqual(res_rs_ok.returncode, 0, res_rs_ok.stdout + res_rs_ok.stderr)
        self.assertEqual((work / "wip.txt").read_text(), "keep\n")

    def test_url_normalization_blocks_localhost_trailing_slash_and_git_ssh_bypass(self):
        work, _ = self.make_fixture("urlbypass")
        # file://localhost<abs-path> 必须被识别为与 upstream 等价而禁止推送
        self.git(work, "remote", "set-url", "origin", "file://localhost" + str(self.upstream_bare))
        p1 = self.write_policy(
            "urlbypass1", PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="origin", PUBLISH_URL="file://localhost" + str(self.upstream_bare), PUBLISH_BRANCH="main",
        )
        r1 = self.run_script(work, p1, "preflight")
        self.assertNotEqual(r1.returncode, 0)
        self.assertEqual(parse_kv(r1.stdout)["REASON"], "publish-to-upstream-forbidden")

        # https://.../repo.git/ 尾斜杠绕过必须被识别为与 upstream 等价
        self.git(work, "remote", "set-url", "upstream", "https://github.com/org/repo.git")
        self.git(work, "remote", "set-url", "origin", "https://github.com/org/repo.git/")
        p2 = self.write_policy(
            "urlbypass2", UPSTREAM_URL="https://github.com/org/repo.git",
            PUBLISH_MODE="auto-lease", PUBLISH_REMOTE="origin",
            PUBLISH_URL="https://github.com/org/repo.git/", PUBLISH_BRANCH="main",
        )
        r2 = self.run_script(work, p2, "preflight")
        self.assertNotEqual(r2.returncode, 0)
        self.assertEqual(parse_kv(r2.stdout)["REASON"], "publish-to-upstream-forbidden")

        # git+ssh:// 绕过必须被识别为与 git@host:path 等价
        self.git(work, "remote", "set-url", "upstream", "git@github.com:org/repo.git")
        self.git(work, "remote", "set-url", "origin", "git+ssh://git@github.com/org/repo.git")
        p3 = self.write_policy(
            "urlbypass3", UPSTREAM_URL="git@github.com:org/repo.git",
            PUBLISH_MODE="auto-lease", PUBLISH_REMOTE="origin",
            PUBLISH_URL="git+ssh://git@github.com/org/repo.git", PUBLISH_BRANCH="main",
        )
        r3 = self.run_script(work, p3, "preflight")
        self.assertNotEqual(r3.returncode, 0)
        self.assertEqual(parse_kv(r3.stdout)["REASON"], "publish-to-upstream-forbidden")

    def test_diff_external_binary_rename_and_hidden_untracked_config_are_handled(self):
        work, seed = self.make_fixture("gitcfg")
        self.commit(seed, "add bin", {"a.bin": b"\x00\x01\x02\x03"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.git(work, "pull", "--quiet", "--ff-only", "upstream", "main")
        self.commit(seed, "upstream advance", {"up.txt": "u\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")

        # 刻意配置会干扰 diff/status 的仓库选项
        self.git(work, "config", "diff.external", "true")
        self.git(work, "config", "status.showUntrackedFiles", "no")
        self.git(work, "mv", "a.bin", "b.bin")
        self.write_file(work, "b.bin", b"\x00\x01\x02\x99")
        self.git(work, "add", "b.bin")
        self.write_file(work, "untracked_wip.txt", "hidden-wip\n")

        policy = self.write_policy("gitcfg", PROJECT_TEST_CMD="test ! -f untracked_wip.txt")
        res = self.run_script(work, policy, "run")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        kv = parse_kv(res.stdout)
        self.assertEqual(kv["STASH_STATE"], "restored")
        self.assertEqual((work / "b.bin").read_bytes(), b"\x00\x01\x02\x99")
        self.assertEqual((work / "untracked_wip.txt").read_text(), "hidden-wip\n")

    def test_forbids_publish_to_upstream_and_checks_port_protocol_strictly(self):
        work, _ = self.make_fixture("forbidup")
        bad_up = self.write_policy(
            "forbidup", PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="upstream", PUBLISH_URL=str(self.upstream_bare), PUBLISH_BRANCH="main",
        )
        res = self.run_script(work, bad_up, "preflight")
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual(parse_kv(res.stdout)["REASON"], "publish-to-upstream-forbidden")

        # 端口不同不得误判等价
        self.git(work, "remote", "set-url", "upstream", "https://git.example.com:8443/org/repo.git")
        diff_port = self.write_policy("diffport", UPSTREAM_URL="https://git.example.com:9443/org/repo.git")
        res2 = self.run_script(work, diff_port, "preflight")
        self.assertNotEqual(res2.returncode, 0)
        self.assertEqual(parse_kv(res2.stdout)["REASON"], "upstream-url-mismatch")

        # http 与 https 不得误判等价
        diff_scheme = self.write_policy("diffscheme", UPSTREAM_URL="http://git.example.com:8443/org/repo.git")
        res3 = self.run_script(work, diff_scheme, "preflight")
        self.assertNotEqual(res3.returncode, 0)
        self.assertEqual(parse_kv(res3.stdout)["REASON"], "upstream-url-mismatch")

    def test_wrong_remote_and_fetch_failure_do_not_stash(self):
        work, _ = self.make_fixture("wrongremote")
        self.write_file(work, "base.txt", "dirty\n")
        before = self.snapshot(work)
        bad_policy = self.write_policy("wrongremote", UPSTREAM_URL=str(self.root / "other.git"))
        res = self.run_script(work, bad_policy, "run")
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual(parse_kv(res.stdout)["REASON"], "upstream-url-mismatch")
        self.assertEqual(self.snapshot(work), before)

        missing_branch_policy = self.write_policy("missingbranch", UPSTREAM_BRANCH="does-not-exist")
        res2 = self.run_script(work, missing_branch_policy, "run")
        self.assertNotEqual(res2.returncode, 0)
        self.assertEqual(parse_kv(res2.stdout)["REASON"], "fetch-failed")
        self.assertEqual(self.snapshot(work), before)

    def test_reentrant_lock_in_common_dir_blocks_second_run(self):
        work, _ = self.make_fixture("lock")
        policy = self.write_policy("lock")
        common_dir = Path(self.git_out(work, "rev-parse", "--path-format=absolute", "--git-common-dir"))
        lock_dir = common_dir / f"{TEST_SLUG}-rebase.lock"
        lock_dir.mkdir()
        res = self.run_script(work, policy, "run")
        self.assertEqual(res.returncode, 22)
        self.assertEqual(parse_kv(res.stdout)["REASON"], "already-running")
        self.assertTrue(lock_dir.is_dir())

    def test_auto_lease_publish_and_stale_lease_rejection(self):
        work, seed = self.make_fixture("publish")
        self.commit(work, "local feature", {"local.txt": "v1\n"})
        self.git(work, "push", "--quiet", "origin", "HEAD:refs/heads/main")
        self.commit(seed, "upstream advance", {"up.txt": "u1\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.git(work, "config", "push.followTags", "true")
        self.git(work, "tag", "-a", "local-tag", "-m", "must not publish")

        policy = self.write_policy(
            "publish", PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="origin", PUBLISH_URL=str(self.origin_bare), PUBLISH_BRANCH="main",
        )
        res = self.run_script(work, policy, "run")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(
            self.all_refs(self.origin_bare),
            "refs/heads/main " + self.git_out(work, "rev-parse", "HEAD"),
        )

        self.commit(seed, "remote ahead", {"ahead.txt": "must keep\n"})
        self.git(seed, "push", "--quiet", "--force", "origin", "HEAD:refs/heads/main")
        origin_before = self.all_refs(self.origin_bare)
        res2 = self.run_script(work, policy, "run")
        self.assertNotEqual(res2.returncode, 0)
        self.assertEqual(parse_kv(res2.stdout)["REASON"], "remote-history-review")
        self.assertEqual(self.all_refs(self.origin_bare), origin_before)

    def test_drop_verified_handles_spaces_abbreviate_and_missing_arg(self):
        work, seed = self.make_fixture("repo with space")
        self.commit(work, "earlier unique", {"earlier.txt": "keep1\n"})
        dup_sha = self.commit(work, "exact duplicate", {"dup.txt": "same\n"})
        self.commit(work, "later unique", {"later.txt": "keep2\n"})
        up_tip = self.commit(seed, "upstream includes dup", {"dup.txt": "same\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.git(work, "config", "rebase.abbreviateCommands", "true")

        # 缺参必须拒绝，不得静默执行普通 rebase
        conservative = self.write_policy("drop-deny", DUPLICATE_POLICY="preserve")
        missing = self.run_script(work, conservative, "run", "--drop-commit")
        self.assertNotEqual(missing.returncode, 0)
        self.assertEqual(parse_kv(missing.stdout)["REASON"], "missing-drop-commit-arg")

        denied = self.run_script(work, conservative, "run", "--drop-commit", dup_sha)
        self.assertNotEqual(denied.returncode, 0)
        self.assertEqual(parse_kv(denied.stdout)["REASON"], "drop-not-authorized")

        smart = self.write_policy("drop-allow", DUPLICATE_POLICY="drop-verified")
        res = self.run_script(work, smart, "run", "--drop-commit", dup_sha)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(replayed := self.git_out(work, "rev-list", "--reverse", f"{up_tip}..HEAD").splitlines(), replayed)
        self.assertEqual(len(replayed), 2)
        self.assertTrue((work / "earlier.txt").is_file())
        self.assertTrue((work / "later.txt").is_file())

    def test_precheck_skip_trigger_error_and_lock_semantics(self):
        if not PRECHECK_SCRIPT.is_file():
            self.skipTest("项目未启用前置检查脚本 precheck_upstream.sh")
        work, seed = self.make_fixture("precheck")
        self.git(work, "tag", "private-local-tag")
        self.git(work, "config", "fetch.prune", "true")
        self.git(work, "config", "fetch.pruneTags", "true")
        self.write_file(work, "base.txt", "unsaved wip\n")
        before = self.snapshot(work)

        # 1. 已确认最新：zero 模式返回 1（跳过），nonzero 模式返回 0（跳过），且不破坏工作区或本地标签
        policy = self.write_policy("precheck-base")
        r_skip = self.run_precheck(self.root, policy, "--repo", str(work), "--trigger-exit", "zero")
        self.assertEqual(r_skip.returncode, 1, r_skip.stdout + r_skip.stderr)
        self.assertEqual(parse_kv(r_skip.stdout)["SHOULD_RUN"], "no")
        self.assertEqual(parse_kv(r_skip.stdout)["REASON"], "up-to-date")
        self.assertEqual(self.snapshot(work), before)
        self.assertIn("refs/tags/private-local-tag", self.all_refs(work))

        r_skip_nz = self.run_precheck(work, policy, "--trigger-exit", "nonzero")
        self.assertEqual(r_skip_nz.returncode, 0, r_skip_nz.stdout + r_skip_nz.stderr)
        self.assertEqual(parse_kv(r_skip_nz.stdout)["SHOULD_RUN"], "no")

        # 2. 上游有新提交：zero 返回 0（触发），nonzero 返回 10（触发），不 stash 不改 HEAD
        self.commit(seed, "upstream advance", {"up.txt": "new\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        r_trig = self.run_precheck(work, policy, "--trigger-exit", "zero")
        self.assertEqual(r_trig.returncode, 0, r_trig.stdout + r_trig.stderr)
        self.assertEqual(parse_kv(r_trig.stdout)["SHOULD_RUN"], "yes")
        self.assertEqual(parse_kv(r_trig.stdout)["REASON"], "upstream-ahead")
        self.assertEqual(self.snapshot(work), before)

        r_trig_nz = self.run_precheck(work, policy, "--trigger-exit", "nonzero")
        self.assertEqual(r_trig_nz.returncode, 10, r_trig_nz.stdout + r_trig_nz.stderr)
        self.assertEqual(parse_kv(r_trig_nz.stdout)["SHOULD_RUN"], "yes")

        # 3. 网络/fetch 失败：默认唤醒 Agent 报告异常；--on-error skip 才跳过
        bad_branch = self.write_policy("precheck-bad", UPSTREAM_BRANCH="nonexistent")
        r_err = self.run_precheck(work, bad_branch, "--trigger-exit", "zero")
        self.assertEqual(r_err.returncode, 0, r_err.stdout + r_err.stderr)
        self.assertEqual(parse_kv(r_err.stdout)["SHOULD_RUN"], "yes")
        self.assertEqual(parse_kv(r_err.stdout)["REASON"], "fetch-failed")

        r_err_skip = self.run_precheck(work, bad_branch, "--trigger-exit", "zero", "--on-error", "skip")
        self.assertEqual(r_err_skip.returncode, 1, r_err_skip.stdout + r_err_skip.stderr)
        self.assertEqual(parse_kv(r_err_skip.stdout)["SHOULD_RUN"], "no")

        # 4. 锁存在时跳过，待续跑状态存在时唤醒
        common_dir = Path(self.git_out(work, "rev-parse", "--path-format=absolute", "--git-common-dir"))
        git_dir = Path(self.git_out(work, "rev-parse", "--path-format=absolute", "--git-dir"))
        lock_dir = common_dir / f"{TEST_SLUG}-rebase.lock"
        lock_dir.mkdir()
        r_lock = self.run_precheck(work, policy)
        self.assertEqual(r_lock.returncode, 1)
        self.assertEqual(parse_kv(r_lock.stdout)["REASON"], "already-running")
        lock_dir.rmdir()

        state_dir = git_dir / f"{TEST_SLUG}-rebase.state"
        state_dir.mkdir()
        (state_dir / "state.env").write_text("SAVED_BRANCH=main\n", encoding="utf-8")
        r_state = self.run_precheck(work, policy)
        self.assertEqual(r_state.returncode, 0)
        self.assertEqual(parse_kv(r_state.stdout)["REASON"], "pending-resume-state")
        shutil.rmtree(state_dir)

    def test_precheck_publish_mode_detects_remote_ahead_and_publish_needed(self):
        if not PRECHECK_SCRIPT.is_file():
            self.skipTest("项目未启用前置检查脚本 precheck_upstream.sh")
        work, seed = self.make_fixture("precheck-pub")
        pub_policy = self.write_policy(
            "precheck-pub", PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="origin", PUBLISH_URL=str(self.origin_bare), PUBLISH_BRANCH="main",
        )
        # 初始两端一致 -> 跳过
        r0 = self.run_precheck(work, pub_policy)
        self.assertEqual(r0.returncode, 1)
        self.assertEqual(parse_kv(r0.stdout)["REASON"], "up-to-date")

        # 本地领先远端 -> 触发 publish-needed
        self.commit(work, "local ahead", {"local.txt": "1\n"})
        r1 = self.run_precheck(work, pub_policy)
        self.assertEqual(r1.returncode, 0)
        self.assertEqual(parse_kv(r1.stdout)["REASON"], "publish-needed")

        # 远端领先（另一设备已推）-> 即使 origin..main 为 0 仍触发 remote-history-review
        self.git(work, "push", "--quiet", "origin", "HEAD:refs/heads/main")
        self.git(seed, "fetch", "--quiet", "origin")
        self.git(seed, "reset", "--quiet", "--hard", "refs/remotes/origin/main")
        self.commit(seed, "remote ahead", {"remote.txt": "2\n"})
        self.git(seed, "push", "--quiet", "origin", "HEAD:refs/heads/main")
        r2 = self.run_precheck(work, pub_policy)
        self.assertEqual(r2.returncode, 0)
        self.assertEqual(parse_kv(r2.stdout)["REASON"], "remote-history-review")

    def test_bash32_trap_and_cli_protocol_resilience(self):
        work, _ = self.make_fixture("bash32trap")
        # 1. policy.env 语法错误与未绑定变量：绝不可被 Bash 3.2 静默归零
        syntax_bad = self.root / "syntax-bad.policy.env"
        syntax_bad.write_text('PROJECT_SLUG="unterminated\n', encoding="utf-8")
        unbound_bad = self.root / "unbound-bad.policy.env"
        unbound_bad.write_text('PROJECT_SLUG="$NO_SUCH_UNBOUND_VAR_XYZ"\n', encoding="utf-8")
        empty_slug = self.write_policy("empty-slug", PROJECT_SLUG="")

        for bad_policy in (syntax_bad, unbound_bad, empty_slug):
            r_exec = self.run_script(work, bad_policy, "preflight")
            self.assertNotEqual(r_exec.returncode, 0, f"{bad_policy.name}: {r_exec.stdout}")
            self.assertEqual(parse_kv(r_exec.stdout).get("RESULT"), "FAILED")

        if PRECHECK_SCRIPT.is_file():
            for bad_policy in (syntax_bad, unbound_bad, empty_slug):
                r_nz = self.run_precheck(work, bad_policy, "--trigger-exit", "nonzero", "--on-error", "trigger")
                self.assertEqual(r_nz.returncode, 10, f"{bad_policy.name}: {r_nz.stdout}\n{r_nz.stderr}")
                self.assertEqual(parse_kv(r_nz.stdout).get("SHOULD_RUN"), "yes")

                r_skip = self.run_precheck(work, bad_policy, "--trigger-exit", "zero", "--on-error", "skip")
                self.assertEqual(r_skip.returncode, 1, f"{bad_policy.name}: {r_skip.stdout}\n{r_skip.stderr}")
                self.assertEqual(parse_kv(r_skip.stdout).get("SHOULD_RUN"), "no")

            # 2. CLI 错误参数位于 --trigger-exit / --on-error 之前时，仍遵守完整协议
            valid_policy = self.write_policy("cli-valid")
            r_cli1 = self.run_precheck(work, valid_policy, "--unknown-flag", "--trigger-exit", "nonzero")
            self.assertEqual(r_cli1.returncode, 10, r_cli1.stdout + r_cli1.stderr)
            self.assertEqual(parse_kv(r_cli1.stdout).get("REASON"), "unknown-argument")

            r_cli2 = self.run_precheck(work, valid_policy, "--unknown-flag", "--on-error", "skip")
            self.assertEqual(r_cli2.returncode, 1, r_cli2.stdout + r_cli2.stderr)
            self.assertEqual(parse_kv(r_cli2.stdout).get("SHOULD_RUN"), "no")

    def test_untracked_skill_dir_and_symlink_protected_without_self_stash(self):
        work, seed = self.make_fixture("skillself")
        self.commit(work, "local feature", {"local.txt": "keep\n"})
        self.commit(seed, "upstream advance", {"up.txt": "u1\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")

        # 把技能脚本复制到仓库内未跟踪目录，并创建跨客户端未跟踪软链接
        skill_scripts = work / ".agents/skills/skillself-rebase-upstream/scripts"
        skill_scripts.mkdir(parents=True)
        shutil.copy2(REBASE_SCRIPT, skill_scripts / "rebase_upstream.sh")
        shutil.copy2(IGNORED_CHECK, skill_scripts / "check_ignored_paths.py")
        claude_link = work / ".claude/skills/skillself-rebase-upstream"
        claude_link.parent.mkdir(parents=True)
        os.symlink("../../.agents/skills/skillself-rebase-upstream", claude_link)

        policy_file = skill_scripts / "policy.env"
        policy_file.write_text(
            f'PROJECT_SLUG="skillself"\n'
            f'MIN_GIT_VERSION="2.38.0"\n'
            f'UPSTREAM_REMOTE="upstream"\n'
            f'UPSTREAM_URL="{self.upstream_bare}"\n'
            f'UPSTREAM_BRANCH="main"\n'
            f'TARGET_BRANCH="main"\n'
            f'DUPLICATE_POLICY="preserve"\n'
            f'CONFLICT_POLICY="stop"\n'
            f'WORKTREE_STRATEGY="stop-on-other-branch"\n'
            f'PROTECTED_SKILL_PATHS=".claude/skills/skillself-rebase-upstream"\n'
            f'PUBLISH_MODE="never"\n'
            f'PROJECT_TEST_CMD=""\n',
            encoding="utf-8",
        )

        # 1. 仅存在未跟踪技能与软链接时：不创建任何 stash，脚本不被藏走且执行成功
        r1 = self.run_cmd(work, [BASH, str(skill_scripts / "rebase_upstream.sh"), "run"], required=False)
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        kv1 = parse_kv(r1.stdout)
        self.assertEqual(kv1["RESULT"], "SUCCESS")
        self.assertEqual(kv1["STASH_STATE"], "none")
        self.assertTrue((skill_scripts / "check_ignored_paths.py").is_file())
        self.assertTrue(claude_link.is_symlink())
        self.assertEqual(self.git_out(work, "stash", "list"), "")

        # 2. 同时存在普通用户脏改动 + 未跟踪技能时：仅 stash 用户改动，技能脚本与软链接原地保留
        self.commit(seed, "upstream advance 2", {"up2.txt": "u2\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.write_file(work, "base.txt", "user wip edit\n")
        self.write_file(work, "user_untracked.txt", "keep wip\n")
        r2 = self.run_cmd(work, [BASH, str(skill_scripts / "rebase_upstream.sh"), "run"], required=False)
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        kv2 = parse_kv(r2.stdout)
        self.assertEqual(kv2["STASH_STATE"], "restored")
        self.assertEqual((work / "base.txt").read_text(), "user wip edit\n")
        self.assertEqual((work / "user_untracked.txt").read_text(), "keep wip\n")
        self.assertTrue((skill_scripts / "rebase_upstream.sh").is_file())
        self.assertTrue(claude_link.is_symlink())

        # 3. 上游企图覆盖未跟踪技能路径时必须拦截
        self.commit(seed, "upstream overwrites skill", {
            ".agents/skills/skillself-rebase-upstream/scripts/rebase_upstream.sh": "#!/bin/sh\necho OVERWRITE\n",
        })
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        r3 = self.run_cmd(work, [BASH, str(skill_scripts / "rebase_upstream.sh"), "run"], required=False)
        self.assertNotEqual(r3.returncode, 0)
        self.assertEqual(parse_kv(r3.stdout).get("REASON"), "protected-skill-path-collision")

    def test_isolated_worktree_syncs_and_resumes_without_touching_dev_branch(self):
        work, seed = self.make_fixture("isolated")
        self.commit(work, "local main feature", {"local.txt": "m1\n"})
        self.git(work, "push", "--quiet", "origin", "HEAD:refs/heads/main")

        # 主工作树切到 feature/dev 并制造脏改动与干扰测试的忽略构建目录 .leandeps
        self.git(work, "checkout", "-q", "-b", "feature/dev")
        self.write_file(work, ".gitignore", "*.env\n.leandeps/\n")
        self.write_file(work, ".leandeps/pollute.txt", "should not affect isolated test\n")
        self.write_file(work, "dev_wip.txt", "ongoing dev work\n")
        dev_head_before = self.git_out(work, "rev-parse", "HEAD")

        # 上游推进
        self.commit(seed, "upstream advance", {"up.txt": "u1\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")

        policy = self.write_policy(
            "isolated",
            WORKTREE_STRATEGY="isolated",
            PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="origin",
            PUBLISH_URL=str(self.origin_bare),
            PUBLISH_BRANCH="main",
            PROJECT_TEST_CMD="test ! -d .leandeps && test -f up.txt && test -f local.txt",
        )

        # preflight 只读通过且不建 worktree
        r_pre = self.run_script(work, policy, "preflight")
        self.assertEqual(r_pre.returncode, 0, r_pre.stdout + r_pre.stderr)
        self.assertEqual(len(self.git_out(work, "worktree", "list", "--porcelain").split("\n\n")), 1)

        # precheck 在 feature/dev 分支上也能正确检查 refs/heads/main 触发唤醒
        if PRECHECK_SCRIPT.is_file():
            r_chk = self.run_precheck(work, policy, "--trigger-code", "0", "--skip-code", "2")
            self.assertEqual(r_chk.returncode, 0, r_chk.stdout + r_chk.stderr)
            self.assertEqual(parse_kv(r_chk.stdout)["REASON"], "upstream-ahead")

        # run 在隔离 worktree 中完成 rebase、干净测试、发布并自动清理 worktree
        r_run = self.run_script(work, policy, "run")
        self.assertEqual(r_run.returncode, 0, r_run.stdout + r_run.stderr)
        kv = parse_kv(r_run.stdout)
        self.assertEqual(kv["RESULT"], "SUCCESS")
        self.assertEqual(self.git_out(work, "symbolic-ref", "--short", "HEAD"), "feature/dev")
        self.assertEqual(self.git_out(work, "rev-parse", "HEAD"), dev_head_before)
        self.assertEqual((work / "dev_wip.txt").read_text(), "ongoing dev work\n")
        self.assertTrue((work / ".leandeps/pollute.txt").is_file())
        self.assertEqual(
            self.all_refs(self.origin_bare),
            "refs/heads/main " + self.git_out(work, "rev-parse", "refs/heads/main"),
        )
        # 隔离 worktree 已自动清理
        self.assertEqual(len(self.git_out(work, "worktree", "list", "--porcelain").split("\n\n")), 1)

        # 冲突暂停保留隔离 worktree -> 在隔离 worktree 解决后从主仓库 resume 收口并清理
        self.commit(seed, "upstream conflict", {"local.txt": "upstream-conflict\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        r_conf = self.run_script(work, policy, "run")
        self.assertEqual(r_conf.returncode, 20, r_conf.stdout + r_conf.stderr)
        wt_path = Path(parse_kv(r_conf.stdout)["WORKTREE_PATH"])
        self.assertTrue(wt_path.is_dir())
        self.write_file(wt_path, "local.txt", "resolved-in-isolated\n")
        self.git(wt_path, "add", "local.txt")
        self.git(wt_path, "rebase", "--continue")
        r_res = self.run_script(work, policy, "resume")
        self.assertEqual(r_res.returncode, 0, r_res.stdout + r_res.stderr)
        self.assertFalse(wt_path.exists())
        self.assertEqual(self.git_out(work, "symbolic-ref", "--short", "HEAD"), "feature/dev")

    def test_precheck_custom_exit_codes_and_pending_state_once(self):
        if not PRECHECK_SCRIPT.is_file():
            self.skipTest("项目未启用前置检查脚本 precheck_upstream.sh")
        work, seed = self.make_fixture("customexit")
        policy = self.write_policy("customexit")

        # 模拟 Cindy preRunHook：0 触发、2 跳过
        r_skip = self.run_precheck(work, policy, "--trigger-code", "0", "--skip-code", "2")
        self.assertEqual(r_skip.returncode, 2, r_skip.stdout + r_skip.stderr)
        self.assertEqual(parse_kv(r_skip.stdout)["REASON"], "up-to-date")

        # 触发码与跳过码相同时报错拦截
        r_bad = self.run_precheck(work, policy, "--trigger-code", "2", "--skip-code", "2")
        self.assertEqual(parse_kv(r_bad.stdout)["REASON"], "conflicting-exit-codes")

        # --pending-state once：首次唤醒（0），后续周期跳过（2）
        git_dir = Path(self.git_out(work, "rev-parse", "--path-format=absolute", "--git-dir"))
        state_dir = git_dir / f"{TEST_SLUG}-rebase.state"
        state_dir.mkdir()
        (state_dir / "state.env").write_text("SAVED_BRANCH=main\n", encoding="utf-8")

        r_once1 = self.run_precheck(work, policy, "--trigger-code", "0", "--skip-code", "2", "--pending-state", "once")
        self.assertEqual(r_once1.returncode, 0, r_once1.stdout + r_once1.stderr)
        self.assertEqual(parse_kv(r_once1.stdout)["REASON"], "pending-resume-state")

        r_once2 = self.run_precheck(work, policy, "--trigger-code", "0", "--skip-code", "2", "--pending-state", "once")
        self.assertEqual(r_once2.returncode, 2, r_once2.stdout + r_once2.stderr)
        self.assertEqual(parse_kv(r_once2.stdout)["REASON"], "pending-resume-already-notified")
        shutil.rmtree(state_dir)

    def test_preflight_detects_lock_and_pending_resume_state(self):
        work, _ = self.make_fixture("preflightstate")
        policy = self.write_policy("preflightstate")
        common_dir = Path(self.git_out(work, "rev-parse", "--path-format=absolute", "--git-common-dir"))
        lock_dir = common_dir / f"{TEST_SLUG}-rebase.lock"
        state_dir = common_dir / f"{TEST_SLUG}-rebase.state"

        # 1. 存在锁目录时 preflight 必须返回 rc=22 / already-running（不可误报 SUCCESS）
        lock_dir.mkdir()
        r_lock = self.run_script(work, policy, "preflight")
        self.assertEqual(r_lock.returncode, 22, r_lock.stdout + r_lock.stderr)
        self.assertEqual(parse_kv(r_lock.stdout)["REASON"], "already-running")
        self.assertTrue(lock_dir.is_dir())
        lock_dir.rmdir()

        # 2. 存在待续跑状态时 preflight 必须返回 rc=1 / pending-resume-state
        state_dir.mkdir()
        (state_dir / "state.env").write_text("SAVED_BRANCH=main\n", encoding="utf-8")
        r_state = self.run_script(work, policy, "preflight")
        self.assertNotEqual(r_state.returncode, 0, r_state.stdout + r_state.stderr)
        self.assertEqual(parse_kv(r_state.stdout)["REASON"], "pending-resume-state")
        shutil.rmtree(state_dir)

    def test_concurrent_mutation_during_validation_blocks_publish(self):
        # 1. 测试中途被另一会话写入未跟踪/修改文件（即使测试命令返回 0）必须阻断发布
        work, seed = self.make_fixture("valmutate")
        self.commit(work, "local feature", {"local.txt": "v1\n"})
        self.git(work, "push", "--quiet", "origin", "HEAD:refs/heads/main")
        self.commit(seed, "upstream advance", {"up.txt": "u1\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        origin_before = self.all_refs(self.origin_bare)

        pol_wt = self.write_policy(
            "valmutate-wt", PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="origin", PUBLISH_URL=str(self.origin_bare), PUBLISH_BRANCH="main",
            PROJECT_TEST_CMD="echo intruder > concurrent_wip.txt",
        )
        r_wt = self.run_script(work, pol_wt, "run")
        self.assertNotEqual(r_wt.returncode, 0, r_wt.stdout + r_wt.stderr)
        self.assertEqual(parse_kv(r_wt.stdout)["REASON"], "worktree-mutated-during-validation")
        self.assertEqual(self.all_refs(self.origin_bare), origin_before)

        # 2. 测试中途 HEAD 被外部会话推进提交，同样必须阻断发布
        work2, seed2 = self.make_fixture("valhead")
        self.commit(work2, "local feature", {"local.txt": "v1\n"})
        self.git(work2, "push", "--quiet", "origin", "HEAD:refs/heads/main")
        self.commit(seed2, "upstream advance", {"up.txt": "u1\n"})
        self.git(seed2, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        origin2_before = self.all_refs(self.origin_bare)

        pol_head = self.write_policy(
            "valhead", PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="origin", PUBLISH_URL=str(self.origin_bare), PUBLISH_BRANCH="main",
            PROJECT_TEST_CMD="git commit --quiet --allow-empty -m concurrent-head-move",
        )
        r_hd = self.run_script(work2, pol_head, "run")
        self.assertNotEqual(r_hd.returncode, 0, r_hd.stdout + r_hd.stderr)
        self.assertEqual(parse_kv(r_hd.stdout)["REASON"], "head-changed-during-validation")
        self.assertEqual(self.all_refs(self.origin_bare), origin2_before)

    def test_skip_if_dirty_protects_active_dev_without_blocking_skill_or_isolated(self):
        work, seed = self.make_fixture("skipdirty")
        self.commit(seed, "upstream advance", {"up.txt": "u1\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")

        # 安装到仓库内未跟踪技能目录，验证未跟踪技能不会误触发 dirty-worktree-skip
        skill_scripts = work / ".agents/skills/skipdirty-rebase-upstream/scripts"
        skill_scripts.mkdir(parents=True)
        shutil.copy2(REBASE_SCRIPT, skill_scripts / "rebase_upstream.sh")
        shutil.copy2(IGNORED_CHECK, skill_scripts / "check_ignored_paths.py")
        if PRECHECK_SCRIPT.is_file():
            shutil.copy2(PRECHECK_SCRIPT, skill_scripts / "precheck_upstream.sh")
        pol_path = skill_scripts / "policy.env"
        pol_path.write_text(
            f'PROJECT_SLUG="skipdirty"\n'
            f'MIN_GIT_VERSION="2.38.0"\n'
            f'UPSTREAM_REMOTE="upstream"\n'
            f'UPSTREAM_URL="{self.upstream_bare}"\n'
            f'UPSTREAM_BRANCH="main"\n'
            f'TARGET_BRANCH="main"\n'
            f'DUPLICATE_POLICY="preserve"\n'
            f'CONFLICT_POLICY="stop"\n'
            f'WORKTREE_STRATEGY="stop-on-other-branch"\n'
            f'DIRTY_WORKTREE_POLICY="skip"\n'
            f'PUBLISH_MODE="never"\n'
            f'PROJECT_TEST_CMD=""\n',
            encoding="utf-8",
        )

        # 1. 有活跃用户未提交改动时：precheck 与 run 均安静跳过，不 fetch、不 stash、不写 state.env
        self.write_file(work, "base.txt", "developer active wip\n")
        before = self.snapshot(work)
        refs_before = self.all_refs(work)
        if PRECHECK_SCRIPT.is_file():
            rp = self.run_cmd(work, [BASH, str(skill_scripts / "precheck_upstream.sh"), "--trigger-code", "0", "--skip-code", "2"], required=False)
            self.assertEqual(rp.returncode, 2, rp.stdout + rp.stderr)
            self.assertEqual(parse_kv(rp.stdout)["REASON"], "dirty-worktree-skip")
            self.assertEqual(self.all_refs(work), refs_before)

        rr = self.run_cmd(work, [BASH, str(skill_scripts / "rebase_upstream.sh"), "run"], required=False)
        self.assertEqual(rr.returncode, 0, rr.stdout + rr.stderr)
        kv_r = parse_kv(rr.stdout)
        self.assertEqual(kv_r["RESULT"], "SKIPPED")
        self.assertEqual(kv_r["REASON"], "dirty-worktree-skip")
        self.assertEqual(self.snapshot(work), before)
        self.assertEqual(self.all_refs(work), refs_before)

        # 2. 清理用户改动（仅剩未跟踪技能目录）时：不触发跳过，正常完成同步
        self.git(work, "checkout", "--", "base.txt")
        if PRECHECK_SCRIPT.is_file():
            rp2 = self.run_cmd(work, [BASH, str(skill_scripts / "precheck_upstream.sh"), "--trigger-code", "0", "--skip-code", "2"], required=False)
            self.assertEqual(rp2.returncode, 0, rp2.stdout + rp2.stderr)
            self.assertEqual(parse_kv(rp2.stdout)["REASON"], "upstream-ahead")
        rr2 = self.run_cmd(work, [BASH, str(skill_scripts / "rebase_upstream.sh"), "run"], required=False)
        self.assertEqual(rr2.returncode, 0, rr2.stdout + rr2.stderr)
        self.assertEqual(parse_kv(rr2.stdout)["RESULT"], "SUCCESS")

        # 3. 切到 feature/dev 且有脏改动 + WORKTREE_STRATEGY=isolated 时：隔离工作树不受主工作树脏改动影响，正常执行
        self.git(work, "checkout", "-q", "-b", "feature/dev")
        self.write_file(work, "dev_wip.txt", "dev wip\n")
        self.commit(seed, "upstream advance 2", {"up2.txt": "u2\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        pol_iso = self.write_policy("skipdirty-iso", WORKTREE_STRATEGY="isolated", DIRTY_WORKTREE_POLICY="skip")
        r_iso = self.run_script(work, pol_iso, "run")
        self.assertEqual(r_iso.returncode, 0, r_iso.stdout + r_iso.stderr)
        self.assertEqual(parse_kv(r_iso.stdout)["RESULT"], "SUCCESS")
        self.assertEqual((work / "dev_wip.txt").read_text(), "dev wip\n")

    def test_batch_drop_multiple_commits_full_absorption_and_guardrails(self):
        work, seed = self.make_fixture("batchdrop")
        # 构造依赖簇 A -> B（均被上游覆盖）+ 独有提交 C
        sha_a = self.commit(work, "feat A", {"feat_a.txt": "v1\n"})
        sha_b = self.commit(work, "fix A", {"feat_a.txt": "v2\n"})
        self.commit(work, "unique C", {"unique_c.txt": "keep-c\n"})
        self.git(work, "push", "--quiet", "origin", "HEAD:refs/heads/main")

        up_tip = self.commit(seed, "upstream covers A+B", {"feat_a.txt": "v2\n", "up.txt": "u1\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")

        smart = self.write_policy(
            "batchdrop-smart",
            DUPLICATE_POLICY="drop-verified",
            CONFLICT_POLICY="semantic-verified",
            PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="origin",
            PUBLISH_URL=str(self.origin_bare),
            PUBLISH_BRANCH="main",
        )
        conservative = self.write_policy("batchdrop-cons")

        # 护栏校验：重复 --drop-commit / 冲突动作 / 保守模式拒用 --edit-commit
        r_dup = self.run_script(work, smart, "run", "--drop-commit", sha_a, "--drop-commit", sha_a)
        self.assertNotEqual(r_dup.returncode, 0)
        self.assertEqual(parse_kv(r_dup.stdout)["REASON"], "duplicate-drop-commit")

        r_conf_act = self.run_script(work, smart, "run", "--drop-commit", sha_a, "--edit-commit", sha_a)
        self.assertNotEqual(r_conf_act.returncode, 0)
        self.assertEqual(parse_kv(r_conf_act.stdout)["REASON"], "conflicting-commit-action")

        r_cons_edit = self.run_script(work, conservative, "run", "--edit-commit", sha_b)
        self.assertNotEqual(r_cons_edit.returncode, 0)
        self.assertEqual(parse_kv(r_cons_edit.stdout)["REASON"], "edit-not-authorized")

        # 1. 批量排除依赖簇 [A, B]，精准保留 C 并发布
        r_batch = self.run_script(work, smart, "run", "--drop-commit", sha_a, "--drop-commit", sha_b)
        self.assertEqual(r_batch.returncode, 0, r_batch.stdout + r_batch.stderr)
        self.assertEqual(parse_kv(r_batch.stdout)["RESULT"], "SUCCESS")
        replayed = self.git_out(work, "rev-list", f"{up_tip}..HEAD").splitlines()
        self.assertEqual(len(replayed), 1)
        self.assertEqual((work / "unique_c.txt").read_text(), "keep-c\n")
        self.assertEqual((work / "feat_a.txt").read_text(), "v2\n")
        self.assertEqual(
            self.all_refs(self.origin_bare),
            "refs/heads/main " + self.git_out(work, "rev-parse", "HEAD"),
        )

        # 2. 全量吸收（剩余唯一本地提交也被上游覆盖，最终 0 条本地提交）+ WIP stash 恢复
        remaining_c = replayed[0]
        up_tip2 = self.commit(seed, "upstream covers C too", {"unique_c.txt": "keep-c\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.write_file(work, "wip_note.txt", "keep-after-full-drop\n")

        r_zero = self.run_script(work, smart, "run", "--drop-commit", remaining_c)
        self.assertEqual(r_zero.returncode, 0, r_zero.stdout + r_zero.stderr)
        kv_zero = parse_kv(r_zero.stdout)
        self.assertEqual(kv_zero["RESULT"], "SUCCESS")
        self.assertEqual(kv_zero["STASH_STATE"], "restored")
        self.assertEqual(self.git_out(work, "rev-parse", "HEAD"), up_tip2)
        self.assertEqual(self.git_out(work, "rev-list", "--count", f"{up_tip2}..HEAD"), "0")
        self.assertEqual((work / "wip_note.txt").read_text(), "keep-after-full-drop\n")

    def test_edit_commit_handles_partial_coverage_and_dependency_migration(self):
        work, seed = self.make_fixture("editmigrate")
        # 提交 A：本地旧 helper（将被上游新接口替代）
        sha_a = self.commit(work, "add old helper", {
            "old_helper.py": "def calc(x):\n    return x + 1\n",
        })
        # 提交 B：依赖提交 A 的应用代码
        sha_b = self.commit(work, "app uses old helper", {
            "app.py": "from old_helper import calc\ndef run():\n    return calc(41)\n",
        })
        # 提交 C：部分覆盖（无文本冲突）= 冗余 dup_util.py + 独有 custom_flag.py
        sha_c = self.commit(work, "partial coverage feature", {
            "dup_util.py": "def fmt(s):\n    return s.strip()\n",
            "custom_flag.py": "ENABLED = True\n",
        })
        self.git(work, "push", "--quiet", "origin", "HEAD:refs/heads/main")

        # 上游新增等价模块（不同文件名，确保重放 C 不会产生 Git 文本冲突）
        up_tip = self.commit(seed, "upstream adds new helper and util", {
            "new_helper.py": "def compute(x):\n    return x + 1\n",
            "up_util.py": "def fmt(s):\n    return s.strip()\n",
        })
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")

        # 留一份未提交 WIP 验证多停点 edit 后 stash 仍完整恢复
        self.write_file(work, "wip.txt", "local-wip-intact\n")

        policy = self.write_policy(
            "editmigrate",
            DUPLICATE_POLICY="drop-verified",
            CONFLICT_POLICY="semantic-verified",
            PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="origin",
            PUBLISH_URL=str(self.origin_bare),
            PUBLISH_BRANCH="main",
            PROJECT_TEST_CMD="python3 -B -m unittest test_migration.py",
        )

        # 一把发起：删 A、停 B（依赖迁移）、停 C（部分覆盖裁剪）
        r1 = self.run_script(
            work, policy, "run",
            "--drop-commit", sha_a,
            "--edit-commit", sha_b,
            "--edit-commit", sha_c,
        )
        self.assertEqual(r1.returncode, 20, r1.stdout + r1.stderr)
        kv1 = parse_kv(r1.stdout)
        self.assertEqual(kv1["RESULT"], "PAUSED")
        self.assertEqual(kv1["REASON"], "rebase-edit-pause")
        self.assertEqual(kv1["STASH_STATE"], "pending")
        self.assertFalse((work / "old_helper.py").exists())

        # 停点 1（B）：迁移调用到上游 new_helper.compute 并主动补测
        self.write_file(work, "app.py", "from new_helper import compute\ndef run():\n    return compute(41)\n")
        self.git(work, "add", "app.py")
        self.git(work, "commit", "--quiet", "--amend", "--no-edit")
        # git rebase --continue 会自动停在第二个 --edit-commit（C），且返回码为 0
        self.git(work, "rebase", "--continue")
        self.assertTrue(Path(self.git_out(work, "rev-parse", "--path-format=absolute", "--git-path", "rebase-merge")).exists())
        self.assertTrue((work / "dup_util.py").is_file())

        # 停点 2（C，无冲突部分覆盖）：删除重复 dup_util.py，保留 custom_flag.py，主动补齐回归测试
        self.git(work, "rm", "--quiet", "dup_util.py")
        self.write_file(
            work, "test_migration.py",
            "import unittest, app, custom_flag, up_util\n"
            "class T(unittest.TestCase):\n"
            "    def test_ok(self):\n"
            "        self.assertEqual(app.run(), 42)\n"
            "        self.assertTrue(custom_flag.ENABLED)\n"
            "        self.assertEqual(up_util.fmt(' hi '), 'hi')\n",
        )
        self.git(work, "add", "test_migration.py")
        self.git(work, "commit", "--quiet", "--amend", "--no-edit")
        self.git(work, "rebase", "--continue")

        # resume 完成测试验证、租约发布与 stash 恢复
        r2 = self.run_script(work, policy, "resume")
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        kv2 = parse_kv(r2.stdout)
        self.assertEqual(kv2["RESULT"], "SUCCESS")
        self.assertEqual(kv2["STASH_STATE"], "restored")
        self.assertEqual(self.git_out(work, "rev-list", "--count", f"{up_tip}..HEAD"), "2")
        self.assertFalse((work / "old_helper.py").exists())
        self.assertFalse((work / "dup_util.py").exists())
        self.assertTrue((work / "custom_flag.py").is_file())
        self.assertTrue((work / "test_migration.py").is_file())
        self.assertEqual((work / "wip.txt").read_text(), "local-wip-intact\n")
        self.assertEqual(
            self.all_refs(self.origin_bare),
            "refs/heads/main " + self.git_out(work, "rev-parse", "HEAD"),
        )

    def test_smart_resume_expected_commits_for_added_tests_and_conservative_guard(self):
        work, seed = self.make_fixture("smartcount")
        self.commit(work, "local conflict", {"base.txt": "local-v1\nline2\nline3\n"})
        self.git(work, "push", "--quiet", "origin", "HEAD:refs/heads/main")
        up_tip = self.commit(seed, "upstream conflict", {"base.txt": "upstream-v1\nline2\nline3\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")
        self.write_file(work, "wip.txt", "preserve-me\n")

        smart = self.write_policy(
            "smartcount-smart",
            DUPLICATE_POLICY="preserve",
            CONFLICT_POLICY="semantic-verified",
            PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="origin",
            PUBLISH_URL=str(self.origin_bare),
            PUBLISH_BRANCH="main",
            PROJECT_TEST_CMD="test -f test_added.py && grep -q merged-v1 base.txt",
        )
        conservative = self.write_policy("smartcount-cons", DUPLICATE_POLICY="preserve", CONFLICT_POLICY="stop")

        r_conf = self.run_script(work, smart, "run")
        self.assertEqual(r_conf.returncode, 20, r_conf.stdout + r_conf.stderr)

        # 解决冲突后，Agent 额外提交一条独立回归测试提交（提交数 1 -> 2）
        self.write_file(work, "base.txt", "merged-v1\nline2\nline3\n")
        self.git(work, "add", "base.txt")
        self.git(work, "rebase", "--continue")
        self.commit(work, "test: add regression test for merged base", {"test_added.py": "# regression\n"})

        # 保守策略严格禁止 --expected-commits 覆写
        r_cons = self.run_script(work, conservative, "resume", "--expected-commits", "2")
        self.assertNotEqual(r_cons.returncode, 0)
        self.assertEqual(parse_kv(r_cons.stdout)["REASON"], "expected-commits-override-not-authorized")

        # 智能策略未传 --expected-commits 时提醒数量变化
        r_plain = self.run_script(work, smart, "resume")
        self.assertNotEqual(r_plain.returncode, 0)
        self.assertEqual(parse_kv(r_plain.stdout)["REASON"], "commit-count-mismatch")
        self.assertIn("--expected-commits 2", parse_kv(r_plain.stdout).get("NEXT_STEP", ""))

        # 智能策略显式传入 --expected-commits 2 后全量验证、发布并恢复 stash
        r_ok = self.run_script(work, smart, "resume", "--expected-commits", "2")
        self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
        kv_ok = parse_kv(r_ok.stdout)
        self.assertEqual(kv_ok["RESULT"], "SUCCESS")
        self.assertEqual(kv_ok["STASH_STATE"], "restored")
        self.assertEqual(self.git_out(work, "rev-list", "--count", f"{up_tip}..HEAD"), "2")
        self.assertEqual((work / "wip.txt").read_text(), "preserve-me\n")


    def test_magpie_policy_binding_and_custom_tests_inventory(self):
        self.assertTrue(POLICY_IN_DIR.is_file(), "缺少项目绑定文件 scripts/policy.env")
        policy_text = POLICY_IN_DIR.read_text(encoding="utf-8")
        expected_entries = [
            'PROJECT_SLUG="magpie"',
            'UPSTREAM_REMOTE="origin"',
            'UPSTREAM_URL="https://github.com/yetone/magpie.git"',
            'UPSTREAM_BRANCH="main"',
            'TARGET_BRANCH="main"',
            'DUPLICATE_POLICY="drop-verified"',
            'CONFLICT_POLICY="semantic-verified"',
            'WORKTREE_STRATEGY="stop-on-other-branch"',
            'DIRTY_WORKTREE_POLICY="skip"',
            'PROTECTED_SKILL_PATHS=".claude/skills/magpie-rebase-upstream"',
            'PUBLISH_MODE="auto-lease"',
            'PUBLISH_REMOTE="personal"',
            'PUBLISH_URL="https://github.com/lazzman/magpie.git"',
            'PUBLISH_BRANCH="main"',
            "run_magpie_tests.sh",
        ]
        for token in expected_entries:
            self.assertIn(token, policy_text, f"policy.env 缺少预期绑定: {token}")

        runner = SCRIPT_DIR / "run_magpie_tests.sh"
        self.assertTrue(runner.is_file(), "缺少定制验证脚本 scripts/run_magpie_tests.sh")
        runner_text = runner.read_text(encoding="utf-8")
        expected_cmds = [
            "TestGroupFirst(Token|VisibleText)|TestVisibleTextEventAcrossProtocols",
            "TestGroupDefaults",
            "TestGroupAddSetRemove|TestUpdateMirrorSays",
            "./internal/update -count=1",
            "TestWhatsNewTellsFailureFromNone",
            "internal/gui/assets/plugins/routing/client.js",
            "internal/gui/assets/plugins/routing/i18n.js",
            "internal/gui/assets/updatesource.js",
            "scripts/mirror-personal-release.mjs",
            "scripts/personal-release-sign.mjs",
            "scripts/personal-release-notes.mjs",
            "scripts/personal-release-local.mjs",
            "internal/gui/tests/group-first-token.test.cjs",
            "internal/gui/tests/settings-update-source.test.cjs",
            "internal/gui/tests/update-mirror.test.cjs",
            "internal/gui/tests/i18n-keys.test.cjs",
            "internal/gui/tests/i18n-en-no-cjk.test.cjs",
            "[no tests to run]",
        ]
        for token in expected_cmds:
            self.assertIn(token, runner_text, f"run_magpie_tests.sh 缺少定制测试项: {token}")

    def test_magpie_test_runner_fails_closed_on_no_tests_to_run(self):
        runner = SCRIPT_DIR / "run_magpie_tests.sh"
        fake_bin = self.root / "fake-bin"
        fake_bin.mkdir()
        go_stub = fake_bin / "go"
        go_stub.write_text("#!/usr/bin/env bash\necho 'testing: warning: no tests to run'\necho 'PASS [no tests to run]'\nexit 0\n", encoding="utf-8")
        go_stub.chmod(0o755)
        node_stub = fake_bin / "node"
        node_stub.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        node_stub.chmod(0o755)

        res = self.run_cmd(
            self.root,
            [BASH, str(runner)],
            extra_env={"PATH": f"{fake_bin}:{self.env.get('PATH', '')}"},
            required=False,
        )
        self.assertNotEqual(res.returncode, 0, "go test 输出 [no tests to run] 时必须失败阻断")
        self.assertIn("selected-tests-not-found", res.stderr)

    def test_magpie_tracked_skill_modification_is_stashed_not_deadlocked(self):
        work, seed = self.make_fixture("trackedskill")
        self.commit(work, "add tracked skill file", {
            ".agents/skills/magpie-rebase-upstream/SKILL.md": "v1\n",
        })
        self.git(work, "push", "--quiet", "origin", "HEAD:refs/heads/main")
        self.commit(seed, "upstream change", {"upstream.txt": "new\n"})
        self.git(seed, "push", "--quiet", "upstream", "HEAD:refs/heads/main")

        self.write_file(work, ".agents/skills/magpie-rebase-upstream/SKILL.md", "v2-local-edit\n")
        policy = self.write_policy(
            "trackedskill",
            PROTECTED_SKILL_PATHS=".claude/skills/magpie-rebase-upstream",
            PUBLISH_MODE="auto-lease",
            PUBLISH_REMOTE="origin",
            PUBLISH_URL=str(self.origin_bare),
            PUBLISH_BRANCH="main",
        )
        r = self.run_script(work, policy, "run")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        kv = parse_kv(r.stdout)
        self.assertEqual(kv["RESULT"], "SUCCESS")
        self.assertEqual(kv["STASH_STATE"], "restored")
        self.assertEqual((work / ".agents/skills/magpie-rebase-upstream/SKILL.md").read_text(encoding="utf-8"), "v2-local-edit\n")
        self.assertEqual(self.git_out(self.origin_bare, "rev-parse", "refs/heads/main"), kv["REBASED_HEAD"])

    def test_magpie_cindy_pre_run_hook_wrapper_contract(self):
        hook = SCRIPT_DIR.parents[3] / "scripts" / "schedule-checks" / "magpie-main-magpie-rebase-upstream.mjs"
        node = shutil.which("node")
        if not hook.is_file() or not node:
            self.skipTest("未找到 node 或 Cindy preRunHook 包装脚本")
        fake_precheck = self.root / "fake_precheck.sh"
        cases = [
            ("up-to-date", 2, True, 2),
            ("dirty-worktree-skip", 2, True, 2),
            ("already-running", 2, False, 2),
            ("pending-resume-already-notified", 2, False, 2),
            ("upstream-ahead", 0, True, 0),
            ("publish-needed", 0, True, 0),
            ("fetch-failed", 0, False, 0),
            ("pending-resume-state", 0, False, 0),
        ]
        for reason, script_rc, expect_ok, expect_rc in cases:
            fake_precheck.write_text(
                f"#!/usr/bin/env bash\nprintf 'SHOULD_RUN=%s\\nPHASE=compare\\nREASON=%s\\n' '{'yes' if script_rc == 0 else 'no'}' '{reason}'\nexit {script_rc}\n",
                encoding="utf-8",
            )
            fake_precheck.chmod(0o755)
            res = self.run_cmd(
                self.root,
                [node, str(hook)],
                extra_env={
                    "MAGPIE_PRECHECK_SCRIPT": str(fake_precheck),
                    "MAGPIE_EXPECTED_ROOT": str(self.root),
                },
                required=False,
            )
            self.assertEqual(res.returncode, expect_rc, f"reason={reason}: {res.stdout} {res.stderr}")
            if expect_ok:
                self.assertIn("CINDY_PRECHECK_OK", res.stdout.splitlines(), f"reason={reason} 应输出 CINDY_PRECHECK_OK")
            else:
                self.assertNotIn("CINDY_PRECHECK_OK", res.stdout.splitlines(), f"reason={reason} 不应输出 CINDY_PRECHECK_OK")

if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]], verbosity=2)
PY
