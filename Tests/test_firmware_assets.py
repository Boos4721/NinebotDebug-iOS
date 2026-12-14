import hashlib
import json
from pathlib import Path
from pathlib import PurePosixPath
import unittest


ROOT = Path(__file__).resolve().parents[1]


class FirmwareAssetsTests(unittest.TestCase):
    def test_manifest_entries_match_firmware_assets(self):
        manifest = json.loads((ROOT / 'package_firmware.json').read_text())
        entries = manifest['firmware']
        names = [entry['fileName'] for entry in entries]
        self.assertEqual(manifest['schemaVersion'], 1)
        self.assertEqual(len(set(names)), len(names))
        self.assertEqual(set(names), {path.name for path in (ROOT / 'FirmwareAssets').glob('*.bin')})
        self.assertIn('DIS_v601_v4_Lighting_BLE_v13_SingleColorFix_blueEncrypt.bin', names)
        self.assertIn('MMAX110_MK2_stock.bin', names)
        for entry in entries:
            with self.subTest(name=entry['fileName']):
                path = PurePosixPath(entry['path'])
                self.assertEqual(path.parts[0], 'FirmwareAssets')
                self.assertEqual(path.name, entry['fileName'])
                self.assertNotIn('..', path.parts)
                self.assertRegex(entry['sha256'], r'^[0-9a-f]{64}$')
                data = (ROOT / path.as_posix()).read_bytes()
                self.assertEqual(len(data), entry['size'])
                self.assertEqual(hashlib.sha256(data).hexdigest(), entry['sha256'])


if __name__ == '__main__':
    unittest.main()
