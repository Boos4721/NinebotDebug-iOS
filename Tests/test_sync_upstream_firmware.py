import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "Scripts" / "sync-upstream-firmware.py"
SPEC = importlib.util.spec_from_file_location("sync_upstream_firmware", SCRIPT)
sync = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sync)


class UpstreamFirmwareSyncTests(unittest.TestCase):
    def test_mapping_is_explicit(self):
        config = sync.load_config()
        self.assertEqual(config["repository"], "EVWD1337/NinebotDebug")
        self.assertEqual(config["directory"], "app/src/main/assets")

    def test_manifest_entry_uses_safe_local_path(self):
        asset = sync.load_config()["assets"][0]
        entry = sync.manifest_entry(asset)
        self.assertEqual(entry["path"], f"FirmwareAssets/{asset['fileName']}")
        self.assertNotIn("upstreamPath", entry)

    def test_replace_manifest_entries_is_idempotent(self):
        asset = sync.load_config()["assets"][0]
        manifest = {"firmware": [sync.manifest_entry(asset)]}
        self.assertFalse(sync.replace_manifest_entries(manifest, [asset]))
        self.assertEqual(len(manifest["firmware"]), 1)

    def test_replace_manifest_entries_adds_missing_entry(self):
        assets = sync.load_config()["assets"]
        manifest = {"firmware": []}
        self.assertTrue(sync.replace_manifest_entries(manifest, assets))
        self.assertEqual(
            {entry["fileName"] for entry in manifest["firmware"]},
            {asset["fileName"] for asset in assets},
        )

    def test_manifest_must_fit_the_app(self):
        for manifest in ({"firmware": [{}] * 513}, {"firmware": [], "note": "a" * 1048576}):
            with self.assertRaises(ValueError):
                sync.manifest_bytes(manifest)


class MainlineSyncTests(unittest.TestCase):
    commit = "a" * 40

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.directory = self.root / "FirmwareAssets"
        self.manifest = self.root / "package_firmware.json"
        self.config = self.root / "config.json"
        self.data = {"first.bin": b"new", "second.bin": b"second"}
        self.assets = [{"fileName": name, "displayName": name, "profiles": ["MZMIX2024"],
                        "kind": "dis", "encrypted": False, "size": len(data),
                        "sha256": hashlib.sha256(data).hexdigest()} for name, data in self.data.items()]
        self.write_config(self.assets)
        self.original = {"firmware": [], "revision": "old", "appUpdate": {"iosVersionCode": 84}}
        self.manifest.write_text(json.dumps(self.original))
        self.listing = [{"type": "file", "name": name,
                         "sha": hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()}
                        for name, data in self.data.items()]
        self.api = self.enterContext(patch.object(sync, "api_json", side_effect=self.api_response))
        self.download = self.enterContext(patch.object(sync, "download_raw", side_effect=self.download_response))

    def write_config(self, assets):
        self.config.write_text(json.dumps({"repository": "owner/repo", "directory": "assets", "assets": assets}))

    def api_response(self, repository, endpoint):
        if endpoint == "commits/main":
            return {"sha": self.commit}
        self.assertEqual(endpoint, f"contents/assets?ref={self.commit}")
        return self.listing

    def download_response(self, repository, path, ref):
        self.assertEqual(ref, self.commit)
        return self.data[Path(path).name]

    def synchronize(self, **kwargs):
        return sync.sync(root=self.root, config_path=self.config, repository="owner/repo", **kwargs)

    def test_first_sync_pins_commit_and_repeat_needs_no_download(self):
        self.assertEqual(len(self.synchronize(dry_run=True)), 3)
        self.assertFalse(self.directory.exists())
        self.assertEqual(json.loads(self.manifest.read_text()), self.original)
        self.assertCountEqual(self.synchronize(), ["FirmwareAssets/first.bin", "FirmwareAssets/second.bin",
                                                   "package_firmware.json"])
        manifest = json.loads(self.manifest.read_text())
        self.assertEqual(manifest["revision"], f"upstream-main-{self.commit[:12]}")
        self.assertEqual(manifest["appUpdate"], self.original["appUpdate"])
        self.assertEqual(manifest["firmware"], [sync.manifest_entry(asset) for asset in self.assets])
        for name, data in self.data.items():
            self.assertEqual((self.directory / name).read_bytes(), data)
        self.download.reset_mock()
        self.assertEqual(self.synchronize(), [])
        self.download.assert_not_called()

    def test_unreviewed_bin_is_rejected_even_if_it_exists_locally(self):
        self.directory.mkdir()
        (self.directory / "second.bin").write_bytes(self.data["second.bin"])
        self.write_config(self.assets[:1])
        with self.assertRaisesRegex(RuntimeError, "second.bin"):
            self.synchronize()
        self.download.assert_not_called()

    def test_rejected_download_leaves_no_partial_changes(self):
        for data in (b"broken", b"bad-size"):
            with self.subTest(data=data):
                self.data["second.bin"] = data
                with self.assertRaisesRegex(ValueError, "mismatch for second.bin"):
                    self.synchronize()
                self.assertFalse((self.directory / "first.bin").exists())
                self.assertEqual(json.loads(self.manifest.read_text()), self.original)

    def test_detects_changes_to_older_assets_and_preserves_local_extras(self):
        self.synchronize()
        self.write_config(self.assets[:1])
        (self.directory / "extra.bin").write_bytes(b"local")
        self.listing[1]["sha"] = "b" * 40
        self.data["second.bin"] = b"change"
        with self.assertRaisesRegex(ValueError, "mismatch for second.bin"):
            self.synchronize()
        self.assertEqual((self.directory / "second.bin").read_bytes(), b"second")
        self.assertEqual((self.directory / "extra.bin").read_bytes(), b"local")

    def test_missing_reviewed_asset_fails_before_writing(self):
        self.listing.pop()
        with self.assertRaisesRegex(RuntimeError, "missing.*second.bin"):
            self.synchronize()
        self.download.assert_not_called()

    def test_invalid_profile_and_encryption_metadata_are_rejected(self):
        for field, value in [("profiles", "model"), ("profiles", [""]), ("encrypted", "false"),
                             ("size", True), ("displayName", " "), ("fileName", "../other.bin")]:
            with self.subTest(field=field):
                self.write_config([{**self.assets[0], field: value}])
                with self.assertRaises(ValueError):
                    self.synchronize()
        self.api.assert_not_called()


if __name__ == "__main__":
    unittest.main()
