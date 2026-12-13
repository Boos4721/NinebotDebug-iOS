#!/usr/bin/env python3
"""Mirror upstream GitHub Releases via gh; run with --dry-run to preview.

GH_TOKEN needs contents:write on TARGET_REPOSITORY. No custom token is required
in Actions. UPSTREAM_TAG optionally limits synchronization to one upstream tag.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import quote


class GitHub:
    def __init__(self, repository):
        if (not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+", repository)
                or repository.split("/")[-1] in (".", "..")):
            raise ValueError("Expected a repository in OWNER/REPO format")
        self.repository = repository

    def request(self, path, *, method="GET", payload=None, paginate=False, file=None):
        endpoint = path if path.startswith("https://") else f"repos/{self.repository}/{path}"
        command = ["gh", "api", endpoint, "--method", method]
        if paginate:
            command += ["--paginate", "--slurp"]
        if file is not None:
            command += ["--input", str(file), "-H", "Content-Type: application/octet-stream"]
        elif payload is not None:
            command += ["--input", "-"]
        result = subprocess.run(command, input=json.dumps(payload) if payload is not None else None,
                                capture_output=True, text=True, check=True)
        return json.loads(result.stdout) if result.stdout.strip() else None

    def releases(self):
        return [item for page in self.request("releases?per_page=100", paginate=True) for item in page]

    def assets(self, release_id):
        return [item for page in self.request(f"releases/{release_id}/assets?per_page=100", paginate=True)
                for item in page]

    def create(self, payload):
        return self.request("releases", method="POST", payload=payload)

    def update(self, release_id, payload):
        return self.request(f"releases/{release_id}", method="PATCH", payload=payload)

    def delete_asset(self, asset_id):
        self.request(f"releases/assets/{asset_id}", method="DELETE")

    def download(self, asset, path):
        with path.open("wb") as output:
            subprocess.run(["gh", "api", f"repos/{self.repository}/releases/assets/{asset['id']}",
                            "-H", "Accept: application/octet-stream"], stdout=output, check=True)

    def upload(self, release_id, path, label):
        endpoint = (f"https://uploads.github.com/repos/{self.repository}/releases/{release_id}/assets"
                    f"?name={quote(path.name, safe='')}&label={quote(label or '', safe='')}")
        return self.request(endpoint, method="POST", file=path)


def marker(repository):
    return f"<!-- ninebot-upstream-mirror:{repository} "


def release_body(repository, release, assets):
    metadata = {key: release.get(key) for key in ("tag_name", "name", "body", "prerelease", "updated_at")}
    metadata["assets"] = sorted(
        [{key: asset.get(key) for key in ("id", "name", "size", "digest", "updated_at", "label")}
         for asset in assets], key=lambda asset: asset["name"])
    fingerprint = hashlib.sha256(json.dumps(metadata, sort_keys=True).encode()).hexdigest()
    return (f"Upstream mirror of [{repository} {release['tag_name']}]({release['html_url']}).\n\n"
            "These are upstream Android/firmware assets. iOS builds use the `ios-v*` releases.\n\n"
            f"---\n\n{release.get('body') or ''}\n\n{marker(repository)}{fingerprint} -->")


def asset_matches(source, destination, *, same_revision=False):
    if destination is None or destination["size"] != source["size"]:
        return False
    digest = source.get("digest")
    return digest == destination.get("digest") if digest else same_revision


def verify_download(asset, path):
    if path.stat().st_size != asset["size"]:
        raise ValueError(f"Size mismatch for {asset['name']}")
    with path.open("rb") as data:
        digest = "sha256:" + hashlib.file_digest(data, "sha256").hexdigest()
    if asset.get("digest") and asset["digest"] != digest:
        raise ValueError(f"SHA-256 mismatch for {asset['name']}")
    return {**asset, "digest": digest}


def sync_release(upstream, target, release, existing=None, *, commit="main", dry_run=False):
    if release["draft"]:
        return "Skipped draft"
    tag = "upstream-" + release["tag_name"]
    assets = upstream.assets(release["id"])
    for asset in assets:
        name = asset["name"]
        if not name or name in (".", "..") or "/" in name or "\\" in name or "\0" in name:
            raise ValueError(f"Unsafe upstream asset name: {name!r}")
    if len({asset["name"] for asset in assets}) != len(assets):
        raise ValueError(f"Duplicate asset names in {tag}")
    body = release_body(upstream.repository, release, assets)
    payload = {"name": f"Upstream · {release.get('name') or release['tag_name']}",
               "body": body, "prerelease": release["prerelease"], "make_latest": "false"}
    if existing and marker(upstream.repository) not in (existing.get("body") or ""):
        raise ValueError(f"Refusing to overwrite an unrelated release: {tag}")
    current = {asset["name"]: asset for asset in target.assets(existing["id"])} if existing else {}
    same_revision = existing is not None and existing.get("body") == body
    if (existing and not existing["draft"] and same_revision
            and existing["name"] == payload["name"] and existing["prerelease"] == payload["prerelease"]
            and set(current) == {asset["name"] for asset in assets}
            and all(asset_matches(asset, current.get(asset["name"]), same_revision=True) for asset in assets)):
        return f"Unchanged {tag}"
    if dry_run:
        return f"Would sync {tag}: {len(assets)} assets"
    if existing is None:
        existing = target.create({**payload, "tag_name": tag, "target_commitish": commit, "draft": True})
    verified = []
    with tempfile.TemporaryDirectory(prefix="ninebot-upstream-") as directory:
        for asset in assets:
            previous = current.get(asset["name"])
            if asset_matches(asset, previous, same_revision=same_revision):
                verified.append(asset)
                continue
            path = Path(directory) / asset["name"]
            upstream.download(asset, path)
            verified.append(verify_download(asset, path))
            if previous:
                target.delete_asset(previous["id"])
            target.upload(existing["id"], path, asset.get("label"))
        for name in set(current) - {asset["name"] for asset in assets}:
            target.delete_asset(current[name]["id"])
    uploaded = {asset["name"]: asset for asset in target.assets(existing["id"])}
    if (set(uploaded) != {asset["name"] for asset in verified}
            or not all(asset_matches(asset, uploaded.get(asset["name"]), same_revision=True) for asset in verified)):
        raise ValueError(f"Uploaded assets failed verification for {tag}")
    target.update(existing["id"], {**payload, "draft": False})
    return f"Synced {tag}: {len(assets)} assets"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    upstream = GitHub(os.environ.get("UPSTREAM_REPOSITORY", "EVWD1337/NinebotDebug"))
    target = GitHub(os.environ.get("TARGET_REPOSITORY", os.environ.get("GITHUB_REPOSITORY", "")))
    if upstream.repository.lower() == target.repository.lower():
        raise ValueError("Source and target repositories must differ")
    tag = os.environ.get("UPSTREAM_TAG", "").strip()
    releases = [release for release in upstream.releases()
                if not release["draft"] and (not tag or release["tag_name"] == tag)]
    if tag and not releases:
        raise ValueError(f"No published upstream release found for {tag}")
    existing = {release["tag_name"]: release for release in target.releases()}
    results = []
    for release in reversed(releases):
        result = sync_release(upstream, target, release, existing.get("upstream-" + release["tag_name"]),
                              commit=os.environ.get("TARGET_COMMIT", "main"), dry_run=args.dry_run)
        print(result, flush=True)
        results.append(result)
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a", encoding="utf-8") as output:
            output.write("## Upstream Release sync\n\n" + "\n".join(f"- {result}" for result in results) + "\n")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print(f"Release sync failed: {error}", file=sys.stderr)
        if isinstance(error, subprocess.CalledProcessError) and error.stderr:
            print(error.stderr, file=sys.stderr)
        sys.exit(1)
