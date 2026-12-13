import hashlib
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[1]


class FirmwareAssetsTests(unittest.TestCase):
    def test_release_binaries_match_the_app_catalog(self):
        source = (ROOT / 'Sources/NinebotPortCore.swift').read_text()
        entries = re.findall(r'item\("([^"]+\.bin)", "([0-9a-f]{64})", (\d+),', source)
        names = [name for name, _, _ in entries]
        self.assertEqual(len(names), 39)
        self.assertEqual(len(set(names)), len(names))
        self.assertEqual(set(names), {path.name for path in (ROOT / 'FirmwareAssets').glob('*.bin')})
        for name, expected_hash, expected_size in entries:
            with self.subTest(name=name):
                data = (ROOT / 'FirmwareAssets' / name).read_bytes()
                self.assertEqual(len(data), int(expected_size))
                self.assertEqual(hashlib.sha256(data).hexdigest(), expected_hash)


if __name__ == '__main__':
    unittest.main()
