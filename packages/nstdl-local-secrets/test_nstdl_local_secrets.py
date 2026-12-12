import base64
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import nstdl_local_secrets as local_secrets


class LocalSecretsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.secret_dir = self.root / "secrets"
        self.manifest = self.root / "manifest.json"
        self.systemctl_log = self.root / "systemctl.log"
        self.systemctl = self.root / "systemctl"
        self.systemctl.write_text(
            f"#!/bin/sh\nprintf '%s\\n' \"$*\" >> {self.systemctl_log}\n"
        )
        self.systemctl.chmod(0o755)
        self.write_manifest(
            {
                "rpc": {
                    "format": "hex",
                    "bytes": 32,
                    "length": None,
                    "owner": "root",
                    "group": "root",
                    "mode": "0400",
                    "rotate": False,
                    "restartServices": [],
                },
                "token": {
                    "format": "base64url",
                    "bytes": 24,
                    "length": None,
                    "owner": "root",
                    "group": "root",
                    "mode": "0400",
                    "rotate": True,
                    "restartServices": ["garage.service", "garage-setup.service"],
                },
                "mailer": {
                    "format": "alphanumeric",
                    "bytes": None,
                    "length": 24,
                    "owner": "root",
                    "group": "root",
                    "mode": "0440",
                    "rotate": True,
                    "restartServices": [],
                },
            }
        )

    def tearDown(self):
        self.tmp.cleanup()

    def write_manifest(self, items: dict):
        self.manifest.write_text(
            json.dumps({"directory": str(self.secret_dir), "items": items})
        )

    def run_cli(self, *args: str, input_text: str | None = None):
        env = {
            **os.environ,
            "NSTDL_LOCAL_SECRETS_MANIFEST": str(self.manifest),
            "NSTDL_SYSTEMCTL": str(self.systemctl),
        }
        return subprocess.run(
            [sys.executable, str(Path(local_secrets.__file__)), *args],
            env=env,
            input=input_text,
            capture_output=True,
            text=True,
        )

    def test_sync_creates_missing_secrets_and_never_overwrites_existing(self):
        missing = self.run_cli("status", "--check")
        self.assertEqual(missing.returncode, 3)
        self.assertRegex(missing.stdout, r"rpc\s+missing: restart nstdl-local-secrets\.service")

        first = self.run_cli("sync")
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(stat.S_IMODE(self.secret_dir.stat().st_mode), 0o711)

        rpc = (self.secret_dir / "rpc").read_text()
        token = (self.secret_dir / "token").read_text()
        mailer = (self.secret_dir / "mailer").read_text()

        self.assertRegex(rpc, r"^[0-9a-f]{64}$")
        self.assertEqual(len(base64.urlsafe_b64decode(token)), 24)
        self.assertRegex(mailer, r"^[A-Za-z0-9]{24}$")
        self.assertEqual(stat.S_IMODE((self.secret_dir / "rpc").stat().st_mode), 0o400)
        self.assertEqual(stat.S_IMODE((self.secret_dir / "mailer").stat().st_mode), 0o440)

        ok = self.run_cli("status", "--check")
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
        self.assertNotIn(rpc, ok.stdout)
        self.assertNotIn(token, ok.stdout)

        # Changing mode converges permissions without replacing the secret value.
        (self.secret_dir / "rpc").chmod(0o644)
        second = self.run_cli("sync")
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual((self.secret_dir / "rpc").read_text(), rpc)
        self.assertEqual(stat.S_IMODE((self.secret_dir / "rpc").stat().st_mode), 0o400)

    def test_rotate_checks_flag_replaces_atomically_and_restarts_services(self):
        self.assertEqual(self.run_cli("sync").returncode, 0)
        before_rpc = (self.secret_dir / "rpc").read_text()
        before_token = (self.secret_dir / "token").read_text()

        blocked = self.run_cli("rotate", "--yes", "rpc")
        self.assertEqual(blocked.returncode, 1)
        self.assertIn("does not allow rotation", blocked.stderr)
        self.assertEqual((self.secret_dir / "rpc").read_text(), before_rpc)

        no_tty = self.run_cli("rotate", "token")
        self.assertEqual(no_tty.returncode, 1)
        self.assertIn("without a terminal", no_tty.stderr)
        self.assertEqual((self.secret_dir / "token").read_text(), before_token)

        rotated = self.run_cli("rotate", "--yes", "token")
        self.assertEqual(rotated.returncode, 0, rotated.stderr)
        after_token = (self.secret_dir / "token").read_text()
        self.assertNotEqual(after_token, before_token)
        self.assertEqual(len(base64.urlsafe_b64decode(after_token)), 24)
        self.assertEqual(
            self.systemctl_log.read_text().strip(),
            "try-restart -- garage.service garage-setup.service",
        )

    def test_status_detects_format_drift_and_orphans_without_deleting(self):
        self.assertEqual(self.run_cli("sync").returncode, 0)
        old_token = (self.secret_dir / "token").read_text()
        (self.secret_dir / "leftover").write_text("stale")

        manifest = json.loads(self.manifest.read_text())
        manifest["items"]["token"]["bytes"] = 32
        self.manifest.write_text(json.dumps(manifest))

        # sync must not silently overwrite an existing secret when format changes.
        self.assertEqual(self.run_cli("sync").returncode, 0)
        self.assertEqual((self.secret_dir / "token").read_text(), old_token)
        self.assertTrue((self.secret_dir / "leftover").exists())

        status = self.run_cli("status", "--check")
        self.assertEqual(status.returncode, 3)
        self.assertRegex(status.stdout, r"token\s+out of sync: run rotate")
        self.assertRegex(status.stdout, r"leftover\s+orphan")
        self.assertNotIn("stale", status.stdout)

    def test_permission_denied_fails_cleanly_without_false_drift(self):
        self.assertEqual(self.run_cli("sync").returncode, 0)
        rpc_path = self.secret_dir / "rpc"
        try:
            rpc_path.chmod(0o000)
            unreadable = self.run_cli("status", "--check")
            self.assertEqual(unreadable.returncode, 1)
            self.assertEqual(unreadable.stdout, "")
            self.assertIn("permission denied", unreadable.stderr)
            self.assertNotIn("Traceback", unreadable.stderr)
        finally:
            rpc_path.chmod(0o400)

        try:
            self.secret_dir.chmod(0o111)
            unlistable = self.run_cli("status")
            self.assertEqual(unlistable.returncode, 1)
            self.assertEqual(unlistable.stdout, "")
            self.assertIn("permission denied", unlistable.stderr)
            self.assertNotIn("Traceback", unlistable.stderr)

            unwritable = self.run_cli("rotate", "--yes", "token")
            self.assertEqual(unwritable.returncode, 1)
            self.assertIn("permission denied", unwritable.stderr)
            self.assertNotIn("Traceback", unwritable.stderr)
        finally:
            self.secret_dir.chmod(0o711)

    def test_status_detects_permission_and_directory_drift(self):
        self.assertEqual(self.run_cli("sync").returncode, 0)
        rpc_path = self.secret_dir / "rpc"
        original = rpc_path.read_text()

        rpc_path.chmod(0o644)
        drifted = self.run_cli("status", "--check")
        self.assertEqual(drifted.returncode, 3)
        self.assertRegex(drifted.stdout, r"rpc\s+permissions out of sync: restart nstdl-local-secrets\.service")

        self.assertEqual(self.run_cli("sync").returncode, 0)
        self.assertEqual(rpc_path.read_text(), original)
        self.assertEqual(self.run_cli("status", "--check").returncode, 0)

        self.secret_dir.chmod(0o755)
        dir_drifted = self.run_cli("status", "--check")
        self.assertEqual(dir_drifted.returncode, 3)
        self.assertIn("permissions out of sync", dir_drifted.stderr)

        self.assertEqual(self.run_cli("sync").returncode, 0)
        self.assertEqual(self.run_cli("status", "--check").returncode, 0)

    def test_non_regular_files_and_symlink_dir_are_refused(self):
        self.assertEqual(self.run_cli("sync").returncode, 0)
        token_path = self.secret_dir / "token"
        token_path.unlink()
        token_path.symlink_to(self.secret_dir / "rpc")

        bad_status = self.run_cli("status", "--check")
        self.assertEqual(bad_status.returncode, 3)
        self.assertRegex(bad_status.stdout, r"token\s+not a regular file")

        bad_sync = self.run_cli("sync")
        self.assertEqual(bad_sync.returncode, 1)
        self.assertIn("not a regular file", bad_sync.stderr)

        bad_rotate = self.run_cli("rotate", "--yes", "token")
        self.assertEqual(bad_rotate.returncode, 1)
        self.assertIn("not a regular file", bad_rotate.stderr)

        real_dir = self.root / "real"
        real_dir.mkdir()
        link_dir = self.root / "link-secrets"
        link_dir.symlink_to(real_dir)
        manifest = json.loads(self.manifest.read_text())
        manifest["directory"] = str(link_dir)
        self.manifest.write_text(json.dumps(manifest))

        bad_dir = self.run_cli("sync")
        self.assertEqual(bad_dir.returncode, 1)
        self.assertIn("not a directory", bad_dir.stderr)


if __name__ == "__main__":
    unittest.main()
