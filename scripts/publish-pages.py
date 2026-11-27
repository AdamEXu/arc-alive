#!/usr/bin/env python3
import argparse
import json
import os
import subprocess
import sys
from pathlib import Path


def git(arguments, input_text=None, check=True):
    result = subprocess.run(["git"] + arguments, input=input_text, capture_output=True, text=True, check=False)
    if check and result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        raise RuntimeError(f"git {' '.join(arguments)} failed: {detail}")
    return result


def main():
    parser = argparse.ArgumentParser(description="Create a pages-branch commit whose root tree is exactly the committed docs directory.")
    parser.add_argument("--docs", default="docs")
    parser.add_argument("--branch", default="pages")
    parser.add_argument("--remote", default="origin")
    parser.add_argument("--push", action="store_true")
    args = parser.parse_args()

    docs = args.docs.rstrip("/")
    if not Path(docs).is_dir():
        raise RuntimeError(f"docs directory does not exist: {docs}")
    tree_result = git(["rev-parse", f"HEAD:{docs}"], check=False)
    if tree_result.returncode != 0:
        raise RuntimeError(f"{docs} is not a committed directory at HEAD")
    tree = tree_result.stdout.strip()

    remote_ref = f"refs/heads/{args.branch}"
    tracking_ref = f"refs/remotes/{args.remote}/{args.branch}"
    remote_listing = git(["ls-remote", "--heads", args.remote, args.branch])
    branch_exists = bool(remote_listing.stdout.strip())
    parent = None
    if branch_exists:
        git(["fetch", "--no-tags", args.remote, f"{remote_ref}:{tracking_ref}"])
        parent = git(["rev-parse", tracking_ref]).stdout.strip()
        published_tree = git(["rev-parse", f"{parent}^{{tree}}"]).stdout.strip()
        if published_tree == tree:
            print(json.dumps({"ok": True, "changed": False, "branch": args.branch, "tree": tree}, sort_keys=True))
            return 0

    source = git(["rev-parse", "HEAD"]).stdout.strip()
    message = f"Publish update metadata\n\nSource: {source}\n"
    commit_command = ["commit-tree", tree]
    if parent:
        commit_command.extend(["-p", parent])
    environment = dict(os.environ)
    environment.setdefault("GIT_AUTHOR_NAME", "github-actions[bot]")
    environment.setdefault("GIT_AUTHOR_EMAIL", "41898282+github-actions[bot]@users.noreply.github.com")
    environment.setdefault("GIT_COMMITTER_NAME", environment["GIT_AUTHOR_NAME"])
    environment.setdefault("GIT_COMMITTER_EMAIL", environment["GIT_AUTHOR_EMAIL"])
    result = subprocess.run(["git"] + commit_command, input=message, capture_output=True, text=True, env=environment, check=False)
    if result.returncode != 0:
        raise RuntimeError(f"git commit-tree failed: {(result.stderr or result.stdout).strip()}")
    commit = result.stdout.strip()
    pushed = False
    if args.push:
        push = git(["push", args.remote, f"{commit}:{remote_ref}"], check=False)
        if push.returncode != 0:
            detail = (push.stderr or push.stdout).strip()
            raise RuntimeError(f"pages branch update was rejected as non-fast-forward or failed: {detail}")
        pushed = True
    print(json.dumps({"ok": True, "changed": True, "branch": args.branch, "tree": tree, "commit": commit, "parent": parent, "pushed": pushed}, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except RuntimeError as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(1)
