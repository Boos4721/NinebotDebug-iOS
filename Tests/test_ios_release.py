import json
from pathlib import Path
import plistlib
import unittest


ROOT = Path(__file__).resolve().parents[1]
RELEASES = 'https://github.com/Boos4721/NinebotDebug-iOS/releases'
IPA = 'NinebotDebug-iOS-unsigned.ipa'


class IOSReleaseTests(unittest.TestCase):
    def test_manifest_matches_app_version_and_asset(self):
        info = plistlib.loads((ROOT / 'Info.plist').read_bytes())
        update = json.loads((ROOT / 'package_firmware.json').read_text())['appUpdate']
        version = info['CFBundleShortVersionString']
        self.assertEqual(update['iosVersionName'], version)
        self.assertEqual(update['iosVersionCode'], int(info['CFBundleVersion']))
        self.assertTrue(update['iosReleaseNotes'].strip())
        self.assertEqual(update['iosDownloadURL'], f'{RELEASES}/download/ios-v{version}/{IPA}')

    def test_readme_points_to_latest_ipa_and_checksum(self):
        readme = (ROOT / 'README.md').read_text()
        url = f'{RELEASES}/latest/download/{IPA}'
        for link in (url, 'https://gh-proxy.com/' + url, url + '.sha256'):
            with self.subTest(link=link):
                self.assertIn(f']({link})', readme)
