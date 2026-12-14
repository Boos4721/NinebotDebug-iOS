#!/usr/bin/env python3
"""Synchronize reviewed BIN files from the NinebotDebug mainline.

The upstream Android project contains more firmware files than this iOS port
has model metadata for.  The mapping in ``upstream-firmware.json`` is therefore
an explicit review boundary: known files are downloaded and verified, while a
new upstream BIN stops the job with an actionable error instead of being
silently published with guessed metadata.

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
    if not SAFE_FILENAME.fullmatch(value):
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
        if not asset.get("profiles"):
            raise ValueError(f"Missing model profile for {name}")
        if not re.fullmatch(r"[0-9a-f]{64}", asset.get("sha256", "")):
            raise ValueError(f"Invalid SHA-256 for {name}")
        if int(asset.get("size", 0)) <= 0:
            raise ValueError(f"Invalid size for {name}")
    return config


def api_json(repository: str, endpoint: str) -> object:
    command = ["gh", "api", f"repos/{repository}/{endpoint}"]
    result = subprocess.run(command, capture_output=True, text=True, check=True)
    return json.loads(result.stdout)


def upstream_binary_names(repository: str, directory: str, ref: str) -> set[str]:
    endpoint = f"contents/{directory}?ref={quote(ref, safe='')}"
    listing = api_json(repository, endpoint)
    if not isinstance(listing, list):
        raise ValueError("Upstream assets endpoint did not return a directory listing")
    return {
        safe_filename(item["name"])
        for item in listing
        if item.get("type") == "file" and item.get("name", "").endswith(".bin")
    }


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
        "size": int(asset["size"]),
        "sha256": asset["sha256"],
        "encrypted": bool(asset["encrypted"]),
    }
    if asset.get("note"):
        entry["note"] = asset["note"]
    return entry


def replace_manifest_entries(manifest: dict, assets: list[dict]) -> bool:
    entries = manifest.get("firmware")
    if not isinstance(entries, list):
        raise ValueError("package_firmware.json has no firmware array")
    indexes = {entry.get("fileName"): index for index, entry in enumerate(entries)}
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


def write_json(path: Path, value: dict) -> None:
    temporary = tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent,
                                            prefix=f".{path.name}.", delete=False)
    try:
        with temporary:
            json.dump(value, temporary, ensure_ascii=False, indent=2)
            temporary.write("\n")
        os.replace(temporary.name, path)
    except Exception:
        try:
            os.unlink(temporary.name)
        except FileNotFoundError:
            pass
        raise


def unknown_upstream_assets(upstream_names: set[str], local_names: set[str]) -> list[str]:
    return sorted(upstream_names - local_names)


def sync(*, root: Path = ROOT, config_path: Path = DEFAULT_CONFIG, ref: str = "main",
         repository: str | None = None, dry_run: bool = False) -> list[str]:
    config = load_config(config_path)
    repository = repository_name(repository or os.environ.get("UPSTREAM_REPOSITORY", config["repository"]))
    directory = config["directory"]
    assets = config["assets"]
    upstream_names = upstream_binary_names(repository, directory, ref)
    local_names = {path.name for path in (root / "FirmwareAssets").glob("*.bin")}
    unknown = unknown_upstream_assets(upstream_names, local_names)
    if unknown:
        names = "\n".join(f"  - {name}" for name in unknown)
        raise RuntimeError(
            "Upstream has new BIN files that are not reviewed in "
            f"{config_path.name}; add model metadata and expected hashes first:\n{names}"
        )

    expected_names = {asset["fileName"] for asset in assets}
    missing = sorted(expected_names - upstream_names)
    if missing:
        raise RuntimeError("Mapped upstream BIN files are missing at ref " f"{ref!r}: {', '.join(missing)}")

    target_directory = root / "FirmwareAssets"
    target_directory.mkdir(parents=True, exist_ok=True)
    changed: list[str] = []
    for asset in assets:
        payload = download_raw(repository, f"{directory}/{asset['fileName']}", ref)
        verify_payload(asset, payload)
        target = target_directory / asset["fileName"]
        if not target.exists() or target.read_bytes() != payload:
            if dry_run:
                changed.append(f"would update {target.relative_to(root)}")
            else:
                temporary = tempfile.NamedTemporaryFile("wb", dir=target_directory,
                                                        prefix=f".{target.name}.", delete=False)
                try:
                    with temporary:
                        temporary.write(payload)
                    os.replace(temporary.name, target)
                except Exception:
                    try:
                        os.unlink(temporary.name)
                    except FileNotFoundError:
                        pass
                    raise
                changed.append(str(target.relative_to(root)))

    manifest_path = root / "package_firmware.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    manifest_changed = replace_manifest_entries(manifest, assets)
    if manifest_changed:
        if not dry_run:
            commit = upstream_commit(repository, ref)
            manifest["revision"] = f"upstream-{ref}-{commit[:12]}"[:80]
            write_json(manifest_path, manifest)
        changed.append(str(manifest_path.relative_to(root)) if not dry_run else "would update package_firmware.json")

    if not changed:
        print(f"Upstream firmware is current at {repository}@{ref}.")
    else:
        print(f"Synchronized {len(assets)} reviewed upstream firmware entries from {repository}@{ref}.")
        for item in changed:
            print(f"- {item}")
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
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as error:
        print(f"sync-upstream-firmware: {error}", file=os.sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
