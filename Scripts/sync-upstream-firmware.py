#!/usr/bin/env python3
"""Synchronize reviewed BIN files from the NinebotDebug mainline.

The iOS manifest pins existing files. ``upstream-firmware.json`` approves
additions and replacements. Resolve the branch once, then verify the entire
upstream directory before installing any changes.

The script uses ``gh api`` so the same code works locally and in GitHub Actions.
``GH_TOKEN`` is picked up by the GitHub CLI when the workflow runs.
"""

from __future__ import annotations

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


ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CONFIG = Path(__file__).with_name("upstream-firmware.json")
SAFE_FILENAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*\.bin$")


def repository_name(value: str) -> str:
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+", value):
        raise ValueError(f"Expected repository in OWNER/REPO format: {value!r}")
    return value


def safe_filename(value: str) -> str:
    if not isinstance(value, str) or len(value) > 200 or not SAFE_FILENAME.fullmatch(value):
        raise ValueError(f"Unsafe firmware filename: {value!r}")
    return value


def load_config(path: Path = DEFAULT_CONFIG) -> dict:
    config = json.loads(path.read_text(encoding="utf-8"))
    repository_name(config["repository"])
    directory = config.get("directory", "")
    if not directory or ".." in Path(directory).parts or directory.startswith("/"):
        raise ValueError(f"Unsafe upstream directory: {directory!r}")
    assets = config.get("assets")
    if not isinstance(assets, list) or not assets:
        raise ValueError("The upstream firmware mapping must contain at least one asset")
    names = set()
    for asset in assets:
        name = safe_filename(asset["fileName"])
        if name in names:
            raise ValueError(f"Duplicate firmware mapping: {name}")
        names.add(name)
        if asset.get("kind") not in ("dis", "tft"):
            raise ValueError(f"Invalid firmware kind for {name}")
        display_name = asset.get("displayName")
        if not isinstance(display_name, str) or not display_name.strip() or len(display_name) > 200:
            raise ValueError(f"Invalid display name for {name}")
        profiles = asset.get("profiles")
        if (not isinstance(profiles, list) or not 1 <= len(profiles) <= 64 or
                not all(isinstance(p, str) and p.strip() and len(p) <= 80 for p in profiles)):
            raise ValueError(f"Missing model profile for {name}")
        if not isinstance(asset.get("encrypted"), bool):
            raise ValueError(f"Invalid encryption flag for {name}")
        note = asset.get("note", "")
        if not isinstance(note, str) or len(note) > 2000:
            raise ValueError(f"Invalid note for {name}")
        if not re.fullmatch(r"[0-9a-f]{64}", asset.get("sha256", "")):
            raise ValueError(f"Invalid SHA-256 for {name}")
        if type(asset.get("size")) is not int or not 0 < asset["size"] <= 64 * 1024 * 1024:
            raise ValueError(f"Invalid size for {name}")
    return config


def api_json(repository: str, endpoint: str) -> object:
    command = ["gh", "api", f"repos/{repository}/{endpoint}"]
    result = subprocess.run(command, capture_output=True, text=True, check=True)
    return json.loads(result.stdout)


def upstream_blobs(repository: str, directory: str, ref: str) -> dict[str, str]:
    endpoint = f"contents/{directory}?ref={quote(ref, safe='')}"
    listing = api_json(repository, endpoint)
    if not isinstance(listing, list):
        raise ValueError("Upstream assets endpoint did not return a directory listing")
    blobs = {
        safe_filename(item["name"]): item["sha"]
        for item in listing
        if item.get("type") == "file" and item.get("name", "").lower().endswith(".bin")
    }
    if not blobs or not all(re.fullmatch(r"[0-9a-f]{40}", sha) for sha in blobs.values()):
        raise ValueError("Upstream did not return valid firmware blob IDs")
    return blobs


def blob_id(payload: bytes) -> str:
    # GitHub's contents API identifies Git blobs. The manifest SHA-256 remains mandatory.
    return hashlib.sha1(f"blob {len(payload)}\0".encode() + payload).hexdigest()


def upstream_commit(repository: str, ref: str) -> str:
    commit = api_json(repository, f"commits/{quote(ref, safe='')}")
    sha = commit.get("sha") if isinstance(commit, dict) else None
    if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError(f"Could not resolve upstream ref {ref!r} to a commit")
    return sha


def download_raw(repository: str, path: str, ref: str) -> bytes:
    endpoint = f"repos/{repository}/contents/{path}?ref={quote(ref, safe='')}"
    result = subprocess.run(
        ["gh", "api", endpoint, "-H", "Accept: application/vnd.github.raw"],
        stdout=subprocess.PIPE,
        check=True,
    )
    return result.stdout


def verify_payload(asset: dict, payload: bytes) -> None:
    name = asset["fileName"]
    expected_size = int(asset["size"])
    actual_sha = hashlib.sha256(payload).hexdigest()
    if len(payload) != expected_size:
        raise ValueError(f"Size mismatch for {name}: expected {expected_size}, got {len(payload)}")
    if actual_sha != asset["sha256"]:
        raise ValueError(f"SHA-256 mismatch for {name}: expected {asset['sha256']}, got {actual_sha}")


def manifest_entry(asset: dict) -> dict:
    entry = {
        "fileName": asset["fileName"],
        "displayName": asset["displayName"],
        "kind": asset["kind"],
        "profiles": asset["profiles"],
        "path": f"FirmwareAssets/{asset['fileName']}",
        "size": asset["size"],
        "sha256": asset["sha256"],
        "encrypted": asset["encrypted"],
    }
    if asset.get("note"):
        entry["note"] = asset["note"]
    return entry


def replace_manifest_entries(manifest: dict, assets: list[dict]) -> bool:
    entries = manifest.get("firmware")
    if not isinstance(entries, list):
        raise ValueError("package_firmware.json has no firmware array")
    indexes = {entry.get("fileName"): index for index, entry in enumerate(entries)}
    if len(indexes) != len(entries):
        raise ValueError("Duplicate firmware names in package_firmware.json")
    changed = False
    for asset in assets:
        replacement = manifest_entry(asset)
        index = indexes.get(asset["fileName"])
        if index is None:
            entries.append(replacement)
            indexes[asset["fileName"]] = len(entries) - 1
            changed = True
        elif entries[index] != replacement:
            entries[index] = replacement
            changed = True
    return changed


def manifest_bytes(manifest: dict) -> bytes:
    data = (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode()
    if len(data) > 1024 * 1024 or len(manifest["firmware"]) > 512:
        raise ValueError("Firmware manifest exceeds the iOS client's limits")
    return data


def sync(*, root: Path = ROOT, config_path: Path = DEFAULT_CONFIG, ref: str = "main",
         repository: str | None = None, dry_run: bool = False) -> list[str]:
    config = load_config(config_path)
    repository = repository_name(repository or os.environ.get("UPSTREAM_REPOSITORY", config["repository"]))
    directory = config["directory"]
    assets = config["assets"]
    manifest_path = root / "package_firmware.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    manifest_changed = replace_manifest_entries(manifest, assets)
    reviewed = {entry["fileName"]: entry for entry in manifest["firmware"]}
    commit = upstream_commit(repository, ref)
    blobs = upstream_blobs(repository, directory, commit)
    unknown = sorted(blobs.keys() - reviewed.keys())
    if unknown:
        names = "\n".join(f"  - {name}" for name in unknown)
        raise RuntimeError(
            "Upstream has new BIN files that are not reviewed in "
            f"{config_path.name}; add model metadata and expected hashes first:\n{names}"
        )

    expected_names = {asset["fileName"] for asset in assets}
    missing = sorted(expected_names - blobs.keys())
    if missing:
        raise RuntimeError("Mapped upstream BIN files are missing at ref " f"{ref!r}: {', '.join(missing)}")

    # Collect verified downloads first. A bad final download must not install the first one.
    changes: dict[Path, bytes] = {}
    for name, sha in sorted(blobs.items()):
        target = root / "FirmwareAssets" / name
        payload = target.read_bytes() if target.is_file() else None
        if payload is None or blob_id(payload) != sha:
            payload = download_raw(repository, f"{directory}/{name}", commit)
            changes[target] = payload
        verify_payload(reviewed[name], payload)
        if target in changes and blob_id(payload) != sha:
            raise ValueError(f"Upstream blob ID mismatch for {name}")

    if manifest_changed:
        manifest["revision"] = f"upstream-{ref[:52]}-{commit[:12]}"
        changes[manifest_path] = manifest_bytes(manifest)

    if changes and not dry_run:
        with tempfile.TemporaryDirectory(dir=root) as temporary:
            for target, data in changes.items():
                (Path(temporary) / target.name).write_bytes(data)
            for target in changes:  # Publish the manifest last.
                target.parent.mkdir(parents=True, exist_ok=True)
                os.replace(Path(temporary) / target.name, target)

    changed = [str(path.relative_to(root)) for path in changes]
    print(f"Verified {len(blobs)} BINs at {repository}@{commit}. {len(changed)} file changes.")
    for item in changed:
        print(f"- {'would update' if dry_run else 'updated'} {item}")
    return changed


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref", default="main", help="Upstream branch, tag, or commit (default: main)")
    parser.add_argument("--repository", help="Override the repository in the mapping file")
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    parser.add_argument("--dry-run", action="store_true", help="Verify and report without writing files")
    args = parser.parse_args()
    try:
        sync(ref=args.ref, repository=args.repository, config_path=args.config, dry_run=args.dry_run)
    except (KeyError, OSError, RuntimeError, TypeError, ValueError, subprocess.CalledProcessError) as error:
        print(f"sync-upstream-firmware: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
