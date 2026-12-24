#!/usr/bin/env bash
# 项目级安全上游 Rebase 执行器模板（Bash 3.2+ / macOS & Linux 兼容）
# 依赖：Git >= 2.38.0、Python >= 3.9、同目录下的 policy.env 与 check_ignored_paths.py。
# 用法：
#   scripts/rebase_upstream.sh preflight [--repo <path>]
#   scripts/rebase_upstream.sh run [--repo <path>] [--drop-commit <40-hex-sha>]... [--edit-commit <40-hex-sha>]... [--skip-if-dirty]
#   scripts/rebase_upstream.sh resume [--repo <path>] [--expected-commits <N>]
#   scripts/rebase_upstream.sh restore-stash [--repo <path>]
#   scripts/rebase_upstream.sh status [--repo <path>]

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
POLICY_FILE="${REBASE_POLICY_FILE:-$SCRIPT_DIR/policy.env}"
IGNORED_CHECK_SCRIPT="$SCRIPT_DIR/check_ignored_paths.py"
PYTHON_BIN="${PYTHON_BIN:-python3}"

RESULT="FAILED"
PHASE="preflight"
REASON=""
BRANCH=""
UPSTREAM=""
ORIGINAL_HEAD=""
REBASED_HEAD=""
STASH_REF=""
STASH_COMMIT=""
STASH_STATE="none"
RESTORE_STASH_REQUIRED="no"
WORKTREE_PATH=""
NEXT_STEP=""
DETAIL_JSON=""

REPO_ARG=""
REPO_ROOT=""
EXEC_ROOT=""
GIT_DIR=""
GIT_COMMON_DIR=""
LOCK_DIR=""
LOCK_ACQUIRED="no"
STATE_DIR=""
ISOLATED_CREATED="no"
ISOLATED_WORKTREE=""
STATE_PERSISTED="no"
PROTECTED_PATHS_NL=""
EMITTED="no"

emit_report() {
    if [ "$EMITTED" = "yes" ]; then
        return 0
    fi
    EMITTED="yes"
    printf 'RESULT=%s\n' "$RESULT"
    printf 'PHASE=%s\n' "$PHASE"
    if [ -n "$REASON" ]; then
        printf 'REASON=%s\n' "$REASON"
    fi
    printf 'BRANCH=%s\n' "$BRANCH"
    printf 'UPSTREAM=%s\n' "$UPSTREAM"
    printf 'ORIGINAL_HEAD=%s\n' "$ORIGINAL_HEAD"
    printf 'REBASED_HEAD=%s\n' "$REBASED_HEAD"
    printf 'STASH_REF=%s\n' "$STASH_REF"
    printf 'STASH_COMMIT=%s\n' "$STASH_COMMIT"
    printf 'STASH_STATE=%s\n' "$STASH_STATE"
    printf 'RESTORE_STASH_REQUIRED=%s\n' "$RESTORE_STASH_REQUIRED"
    if [ -n "$WORKTREE_PATH" ]; then
        printf 'WORKTREE_PATH=%s\n' "$WORKTREE_PATH"
    fi
    if [ -n "$DETAIL_JSON" ]; then
        printf 'DETAIL_JSON=%s\n' "$DETAIL_JSON"
    fi
    if [ -n "$NEXT_STEP" ]; then
        printf 'NEXT_STEP=%s\n' "$NEXT_STEP"
    fi
}

cleanup_on_exit() {
    local exit_code=$?
    # 若在持久化 state.env 之前就创建了隔离 worktree 且意外退出，安全回收空/干净隔离 worktree
    if [ "$ISOLATED_CREATED" = "yes" ] && [ "$STATE_PERSISTED" != "yes" ] && [ -n "$ISOLATED_WORKTREE" ] && [ -d "$ISOLATED_WORKTREE" ]; then
        git -C "$REPO_ROOT" worktree remove "$ISOLATED_WORKTREE" >/dev/null 2>&1 || true
    fi
    if [ "$LOCK_ACQUIRED" = "yes" ] && [ -n "$LOCK_DIR" ] && [ -d "$LOCK_DIR" ]; then
        rm -rf "$LOCK_DIR" || true
        LOCK_ACQUIRED="no"
    fi
    if [ "$EMITTED" != "yes" ]; then
        # Bash 3.2 下语法错/set -u 触发 EXIT trap 时 $? 可能为 0，必须显式转为非零失败
        if [ "$exit_code" -eq 0 ]; then
            exit_code=1
        fi
        RESULT="FAILED"
        if [ -z "$REASON" ]; then
            REASON="unexpected-error"
        fi
        if [ "$STASH_STATE" = "pending" ] || [ "$STASH_STATE" = "restored-pending-verification" ]; then
            RESTORE_STASH_REQUIRED="manual"
        fi
        emit_report
        exit "$exit_code"
    fi
}
trap cleanup_on_exit EXIT

fail() {
    local code=$1
    local reason=$2
    local next_step=${3:-""}
    RESULT="FAILED"
    REASON="$reason"
    if [ -n "$next_step" ]; then
        NEXT_STEP="$next_step"
    fi
    if [ "$STASH_STATE" = "pending" ] || [ "$STASH_STATE" = "restored-pending-verification" ]; then
        RESTORE_STASH_REQUIRED="manual"
    fi
    emit_report
    exit "$code"
}

check_no_placeholder() {
    local var_name=$1
    local var_val=$2
    case "$var_val" in
        *__*__*)
            fail 1 "unconfigured-policy-placeholder" "策略文件 $POLICY_FILE 中的 $var_name 仍含未替换占位符：$var_val"
            ;;
    esac
}

load_policy() {
    if [ ! -f "$POLICY_FILE" ]; then
        fail 1 "missing-policy-file" "未找到策略文件：$POLICY_FILE"
    fi
    if ! bash -n "$POLICY_FILE" >/dev/null 2>&1; then
        fail 1 "invalid-policy-syntax" "策略文件存在语法错误：$POLICY_FILE"
    fi
    # shellcheck disable=SC1090
    source "$POLICY_FILE"
    local req_var req_val
    for req_var in PROJECT_SLUG UPSTREAM_REMOTE UPSTREAM_URL UPSTREAM_BRANCH TARGET_BRANCH; do
        eval "req_val=\${${req_var}:-}"
        if [ -z "$req_val" ]; then
            fail 1 "missing-policy-field" "策略文件 $POLICY_FILE 缺少必填项 $req_var"
        fi
        check_no_placeholder "$req_var" "$req_val"
    done
    MIN_GIT_VERSION="${MIN_GIT_VERSION:-2.38.0}"
    DUPLICATE_POLICY="${DUPLICATE_POLICY:-preserve}"
    CONFLICT_POLICY="${CONFLICT_POLICY:-stop}"
    WORKTREE_STRATEGY="${WORKTREE_STRATEGY:-stop-on-other-branch}"
    DIRTY_WORKTREE_POLICY="${DIRTY_WORKTREE_POLICY:-stash}"
    case "$DIRTY_WORKTREE_POLICY" in
        stash|skip) ;;
        *) fail 1 "invalid-dirty-worktree-policy" "DIRTY_WORKTREE_POLICY 仅支持 stash 或 skip：$DIRTY_WORKTREE_POLICY" ;;
    esac
    PROTECTED_SKILL_PATHS="${PROTECTED_SKILL_PATHS:-}"
    PUBLISH_MODE="${PUBLISH_MODE:-never}"
    PUBLISH_REMOTE="${PUBLISH_REMOTE:-}"
    PUBLISH_URL="${PUBLISH_URL:-}"
    PUBLISH_BRANCH="${PUBLISH_BRANCH:-}"
    PROJECT_TEST_CMD="${PROJECT_TEST_CMD:-}"
    UPSTREAM="${UPSTREAM_REMOTE}/${UPSTREAM_BRANCH}"
}

check_runtime_versions() {
    if ! command -v "$PYTHON_BIN" >/dev/null 2>&1; then
        fail 1 "missing-python" "需要 Python 3.9+ 以运行安全核验脚本"
    fi
    if ! "$PYTHON_BIN" -B -c "import sys; raise SystemExit(0 if sys.version_info >= (3, 9) else 1)"; then
        fail 1 "python-version-too-old" "Python 版本低于 3.9，停止执行"
    fi
    if [ ! -f "$IGNORED_CHECK_SCRIPT" ]; then
        fail 1 "missing-ignored-path-check" "缺少同目录安全脚本：$IGNORED_CHECK_SCRIPT"
    fi
    local git_ver
    git_ver=$(git --version 2>/dev/null || true)
    if ! "$PYTHON_BIN" -B - "$git_ver" "$MIN_GIT_VERSION" <<'PY'
import re, sys
actual_m = re.search(r"(\d+)\.(\d+)(?:\.(\d+))?", sys.argv[1])
req_m = re.search(r"(\d+)\.(\d+)(?:\.(\d+))?", sys.argv[2])
if not actual_m or not req_m:
    raise SystemExit(1)
actual = tuple(int(x or 0) for x in actual_m.groups())
req = tuple(int(x or 0) for x in req_m.groups())
raise SystemExit(0 if actual >= req else 1)
PY
    then
        fail 1 "git-version-too-old" "当前 Git (${git_ver:-unknown}) 低于最低要求 ${MIN_GIT_VERSION}（需支持 --no-update-refs 等保护参数）"
    fi
}

urls_equivalent() {
    "$PYTHON_BIN" -B - "$1" "$2" "$3" <<'PY'
import os, re, sys
from urllib.parse import unquote, urlparse

def normalize(url: str, repo_root: str) -> str:
    u = url.strip()
    if u.lower().startswith("file://"):
        parsed_file = urlparse(u)
        if parsed_file.netloc.lower() in ("", "localhost"):
            p = os.path.realpath(unquote(parsed_file.path)).rstrip("/")
            if p.endswith(".git"):
                p = p[:-4].rstrip("/")
            return "local:" + p
        return f"strict:file://{parsed_file.netloc.lower()}{parsed_file.path.rstrip('/')}"
    if u.startswith("/") or u.startswith("./") or u.startswith("../"):
        base = u if os.path.isabs(u) else os.path.join(repo_root, u)
        p = os.path.realpath(base).rstrip("/")
        if p.endswith(".git"):
            p = p[:-4].rstrip("/")
        return "local:" + p
    scp = re.match(r"^(?:[^@]+@)?([^:/]+):(.+)$", u)
    if scp and "://" not in u:
        scheme = "ssh"
        host = scp.group(1).lower()
        port = None
        path = scp.group(2)
    else:
        parsed = urlparse(u)
        if not parsed.scheme or not parsed.netloc:
            p = os.path.realpath(os.path.join(repo_root, u)).rstrip("/")
            if p.endswith(".git"):
                p = p[:-4].rstrip("/")
            return "local:" + p
        scheme = parsed.scheme.lower()
        if scheme in ("git+ssh", "ssh+git"):
            scheme = "ssh"
        host = (parsed.hostname or "").lower()
        try:
            port = parsed.port
        except ValueError:
            return "invalid:" + u
        path = parsed.path
    path = re.sub(r"/+", "/", path).strip("/")
    if path.endswith(".git"):
        path = path[:-4].rstrip("/")
    default_ports = {"https": 443, "ssh": 22, "http": 80, "git": 9418}
    is_default = (port is None) or (port == default_ports.get(scheme))
    if scheme in ("https", "ssh") and is_default:
        return f"secure-default:{host}/{path}"
    eff_port = port if port is not None else default_ports.get(scheme, "")
    return f"strict:{scheme}://{host}:{eff_port}/{path}"

raise SystemExit(0 if normalize(sys.argv[1], sys.argv[3]) == normalize(sys.argv[2], sys.argv[3]) else 1)
PY
}

init_repo_paths() {
    local target_dir=""
    if [ -n "$REPO_ARG" ]; then
        if [ ! -d "$REPO_ARG" ]; then
            fail 1 "invalid-repo-path" "指定仓库目录不存在：$REPO_ARG"
        fi
        target_dir="$REPO_ARG"
    else
        target_dir=$(git rev-parse --show-toplevel 2>/dev/null || true)
        if [ -z "$target_dir" ] && [ -z "${REBASE_POLICY_FILE:-}" ]; then
            target_dir=$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || true)
        fi
    fi
    if [ -z "$target_dir" ]; then
        fail 1 "not-a-git-repository" "当前目录不是有效 Git 仓库，请切入仓库目录或传入 --repo <path>"
    fi
    REPO_ROOT=$(git -C "$target_dir" rev-parse --show-toplevel 2>/dev/null || true)
    if [ -z "$REPO_ROOT" ]; then
        fail 1 "not-a-git-repository" "指定目录不是有效 Git 仓库：$target_dir"
    fi
    EXEC_ROOT="$REPO_ROOT"
    GIT_DIR=$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-dir)
    GIT_COMMON_DIR=$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-common-dir)
    # 锁与状态目录均放在 git-common-dir，使隔离 worktree 内外调用 resume/restore-stash/precheck 状态完全一致
    LOCK_DIR="${GIT_COMMON_DIR}/${PROJECT_SLUG}-rebase.lock"
    STATE_DIR="${GIT_COMMON_DIR}/${PROJECT_SLUG}-rebase.state"
}

discover_protected_skill_paths() {
    # 仅在主工作树运行时豁免未跟踪的技能根目录与配置中的跨客户端软链接
    if [ "$EXEC_ROOT" != "$REPO_ROOT" ]; then
        PROTECTED_PATHS_NL=""
        return 0
    fi
    PROTECTED_PATHS_NL=$("$PYTHON_BIN" -B - "$REPO_ROOT" "$SCRIPT_DIR" "$PROTECTED_SKILL_PATHS" <<'PY'
import os, pathlib, sys
repo = pathlib.Path(os.path.realpath(sys.argv[1]))
script_dir = pathlib.Path(os.path.realpath(sys.argv[2]))
extra_raw = sys.argv[3]
paths = []

# 若脚本位于仓库内某技能的 scripts/ 目录，自动豁免其父目录（技能根目录）
skill_root = script_dir.parent if script_dir.name == "scripts" else script_dir
try:
    rel = skill_root.relative_to(repo).as_posix().strip("/")
    if rel and rel != ".":
        paths.append(rel)
except ValueError:
    pass

for item in extra_raw.split(":"):
    raw = item.strip()
    if not raw:
        continue
    if raw.startswith("/") or raw.startswith("\\"):
        raise SystemExit(2)
    cleaned = raw.replace("\\", "/").rstrip("/")
    if not cleaned or cleaned == ".":
        continue
    parts = cleaned.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise SystemExit(2)
    if cleaned not in paths:
        paths.append(cleaned)

if paths:
    print("\n".join(paths))
PY
) || fail 1 "invalid-protected-skill-paths" "PROTECTED_SKILL_PATHS 含非法路径（禁止绝对路径或 ..）"
}

acquire_lock() {
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        LOCK_ACQUIRED="yes"
        printf 'PID=%s\nSTARTED_AT=%s\nWORKTREE=%s\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$REPO_ROOT" >"$LOCK_DIR/owner"
        return 0
    fi
    fail 22 "already-running" "检测到锁目录 $LOCK_DIR，可能有另一实例（或另一 worktree）正在运行；若确认已异常退出，请核实无残留 Git 操作后人工清理锁目录"
}

assert_no_git_operation_in_progress() {
    local wt=${1:-$EXEC_ROOT}
    local rel p
    for rel in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
        p=$(git -C "$wt" rev-parse --path-format=absolute --git-path "$rel")
        if [ -e "$p" ]; then
            fail 1 "git-operation-in-progress" "检测到未完成的 Git 操作（$rel），保留现场并停止"
        fi
    done
}

assert_no_dirty_submodules() {
    local wt=${1:-$EXEC_ROOT}
    local dirty_sub
    dirty_sub=$("$PYTHON_BIN" -B - "$wt" <<'PY'
import subprocess, sys
repo = sys.argv[1]
s_all = subprocess.run(["git", "-C", repo, "status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=all"], check=True, capture_output=True, text=True).stdout
s_none = subprocess.run(["git", "-C", repo, "status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none"], check=True, capture_output=True, text=True).stdout
if s_none != s_all:
    print("dirty-submodule")
PY
)
    if [ -n "$dirty_sub" ]; then
        fail 1 "dirty-submodule" "检测到未提交的子模块工作区/指针改动，git stash 无法安全保护子模块，请先人工处理子模块后再执行"
    fi
}

has_non_protected_dirty_changes() {
    local wt=${1:-$EXEC_ROOT}
    REBASE_PROTECTED_PATHS="$PROTECTED_PATHS_NL" "$PYTHON_BIN" -B - "$wt" <<'PY'
import os, subprocess, sys
repo = sys.argv[1]
protected = [p.encode("utf-8") for p in os.environ.get("REBASE_PROTECTED_PATHS", "").splitlines() if p]

def is_protected(raw_path: bytes) -> bool:
    return any(raw_path == pref or raw_path.startswith(pref + b"/") for pref in protected)

raw = subprocess.run(
    ["git", "-C", repo, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=all"],
    check=True, capture_output=True,
).stdout
entries = raw.split(b"\0")
i = 0
dirty = False
while i < len(entries):
    rec = entries[i]
    if not rec:
        i += 1
        continue
    status = rec[:2]
    path = rec[3:]
    # R/C 记录在 -z 下会多占一个源路径条目
    if status[0:1] in (b"R", b"C") or status[1:2] in (b"R", b"C"):
        i += 2
        dirty = True
        break
    i += 1
    if status == b"??" and is_protected(path):
        continue
    dirty = True
    break
raise SystemExit(0 if dirty else 1)
PY
}

assert_clean_worktree() {
    local reason=$1
    local msg=$2
    local wt=${3:-$EXEC_ROOT}
    assert_no_dirty_submodules "$wt"
    if has_non_protected_dirty_changes "$wt"; then
        fail 1 "$reason" "$msg"
    fi
}

find_branch_checked_out_worktree() {
    "$PYTHON_BIN" -B - "$REPO_ROOT" "refs/heads/${TARGET_BRANCH}" <<'PY'
import os, subprocess, sys
repo, target_ref = sys.argv[1], sys.argv[2]
out = subprocess.run(["git", "-C", repo, "worktree", "list", "--porcelain"], check=True, capture_output=True, text=True).stdout
wt = None
for line in out.splitlines() + [""]:
    if line.startswith("worktree "):
        wt = os.path.realpath(line[9:].strip())
    elif line.startswith("branch ") and line[7:].strip() == target_ref:
        print(wt or "")
        raise SystemExit(0)
    elif line == "":
        wt = None
PY
}

check_protected_skill_overlap() {
    if [ -z "$PROTECTED_PATHS_NL" ]; then
        return 0
    fi
    local detail
    if ! detail=$(REBASE_PROTECTED_PATHS="$PROTECTED_PATHS_NL" "$PYTHON_BIN" -B - "$EXEC_ROOT" "$UPSTREAM_COMMIT" "$ORIGINAL_HEAD" <<'PY'
import json, os, subprocess, sys, unicodedata

repo, upstream, original_head = sys.argv[1], sys.argv[2], sys.argv[3]
protected = [p.encode("utf-8") for p in os.environ.get("REBASE_PROTECTED_PATHS", "").splitlines() if p]

def key(raw: bytes) -> str:
    return unicodedata.normalize("NFC", os.fsdecode(raw)).casefold().rstrip("/")

def ancestors(k: str):
    parts = k.split("/")
    return ["/".join(parts[:i]) for i in range(1, len(parts))]

def is_protected(raw_path: bytes) -> bool:
    return any(raw_path == pref or raw_path.startswith(pref + b"/") for pref in protected)

untracked = subprocess.run(
    ["git", "-C", repo, "ls-files", "--others", "--exclude-standard", "-z"],
    check=True, capture_output=True,
).stdout.split(b"\0")[:-1]
untracked_skill = [p for p in untracked if is_protected(p)]
if not untracked_skill:
    raise SystemExit(0)

incoming = set(subprocess.run(
    ["git", "-C", repo, "ls-tree", "-r", "--name-only", "-z", upstream],
    check=True, capture_output=True,
).stdout.split(b"\0")[:-1])
commits = subprocess.run(
    ["git", "-C", repo, "rev-list", f"{upstream}..{original_head}"],
    check=True, capture_output=True, text=True,
).stdout.splitlines()
for c in commits:
    incoming.update(subprocess.run(
        ["git", "-C", repo, "diff-tree", "--root", "--no-commit-id", "--name-only", "--no-renames", "--diff-filter=ACMT", "-r", "-z", c],
        check=True, capture_output=True,
    ).stdout.split(b"\0")[:-1])

skill_by_key = {key(p): p for p in untracked_skill}
skill_desc = {}
for k, raw in skill_by_key.items():
    for parent in ancestors(k):
        skill_desc.setdefault(parent, raw)

collisions = []
for inc in sorted(incoming):
    ik = key(inc)
    hit = next((skill_by_key[p] for p in [ik, *ancestors(ik)] if p in skill_by_key), skill_desc.get(ik))
    if hit is not None:
        collisions.append({"protected": os.fsdecode(hit), "incoming": os.fsdecode(inc)})

if collisions:
    print(json.dumps({"count": len(collisions), "paths": collisions[:20]}, ensure_ascii=True))
    raise SystemExit(1)
PY
    ); then
        DETAIL_JSON="$detail"
        fail 1 "protected-skill-path-collision" "上游或待重放提交会覆盖未跟踪的项目技能路径，已停止以防静默丢失"
    fi
}

verify_identity_and_remotes() {
    local current_branch
    current_branch=$(git -C "$REPO_ROOT" symbolic-ref --quiet --short HEAD || true)
    NEED_ISOLATED_WORKTREE="no"

    if [ "$WORKTREE_STRATEGY" = "isolated" ]; then
        if [ "$current_branch" = "$TARGET_BRANCH" ]; then
            BRANCH="$current_branch"
            ORIGINAL_HEAD=$(git -C "$REPO_ROOT" rev-parse --verify 'HEAD^{commit}')
        else
            local checked_out_wt
            checked_out_wt=$(find_branch_checked_out_worktree)
            if [ -n "$checked_out_wt" ]; then
                fail 1 "target-branch-checked-out-elsewhere" "目标分支 $TARGET_BRANCH 已被另一 worktree ($checked_out_wt) 检出，不扰动该工作树"
            fi
            ORIGINAL_HEAD=$(git -C "$REPO_ROOT" rev-parse --verify "refs/heads/${TARGET_BRANCH}^{commit}" 2>/dev/null || true)
            if [ -z "$ORIGINAL_HEAD" ]; then
                fail 1 "missing-target-branch" "本地目标分支 refs/heads/${TARGET_BRANCH} 不存在"
            fi
            BRANCH="$TARGET_BRANCH"
            NEED_ISOLATED_WORKTREE="yes"
        fi
    else
        if [ -z "$current_branch" ]; then
            fail 1 "detached-head" "当前处于 detached HEAD，停止执行"
        fi
        BRANCH="$current_branch"
        if [ "$current_branch" != "$TARGET_BRANCH" ]; then
            fail 1 "branch-mismatch" "当前分支为 $current_branch，与目标分支 $TARGET_BRANCH 不符（策略：$WORKTREE_STRATEGY），不自动切换分支"
        fi
        ORIGINAL_HEAD=$(git -C "$REPO_ROOT" rev-parse --verify 'HEAD^{commit}')
    fi

    local actual_upstream_url
    actual_upstream_url=$(git -C "$REPO_ROOT" remote get-url "$UPSTREAM_REMOTE" 2>/dev/null || true)
    if [ -z "$actual_upstream_url" ] || ! urls_equivalent "$actual_upstream_url" "$UPSTREAM_URL" "$REPO_ROOT"; then
        fail 1 "upstream-url-mismatch" "上游远程 $UPSTREAM_REMOTE 地址与已批准值不符"
    fi

    if [ "$PUBLISH_MODE" = "auto-lease" ]; then
        if [ -z "$PUBLISH_REMOTE" ] || [ -z "$PUBLISH_URL" ] || [ -z "$PUBLISH_BRANCH" ]; then
            fail 1 "incomplete-publish-policy" "auto-lease 发布模式缺少已核验的远程、URL 或目标分支"
        fi
        if [ "$PUBLISH_REMOTE" = "$UPSTREAM_REMOTE" ]; then
            fail 1 "publish-to-upstream-forbidden" "禁止将发布目标设为上游远程 $UPSTREAM_REMOTE"
        fi
        local push_urls line_count
        push_urls=$(git -C "$REPO_ROOT" remote get-url --push --all "$PUBLISH_REMOTE" 2>/dev/null || true)
        line_count=$(printf '%s\n' "$push_urls" | sed '/^$/d' | wc -l | tr -d ' ')
        if [ "$line_count" != "1" ]; then
            fail 1 "publish-url-changed-or-multiple" "发布远程 $PUBLISH_REMOTE 缺失或配置了多个 push URL"
        fi
        if ! urls_equivalent "$push_urls" "$PUBLISH_URL" "$REPO_ROOT"; then
            fail 1 "publish-url-mismatch" "发布远程 $PUBLISH_REMOTE 实际地址与已批准值不符"
        fi
        if urls_equivalent "$push_urls" "$UPSTREAM_URL" "$REPO_ROOT"; then
            fail 1 "publish-to-upstream-forbidden" "发布地址与上游仓库地址等价，禁止自动推送至 upstream"
        fi
        local fetch_pub_url
        fetch_pub_url=$(git -C "$REPO_ROOT" remote get-url "$PUBLISH_REMOTE" 2>/dev/null || true)
        if [ -z "$fetch_pub_url" ] || ! urls_equivalent "$fetch_pub_url" "$push_urls" "$REPO_ROOT"; then
            fail 1 "publish-fetch-push-url-mismatch" "发布远程 $PUBLISH_REMOTE 的 fetch/push URL 不一致，停止核查"
        fi
        RESOLVED_PUBLISH_URL="$push_urls"
    else
        RESOLVED_PUBLISH_URL=""
    fi
}

restricted_fetch() {
    local remote=$1
    local branch=$2
    local source_ref="refs/heads/${branch}"
    local dest_ref="refs/remotes/${remote}/${branch}"
    if ! git -C "$REPO_ROOT" check-ref-format "$source_ref" || ! git -C "$REPO_ROOT" check-ref-format "$dest_ref"; then
        fail 1 "invalid-fetch-ref" "非法引用名：$source_ref -> $dest_ref"
    fi
    PHASE="fetch"
    if ! git -C "$REPO_ROOT" fetch --no-prune --no-prune-tags --no-tags --no-recurse-submodules --refmap= -- "$remote" "+${source_ref}:${dest_ref}" >/dev/null 2>&1; then
        fail 1 "fetch-failed" "抓取 ${remote}/${branch} 失败，不回退旧引用，未创建 stash"
    fi
    PHASE="verify-upstream"
    local fetched
    fetched=$(git -C "$REPO_ROOT" rev-parse --verify --end-of-options "${dest_ref}^{commit}" 2>/dev/null || true)
    if [ -z "$fetched" ]; then
        fail 1 "invalid-fetched-ref" "无法解析抓取后的提交：$dest_ref"
    fi
    FETCHED_COMMIT="$fetched"
}

run_ignored_path_check() {
    local check_out=""
    local check_rc=0
    check_out=$("$PYTHON_BIN" -B "$IGNORED_CHECK_SCRIPT" --repository "$EXEC_ROOT" --upstream "$UPSTREAM_COMMIT" 2>&1) || check_rc=$?
    if [ "$check_rc" -ne 0 ]; then
        local check_reason check_detail
        check_reason=$(printf '%s\n' "$check_out" | awk -F= '/^REASON=/{v=substr($0,8)} END{print v}')
        check_detail=$(printf '%s\n' "$check_out" | awk -F= '/^DETAIL_JSON=/{v=substr($0,13)} END{print v}')
        DETAIL_JSON="$check_detail"
        fail 1 "${check_reason:-ignored-path-check-failed}" "忽略路径保护触发，已保持现场；请先人工核对并备份 DETAIL_JSON 中的占用路径，不得自动 stash --all 或删除文件"
    fi
}

capture_worktree_baseline() {
    mkdir -p "$STATE_DIR"
    REBASE_PROTECTED_PATHS="$PROTECTED_PATHS_NL" "$PYTHON_BIN" -B - "$EXEC_ROOT" "$STATE_DIR/baseline.json" <<'PY'
import hashlib, json, os, subprocess, sys

repo, out_path = sys.argv[1], sys.argv[2]
protected = [p.encode("utf-8") for p in os.environ.get("REBASE_PROTECTED_PATHS", "").splitlines() if p]

def is_protected(raw_path: bytes) -> bool:
    return any(raw_path == pref or raw_path.startswith(pref + b"/") for pref in protected)

def capture_diff_signature(cached: bool):
    args = [
        "git", "-C", repo,
        "-c", "diff.noprefix=false", "-c", "diff.mnemonicPrefix=false",
        "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames", "--binary",
    ]
    if cached:
        args.append("--cached")
    raw = subprocess.run(args, check=True, capture_output=True).stdout
    files = {}
    current = None
    in_hunk = False
    for line in raw.splitlines():
        if line.startswith(b"diff --git "):
            current = os.fsdecode(line)
            files[current] = {"meta": [], "changes": [], "binary": False}
            in_hunk = False
            continue
        if current is None:
            continue
        if line.startswith(b"index "):
            continue
        if line.startswith(b"@@ "):
            in_hunk = True
            continue
        if line.startswith(b"GIT binary patch") or line.startswith(b"Binary files "):
            files[current]["binary"] = True
            continue
        if not in_hunk:
            if line.startswith((b"new file mode ", b"deleted file mode ", b"old mode ", b"new mode ", b"--- ", b"+++ ")):
                files[current]["meta"].append(os.fsdecode(line))
        else:
            if line.startswith((b"+", b"-")):
                files[current]["changes"].append(os.fsdecode(line))
    name_args = ["git", "-C", repo, "diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--numstat", "-z"]
    if cached:
        name_args.append("--cached")
    numstat = subprocess.run(name_args, check=True, capture_output=True).stdout
    bin_hashes = {}
    for entry in numstat.split(b"\0"):
        if entry.startswith(b"-\t-\t"):
            rel = os.fsdecode(entry[4:])
            if cached:
                blob = subprocess.run(["git", "-C", repo, "show", f":{rel}"], capture_output=True)
                bin_hashes[rel] = hashlib.sha256(blob.stdout).hexdigest() if blob.returncode == 0 else "DELETED"
            else:
                full = os.path.join(repo, rel)
                bin_hashes[rel] = hashlib.sha256(open(full, "rb").read()).hexdigest() if os.path.isfile(full) else "DELETED"
    return {"files": files, "binary_hashes": bin_hashes}

raw_ut = subprocess.run(
    ["git", "-C", repo, "ls-files", "--others", "--exclude-standard", "-z"],
    check=True, capture_output=True,
).stdout
untracked = {}
for entry in raw_ut.split(b"\0")[:-1]:
    if is_protected(entry):
        continue
    rel = os.fsdecode(entry)
    full = os.path.join(repo, rel)
    if os.path.islink(full):
        untracked[rel] = {"type": "symlink", "target": os.readlink(full)}
    elif os.path.isfile(full):
        untracked[rel] = {"type": "file", "sha256": hashlib.sha256(open(full, "rb").read()).hexdigest()}
    else:
        untracked[rel] = {"type": "other"}

stashes_before = subprocess.run(
    ["git", "-C", repo, "stash", "list", "--format=%H"],
    check=True, capture_output=True, text=True,
).stdout.splitlines()

payload = {
    "index": capture_diff_signature(cached=True),
    "worktree": capture_diff_signature(cached=False),
    "untracked": untracked,
    "stashes_before": stashes_before,
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, sort_keys=True, ensure_ascii=True)
PY
}

verify_restored_baseline() {
    REBASE_PROTECTED_PATHS="$PROTECTED_PATHS_NL" "$PYTHON_BIN" -B - "$EXEC_ROOT" "$STATE_DIR/baseline.json" "$STASH_COMMIT" <<'PY'
import hashlib, json, os, subprocess, sys

repo, baseline_path, own_stash = sys.argv[1], sys.argv[2], sys.argv[3]
before = json.load(open(baseline_path, "r", encoding="utf-8"))
protected = [p.encode("utf-8") for p in os.environ.get("REBASE_PROTECTED_PATHS", "").splitlines() if p]

def is_protected(raw_path: bytes) -> bool:
    return any(raw_path == pref or raw_path.startswith(pref + b"/") for pref in protected)

def capture_diff_signature(cached: bool):
    args = [
        "git", "-C", repo,
        "-c", "diff.noprefix=false", "-c", "diff.mnemonicPrefix=false",
        "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames", "--binary",
    ]
    if cached:
        args.append("--cached")
    raw = subprocess.run(args, check=True, capture_output=True).stdout
    files = {}
    current = None
    in_hunk = False
    for line in raw.splitlines():
        if line.startswith(b"diff --git "):
            current = os.fsdecode(line)
            files[current] = {"meta": [], "changes": [], "binary": False}
            in_hunk = False
            continue
        if current is None:
            continue
        if line.startswith(b"index "):
            continue
        if line.startswith(b"@@ "):
            in_hunk = True
            continue
        if line.startswith(b"GIT binary patch") or line.startswith(b"Binary files "):
            files[current]["binary"] = True
            continue
        if not in_hunk:
            if line.startswith((b"new file mode ", b"deleted file mode ", b"old mode ", b"new mode ", b"--- ", b"+++ ")):
                files[current]["meta"].append(os.fsdecode(line))
        else:
            if line.startswith((b"+", b"-")):
                files[current]["changes"].append(os.fsdecode(line))
    name_args = ["git", "-C", repo, "diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--numstat", "-z"]
    if cached:
        name_args.append("--cached")
    numstat = subprocess.run(name_args, check=True, capture_output=True).stdout
    bin_hashes = {}
    for entry in numstat.split(b"\0"):
        if entry.startswith(b"-\t-\t"):
            rel = os.fsdecode(entry[4:])
            if cached:
                blob = subprocess.run(["git", "-C", repo, "show", f":{rel}"], capture_output=True)
                bin_hashes[rel] = hashlib.sha256(blob.stdout).hexdigest() if blob.returncode == 0 else "DELETED"
            else:
                full = os.path.join(repo, rel)
                bin_hashes[rel] = hashlib.sha256(open(full, "rb").read()).hexdigest() if os.path.isfile(full) else "DELETED"
    return {"files": files, "binary_hashes": bin_hashes}

raw_ut = subprocess.run(
    ["git", "-C", repo, "ls-files", "--others", "--exclude-standard", "-z"],
    check=True, capture_output=True,
).stdout
untracked = {}
for entry in raw_ut.split(b"\0")[:-1]:
    if is_protected(entry):
        continue
    rel = os.fsdecode(entry)
    full = os.path.join(repo, rel)
    if os.path.islink(full):
        untracked[rel] = {"type": "symlink", "target": os.readlink(full)}
    elif os.path.isfile(full):
        untracked[rel] = {"type": "file", "sha256": hashlib.sha256(open(full, "rb").read()).hexdigest()}
    else:
        untracked[rel] = {"type": "other"}

stashes_now = subprocess.run(
    ["git", "-C", repo, "stash", "list", "--format=%H"],
    check=True, capture_output=True, text=True,
).stdout.splitlines()

expected_stashes = [own_stash, *before["stashes_before"]]
if stashes_now != expected_stashes:
    raise SystemExit(1)
if capture_diff_signature(cached=True) != before["index"]:
    raise SystemExit(1)
if capture_diff_signature(cached=False) != before["worktree"]:
    raise SystemExit(1)
if untracked != before["untracked"]:
    raise SystemExit(1)
PY
}

push_stash_preserving_skill() {
    local message=$1
    REBASE_PROTECTED_PATHS="$PROTECTED_PATHS_NL" "$PYTHON_BIN" -B - "$EXEC_ROOT" "$message" <<'PY'
import os, subprocess, sys
repo, message = sys.argv[1], sys.argv[2]
protected = [p.encode("utf-8") for p in os.environ.get("REBASE_PROTECTED_PATHS", "").splitlines() if p]

def is_protected(raw_path: bytes) -> bool:
    return any(raw_path == pref or raw_path.startswith(pref + b"/") for pref in protected)

excludes = []
if protected:
    raw_ut = subprocess.run(
        ["git", "-C", repo, "ls-files", "--others", "--exclude-standard", "-z"],
        check=True, capture_output=True,
    ).stdout.split(b"\0")[:-1]
    for entry in raw_ut:
        if is_protected(entry):
            excludes.append(":(exclude,literal)" + os.fsdecode(entry))

cmd = ["git", "-C", repo, "stash", "push", "--quiet", "--include-untracked", "-m", message]
if excludes:
    cmd.extend(["--", ".", *excludes])
res = subprocess.run(cmd, capture_output=True, text=True)
if res.returncode != 0:
    sys.stderr.write(res.stderr)
    raise SystemExit(res.returncode)
PY
}

save_state_file() {
    mkdir -p "$STATE_DIR"
    "$PYTHON_BIN" -B - "$STATE_DIR/state.env" \
        "$BRANCH" "$UPSTREAM_COMMIT" "$ORIGINAL_HEAD" "$EXPECTED_REMOTE_OID" \
        "$RESOLVED_PUBLISH_URL" "$STASH_CREATED" "$STASH_REF" "$STASH_COMMIT" \
        "${DROP_COMMITS:-}" "${EDIT_COMMITS:-}" "$ORIGINAL_COMMIT_COUNT" "$WAS_NOOP" "${PUBLISHED:-no}" \
        "$ISOLATED_CREATED" "$ISOLATED_WORKTREE" <<'PY'
import shlex, sys
out = sys.argv[1]
keys = [
    "SAVED_BRANCH", "UPSTREAM_COMMIT", "ORIGINAL_HEAD", "EXPECTED_REMOTE_OID",
    "RESOLVED_PUBLISH_URL", "STASH_CREATED", "STASH_REF", "STASH_COMMIT",
    "DROP_COMMITS", "EDIT_COMMITS", "ORIGINAL_COMMIT_COUNT", "WAS_NOOP", "PUBLISHED",
    "ISOLATED_CREATED", "ISOLATED_WORKTREE",
]
with open(out, "w", encoding="utf-8") as fh:
    for k, v in zip(keys, sys.argv[2:]):
        fh.write(f"{k}={shlex.quote(v)}\n")
PY
    STATE_PERSISTED="yes"
}

count_csv_items() {
    local csv=${1:-}
    if [ -z "$csv" ]; then
        printf '0\n'
        return 0
    fi
    "$PYTHON_BIN" -B - "$csv" <<'PY'
import sys
print(len([x for x in sys.argv[1].split(",") if x]))
PY
}

add_unique_commit_action() {
    local kind=$1
    local item=$2
    if [ "$kind" = "drop" ]; then
        case ",${DROP_COMMITS}," in
            *",${item},"*)
                fail 1 "duplicate-drop-commit" "重复指定了 --drop-commit $item"
                ;;
        esac
        if [ -z "$DROP_COMMITS" ]; then
            DROP_COMMITS="$item"
        else
            DROP_COMMITS="${DROP_COMMITS},${item}"
        fi
    else
        case ",${EDIT_COMMITS}," in
            *",${item},"*)
                fail 1 "duplicate-edit-commit" "重复指定了 --edit-commit $item"
                ;;
        esac
        if [ -z "$EDIT_COMMITS" ]; then
            EDIT_COMMITS="$item"
        else
            EDIT_COMMITS="${EDIT_COMMITS},${item}"
        fi
    fi
}

is_smart_commit_rewrite_authorized() {
    [ "$DUPLICATE_POLICY" = "drop-verified" ] || [ "$CONFLICT_POLICY" = "semantic-verified" ]
}

remove_isolated_worktree_safely() {
    if [ "$ISOLATED_CREATED" != "yes" ] || [ -z "$ISOLATED_WORKTREE" ]; then
        return 0
    fi
    if [ -d "$ISOLATED_WORKTREE" ]; then
        if ! git -C "$REPO_ROOT" worktree remove "$ISOLATED_WORKTREE" >/dev/null 2>&1; then
            fail 1 "isolated-worktree-cleanup-failed" "无法安全清理隔离工作树 $ISOLATED_WORKTREE（可能含未提交或未跟踪文件），已保留现场供人工检查"
        fi
    fi
    ISOLATED_CREATED="no"
    ISOLATED_WORKTREE=""
    WORKTREE_PATH=""
}

restore_stash_safely() {
    if [ "$STASH_CREATED" != "yes" ]; then
        STASH_STATE="none"
        RESTORE_STASH_REQUIRED="no"
        return 0
    fi
    PHASE="restore-stash"
    local current_commit
    current_commit=$(git -C "$EXEC_ROOT" rev-parse --verify "${STASH_REF}^{commit}" 2>/dev/null || true)
    if [ -z "$current_commit" ] || [ "$current_commit" != "$STASH_COMMIT" ]; then
        STASH_STATE="reference-changed"
        RESTORE_STASH_REQUIRED="manual"
        fail 1 "stash-reference-changed" "stash 引用已移位，请人工按哈希 $STASH_COMMIT 核验后恢复"
    fi
    if ! git -C "$EXEC_ROOT" stash apply --index "$STASH_COMMIT" >/dev/null 2>&1; then
        RESULT="STASH_CONFLICT"
        REASON="stash-apply-index-conflict"
        STASH_STATE="conflict"
        RESTORE_STASH_REQUIRED="manual"
        NEXT_STEP="保留现场与 stash ($STASH_COMMIT)，请人工解决恢复冲突，不得降级为无 --index 的重试"
        emit_report
        exit 21
    fi
    STASH_STATE="restored-pending-verification"
    if ! verify_restored_baseline; then
        RESTORE_STASH_REQUIRED="manual"
        fail 1 "stash-verification-failed" "stash 应用后暂存/未暂存/未跟踪或既有 stash 基线核验不一致，已保留 stash ($STASH_COMMIT) 供人工确认"
    fi
    current_commit=$(git -C "$EXEC_ROOT" rev-parse --verify "${STASH_REF}^{commit}" 2>/dev/null || true)
    if [ "$current_commit" != "$STASH_COMMIT" ]; then
        STASH_STATE="reference-changed"
        RESTORE_STASH_REQUIRED="manual"
        fail 1 "stash-reference-changed-before-drop" "删除前检测到 stash 引用移位，已保留 stash ($STASH_COMMIT)"
    fi
    git -C "$EXEC_ROOT" stash drop --quiet "$STASH_REF"
    STASH_CREATED="no"
    STASH_STATE="restored"
    RESTORE_STASH_REQUIRED="no"
    save_state_file
}

run_validations() {
    PHASE="validate"
    if [ -n "$(git -C "$EXEC_ROOT" diff --name-only --diff-filter=U)" ]; then
        fail 1 "unmerged-paths-remain" "工作区仍存在未解决冲突文件"
    fi
    if [ "$WAS_NOOP" != "yes" ] || [ "$STASH_CREATED" = "yes" ] || [ "$ISOLATED_CREATED" = "yes" ]; then
        if ! git -C "$EXEC_ROOT" diff --check >/dev/null 2>&1; then
            fail 1 "git-diff-check-failed" "git diff --check 发现冲突标记或格式问题"
        fi
    fi
    if ! git -C "$EXEC_ROOT" fsck --no-reflogs --no-progress >/dev/null 2>&1; then
        fail 1 "git-fsck-failed" "Git 对象库完整性校验失败"
    fi
    if [ -n "$PROJECT_TEST_CMD" ]; then
        if ! (cd "$EXEC_ROOT" && bash -c "$PROJECT_TEST_CMD" >&2); then
            fail 1 "project-tests-failed" "项目测试未通过（基于干净的 REBASED_HEAD），已停止发布；若通过 git commit --amend 等保持提交数不变的方式修复，可运行 resume 重试，否则先运行 restore-stash 恢复工作区并结束本轮状态"
        fi
    fi
    # 复核长耗时测试期间工作区与 HEAD 未被并发会话篡改，杜绝发布未验证状态
    local head_after_val
    head_after_val=$(git -C "$EXEC_ROOT" rev-parse --verify 'HEAD^{commit}')
    if [ "$head_after_val" != "$REBASED_HEAD" ]; then
        fail 1 "head-changed-during-validation" "验证期间 HEAD 从 $REBASED_HEAD 被外部修改为 $head_after_val，已阻断发布"
    fi
    if [ "$WAS_NOOP" != "yes" ] || [ "$STASH_CREATED" = "yes" ] || [ "$ISOLATED_CREATED" = "yes" ] || [ "$PUBLISH_MODE" = "auto-lease" ] || [ -n "$PROJECT_TEST_CMD" ]; then
        assert_clean_worktree "worktree-mutated-during-validation" "验证期间检测到工作区被外部修改或写入未跟踪文件，已阻断发布以防发布未验证的 HEAD" "$EXEC_ROOT"
    fi
}

publish_with_frozen_lease() {
    if [ "$PUBLISH_MODE" != "auto-lease" ] || [ "${PUBLISHED:-no}" = "yes" ]; then
        return 0
    fi
    PHASE="publish"
    local publish_ref="refs/heads/${PUBLISH_BRANCH}"
    if [ -z "$EXPECTED_REMOTE_OID" ] || [ -z "$ORIGINAL_HEAD" ] || [ -z "$RESOLVED_PUBLISH_URL" ]; then
        fail 1 "missing-publish-freeze" "缺少预检冻结的发布参数，禁止推送"
    fi
    if ! git -C "$EXEC_ROOT" merge-base --is-ancestor "$EXPECTED_REMOTE_OID" "$ORIGINAL_HEAD"; then
        fail 1 "remote-history-review" "远端历史门控未通过，停止发布"
    fi
    local current_push_urls
    current_push_urls=$(git -C "$EXEC_ROOT" remote get-url --push --all "$PUBLISH_REMOTE" 2>/dev/null || true)
    if [ "$current_push_urls" != "$RESOLVED_PUBLISH_URL" ]; then
        fail 1 "publish-url-changed-or-multiple" "发布远程 URL 已变更或变为多目标，停止发布"
    fi
    if ! git -C "$EXEC_ROOT" push --no-follow-tags --no-recurse-submodules "--force-with-lease=${publish_ref}:${EXPECTED_REMOTE_OID}" -- "$RESOLVED_PUBLISH_URL" "HEAD:${publish_ref}" >/dev/null 2>&1; then
        fail 1 "publish-lease-rejected" "受保护强推失败（EXPECTED_REMOTE_OID=${EXPECTED_REMOTE_OID}），保留本地成果与 stash，禁止改用 --force 或刷新租约重试；如需恢复现场并结束本轮状态可运行 restore-stash"
    fi
    PUBLISHED="yes"
    save_state_file
}

finalize_after_rebase() {
    REBASED_HEAD=$(git -C "$EXEC_ROOT" rev-parse --verify 'HEAD^{commit}')
    if [ "$WAS_NOOP" != "yes" ]; then
        if ! git -C "$EXEC_ROOT" merge-base --is-ancestor "$UPSTREAM_COMMIT" "$REBASED_HEAD"; then
            fail 1 "rebase-not-completed" "当前 HEAD 未包含目标上游 $UPSTREAM_COMMIT，请确认未执行 rebase --abort"
        fi
        local actual_count expected_count drop_count
        actual_count=$(git -C "$EXEC_ROOT" rev-list --count "${UPSTREAM_COMMIT}..${REBASED_HEAD}")
        drop_count=$(count_csv_items "${DROP_COMMITS:-}")
        if [ -n "${OVERRIDE_EXPECTED_COMMITS:-}" ]; then
            expected_count="$OVERRIDE_EXPECTED_COMMITS"
        else
            expected_count=$((ORIGINAL_COMMIT_COUNT - drop_count))
        fi
        if [ "$actual_count" -ne "$expected_count" ]; then
            if is_smart_commit_rewrite_authorized; then
                fail 1 "commit-count-mismatch" "重放后提交数为 ${actual_count}，预期 ${expected_count}；若因智能合并吸收变空提交或补充回归测试提交导致数量变化，请核对 range-diff 后运行 resume --expected-commits ${actual_count} 继续"
            fi
            fail 1 "commit-count-mismatch" "重放后提交数为 ${actual_count}，预期 ${expected_count}，停止自动后续步骤供人工核对 range-diff"
        fi
    fi
    run_validations
    publish_with_frozen_lease
    restore_stash_safely
    remove_isolated_worktree_safely
    rm -rf "$STATE_DIR"
    STATE_PERSISTED="no"
    PHASE="complete"
    RESULT="SUCCESS"
    emit_report
}

parse_common_repo_arg() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --repo)
                if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
                    fail 1 "missing-repo-arg" "--repo 缺少路径参数"
                fi
                REPO_ARG="$2"
                shift 2
                ;;
            *)
                fail 1 "unknown-argument" "未知参数：$1"
                ;;
        esac
    done
}

cmd_preflight() {
    parse_common_repo_arg "$@"
    load_policy
    check_runtime_versions
    init_repo_paths
    if [ -d "$LOCK_DIR" ]; then
        fail 22 "already-running" "检测到锁目录 $LOCK_DIR，可能有另一实例正在运行"
    fi
    if [ -f "$STATE_DIR/state.env" ]; then
        fail 1 "pending-resume-state" "存在未完结的续跑状态（$STATE_DIR/state.env），请先运行 status 核查并按流程 resume 或 restore-stash"
    fi
    verify_identity_and_remotes
    if [ "$NEED_ISOLATED_WORKTREE" != "yes" ]; then
        assert_no_git_operation_in_progress "$REPO_ROOT"
    fi
    discover_protected_skill_paths
    RESULT="SUCCESS"
    PHASE="preflight"
    emit_report
}

cmd_status() {
    parse_common_repo_arg "$@"
    load_policy
    init_repo_paths
    if [ -d "$LOCK_DIR" ]; then
        printf 'LOCK_STATE=present\nLOCK_DIR=%s\n' "$LOCK_DIR"
    else
        printf 'LOCK_STATE=none\n'
    fi
    if [ -f "$STATE_DIR/state.env" ]; then
        printf 'RESUME_STATE=pending\nSTATE_FILE=%s\n' "$STATE_DIR/state.env"
    else
        printf 'RESUME_STATE=none\n'
    fi
    EMITTED="yes"
}

cmd_run() {
    DROP_COMMITS=""
    EDIT_COMMITS=""
    OVERRIDE_EXPECTED_COMMITS=""
    local cli_skip_if_dirty="no"
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --repo)
                if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
                    fail 1 "missing-repo-arg" "--repo 缺少路径参数"
                fi
                REPO_ARG="$2"
                shift 2
                ;;
            --skip-if-dirty)
                cli_skip_if_dirty="yes"
                shift
                ;;
            --drop-commit)
                if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
                    fail 1 "missing-drop-commit-arg" "--drop-commit 必须提供 40 位完整提交哈希"
                fi
                add_unique_commit_action "drop" "$2"
                shift 2
                ;;
            --edit-commit)
                if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
                    fail 1 "missing-edit-commit-arg" "--edit-commit 必须提供 40 位完整提交哈希"
                fi
                add_unique_commit_action "edit" "$2"
                shift 2
                ;;
            *)
                fail 1 "unknown-argument" "未知参数：$1"
                ;;
        esac
    done

    load_policy
    if [ "$cli_skip_if_dirty" = "yes" ]; then
        DIRTY_WORKTREE_POLICY="skip"
    fi
    check_runtime_versions
    init_repo_paths
    acquire_lock

    if [ -f "$STATE_DIR/state.env" ]; then
        fail 1 "pending-resume-state" "存在未完结的续跑状态（$STATE_DIR/state.env），请先执行 resume 或 restore-stash"
    fi

    verify_identity_and_remotes
    if [ "$NEED_ISOLATED_WORKTREE" != "yes" ]; then
        assert_no_git_operation_in_progress "$REPO_ROOT"
        if [ "$DIRTY_WORKTREE_POLICY" = "skip" ]; then
            discover_protected_skill_paths
            local sub_dirty="no"
            if [ -n "$("$PYTHON_BIN" -B - "$REPO_ROOT" <<'PY'
import subprocess, sys
repo = sys.argv[1]
s_all = subprocess.run(["git", "-C", repo, "status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=all"], check=True, capture_output=True, text=True).stdout
s_none = subprocess.run(["git", "-C", repo, "status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none"], check=True, capture_output=True, text=True).stdout
if s_none != s_all:
    print("dirty-submodule")
PY
)" ]; then
                sub_dirty="yes"
            fi
            if [ "$sub_dirty" = "yes" ] || has_non_protected_dirty_changes "$REPO_ROOT"; then
                RESULT="SKIPPED"
                PHASE="preflight"
                REASON="dirty-worktree-skip"
                NEXT_STEP="检测到主工作树有活跃未提交改动或脏子模块，按 skip 策略安静跳过本轮，未 fetch、未 stash、不打扰当前开发"
                emit_report
                return 0
            fi
        fi
    fi

    if [ -n "$DROP_COMMITS" ]; then
        if [ "$DUPLICATE_POLICY" != "drop-verified" ]; then
            fail 1 "drop-not-authorized" "当前策略 ($DUPLICATE_POLICY) 未授权排除提交"
        fi
        if ! "$PYTHON_BIN" -B - "$DROP_COMMITS" <<'PY'
import re, sys
for sha in [x for x in sys.argv[1].split(",") if x]:
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise SystemExit(1)
PY
        then
            fail 1 "invalid-drop-commit" "--drop-commit 必须是 40 位完整提交哈希"
        fi
    fi

    if [ -n "$EDIT_COMMITS" ]; then
        if ! is_smart_commit_rewrite_authorized; then
            fail 1 "edit-not-authorized" "当前策略（DUPLICATE_POLICY=${DUPLICATE_POLICY}, CONFLICT_POLICY=${CONFLICT_POLICY}）未授权 --edit-commit 停点改写"
        fi
        if ! "$PYTHON_BIN" -B - "$EDIT_COMMITS" <<'PY'
import re, sys
for sha in [x for x in sys.argv[1].split(",") if x]:
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise SystemExit(1)
PY
        then
            fail 1 "invalid-edit-commit" "--edit-commit 必须是 40 位完整提交哈希"
        fi
    fi

    if [ -n "$DROP_COMMITS" ] && [ -n "$EDIT_COMMITS" ]; then
        if ! "$PYTHON_BIN" -B - "$DROP_COMMITS" "$EDIT_COMMITS" <<'PY'
import sys
drops = {x for x in sys.argv[1].split(",") if x}
edits = {x for x in sys.argv[2].split(",") if x}
raise SystemExit(1 if (drops & edits) else 0)
PY
        then
            fail 1 "conflicting-commit-action" "同一提交不能同时指定 --drop-commit 与 --edit-commit"
        fi
    fi

    restricted_fetch "$UPSTREAM_REMOTE" "$UPSTREAM_BRANCH"
    UPSTREAM_COMMIT="$FETCHED_COMMIT"

    EXPECTED_REMOTE_OID=""
    if [ "$PUBLISH_MODE" = "auto-lease" ]; then
        restricted_fetch "$PUBLISH_REMOTE" "$PUBLISH_BRANCH"
        EXPECTED_REMOTE_OID="$FETCHED_COMMIT"
        PHASE="preflight"
        if ! git -C "$REPO_ROOT" merge-base --is-ancestor "$EXPECTED_REMOTE_OID" "$ORIGINAL_HEAD"; then
            fail 1 "remote-history-review" "远端分支含未整合提交（$EXPECTED_REMOTE_OID），停止于 stash/rebase 之前"
        fi
    fi

    PHASE="preflight"
    WAS_NOOP="no"
    if git -C "$REPO_ROOT" merge-base --is-ancestor "$UPSTREAM_COMMIT" "$ORIGINAL_HEAD"; then
        WAS_NOOP="yes"
        REASON="already-current"
        if [ -n "$DROP_COMMITS" ]; then
            fail 1 "noop-with-drop-commit" "分支已包含上游最新提交，不支持在 NOOP 路径上隐式跳过 --drop-commit"
        fi
        if [ -n "$EDIT_COMMITS" ]; then
            fail 1 "noop-with-edit-commit" "分支已包含上游最新提交，不支持在 NOOP 路径上隐式跳过 --edit-commit"
        fi
    fi

    ORIGINAL_COMMIT_COUNT=$(git -C "$REPO_ROOT" rev-list --count "${UPSTREAM_COMMIT}..${ORIGINAL_HEAD}")

    if [ "$WAS_NOOP" != "yes" ]; then
        if [ -n "$(git -C "$REPO_ROOT" rev-list --merges "${UPSTREAM_COMMIT}..${ORIGINAL_HEAD}")" ]; then
            fail 1 "merge-history-review" "重放范围含 merge 提交，停止并交由人工审查"
        fi
        if [ -n "$DROP_COMMITS" ]; then
            if ! "$PYTHON_BIN" -B - "$REPO_ROOT" "${UPSTREAM_COMMIT}..${ORIGINAL_HEAD}" "$DROP_COMMITS" <<'PY'
import subprocess, sys
commits = set(subprocess.run(
    ["git", "-C", sys.argv[1], "rev-list", sys.argv[2]],
    check=True, capture_output=True, text=True,
).stdout.splitlines())
targets = [x for x in sys.argv[3].split(",") if x]
raise SystemExit(0 if all(t in commits for t in targets) else 1)
PY
            then
                fail 1 "drop-commit-out-of-range" "存在不在本轮线性重放范围内的 --drop-commit：$DROP_COMMITS"
            fi
        fi
        if [ -n "$EDIT_COMMITS" ]; then
            if ! "$PYTHON_BIN" -B - "$REPO_ROOT" "${UPSTREAM_COMMIT}..${ORIGINAL_HEAD}" "$EDIT_COMMITS" <<'PY'
import subprocess, sys
commits = set(subprocess.run(
    ["git", "-C", sys.argv[1], "rev-list", sys.argv[2]],
    check=True, capture_output=True, text=True,
).stdout.splitlines())
targets = [x for x in sys.argv[3].split(",") if x]
raise SystemExit(0 if all(t in commits for t in targets) else 1)
PY
            then
                fail 1 "edit-commit-out-of-range" "存在不在本轮线性重放范围内的 --edit-commit：$EDIT_COMMITS"
            fi
        fi
    fi

    STASH_CREATED="no"
    STASH_REF=""
    STASH_COMMIT=""
    PUBLISHED="no"
    local need_clean_worktree="no"
    if [ "$WAS_NOOP" != "yes" ] || [ "$PUBLISH_MODE" = "auto-lease" ] || [ -n "$PROJECT_TEST_CMD" ]; then
        need_clean_worktree="yes"
    fi

    # 若处于隔离 worktree 模式且主工作树不在 TARGET_BRANCH：仅在确实需要工作树执行时创建隔离 worktree
    if [ "$NEED_ISOLATED_WORKTREE" = "yes" ]; then
        if [ "$need_clean_worktree" != "yes" ]; then
            # 纯本地 NOOP 且无测试/发布，无需建 worktree 即可收口
            REBASED_HEAD="$ORIGINAL_HEAD"
            if ! git -C "$REPO_ROOT" fsck --no-reflogs --no-progress >/dev/null 2>&1; then
                fail 1 "git-fsck-failed" "Git 对象库完整性校验失败"
            fi
            PHASE="complete"
            RESULT="SUCCESS"
            emit_report
            return 0
        fi
        local iso_path="${GIT_COMMON_DIR}/${PROJECT_SLUG}-rebase.worktree"
        if [ -e "$iso_path" ]; then
            fail 1 "stale-isolated-worktree" "隔离工作树目录 $iso_path 已存在，请先人工核查并清理后再执行"
        fi
        if ! git -C "$REPO_ROOT" worktree add --quiet "$iso_path" "$TARGET_BRANCH" >/dev/null 2>&1; then
            fail 1 "isolated-worktree-create-failed" "无法为 $TARGET_BRANCH 创建隔离工作树：$iso_path"
        fi
        ISOLATED_CREATED="yes"
        ISOLATED_WORKTREE="$iso_path"
        EXEC_ROOT="$iso_path"
        WORKTREE_PATH="$iso_path"
    fi

    discover_protected_skill_paths

    if [ "$WAS_NOOP" != "yes" ]; then
        # 在 stash 之前执行忽略路径碰撞保护与受保护技能路径覆盖检查
        run_ignored_path_check
        check_protected_skill_overlap
    fi

    if [ "$need_clean_worktree" = "yes" ] && [ "$ISOLATED_CREATED" != "yes" ]; then
        assert_no_dirty_submodules "$EXEC_ROOT"
        if has_non_protected_dirty_changes "$EXEC_ROOT"; then
            PHASE="stash"
            capture_worktree_baseline
            local stashes_before_count stashes_after_count
            stashes_before_count=$(git -C "$EXEC_ROOT" stash list --format='%H' | wc -l | tr -d ' ')
            push_stash_preserving_skill "${PROJECT_SLUG}-rebase-autostash"
            stashes_after_count=$(git -C "$EXEC_ROOT" stash list --format='%H' | wc -l | tr -d ' ')
            if [ "$stashes_after_count" -le "$stashes_before_count" ]; then
                fail 1 "stash-not-created" "工作区不干净但 git stash 未创建新条目，拒绝绑定既有 stash，请人工核查"
            fi
            if has_non_protected_dirty_changes "$EXEC_ROOT"; then
                fail 1 "stash-incomplete" "创建 stash 后工作区仍有未受保护的残留改动，停止执行供人工核查"
            fi
            STASH_CREATED="yes"
            STASH_REF="stash@{0}"
            STASH_COMMIT=$(git -C "$EXEC_ROOT" rev-parse --verify 'stash@{0}^{commit}')
            STASH_STATE="pending"
            RESTORE_STASH_REQUIRED="yes"
        fi
    fi

    save_state_file

    if [ "$WAS_NOOP" != "yes" ]; then
        PHASE="rebase"
        run_ignored_path_check
        local rebase_rc=0
        if [ -z "$DROP_COMMITS" ] && [ -z "$EDIT_COMMITS" ]; then
            git -C "$EXEC_ROOT" rebase --merge --no-fork-point --no-autosquash --no-autostash --no-update-refs --keep-empty --reapply-cherry-picks --empty=keep "$UPSTREAM_COMMIT" >/dev/null 2>&1 || rebase_rc=$?
        else
            local editor_script="$STATE_DIR/sequence_editor.py"
            cat >"$editor_script" <<'PY'
import os, subprocess, sys
drop_targets = {x for x in os.environ.get("TARGET_DROP_COMMITS", "").split(",") if x}
edit_targets = {x for x in os.environ.get("TARGET_EDIT_COMMITS", "").split(",") if x}
repo = os.environ["TARGET_REPO_ROOT"]
todo_path = sys.argv[1]
lines = open(todo_path, "r", encoding="utf-8").read().splitlines(True)
matched_drops = set()
matched_edits = set()
updated = []
for line in lines:
    stripped = line.strip()
    parts = stripped.split()
    if len(parts) >= 2 and parts[0] in ("pick", "p"):
        full = subprocess.run(
            ["git", "-C", repo, "rev-parse", "--verify", parts[1] + "^{commit}"],
            check=True, capture_output=True, text=True,
        ).stdout.strip()
        if full in drop_targets:
            if full in matched_drops:
                raise SystemExit(f"duplicate todo entry for drop commit {full}")
            cmd = parts[0]
            idx = line.index(cmd)
            updated.append(line[:idx] + "drop" + line[idx + len(cmd):])
            matched_drops.add(full)
            continue
        if full in edit_targets:
            if full in matched_edits:
                raise SystemExit(f"duplicate todo entry for edit commit {full}")
            cmd = parts[0]
            idx = line.index(cmd)
            updated.append(line[:idx] + "edit" + line[idx + len(cmd):])
            matched_edits.add(full)
            continue
    updated.append(line)
if matched_drops != drop_targets:
    raise SystemExit(f"drop commit mismatch: expected {sorted(drop_targets)}, matched {sorted(matched_drops)}")
if matched_edits != edit_targets:
    raise SystemExit(f"edit commit mismatch: expected {sorted(edit_targets)}, matched {sorted(matched_edits)}")
with open(todo_path, "w", encoding="utf-8") as fh:
    fh.writelines(updated)
PY
            local seq_editor
            seq_editor=$("$PYTHON_BIN" -B -c 'import shlex, sys; print(shlex.quote(sys.argv[1]) + " -B " + shlex.quote(sys.argv[2]))' "$PYTHON_BIN" "$editor_script")
            TARGET_DROP_COMMITS="$DROP_COMMITS" TARGET_EDIT_COMMITS="$EDIT_COMMITS" TARGET_REPO_ROOT="$EXEC_ROOT" \
                GIT_SEQUENCE_EDITOR="$seq_editor" \
                git -C "$EXEC_ROOT" -c rebase.abbreviateCommands=false rebase -i --no-fork-point --no-autosquash --no-autostash --no-update-refs --keep-empty --reapply-cherry-picks --empty=keep "$UPSTREAM_COMMIT" >/dev/null 2>&1 || rebase_rc=$?
        fi

        local rm_path ra_path
        rm_path=$(git -C "$EXEC_ROOT" rev-parse --path-format=absolute --git-path rebase-merge)
        ra_path=$(git -C "$EXEC_ROOT" rev-parse --path-format=absolute --git-path rebase-apply)
        if [ -e "$rm_path" ] || [ -e "$ra_path" ]; then
            if [ "$STASH_CREATED" = "yes" ]; then
                RESTORE_STASH_REQUIRED="yes"
            fi
            local unmerged_now paused_head
            unmerged_now=$(git -C "$EXEC_ROOT" diff --name-only --diff-filter=U 2>/dev/null || true)
            paused_head=$(git -C "$EXEC_ROOT" rev-parse --verify 'HEAD^{commit}' 2>/dev/null || true)
            if [ "$rebase_rc" -eq 0 ] && [ -z "$unmerged_now" ]; then
                RESULT="PAUSED"
                REASON="rebase-edit-pause"
                if [ "$ISOLATED_CREATED" = "yes" ]; then
                    NEXT_STEP="已在隔离工作树 ($ISOLATED_WORKTREE) 停在 --edit-commit 提交 (${paused_head})；完成部分覆盖裁剪/依赖适配与补测后执行 git commit --amend && git rebase --continue（如有后续停点继续处理），全部完成后运行 scripts/rebase_upstream.sh resume"
                else
                    NEXT_STEP="已停在 --edit-commit 提交 (${paused_head})；完成部分覆盖裁剪/依赖适配与补测后执行 git commit --amend && git rebase --continue（如有后续停点继续处理），全部完成后运行 scripts/rebase_upstream.sh resume"
                fi
            else
                RESULT="CONFLICT"
                REASON="rebase-conflict"
                if [ "$ISOLATED_CREATED" = "yes" ]; then
                    NEXT_STEP="保留隔离工作树现场 ($ISOLATED_WORKTREE)；在该目录解决冲突并执行 git rebase --continue 后运行 scripts/rebase_upstream.sh resume（不可使用 --skip）"
                else
                    NEXT_STEP="保留现场；按策略解决冲突并执行 git rebase --continue 后运行 scripts/rebase_upstream.sh resume（不可使用 --skip）"
                fi
            fi
            emit_report
            exit 20
        fi
        if [ "$rebase_rc" -ne 0 ]; then
            fail 1 "rebase-failed" "rebase 异常失败，已保留现场与状态文件"
        fi
    fi

    finalize_after_rebase
}

cmd_resume() {
    OVERRIDE_EXPECTED_COMMITS=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --repo)
                if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
                    fail 1 "missing-repo-arg" "--repo 缺少路径参数"
                fi
                REPO_ARG="$2"
                shift 2
                ;;
            --expected-commits)
                if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
                    fail 1 "missing-expected-commits-arg" "--expected-commits 需要非负整数"
                fi
                if ! printf '%s' "$2" | grep -Eq '^[0-9]+$'; then
                    fail 1 "invalid-expected-commits" "--expected-commits 必须是非负整数：$2"
                fi
                OVERRIDE_EXPECTED_COMMITS="$2"
                shift 2
                ;;
            *)
                fail 1 "unknown-argument" "未知参数：$1"
                ;;
        esac
    done

    load_policy
    check_runtime_versions
    init_repo_paths
    acquire_lock

    if [ -n "$OVERRIDE_EXPECTED_COMMITS" ] && ! is_smart_commit_rewrite_authorized; then
        fail 1 "expected-commits-override-not-authorized" "当前保守策略（DUPLICATE_POLICY=${DUPLICATE_POLICY}, CONFLICT_POLICY=${CONFLICT_POLICY}）不允许通过 --expected-commits 更改预期提交数"
    fi

    if [ ! -f "$STATE_DIR/state.env" ]; then
        fail 1 "no-resume-state" "未找到待续跑的状态文件：$STATE_DIR/state.env"
    fi
    # shellcheck disable=SC1090
    source "$STATE_DIR/state.env"
    DROP_COMMITS="${DROP_COMMITS:-${DROP_COMMIT:-}}"
    EDIT_COMMITS="${EDIT_COMMITS:-}"
    STATE_PERSISTED="yes"
    BRANCH="$SAVED_BRANCH"
    ISOLATED_CREATED="${ISOLATED_CREATED:-no}"
    ISOLATED_WORKTREE="${ISOLATED_WORKTREE:-}"
    if [ "$ISOLATED_CREATED" = "yes" ]; then
        if [ -z "$ISOLATED_WORKTREE" ] || [ ! -d "$ISOLATED_WORKTREE" ]; then
            fail 1 "missing-isolated-worktree" "状态记录的隔离工作树不存在：$ISOLATED_WORKTREE"
        fi
        EXEC_ROOT="$ISOLATED_WORKTREE"
        WORKTREE_PATH="$ISOLATED_WORKTREE"
    fi
    discover_protected_skill_paths

    if [ "$STASH_CREATED" = "yes" ]; then
        STASH_STATE="pending"
        RESTORE_STASH_REQUIRED="yes"
    fi

    assert_no_git_operation_in_progress "$EXEC_ROOT"
    local current_branch
    current_branch=$(git -C "$EXEC_ROOT" symbolic-ref --quiet --short HEAD || true)
    if [ -z "$current_branch" ] || [ "$current_branch" != "$SAVED_BRANCH" ]; then
        fail 1 "resume-branch-mismatch" "续跑时当前分支 (${current_branch:-DETACHED}) 与记录分支 ($SAVED_BRANCH) 不符"
    fi
    if [ "$WAS_NOOP" != "yes" ] || [ "$PUBLISH_MODE" = "auto-lease" ] || [ -n "$PROJECT_TEST_CMD" ]; then
        assert_clean_worktree "dirty-worktree-on-resume" "resume 要求工作区、暂存区、未跟踪文件与子模块完全干净（确保测试与发布的是干净的 REBASED_HEAD），请先提交或清理改动后再续跑" "$EXEC_ROOT"
    fi

    finalize_after_rebase
}

cmd_restore_stash() {
    parse_common_repo_arg "$@"
    load_policy
    check_runtime_versions
    init_repo_paths
    acquire_lock

    if [ ! -f "$STATE_DIR/state.env" ]; then
        fail 1 "no-resume-state" "未找到待恢复的状态文件：$STATE_DIR/state.env"
    fi
    # shellcheck disable=SC1090
    source "$STATE_DIR/state.env"
    DROP_COMMITS="${DROP_COMMITS:-${DROP_COMMIT:-}}"
    EDIT_COMMITS="${EDIT_COMMITS:-}"
    STATE_PERSISTED="yes"
    BRANCH="$SAVED_BRANCH"
    ISOLATED_CREATED="${ISOLATED_CREATED:-no}"
    ISOLATED_WORKTREE="${ISOLATED_WORKTREE:-}"
    if [ "$ISOLATED_CREATED" = "yes" ]; then
        if [ -n "$ISOLATED_WORKTREE" ] && [ -d "$ISOLATED_WORKTREE" ]; then
            EXEC_ROOT="$ISOLATED_WORKTREE"
            WORKTREE_PATH="$ISOLATED_WORKTREE"
        fi
    fi
    discover_protected_skill_paths

    if [ "$STASH_CREATED" = "yes" ]; then
        STASH_STATE="pending"
        RESTORE_STASH_REQUIRED="yes"
    fi

    assert_no_git_operation_in_progress "$EXEC_ROOT"
    local current_branch
    current_branch=$(git -C "$EXEC_ROOT" symbolic-ref --quiet --short HEAD || true)
    if [ -z "$current_branch" ] || [ "$current_branch" != "$SAVED_BRANCH" ]; then
        fail 1 "restore-stash-branch-mismatch" "restore-stash 必须在原分支 ($SAVED_BRANCH) 上执行，当前为 ${current_branch:-DETACHED}"
    fi
    if [ "$STASH_CREATED" = "yes" ]; then
        assert_clean_worktree "dirty-worktree-on-restore-stash" "restore-stash 要求当前工作区完全干净，避免将暂存改动混写入未提交文件" "$EXEC_ROOT"
    fi

    REBASED_HEAD=$(git -C "$EXEC_ROOT" rev-parse --verify 'HEAD^{commit}')
    restore_stash_safely
    remove_isolated_worktree_safely
    rm -rf "$STATE_DIR"
    STATE_PERSISTED="no"
    PHASE="complete"
    RESULT="SUCCESS"
    if [ "${PUBLISHED:-no}" = "yes" ]; then
        REASON="stash-restored-after-publish"
    else
        REASON="stash-restored-without-publish"
    fi
    emit_report
}

ACTION="${1:-}"
if [ -z "$ACTION" ]; then
    fail 1 "missing-action" "用法：rebase_upstream.sh <preflight|run|resume|restore-stash|status> [--repo <path>]"
fi
shift
case "$ACTION" in
    preflight) cmd_preflight "$@" ;;
    run) cmd_run "$@" ;;
    resume) cmd_resume "$@" ;;
    restore-stash) cmd_restore_stash "$@" ;;
    status) cmd_status "$@" ;;
    *) fail 1 "unknown-action" "不支持的子命令：$ACTION" ;;
esac
