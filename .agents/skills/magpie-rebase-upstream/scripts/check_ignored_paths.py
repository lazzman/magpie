"""只读检查忽略路径是否会被上游或线性重放覆盖，不备份、不修改仓库。"""

import argparse
import json
import os
from pathlib import Path
import subprocess
import unicodedata


def git(repository, *arguments):
    return subprocess.run(
        ["git", "-C", str(repository), *arguments],
        check=True, capture_output=True, timeout=30,
    ).stdout


def path_key(raw_path):
    return unicodedata.normalize("NFC", os.fsdecode(raw_path)).casefold().rstrip("/")


def ancestors(path):
    parts = path.split("/")
    return ["/".join(parts[:position]) for position in range(1, len(parts))]


def find_collisions(ignored_paths, incoming_paths):
    ignored_by_key = {path_key(path): path for path in ignored_paths}
    ignored_descendants = {}
    for key, raw_path in ignored_by_key.items():
        ignored_descendants.setdefault("", raw_path)
        for parent in ancestors(key):
            ignored_descendants.setdefault(parent, raw_path)
    collisions = []
    for incoming in sorted(incoming_paths):
        key = path_key(incoming)
        ignored = next(
            (ignored_by_key[parent] for parent in [key, *ancestors(key)]
             if parent in ignored_by_key),
            ignored_descendants.get(key),
        )
        if ignored is not None:
            collisions.append({
                "ignored": os.fsdecode(ignored),
                "incoming": os.fsdecode(incoming) or "./",
            })
    return collisions


def has_symlink_component(root, relative_path):
    current = root
    for part in relative_path.rstrip("/").split("/"):
        if not part:
            continue
        current = current / part
        if current.is_symlink():
            return True
    return False


def is_directory_explicitly_ignored(root, directory):
    target = directory.rstrip("/")
    result = subprocess.run(
        ["git", "-C", str(root), "check-ignore", "--no-index", "-q", "--", target],
        capture_output=True, timeout=30,
    )
    if result.returncode == 0:
        return True
    if result.returncode == 1:
        return False
    raise subprocess.CalledProcessError(result.returncode, result.args, result.stdout, result.stderr)


def refine_directory_collisions(root, collisions):
    """对并非整目录忽略、仅因内部全是忽略文件而被 --directory 折叠的目录，按需展开核对真实路径。"""
    confirmed = []
    by_directory = {}
    for collision in collisions:
        ignored = collision["ignored"]
        incoming = collision["incoming"]
        ignored_key = path_key(ignored)
        incoming_key = path_key(incoming)
        is_strict_child = ignored.endswith("/") and incoming_key.startswith(ignored_key + "/")
        if (
            is_strict_child
            and not has_symlink_component(root, ignored)
            and not is_directory_explicitly_ignored(root, ignored)
        ):
            by_directory.setdefault(ignored, []).append(os.fsencode(incoming))
        else:
            confirmed.append(collision)
    for directory, candidate_incoming in by_directory.items():
        expanded = git(
            root, "ls-files", "--others", "--ignored", "--exclude-standard", "-z",
            "--", directory,
        ).split(b"\0")[:-1]
        confirmed.extend(find_collisions(expanded, candidate_incoming))
    return confirmed


def diff_add_delete(repository, *revisions):
    changes = git(
        repository, "diff-tree", "--root", "--no-commit-id", "--name-status",
        "--no-renames", "--diff-filter=AD", "-r", "-z", *revisions,
    ).split(b"\0")[:-1]
    added = set()
    removed = set()
    for status, path in zip(changes[::2], changes[1::2]):
        if status == b"A":
            added.add(path)
        elif status == b"D":
            removed.add(path)
    return added, removed


def parent_chain(path):
    parent = path.rpartition(b"/")[0]
    if not parent:
        return [b""]
    parts = parent.split(b"/")
    return [b"/".join(parts[:position]) for position in range(1, len(parts) + 1)]


def implicit_rename_targets(mover_added, mover_removed, other_added):
    """计算跨目录删增触发 Git 目录重命名推断时，另一侧新增文件可能落入的精确路径。"""
    if not mover_added or not mover_removed or not other_added:
        return set()
    removed_dirs = set()
    for path in mover_removed:
        removed_dirs.update(parent_chain(path))
    # 展开新增文件的全部祖先目录并包含仓库根 b""，以覆盖嵌套目录整体迁入子目录或迁至仓库根的场景
    added_dirs = {b""}
    for path in mover_added:
        added_dirs.update(parent_chain(path))
    targets = set()
    for other_path in other_added:
        for removed_dir in removed_dirs:
            if removed_dir == b"":
                relative = other_path
            else:
                prefix = removed_dir + b"/"
                if not other_path.startswith(prefix):
                    continue
                relative = other_path[len(prefix):]
            for target_dir in added_dirs:
                if target_dir == removed_dir:
                    continue
                targets.add((target_dir + b"/" + relative) if target_dir else relative)
    return targets


def inspect(repository, upstream_reference):
    root = Path(os.fsdecode(git(repository, "rev-parse", "--show-toplevel")).removesuffix("\n"))
    upstream = git(root, "rev-parse", "--verify", "--end-of-options", f"{upstream_reference}^{{commit}}").strip().decode("ascii")
    head = git(root, "rev-parse", "--verify", "HEAD^{commit}").strip().decode("ascii")
    try:
        git(root, "merge-base", "--is-ancestor", upstream, head)
    except subprocess.CalledProcessError as error:
        if error.returncode != 1:
            raise
    else:
        return [], "not-needed"
    replay_range = f"{upstream}..{head}"
    if git(root, "rev-list", "--merges", replay_range).strip():
        raise ValueError("重放范围包含 merge，须先人工审查")
    ignored_paths = git(
        root, "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z",
    ).split(b"\0")[:-1]
    if not ignored_paths:
        return [], "clear"
    incoming_paths = set(git(root, "ls-tree", "-r", "--name-only", "-z", upstream).split(b"\0")[:-1])
    commits = git(root, "rev-list", "--reverse", replay_range).splitlines()
    upstream_added = set()
    upstream_removed = set()
    if commits:
        bases = git(root, "merge-base", "--all", upstream, head).splitlines()
        if len(bases) != 1:
            raise ValueError("无法唯一确定目录迁移检查的共同基线，须人工审查")
        upstream_added, upstream_removed = diff_add_delete(root, bases[0].decode("ascii"), upstream)
    local_added = set()
    for commit in commits:
        sha = commit.decode("ascii")
        incoming_paths.update(git(
            root, "diff-tree", "--root", "--no-commit-id", "--name-only",
            "--no-renames", "--diff-filter=ACMT", "-r", "-z", sha,
        ).split(b"\0")[:-1])
        commit_added, commit_removed = diff_add_delete(root, sha)
        incoming_paths.update(implicit_rename_targets(commit_added, commit_removed, upstream_added | local_added))
        local_added.update(commit_added)
    incoming_paths.update(implicit_rename_targets(upstream_added, upstream_removed, local_added))
    collisions = find_collisions(ignored_paths, incoming_paths)
    return refine_directory_collisions(root, collisions), "clear"


def fail(reason, detail):
    print("RESULT=FAILED\nPHASE=preflight\nCHECK=ignored-paths")
    print(f"REASON={reason}")
    print("DETAIL_JSON=" + json.dumps(detail, ensure_ascii=True))
    return 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository", default=".", help="已核验的仓库或工作树目录")
    parser.add_argument("--upstream", required=True, help="本轮成功 fetch 后冻结的上游提交哈希")
    arguments = parser.parse_args()
    try:
        collisions, state = inspect(arguments.repository, arguments.upstream)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        return fail("ignored-path-check-failed", str(error))
    if collisions:
        return fail("ignored-path-collision", {
            "count": len(collisions), "paths": collisions[:20],
            "next_step": "保持现场；先人工确认并备份占用路径，再重新检查。不得自动 stash --all 或删除文件。",
        })
    print(f"PHASE=preflight\nIGNORED_PATH_CHECK={state}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
