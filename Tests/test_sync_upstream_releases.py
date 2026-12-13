import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch


SCRIPT = Path(__file__).resolve().parents[1] / "Scripts" / "sync-upstream-releases.py"
SPEC = importlib.util.spec_from_file_location("sync_upstream_releases", SCRIPT)
sync = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sync)


class ReleaseSyncTests(unittest.TestCase):
    def setUp(self):
        self.data = b"upstream fixture"
        self.asset = {"id": 20, "name": "fixture.bin", "size": len(self.data), "label": "Firmware",
                      "digest": "sha256:" + hashlib.sha256(self.data).hexdigest(), "updated_at": "2026-12-13"}
        self.release = {"id": 1, "tag_name": "v2.8.5", "name": "NinebotDebug 2.8.5",
                        "body": "Original notes", "html_url": "https://github.com/owner/upstream/releases/tag/v2.8.5",
                        "draft": False, "prerelease": False}
        self.upstream = Mock(spec=sync.GitHub, repository="owner/upstream")
        self.target = Mock(spec=sync.GitHub, repository="owner/ios")
        self.upstream.assets.return_value = [self.asset]
        self.upstream.download.side_effect = lambda asset, path: path.write_bytes(self.data)
        self.target.create.return_value = {"id": 30}
        self.target.assets.return_value = [self.asset]
        self.existing = {"id": 30, "name": "Upstream · NinebotDebug 2.8.5", "draft": False, "prerelease": False,
                         "body": sync.release_body(self.upstream.repository, self.release, [self.asset])}

    def test_new_release_is_draft_until_all_verified_assets_are_uploaded(self):
        result = sync.sync_release(self.upstream, self.target, self.release, commit="abc123")
        self.assertEqual(result, "Synced upstream-v2.8.5: 1 assets")
        created = self.target.create.call_args.args[0]
        self.assertEqual(created["tag_name"], "upstream-v2.8.5")
        self.assertEqual(created["target_commitish"], "abc123")
        self.assertTrue(created["draft"])
        self.assertEqual(created["make_latest"], "false")
        self.assertIn("Original notes", created["body"])
        self.assertIn("ios-v*", created["body"])
        self.target.upload.assert_called_once()
        self.assertEqual(self.target.upload.call_args.args[2], "Firmware")
        self.assertFalse(self.target.update.call_args.args[1]["draft"])
        self.assertEqual(self.target.update.call_args.args[1]["make_latest"], "false")

    def test_identical_release_skips_downloads_and_writes(self):
        result = sync.sync_release(self.upstream, self.target, self.release, self.existing)
        self.assertEqual(result, "Unchanged upstream-v2.8.5")
        self.upstream.download.assert_not_called()
        self.target.create.assert_not_called()
        self.target.update.assert_not_called()

    def test_dry_run_never_modifies_releases(self):
        self.assertIn("Would sync", sync.sync_release(self.upstream, self.target, self.release, dry_run=True))
        self.upstream.download.assert_not_called()
        self.target.create.assert_not_called()
        self.target.upload.assert_not_called()
        self.target.update.assert_not_called()

    def test_upstream_draft_is_skipped(self):
        self.release["draft"] = True
        self.assertEqual(sync.sync_release(self.upstream, self.target, self.release), "Skipped draft")
        self.upstream.assets.assert_not_called()
        self.target.create.assert_not_called()

    def test_prerelease_flag_is_preserved(self):
        self.release["prerelease"] = True
        sync.sync_release(self.upstream, self.target, self.release)
        self.assertTrue(self.target.create.call_args.args[0]["prerelease"])
        self.assertTrue(self.target.update.call_args.args[1]["prerelease"])

    def test_unrelated_release_cannot_be_overwritten(self):
        self.existing["body"] = "Manually published release"
        with self.assertRaisesRegex(ValueError, "unrelated release"):
            sync.sync_release(self.upstream, self.target, self.release, self.existing)
        self.target.delete_asset.assert_not_called()
        self.target.update.assert_not_called()

    def test_changed_asset_replaces_old_bytes_and_removes_obsolete_asset(self):
        changed = {**self.asset, "id": 200, "digest": "sha256:old"}
        obsolete = {**self.asset, "id": 201, "name": "obsolete.bin"}
        self.target.assets.side_effect = [[changed, obsolete], [self.asset]]
        sync.sync_release(self.upstream, self.target, self.release, self.existing)
        self.upstream.download.assert_called_once()
        self.assertEqual([call.args[0] for call in self.target.delete_asset.call_args_list], [200, 201])
        self.target.upload.assert_called_once()

    def test_metadata_only_change_reuses_verified_assets(self):
        self.release["body"] = "Updated release notes"
        sync.sync_release(self.upstream, self.target, self.release, self.existing)
        self.upstream.download.assert_not_called()
        self.assertIn("Updated release notes", self.target.update.call_args.args[1]["body"])

    def test_incomplete_draft_resumes_and_publishes(self):
        self.existing["draft"] = True
        self.target.assets.side_effect = [[], [self.asset]]
        sync.sync_release(self.upstream, self.target, self.release, self.existing)
        self.target.create.assert_not_called()
        self.target.upload.assert_called_once()
        self.assertFalse(self.target.update.call_args.args[1]["draft"])

    def test_corrupt_download_is_never_uploaded_or_published(self):
        for data, message in [(b"short", "Size mismatch"), (b"x" * len(self.data), "SHA-256 mismatch")]:
            with self.subTest(message=message):
                self.upstream.download.side_effect = lambda asset, path: path.write_bytes(data)
                with self.assertRaisesRegex(ValueError, message):
                    sync.sync_release(self.upstream, self.target, self.release)
                self.target.upload.assert_not_called()
                self.target.update.assert_not_called()

    def test_failed_upload_does_not_publish(self):
        self.target.upload.side_effect = subprocess.CalledProcessError(1, ["gh", "api"])
        with self.assertRaises(subprocess.CalledProcessError):
            sync.sync_release(self.upstream, self.target, self.release)
        self.target.update.assert_not_called()

    def test_missing_or_corrupt_uploaded_assets_do_not_publish(self):
        for assets in [[], [{**self.asset, "size": 0}], [{**self.asset, "digest": "sha256:bad"}]]:
            with self.subTest(assets=assets):
                self.target.assets.return_value = assets
                with self.assertRaisesRegex(ValueError, "failed verification"):
                    sync.sync_release(self.upstream, self.target, self.release)
                self.target.update.assert_not_called()

    def test_invalid_and_duplicate_asset_names_are_rejected(self):
        for name in ["", ".", "..", "../secret", "a/b.bin", "a\\b.bin", "a\0.bin"]:
            with self.subTest(name=name):
                self.upstream.assets.return_value = [{**self.asset, "name": name}]
                with self.assertRaisesRegex(ValueError, "Unsafe"):
                    sync.sync_release(self.upstream, self.target, self.release)
        self.upstream.assets.return_value = [self.asset, self.asset]
        with self.assertRaisesRegex(ValueError, "Duplicate"):
            sync.sync_release(self.upstream, self.target, self.release)
        self.target.create.assert_not_called()

    def test_assets_without_github_digest_are_still_hashed(self):
        self.upstream.assets.return_value = [{**self.asset, "digest": None}]
        sync.sync_release(self.upstream, self.target, self.release)
        self.upstream.download.assert_called_once()
        self.target.update.assert_called_once()

    def test_empty_release_can_be_mirrored(self):
        self.upstream.assets.return_value = []
        self.target.assets.return_value = []
        sync.sync_release(self.upstream, self.target, self.release)
        self.upstream.download.assert_not_called()
        self.target.update.assert_called_once()


class GitHubClientTests(unittest.TestCase):
    @patch.object(sync.subprocess, "run")
    def test_api_pagination_and_json_payload(self, run):
        run.return_value = subprocess.CompletedProcess([], 0, stdout='[[{"id": 1}], [{"id": 2}]]')
        client = sync.GitHub("owner/repo")
        self.assertEqual(client.releases(), [{"id": 1}, {"id": 2}])
        self.assertIn("--paginate", run.call_args.args[0])
        self.assertEqual(client.assets(1), [{"id": 1}, {"id": 2}])
        run.return_value.stdout = '{"id": 3}'
        self.assertEqual(client.create({"draft": True}), {"id": 3})
        self.assertEqual(json.loads(run.call_args.kwargs["input"]), {"draft": True})
        client.update(3, {"draft": False})
        self.assertIn("PATCH", run.call_args.args[0])
        run.return_value.stdout = ""
        client.delete_asset(4)
        self.assertIn("DELETE", run.call_args.args[0])

    @patch.object(sync.subprocess, "run")
    def test_asset_download_and_upload_use_files_without_shell(self, run):
        client = sync.GitHub("owner/repo")
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "firmware theme.bin"
            client.download({"id": 42}, path)
            self.assertIn("repos/owner/repo/releases/assets/42", run.call_args.args[0])
            self.assertIn("Accept: application/octet-stream", run.call_args.args[0])
            self.assertNotIn("shell", run.call_args.kwargs)
            run.return_value = subprocess.CompletedProcess([], 0, stdout='{}')
            client.upload(1, path, "User theme")
            command = run.call_args.args[0]
            self.assertIn("name=firmware%20theme.bin&label=User%20theme", command[2])
            self.assertIn(str(path), command)
            self.assertIn("Content-Type: application/octet-stream", command)

    def test_repository_validation(self):
        for repository in ["", "../repo", "owner/repo/extra", "owner;echo/repo"]:
            with self.subTest(repository=repository), self.assertRaises(ValueError):
                sync.GitHub(repository)

    @patch.object(sync, "GitHub")
    @patch.object(sync.sys, "argv", [str(SCRIPT), "--dry-run"])
    @patch.dict(os.environ, {"TARGET_REPOSITORY": "owner/ios", "UPSTREAM_TAG": "v2.8.5"}, clear=True)
    def test_main_filters_tag_and_honors_dry_run(self, github):
        source, target = Mock(), Mock()
        source.repository = "owner/upstream"
        target.repository = "owner/ios"
        source.releases.return_value = [{"tag_name": "v2.8.5", "draft": False},
                                        {"tag_name": "v2.8.4", "draft": False}]
        target.releases.return_value = []
        github.side_effect = [source, target]
        with patch.object(sync, "sync_release", return_value="Would sync upstream-v2.8.5") as mirror:
            sync.main()
            mirror.assert_called_once_with(source, target, source.releases.return_value[0], None,
                                           commit="main", dry_run=True)


if __name__ == "__main__":
    unittest.main()
