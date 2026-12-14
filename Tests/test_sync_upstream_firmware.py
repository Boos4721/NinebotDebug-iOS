import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "Scripts" / "sync-upstream-firmware.py"
SPEC = importlib.util.spec_from_file_location("sync_upstream_firmware", SCRIPT)
sync = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sync)


class UpstreamFirmwareSyncTests(unittest.TestCase):
    def test_mapping_is_explicit_and_matches_checked_in_assets(self):
        config = sync.load_config()
        self.assertEqual(config["repository"], "EVWD1337/NinebotDebug")
        names = {asset["fileName"] for asset in config["assets"]}
        self.assertEqual(names, {
            "DIS_v601_v4_Lighting_BLE_v13_SingleColorFix_blueEncrypt.bin",
            "MMAX110_MK2_stock.bin",
        })
        for asset in config["assets"]:
            payload = (ROOT / "FirmwareAssets" / asset["fileName"]).read_bytes()
            sync.verify_payload(asset, payload)

    def test_new_upstream_assets_are_reported_instead_of_guessed(self):
        self.assertEqual(
            sync.unknown_upstream_assets({"known.bin", "new.bin"}, {"known.bin"}),
            ["new.bin"],
        )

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

    def test_write_json_is_valid_and_atomic(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "manifest.json"
            sync.write_json(path, {"firmware": [], "revision": "test"})
            self.assertEqual(json.loads(path.read_text()), {"firmware": [], "revision": "test"})


if __name__ == "__main__":
    unittest.main()
