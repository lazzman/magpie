#!/usr/bin/env bash
# 项目级上游 Rebase 客户端自动化前置检查脚本模板（Bash 3.2+ / macOS & Linux 兼容）
# 用途：供支持“前置检查（pre-check / preRunHook）”的客户端自动化调用，零 token 跳过确认为最新的空跑；
#       仅做只读校验与受限 fetch，绝不修改 HEAD、不创建 stash、不 rebase、不推送、不改 Git 配置。
#       默认策略：网络失败或任何预检异常均触发唤醒 Agent 报告异常，绝不静默吞错。
# 用法：
#   scripts/precheck_upstream.sh [--repo <path>]
#       [--trigger-exit zero|nonzero]
#       [--trigger-code <0-255>] [--skip-code <0-255>]
#       [--on-error trigger|skip]
#       [--pending-state trigger|skip|once]
#       [--skip-if-dirty]
# 示例（适配退出码 0 触发、退出码 2 跳过的客户端 preRunHook）：
#   scripts/precheck_upstream.sh --trigger-code 0 --skip-code 2 --pending-state once

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
POLICY_FILE="${REBASE_POLICY_FILE:-$SCRIPT_DIR/policy.env}"
PYTHON_BIN="${PYTHON_BIN:-python3}"

TRIGGER_EXIT="zero"
CUSTOM_TRIGGER_CODE=""
CUSTOM_SKIP_CODE=""
ON_ERROR="trigger"
PENDING_STATE_MODE="trigger"
CLI_SKIP_IF_DIRTY="no"
REPO_ARG=""

SHOULD_RUN="yes"
PHASE="preflight"
REASON=""
BRANCH=""
UPSTREAM=""
LOCAL_HEAD=""
UPSTREAM_COMMIT=""
REMOTE_HEAD=""
DETAIL=""

REPO_ROOT=""
GIT_DIR=""
GIT_COMMON_DIR=""
LOCK_DIR=""
STATE_DIR=""
EMITTED="no"

resolve_exit_codes() {
    if [ "$TRIGGER_EXIT" = "zero" ]; then
        EFF_TRIGGER_CODE="0"
        EFF_SKIP_CODE="1"
    else
        EFF_TRIGGER_CODE="10"
        EFF_SKIP_CODE="0"
    fi
    if [ -n "$CUSTOM_TRIGGER_CODE" ]; then
        EFF_TRIGGER_CODE="$CUSTOM_TRIGGER_CODE"
    fi
    if [ -n "$CUSTOM_SKIP_CODE" ]; then
        EFF_SKIP_CODE="$CUSTOM_SKIP_CODE"
    fi
}

exit_code_for() {
    local should_run=$1
    resolve_exit_codes
    if [ "$should_run" = "yes" ]; then
        return "$EFF_TRIGGER_CODE"
    fi
    return "$EFF_SKIP_CODE"
}

emit_and_exit() {
    local should_run=$1
    local reason=$2
    local detail=${3:-""}
    SHOULD_RUN="$should_run"
    REASON="$reason"
    DETAIL="$detail"
    if [ "$EMITTED" != "yes" ]; then
        EMITTED="yes"
        printf 'SHOULD_RUN=%s\n' "$SHOULD_RUN"
        printf 'PHASE=%s\n' "$PHASE"
        printf 'REASON=%s\n' "$REASON"
        printf 'BRANCH=%s\n' "$BRANCH"
        printf 'UPSTREAM=%s\n' "$UPSTREAM"
        printf 'LOCAL_HEAD=%s\n' "$LOCAL_HEAD"
        printf 'UPSTREAM_COMMIT=%s\n' "$UPSTREAM_COMMIT"
        printf 'REMOTE_HEAD=%s\n' "$REMOTE_HEAD"
        if [ -n "$DETAIL" ]; then
            printf 'DETAIL=%s\n' "$DETAIL"
        fi
    fi
    local rc=0
    exit_code_for "$SHOULD_RUN" || rc=$?
    exit "$rc"
}

handle_error() {
    local reason=$1
    local detail=${2:-""}
    if [ "$ON_ERROR" = "skip" ]; then
        emit_and_exit "no" "$reason" "$detail"
    fi
    emit_and_exit "yes" "$reason" "$detail"
}

on_unexpected_exit() {
    if [ "$EMITTED" != "yes" ]; then
        # Bash 3.2 下语法错/set -u 触发 EXIT trap 时 $? 可能为 0，不能用 rc!=0 过滤
        local target_run="yes"
        if [ "$ON_ERROR" = "skip" ]; then
            target_run="no"
        fi
        EMITTED="yes"
        printf 'SHOULD_RUN=%s\nPHASE=%s\nREASON=unexpected-error\nBRANCH=%s\nUPSTREAM=%s\nLOCAL_HEAD=%s\nUPSTREAM_COMMIT=%s\nREMOTE_HEAD=%s\n' \
            "$target_run" "$PHASE" "$BRANCH" "$UPSTREAM" "$LOCAL_HEAD" "$UPSTREAM_COMMIT" "$REMOTE_HEAD"
        local out_rc=0
        exit_code_for "$target_run" || out_rc=$?
        exit "$out_rc"
    fi
}
trap on_unexpected_exit EXIT

ARG_ERR_REASON=""
ARG_ERR_DETAIL=""
record_arg_error() {
    if [ -z "$ARG_ERR_REASON" ]; then
        ARG_ERR_REASON="$1"
        ARG_ERR_DETAIL="${2:-}"
    fi
}

is_valid_exit_code() {
    case "$1" in
        ""|*[!0-9]*) return 1 ;;
    esac
    if [ "$1" -lt 0 ] || [ "$1" -gt 255 ]; then
        return 1
    fi
    return 0
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --repo)
            if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
                record_arg_error "missing-repo-arg" "--repo 缺少路径参数"
                if [ "$#" -ge 2 ]; then shift 2; else shift; fi
            else
                REPO_ARG="$2"
                shift 2
            fi
            ;;
        --trigger-exit)
            if [ "$#" -lt 2 ]; then
                record_arg_error "invalid-trigger-exit" "--trigger-exit 仅支持 zero 或 nonzero"
                shift
            else
                case "$2" in
                    zero|nonzero) TRIGGER_EXIT="$2" ;;
                    *) record_arg_error "invalid-trigger-exit" "--trigger-exit 仅支持 zero 或 nonzero" ;;
                esac
                shift 2
            fi
            ;;
        --trigger-code)
            if [ "$#" -lt 2 ]; then
                record_arg_error "invalid-exit-code" "--trigger-code 需要 0-255 整数"
                shift
            else
                if is_valid_exit_code "$2"; then
                    CUSTOM_TRIGGER_CODE="$2"
                else
                    record_arg_error "invalid-exit-code" "--trigger-code 必须为 0-255 整数：$2"
                fi
                shift 2
            fi
            ;;
        --skip-code)
            if [ "$#" -lt 2 ]; then
                record_arg_error "invalid-exit-code" "--skip-code 需要 0-255 整数"
                shift
            else
                if is_valid_exit_code "$2"; then
                    CUSTOM_SKIP_CODE="$2"
                else
                    record_arg_error "invalid-exit-code" "--skip-code 必须为 0-255 整数：$2"
                fi
                shift 2
            fi
            ;;
        --on-error)
            if [ "$#" -lt 2 ]; then
                record_arg_error "invalid-on-error" "--on-error 仅支持 trigger 或 skip"
                shift
            else
                case "$2" in
                    trigger|skip) ON_ERROR="$2" ;;
                    *) record_arg_error "invalid-on-error" "--on-error 仅支持 trigger 或 skip" ;;
                esac
                shift 2
            fi
            ;;
        --pending-state)
            if [ "$#" -lt 2 ]; then
                record_arg_error "invalid-pending-state" "--pending-state 仅支持 trigger、skip 或 once"
                shift
            else
                case "$2" in
                    trigger|skip|once) PENDING_STATE_MODE="$2" ;;
                    *) record_arg_error "invalid-pending-state" "--pending-state 仅支持 trigger、skip 或 once" ;;
                esac
                shift 2
            fi
            ;;
        --skip-if-dirty)
            CLI_SKIP_IF_DIRTY="yes"
            shift
            ;;
        *)
            record_arg_error "unknown-argument" "未知参数：$1"
            shift
            ;;
    esac
done

resolve_exit_codes
if [ "$EFF_TRIGGER_CODE" = "$EFF_SKIP_CODE" ]; then
    # 退出码冲突时退回默认 0/1 并报参数错误，避免触发与跳过不可区分
    CUSTOM_TRIGGER_CODE=""
    CUSTOM_SKIP_CODE=""
    record_arg_error "conflicting-exit-codes" "--trigger-code 与 --skip-code 不能相同"
fi

if [ -n "$ARG_ERR_REASON" ]; then
    handle_error "$ARG_ERR_REASON" "$ARG_ERR_DETAIL"
fi

check_no_placeholder() {
    case "$2" in
        *__*__*)
            handle_error "unconfigured-policy-placeholder" "策略文件 $POLICY_FILE 中的 $1 仍含未替换占位符"
            ;;
    esac
}

if [ ! -f "$POLICY_FILE" ]; then
    handle_error "missing-policy-file" "未找到策略文件：$POLICY_FILE"
fi
if ! bash -n "$POLICY_FILE" >/dev/null 2>&1; then
    handle_error "invalid-policy-syntax" "策略文件存在语法错误：$POLICY_FILE"
fi
# shellcheck disable=SC1090
source "$POLICY_FILE"
for req_var in PROJECT_SLUG UPSTREAM_REMOTE UPSTREAM_URL UPSTREAM_BRANCH TARGET_BRANCH; do
    eval "req_val=\${${req_var}:-}"
    if [ -z "$req_val" ]; then
        handle_error "missing-policy-field" "策略文件 $POLICY_FILE 缺少必填项 $req_var"
    fi
    check_no_placeholder "$req_var" "$req_val"
done

MIN_GIT_VERSION="${MIN_GIT_VERSION:-2.38.0}"
WORKTREE_STRATEGY="${WORKTREE_STRATEGY:-stop-on-other-branch}"
DIRTY_WORKTREE_POLICY="${DIRTY_WORKTREE_POLICY:-stash}"
if [ "$CLI_SKIP_IF_DIRTY" = "yes" ]; then
    DIRTY_WORKTREE_POLICY="skip"
fi
case "$DIRTY_WORKTREE_POLICY" in
    stash|skip) ;;
    *) handle_error "invalid-dirty-worktree-policy" "DIRTY_WORKTREE_POLICY 仅支持 stash 或 skip：$DIRTY_WORKTREE_POLICY" ;;
esac
PROTECTED_SKILL_PATHS="${PROTECTED_SKILL_PATHS:-}"
PUBLISH_MODE="${PUBLISH_MODE:-never}"
PUBLISH_REMOTE="${PUBLISH_REMOTE:-}"
PUBLISH_URL="${PUBLISH_URL:-}"
PUBLISH_BRANCH="${PUBLISH_BRANCH:-}"
UPSTREAM="${UPSTREAM_REMOTE}/${UPSTREAM_BRANCH}"

if ! command -v "$PYTHON_BIN" >/dev/null 2>&1; then
    handle_error "missing-python" "缺少 Python 3.9+"
fi
if ! "$PYTHON_BIN" -B -c "import sys; raise SystemExit(0 if sys.version_info >= (3, 9) else 1)"; then
    handle_error "python-version-too-old" "Python 版本低于 3.9"
fi

git_ver=$(git --version 2>/dev/null || true)
if ! "$PYTHON_BIN" -B - "$git_ver" "$MIN_GIT_VERSION" <<'PY'
import re, sys
a = re.search(r"(\d+)\.(\d+)(?:\.(\d+))?", sys.argv[1])
r = re.search(r"(\d+)\.(\d+)(?:\.(\d+))?", sys.argv[2])
if not a or not r:
    raise SystemExit(1)
raise SystemExit(0 if tuple(int(x or 0) for x in a.groups()) >= tuple(int(x or 0) for x in r.groups()) else 1)
PY
then
    handle_error "git-version-too-old" "Git 版本低于 ${MIN_GIT_VERSION}"
fi

urls_equivalent() {
    "$PYTHON_BIN" -B - "$1" "$2" "$3" <<'PY'
import os, re, sys
from urllib.parse import unquote, urlparse

def normalize(url: str, repo_root: str) -> str:
    u = url.strip()
    if u.lower().startswith("file://"):
        pf = urlparse(u)
        if pf.netloc.lower() in ("", "localhost"):
            p = os.path.realpath(unquote(pf.path)).rstrip("/")
            if p.endswith(".git"):
                p = p[:-4].rstrip("/")
            return "local:" + p
        return f"strict:file://{pf.netloc.lower()}{pf.path.rstrip('/')}"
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

target_dir=""
if [ -n "$REPO_ARG" ]; then
    if [ ! -d "$REPO_ARG" ]; then
        handle_error "invalid-repo-path" "指定仓库目录不存在：$REPO_ARG"
    fi
    target_dir="$REPO_ARG"
else
    target_dir=$(git rev-parse --show-toplevel 2>/dev/null || true)
    if [ -z "$target_dir" ] && [ -z "${REBASE_POLICY_FILE:-}" ]; then
        target_dir=$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || true)
    fi
fi
if [ -z "$target_dir" ]; then
    handle_error "not-a-git-repository" "当前目录不是有效 Git 仓库"
fi
REPO_ROOT=$(git -C "$target_dir" rev-parse --show-toplevel 2>/dev/null || true)
if [ -z "$REPO_ROOT" ]; then
    handle_error "not-a-git-repository" "指定目录不是有效 Git 仓库：$target_dir"
fi

GIT_DIR=$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-dir)
GIT_COMMON_DIR=$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-common-dir)
LOCK_DIR="${GIT_COMMON_DIR}/${PROJECT_SLUG}-rebase.lock"
STATE_DIR="${GIT_COMMON_DIR}/${PROJECT_SLUG}-rebase.state"

skip_if_locked() {
    if [ -n "$LOCK_DIR" ] && [ -d "$LOCK_DIR" ]; then
        emit_and_exit "no" "already-running" "检测到锁目录 $LOCK_DIR，跳过本轮触发"
    fi
}

# 已有运行中的任务时直接跳过，避免并发重叠唤醒 Agent 或干扰正在进行的 rebase
skip_if_locked

# 若存在未完结的冲突/续跑状态，按 --pending-state 策略处理（once 可避免每轮重复刷屏唤醒）
if [ -f "$STATE_DIR/state.env" ]; then
    case "$PENDING_STATE_MODE" in
        skip)
            emit_and_exit "no" "pending-resume-state" "检测到未完结状态 $STATE_DIR/state.env，按 --pending-state skip 跳过"
            ;;
        once)
            marker="$STATE_DIR/precheck-notified"
            if [ -f "$marker" ]; then
                emit_and_exit "no" "pending-resume-already-notified" "未完结状态 $STATE_DIR/state.env 已提醒过一次，等待人工处理"
            fi
            : >"$marker" 2>/dev/null || true
            emit_and_exit "yes" "pending-resume-state" "首次检测到未完结状态 $STATE_DIR/state.env，唤醒 Agent 提醒处理"
            ;;
        *)
            emit_and_exit "yes" "pending-resume-state" "检测到未完结状态 $STATE_DIR/state.env，需唤醒 Agent 核查"
            ;;
    esac
fi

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

current_branch=$(git -C "$REPO_ROOT" symbolic-ref --quiet --short HEAD || true)
use_isolated_check="no"
if [ "$WORKTREE_STRATEGY" = "isolated" ] && [ "$current_branch" != "$TARGET_BRANCH" ]; then
    checked_out_wt=$(find_branch_checked_out_worktree)
    if [ -n "$checked_out_wt" ]; then
        skip_if_locked
        handle_error "target-branch-checked-out-elsewhere" "目标分支 $TARGET_BRANCH 已被另一 worktree ($checked_out_wt) 检出"
    fi
    LOCAL_HEAD=$(git -C "$REPO_ROOT" rev-parse --verify "refs/heads/${TARGET_BRANCH}^{commit}" 2>/dev/null || true)
    if [ -z "$LOCAL_HEAD" ]; then
        handle_error "missing-target-branch" "本地目标分支 refs/heads/${TARGET_BRANCH} 不存在"
    fi
    BRANCH="$TARGET_BRANCH"
    use_isolated_check="yes"
else
    for rel in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
        p=$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-path "$rel")
        if [ -e "$p" ]; then
            skip_if_locked
            handle_error "git-operation-in-progress" "存在未完成的 Git 操作（$rel）"
        fi
    done
    if [ -z "$current_branch" ]; then
        skip_if_locked
        handle_error "detached-head" "当前处于 detached HEAD"
    fi
    BRANCH="$current_branch"
    if [ "$current_branch" != "$TARGET_BRANCH" ]; then
        skip_if_locked
        handle_error "branch-mismatch" "当前分支 $current_branch 与目标分支 $TARGET_BRANCH 不符"
    fi
    LOCAL_HEAD=$(git -C "$REPO_ROOT" rev-parse --verify 'HEAD^{commit}')
    # 若配置了 DIRTY_WORKTREE_POLICY=skip 或 --skip-if-dirty，检测到主工作树有活跃未提交改动或脏子模块时安静跳过
    if [ "$DIRTY_WORKTREE_POLICY" = "skip" ]; then
        dirty_check_rc=0
        "$PYTHON_BIN" -B - "$REPO_ROOT" "$SCRIPT_DIR" "$PROTECTED_SKILL_PATHS" <<'PY' || dirty_check_rc=$?
import os, pathlib, subprocess, sys
repo = pathlib.Path(os.path.realpath(sys.argv[1]))
script_dir = pathlib.Path(os.path.realpath(sys.argv[2]))
extra_raw = sys.argv[3]
protected = []
skill_root = script_dir.parent if script_dir.name == "scripts" else script_dir
try:
    rel = skill_root.relative_to(repo).as_posix().strip("/")
    if rel and rel != ".":
        protected.append(rel.encode("utf-8"))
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
    if any(part in ("", ".", "..") for part in cleaned.split("/")):
        raise SystemExit(2)
    enc = cleaned.encode("utf-8")
    if enc not in protected:
        protected.append(enc)

def is_protected(raw_path: bytes) -> bool:
    return any(raw_path == pref or raw_path.startswith(pref + b"/") for pref in protected)

s_all = subprocess.run(["git", "-C", str(repo), "status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=all"], check=True, capture_output=True, text=True).stdout
s_none = subprocess.run(["git", "-C", str(repo), "status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none"], check=True, capture_output=True, text=True).stdout
if s_none != s_all:
    raise SystemExit(10)

raw = subprocess.run(
    ["git", "-C", str(repo), "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=all"],
    check=True, capture_output=True,
).stdout
entries = raw.split(b"\0")
i = 0
while i < len(entries):
    rec = entries[i]
    if not rec:
        i += 1
        continue
    status = rec[:2]
    path = rec[3:]
    if status[0:1] in (b"R", b"C") or status[1:2] in (b"R", b"C"):
        raise SystemExit(10)
    i += 1
    if status == b"??" and is_protected(path):
        continue
    raise SystemExit(10)
raise SystemExit(0)
PY
        if [ "$dirty_check_rc" -eq 2 ]; then
            handle_error "invalid-protected-skill-paths" "PROTECTED_SKILL_PATHS 含非法路径"
        elif [ "$dirty_check_rc" -eq 10 ]; then
            skip_if_locked
            emit_and_exit "no" "dirty-worktree-skip" "主工作树存在活跃未提交改动或脏子模块，按 skip 策略跳过本轮唤醒"
        elif [ "$dirty_check_rc" -ne 0 ]; then
            handle_error "dirty-check-failed" "检查主工作树脏状态失败"
        fi
    fi
fi

actual_upstream_url=$(git -C "$REPO_ROOT" remote get-url "$UPSTREAM_REMOTE" 2>/dev/null || true)
if [ -z "$actual_upstream_url" ] || ! urls_equivalent "$actual_upstream_url" "$UPSTREAM_URL" "$REPO_ROOT"; then
    handle_error "upstream-url-mismatch" "上游远程 $UPSTREAM_REMOTE 地址与已批准值不符"
fi

if [ "$PUBLISH_MODE" = "auto-lease" ]; then
    if [ -z "$PUBLISH_REMOTE" ] || [ -z "$PUBLISH_URL" ] || [ -z "$PUBLISH_BRANCH" ]; then
        handle_error "incomplete-publish-policy" "auto-lease 缺少发布配置"
    fi
    if [ "$PUBLISH_REMOTE" = "$UPSTREAM_REMOTE" ]; then
        handle_error "publish-to-upstream-forbidden" "禁止发布到上游远程"
    fi
    push_urls=$(git -C "$REPO_ROOT" remote get-url --push --all "$PUBLISH_REMOTE" 2>/dev/null || true)
    line_count=$(printf '%s\n' "$push_urls" | sed '/^$/d' | wc -l | tr -d ' ')
    if [ "$line_count" != "1" ]; then
        handle_error "publish-url-changed-or-multiple" "发布远程缺失或含多个 push URL"
    fi
    if ! urls_equivalent "$push_urls" "$PUBLISH_URL" "$REPO_ROOT"; then
        handle_error "publish-url-mismatch" "发布远程地址与已批准值不符"
    fi
    if urls_equivalent "$push_urls" "$UPSTREAM_URL" "$REPO_ROOT"; then
        handle_error "publish-to-upstream-forbidden" "发布地址与上游等价，禁止自动推送"
    fi
    fetch_pub_url=$(git -C "$REPO_ROOT" remote get-url "$PUBLISH_REMOTE" 2>/dev/null || true)
    if [ -z "$fetch_pub_url" ] || ! urls_equivalent "$fetch_pub_url" "$push_urls" "$REPO_ROOT"; then
        handle_error "publish-fetch-push-url-mismatch" "发布远程 fetch/push URL 不一致"
    fi
fi

restricted_fetch() {
    local remote=$1
    local branch=$2
    local source_ref="refs/heads/${branch}"
    local dest_ref="refs/remotes/${remote}/${branch}"
    if ! git -C "$REPO_ROOT" check-ref-format "$source_ref" || ! git -C "$REPO_ROOT" check-ref-format "$dest_ref"; then
        handle_error "invalid-fetch-ref" "非法引用名：$source_ref -> $dest_ref"
    fi
    PHASE="fetch"
    if ! git -C "$REPO_ROOT" fetch --no-prune --no-prune-tags --no-tags --no-recurse-submodules --refmap= -- "$remote" "+${source_ref}:${dest_ref}" >/dev/null 2>&1; then
        skip_if_locked
        handle_error "fetch-failed" "抓取 ${remote}/${branch} 失败，需唤醒 Agent 报告异常"
    fi
    local fetched
    fetched=$(git -C "$REPO_ROOT" rev-parse --verify --end-of-options "${dest_ref}^{commit}" 2>/dev/null || true)
    if [ -z "$fetched" ]; then
        handle_error "invalid-fetched-ref" "无法解析抓取提交：$dest_ref"
    fi
    FETCHED_COMMIT="$fetched"
}

restricted_fetch "$UPSTREAM_REMOTE" "$UPSTREAM_BRANCH"
UPSTREAM_COMMIT="$FETCHED_COMMIT"

PHASE="compare"
if ! git -C "$REPO_ROOT" merge-base --is-ancestor "$UPSTREAM_COMMIT" "$LOCAL_HEAD"; then
    emit_and_exit "yes" "upstream-ahead" "上游存在新提交，需唤醒 Agent 执行 Rebase 流程"
fi

if [ "$PUBLISH_MODE" = "auto-lease" ]; then
    restricted_fetch "$PUBLISH_REMOTE" "$PUBLISH_BRANCH"
    REMOTE_HEAD="$FETCHED_COMMIT"
    PHASE="compare"
    if [ "$REMOTE_HEAD" != "$LOCAL_HEAD" ]; then
        if git -C "$REPO_ROOT" merge-base --is-ancestor "$REMOTE_HEAD" "$LOCAL_HEAD"; then
            emit_and_exit "yes" "publish-needed" "本地分支领先个人远端，需唤醒 Agent 验证并发布"
        fi
        emit_and_exit "yes" "remote-history-review" "个人远端领先或分叉，需唤醒 Agent 审查，不得静默跳过"
    fi
fi

emit_and_exit "no" "up-to-date" "本地已包含最新上游且同步状态一致，无需唤醒 Agent（isolated=${use_isolated_check}）"
