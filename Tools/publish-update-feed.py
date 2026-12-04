#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Vorssaint

"""Publish a public update feed using gh's authenticated API access.

Only CI/the maintainer uses the API. App installations read the static file
without credentials. The updates branch is independent of application sources.
"""

import base64
import json
import re
import subprocess
import sys


def api(path, method="GET", body=None, missing_ok=False):
    command = ["gh", "api", "--method", method, path]
    if body is not None:
        command += ["--input", "-"]
    result = subprocess.run(command, input=json.dumps(body) if body is not None else None,
                            text=True, capture_output=True)
    if result.returncode:
        if missing_ok and "HTTP 404" in result.stderr:
            return None
        raise RuntimeError(result.stderr.strip())
    return json.loads(result.stdout) if result.stdout.strip() else None


def build_feed(releases, repository):
    feed = []
    prefix = f"https://github.com/{repository}/releases/download/"
    for release in releases:
        if release.get("draft"):
            continue
        assets = []
        for asset in release.get("assets", []):
            url = asset.get("browser_download_url", "")
            digest = asset.get("digest", "")
            if (asset.get("name") in {"Vorssaint.dmg", "Vorssaint-Developer.dmg"}
                    and url.startswith(prefix)
                    and re.fullmatch(r"sha256:[a-fA-F0-9]{64}", digest or "")
                    and 0 < asset.get("size", 0) <= 200 * 1024 * 1024):
                assets.append({key: asset[key] for key in ("name", "browser_download_url", "size", "digest")})
        # Publish the pair atomically. A partially uploaded release isn't an update.
        if {asset["name"] for asset in assets} != {"Vorssaint.dmg", "Vorssaint-Developer.dmg"}:
            continue
        feed.append({"tag_name": release["tag_name"], "prerelease": release.get("prerelease", False),
                     "draft": False, "body": release.get("body"), "assets": assets})
    return feed


def publish(repository, required_tag=None):
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise ValueError("Expected owner/repository")
    root = f"repos/{repository}"
    releases = api(f"{root}/releases?per_page=20")
    feed = build_feed(releases, repository)
    if required_tag and not any(release["tag_name"] == required_tag for release in feed):
        raise RuntimeError(f"Release {required_tag} is missing a complete, verified pair of update assets")
    data = json.dumps(feed, indent=2) + "\n"
    ref = api(f"{root}/git/ref/heads/updates", missing_ok=True)
    parent = ref["object"]["sha"] if ref else None
    tree = {"tree": [{"path": "releases.json", "mode": "100644", "type": "blob", "content": data}]}
    if parent:
        saved = api(f"{root}/contents/releases.json?ref=updates", missing_ok=True)
        if saved and base64.b64decode(saved.get("content", "")).decode() == data:
            print("Update feed is already current")
            return
        tree["base_tree"] = api(f"{root}/git/commits/{parent}")["tree"]["sha"]
    tree_sha = api(f"{root}/git/trees", "POST", tree)["sha"]
    commit = api(f"{root}/git/commits", "POST", {
        "message": "Publish app update feed", "tree": tree_sha,
        "parents": [parent] if parent else [],
    })["sha"]
    if parent:
        api(f"{root}/git/refs/heads/updates", "PATCH", {"sha": commit, "force": False})
    else:
        api(f"{root}/git/refs", "POST", {"ref": "refs/heads/updates", "sha": commit})
    print(f"Published https://raw.githubusercontent.com/{repository}/updates/releases.json")


if __name__ == "__main__":
    try:
        publish(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else None)
    except (IndexError, ValueError, RuntimeError) as error:
        print(f"Update feed publication failed: {error}", file=sys.stderr)
        sys.exit(1)
