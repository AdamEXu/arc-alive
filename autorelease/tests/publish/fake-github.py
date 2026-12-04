#!/usr/bin/env python3
import hashlib
import json
import os
import shutil
import subprocess
import sys

STATE = os.environ["FAKE_GITHUB_STATE"]
ORIGIN = os.environ["FAKE_GITHUB_ORIGIN"]


def load():
    if os.path.exists(STATE):
        return json.load(open(STATE))
    return {"next_id": 1, "releases": []}


def save(state):
    with open(STATE, "w") as handle:
        json.dump(state, handle, indent=2)


def option(args, name):
    if name in args:
        return args[args.index(name) + 1]
    return None


def find(state, tag):
    matches = [item for item in state["releases"] if item["tag_name"] == tag]
    if not matches:
        print(f"release not found: {tag}", file=sys.stderr)
        raise SystemExit(1)
    return matches[0]


def gh(args):
    state = load()
    if args[:2] == ["run", "list"]:
        print(json.dumps([{"databaseId": 1, "status": "completed", "conclusion": "success"}]))
        return
    if args[:2] == ["release", "list"]:
        for release in state["releases"]:
            print(release["tag_name"])
        return
    if args[:2] == ["release", "create"]:
        tag = args[2]
        draft = "--draft" in args
        state["releases"].append({
            "id": state["next_id"], "tag_name": tag, "draft": draft, "immutable": not draft, "assets": [],
        })
        state["next_id"] += 1
        save(state)
        return
    if args[:2] == ["release", "upload"]:
        release = find(state, args[2])
        if release["immutable"]:
            print("Cannot upload assets to an immutable release.", file=sys.stderr)
            raise SystemExit(1)
        path = args[3]
        data = open(path, "rb").read()
        release["assets"].append({
            "id": state["next_id"], "name": os.path.basename(path), "size": len(data),
            "digest": "sha256:" + hashlib.sha256(data).hexdigest(), "state": "uploaded", "path": os.path.abspath(path),
        })
        state["next_id"] += 1
        save(state)
        return
    if args[0] == "api":
        method = option(args, "-X") or "GET"
        url = next(item for item in args[1:] if item.startswith("repos/"))
        if method == "GET":
            releases = [{key: value for key, value in item.items()} for item in state["releases"]]
            for item in releases:
                item["assets"] = [{k: v for k, v in asset.items() if k != "path"} for asset in item["assets"]]
            output = subprocess.run(["jq", "-c", option(args, "--jq")], input=json.dumps(releases), capture_output=True, text=True, check=True).stdout
            sys.stdout.write(output)
            return
        if method == "DELETE" and "/releases/assets/" in url:
            asset_id = int(url.rsplit("/", 1)[1])
            for release in state["releases"]:
                if release["immutable"] and any(asset["id"] == asset_id for asset in release["assets"]):
                    raise SystemExit(1)
                release["assets"] = [asset for asset in release["assets"] if asset["id"] != asset_id]
            save(state)
            return
        if method == "PATCH" and "/releases/" in url:
            release_id = int(url.rsplit("/", 1)[1])
            release = next(item for item in state["releases"] if item["id"] == release_id)
            if "draft=false" in args:
                release["draft"] = False
                release["immutable"] = True
            save(state)
            print(json.dumps({"id": release_id}))
            return
    print(f"fake gh: unsupported {args}", file=sys.stderr)
    raise SystemExit(64)


def curl(args):
    output = option(args, "-o")
    url = [item for item in args if item.startswith("https://")][-1].split("?", 1)[0]
    state = load()
    for prefix in ("https://arc.axu.dev/update/v1/", "https://raw.githubusercontent.com/AdamEXu/arc-alive/pages/update/v1/"):
        if url.startswith(prefix):
            name = url[len(prefix):]
            data = subprocess.run(["git", "-C", ORIGIN, "show", f"main:docs/update/v1/{name}"], capture_output=True, check=True).stdout
            open(output, "wb").write(data)
            return
    prefix = "https://github.com/AdamEXu/arc-alive/releases/download/"
    if url.startswith(prefix):
        tag, name = url[len(prefix):].split("/", 1)
        for release in state["releases"]:
            if release["tag_name"] == tag and not release["draft"]:
                for asset in release["assets"]:
                    if asset["name"] == name:
                        shutil.copyfile(asset["path"], output)
                        return
    raise SystemExit(22)


if os.path.basename(sys.argv[0]) == "gh":
    gh(sys.argv[1:])
else:
    curl(sys.argv[1:])
