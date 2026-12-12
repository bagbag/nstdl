"""Tests for nstdl secret, against real rage/mkpasswd/xkcdpass and a throwaway
identity in a temporary git repository. agenix is replaced by a stub that
records its arguments."""

import base64
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

# The tests import nstdl.py from the source tree; keep __pycache__ out of it.
sys.dont_write_bytecode = True

SCRIPT = Path(__file__).with_name("nstdl.py")
sys.path.insert(0, str(SCRIPT.parent))
import nstdl  # noqa: E402


class SecretCommandTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        (self.root / "flake.nix").write_text("{ }\n")

        identity = self.root / "identity.txt"
        subprocess.run(["rage-keygen", "-o", str(identity)], check=True, stderr=subprocess.DEVNULL)
        self.identity = str(identity)
        recipient = subprocess.run(
            ["rage-keygen", "-y", str(identity)], check=True, capture_output=True, text=True
        ).stdout.strip()

        self.agenix_log = self.root / "agenix.log"
        agenix = self.root / "agenix-stub"
        # Like agenix-rekey, fails while a host-granted secret has no file.
        agenix.write_text(
            f'#!/bin/sh\nfor f in secrets/key.age secrets/admin-password-hash.age secrets/npm-token.age; '
            f'do test -f "$f" || exit 1; done\necho "$*" >> {self.agenix_log}\n'
        )
        agenix.chmod(0o755)

        def item(file, generator=None, rotate=False, hosts=()):
            return {"file": file, "rotate": rotate, "generator": generator, "hosts": list(hosts)}

        host = {"name": "server", "pubkey": "ssh-ed25519 AAAAhost", "rekeyedDir": "secrets/rekeyed/server"}
        random = {
            "type": "random",
            "format": "hex",
            "bytes": 32,
            "length": None,
            "words": 6,
            "from": None,
            "method": "yescrypt",
            "rounds": None,
        }
        manifest = {
            "recipients": [recipient],
            "identities": [self.identity, "~/does-not-exist"],
            "items": {
                "key": item("secrets/key.age", random, hosts=[host]),
                "token": item("secrets/token.age", {**random, "bytes": 16, "format": "base64"}, rotate=True),
                "admin-password": item("secrets/admin-password.age", {**random, "type": "passphrase", "words": 4}),
                "admin-password-hash": item(
                    "secrets/admin-password-hash.age",
                    {**random, "type": "password-hash", "from": "admin-password"},
                    hosts=[host],
                ),
                "npm-token": item("secrets/npm-token.age", hosts=[host]),
                "api-token": item("secrets/api-token.age"),
                "chosen-password-hash": item(
                    "secrets/chosen-password-hash.age", {**random, "type": "password-hash"}
                ),
                "ext-password": item("secrets/ext-password.age"),
                "ext-password-hash": item(
                    "secrets/ext-password-hash.age", {**random, "type": "password-hash", "from": "ext-password"}
                ),
            },
            "deploy": {"nodes": ["server"]},
        }
        self.manifest = self.root / "manifest.json"
        self.manifest.write_text(json.dumps(manifest))
        self.environment = {**os.environ, "NSTDL_MANIFEST": str(self.manifest), "NSTDL_AGENIX": str(agenix)}

    def assert_hash_of(self, name, password, prefix="$y$"):
        stored = self.decrypt(name)
        self.assertTrue(stored.startswith(prefix), stored[:20])
        recomputed = subprocess.run(
            ["mkpasswd", f"--salt={stored.rsplit('$', 1)[0]}", "--stdin"],
            input=password,
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        self.assertEqual(recomputed, stored)

    def tearDown(self):
        self.directory.cleanup()

    def nstdl(self, *args, input=None):
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            cwd=self.root,
            env=self.environment,
            input=input,
            capture_output=True,
            text=True,
        )

    def decrypt(self, name):
        return subprocess.run(
            ["rage", "-d", "-i", self.identity, str(self.root / "secrets" / f"{name}.age")],
            check=True,
            capture_output=True,
            text=True,
        ).stdout

    def file_bytes(self, name):
        return (self.root / "secrets" / f"{name}.age").read_bytes()

    def test_sync_creates_generated_values_and_rekeys(self):
        result = self.nstdl("--yes", "secret", "sync")
        self.assertEqual(result.returncode, 0, result.stderr)

        key = self.decrypt("key")
        self.assertRegex(key, r"^[0-9a-f]{64}$")
        self.assertEqual(len(base64.b64decode(self.decrypt("token"), validate=True)), 16)
        passphrase = self.decrypt("admin-password")
        self.assertEqual(len(passphrase.split(" ")), 4)

        self.assert_hash_of("admin-password-hash", passphrase)

        self.assertFalse((self.root / "secrets/npm-token.age").exists())
        self.assertFalse((self.root / "secrets/chosen-password-hash.age").exists())
        self.assertIn("npm-token, api-token, chosen-password-hash, ext-password", result.stderr)
        # Rekeying now would fail on the host-granted npm-token.
        self.assertIn("Rekey deferred until these have a value: npm-token", result.stderr)
        self.assertFalse(self.agenix_log.exists())

        done = self.nstdl("--yes", "secret", "set", "npm-token", input="npm_abc\n")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.agenix_log.read_text(), "rekey -a\n")

        tracked = subprocess.run(
            ["git", "ls-files"], cwd=self.root, check=True, capture_output=True, text=True
        ).stdout.split()
        self.assertIn("secrets/key.age", tracked)
        self.assertEqual([path for path in os.listdir(self.root / "secrets") if path.startswith(".")], [])

    def test_sync_never_replaces_existing_values(self):
        self.nstdl("--yes", "secret", "sync")
        before = {name: self.file_bytes(name) for name in ("key", "token", "admin-password", "admin-password-hash")}
        result = self.nstdl("--yes", "secret", "sync")
        self.assertEqual(result.returncode, 0, result.stderr)
        for name, content in before.items():
            self.assertEqual(self.file_bytes(name), content, name)

    def test_sync_refuses_a_derived_value_whose_source_it_would_create(self):
        self.nstdl("--yes", "secret", "sync")
        hash_before = self.file_bytes("admin-password-hash")
        (self.root / "secrets/admin-password.age").unlink()

        result = self.nstdl("--yes", "secret", "sync")
        self.assertEqual(result.returncode, 1)
        self.assertIn("'admin-password-hash' exists but its source 'admin-password' does not", result.stderr)
        self.assertFalse((self.root / "secrets/admin-password.age").exists())
        self.assertEqual(self.file_bytes("admin-password-hash"), hash_before)

    def test_rotate_respects_the_rotate_flag(self):
        self.nstdl("--yes", "secret", "sync")
        key, token = self.file_bytes("key"), self.file_bytes("token")

        refused = self.nstdl("--yes", "secret", "rotate", "key")
        self.assertEqual(refused.returncode, 1)
        self.assertIn("does not allow rotation", refused.stderr)
        self.assertEqual(self.file_bytes("key"), key)

        derived = self.nstdl("--yes", "secret", "rotate", "admin-password-hash")
        self.assertEqual(derived.returncode, 1)
        self.assertIn("rotate its source 'admin-password'", derived.stderr)

        rotated = self.nstdl("--yes", "secret", "rotate", "token")
        self.assertEqual(rotated.returncode, 0, rotated.stderr)
        self.assertNotEqual(self.file_bytes("token"), token)

    def test_hash_of_an_entered_source_waits_for_set(self):
        status = self.nstdl("secret", "status")
        self.assertRegex(status.stdout, r"ext-password-hash\s+missing: run set ext-password")

        synced = self.nstdl("--yes", "secret", "sync")
        self.assertEqual(synced.returncode, 0, synced.stderr)
        self.assertIn("ext-password-hash (set ext-password)", synced.stderr)
        self.assertFalse((self.root / "secrets/ext-password-hash.age").exists())

        self.assertEqual(self.nstdl("--yes", "secret", "set", "ext-password", input="one\n").returncode, 0)
        self.assert_hash_of("ext-password-hash", "one")

    def test_replacing_derives_hashes_from_the_new_value_without_an_identity(self):
        self.nstdl("--yes", "secret", "set", "ext-password", input="one\n")
        hidden = self.root / "identity.hidden"
        os.rename(self.identity, hidden)
        try:
            rotated = self.nstdl("--yes", "secret", "set", "--replace", "ext-password", input="two\n")
        finally:
            os.rename(hidden, self.identity)
        self.assertEqual(rotated.returncode, 0, rotated.stderr)
        self.assertEqual(self.decrypt("ext-password"), "two")
        self.assert_hash_of("ext-password-hash", "two")

    def test_a_failed_hash_leaves_source_and_hash_unchanged(self):
        self.nstdl("--yes", "secret", "set", "ext-password", input="one\n")
        before = {name: self.file_bytes(name) for name in ("ext-password", "ext-password-hash")}
        stubs = self.root / "failing"
        stubs.mkdir()
        (stubs / "mkpasswd").write_text("#!/bin/sh\nexit 1\n")
        (stubs / "mkpasswd").chmod(0o755)
        self.environment["PATH"] = f"{stubs}:{os.environ['PATH']}"
        rotated = self.nstdl("--yes", "secret", "set", "--replace", "ext-password", input="two\n")
        self.assertEqual(rotated.returncode, 1)
        for name, content in before.items():
            self.assertEqual(self.file_bytes(name), content, name)

    def test_status_detects_and_sync_repairs_a_partially_published_source(self):
        created = self.nstdl("--yes", "secret", "set", "ext-password", input="one\n")
        self.assertEqual(created.returncode, 0, created.stderr)
        old_hash = self.file_bytes("ext-password-hash")
        updated = self.nstdl("--yes", "secret", "set", "--replace", "ext-password", input="two\n")
        self.assertEqual(updated.returncode, 0, updated.stderr)
        (self.root / "secrets/ext-password-hash.age").write_bytes(old_hash)

        status = self.nstdl("secret", "status", "--check")
        self.assertEqual(status.returncode, 3, status.stderr)
        self.assertRegex(status.stdout, r"ext-password-hash\s+out of sync: run sync")

        synced = self.nstdl("--yes", "secret", "sync")
        self.assertEqual(synced.returncode, 0, synced.stderr)
        self.assertIn("Repaired 1 derived hash(es).", synced.stderr)
        self.assert_hash_of("ext-password-hash", "two")

    def redeclare(self, name, **generator):
        manifest = json.loads(self.manifest.read_text())
        manifest["items"][name]["generator"].update(generator)
        self.manifest.write_text(json.dumps(manifest))

    def test_sha512crypt_hash_follows_its_declared_rounds(self):
        self.redeclare("admin-password-hash", method="sha512crypt", rounds=1000)
        created = self.nstdl("--yes", "secret", "sync")
        self.assertEqual(created.returncode, 0, created.stderr)
        passphrase = self.decrypt("admin-password")
        self.assert_hash_of("admin-password-hash", passphrase, "$6$rounds=1000$")

        self.redeclare("admin-password-hash", rounds=2000)
        status = self.nstdl("secret", "status", "--check")
        self.assertRegex(status.stdout, r"admin-password-hash\s+out of sync: run sync")
        synced = self.nstdl("--yes", "secret", "sync")
        self.assertIn("Repaired 1 derived hash(es).", synced.stderr)
        self.assert_hash_of("admin-password-hash", passphrase, "$6$rounds=2000$")

    def test_sha512crypt_at_its_default_rounds_stays_in_sync(self):
        # crypt omits the rounds= field at 5000, which must not read as a changed declaration.
        self.redeclare("admin-password-hash", method="sha512crypt", rounds=5000)
        self.nstdl("--yes", "secret", "sync")
        self.assertFalse(self.decrypt("admin-password-hash").startswith("$6$rounds="))
        status = self.nstdl("secret", "status")
        self.assertNotRegex(status.stdout, r"admin-password-hash\s+out of sync")

    def test_argon2id_hash_generates_verifies_and_repairs_on_method_change(self):
        self.redeclare("admin-password-hash", method="argon2id", rounds=None)
        created = self.nstdl("--yes", "secret", "sync")
        self.assertEqual(created.returncode, 0, created.stderr)
        passphrase = self.decrypt("admin-password")
        digest = self.decrypt("admin-password-hash")
        self.assertTrue(digest.startswith("$argon2id$"), digest)
        self.assertTrue(nstdl.verify_password_hash(digest, passphrase))
        self.assertFalse(nstdl.verify_password_hash(digest, passphrase + "!"))
        status = self.nstdl("secret", "status")
        self.assertNotRegex(status.stdout, r"admin-password-hash\s+out of sync")

        self.redeclare("admin-password-hash", method="yescrypt", rounds=None)
        drifted = self.nstdl("secret", "status", "--check")
        self.assertEqual(drifted.returncode, 3, drifted.stderr)
        self.assertRegex(drifted.stdout, r"admin-password-hash\s+out of sync: run sync")
        repaired = self.nstdl("--yes", "secret", "sync")
        self.assertIn("Repaired 1 derived hash(es).", repaired.stderr)
        self.assertTrue(self.decrypt("admin-password-hash").startswith("$y$"))

    def test_status_reports_an_entered_hash_whose_method_changed(self):
        # `set` prompts for a chosen password at a terminal only; store a yescrypt hash directly.
        stored = subprocess.run(
            ["mkpasswd", "--method=yescrypt", "--stdin"], input="chosen", check=True, capture_output=True, text=True
        ).stdout
        recipient = json.loads(self.manifest.read_text())["recipients"][0]
        (self.root / "secrets").mkdir(exist_ok=True)
        subprocess.run(
            ["rage", "-e", "-r", recipient, "-o", str(self.root / "secrets/chosen-password-hash.age")],
            input=stored,
            check=True,
            text=True,
        )
        self.assertRegex(self.nstdl("secret", "status").stdout, r"chosen-password-hash\s+ok")
        self.redeclare("chosen-password-hash", method="sha512crypt", rounds=1000)
        status = self.nstdl("secret", "status")
        self.assertRegex(status.stdout, r"chosen-password-hash\s+hash method changed: run set --replace")

    def test_status_cannot_verify_a_derived_hash_without_an_identity(self):
        created = self.nstdl("--yes", "secret", "set", "ext-password", input="one\n")
        self.assertEqual(created.returncode, 0, created.stderr)
        hidden = self.root / "identity.hidden"
        os.rename(self.identity, hidden)
        try:
            status = self.nstdl("secret", "status", "--check")
        finally:
            os.rename(hidden, self.identity)
        self.assertEqual(status.returncode, 3, status.stderr)
        self.assertRegex(status.stdout, r"ext-password-hash\s+cannot verify source/hash")

    def second_administrator(self, name: str = "identity2.txt"):
        """A second post-quantum age key (the rage-keygen default): adding or
        dropping it changes the mlkem768x25519 stanza count."""
        identity = self.root / name
        subprocess.run(["rage-keygen", "-o", str(identity)], check=True, stderr=subprocess.DEVNULL)
        recipient = subprocess.run(
            ["rage-keygen", "-y", str(identity)], check=True, capture_output=True, text=True
        ).stdout.strip()
        return str(identity), recipient

    def change_manifest(self, **fields):
        self.manifest.write_text(json.dumps({**json.loads(self.manifest.read_text()), **fields}))

    def test_status_detects_and_sync_reencrypts_for_changed_administrators(self):
        self.nstdl("--yes", "secret", "sync")
        self.nstdl("--yes", "secret", "set", "npm-token", input="npm_abc\n")
        names = ("key", "token", "admin-password", "admin-password-hash", "npm-token")
        values = {name: self.decrypt(name) for name in names}
        identity, recipient = self.second_administrator()
        first = json.loads(self.manifest.read_text())["recipients"][0]
        self.change_manifest(recipients=[first, recipient])

        status = self.nstdl("secret", "status", "--check")
        self.assertEqual(status.returncode, 3, status.stderr)
        for name in names:
            self.assertRegex(status.stdout, rf"{name}\s+recipients changed: run sync")

        synced = self.nstdl("--yes", "secret", "sync")
        self.assertEqual(synced.returncode, 0, synced.stderr)
        self.assertIn("Re-encrypted 5 secret(s)", synced.stderr)
        for name, value in values.items():
            self.assertEqual(self.decrypt(name), value, name)
            second = subprocess.run(
                ["rage", "-d", "-i", identity, str(self.root / "secrets" / f"{name}.age")],
                check=True, capture_output=True, text=True,
            ).stdout
            self.assertEqual(second, value, name)
        self.assertNotIn("recipients changed", self.nstdl("secret", "status").stdout)

        # Dropping a key is a change too.
        self.change_manifest(recipients=[recipient], identities=[identity])
        self.assertRegex(self.nstdl("secret", "status").stdout, r"key\s+recipients changed: run sync")
        self.assertEqual(self.nstdl("--yes", "secret", "sync").returncode, 0)
        with self.assertRaises(subprocess.CalledProcessError):
            self.decrypt("key")

    def test_a_file_that_is_not_age_is_reported_per_secret(self):
        self.nstdl("--yes", "secret", "sync")
        broken = self.root / "secrets" / "key.age"
        broken.write_text("$6$not$encrypted\n")

        status = self.nstdl("secret", "status", "--check")
        self.assertEqual(status.returncode, 3, status.stderr)
        self.assertRegex(status.stdout, r"key\s+not an age file: replace or delete it")
        self.assertRegex(status.stdout, r"token\s+ok")

        synced = self.nstdl("--yes", "secret", "sync")
        self.assertEqual(synced.returncode, 1)
        self.assertIn("secrets/key.age", synced.stderr)
        self.assertEqual(broken.read_text(), "$6$not$encrypted\n")

    def test_sync_cannot_reencrypt_without_a_key_it_is_encrypted_to(self):
        self.nstdl("--yes", "secret", "sync")
        before = {path.name: path.read_bytes() for path in (self.root / "secrets").glob("*.age")}
        first = json.loads(self.manifest.read_text())["recipients"][0]
        identity, recipient = self.second_administrator()
        self.change_manifest(recipients=[first, recipient], identities=[identity])

        synced = self.nstdl("--yes", "secret", "sync")
        self.assertEqual(synced.returncode, 1)
        self.assertIn("no identity here can decrypt it", synced.stderr)
        after = {path.name: path.read_bytes() for path in (self.root / "secrets").glob("*.age")}
        self.assertEqual(after, before)

    def test_sync_identity_migrates_classic_ssh_secrets_to_post_quantum(self):
        ssh_key = self.root / "retired-ssh"
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(ssh_key)], check=True)
        ssh_pub = " ".join(ssh_key.with_suffix(".pub").read_text().split()[:2])
        pq_identity = json.loads(self.manifest.read_text())["identities"][0]
        pq_recipient = json.loads(self.manifest.read_text())["recipients"][0]

        self.change_manifest(recipients=[ssh_pub], identities=[str(ssh_key)])
        self.assertEqual(self.nstdl("--yes", "secret", "sync").returncode, 0)
        original = subprocess.run(
            ["rage", "-d", "-i", str(ssh_key), str(self.root / "secrets" / "key.age")],
            check=True, capture_output=True, text=True,
        ).stdout

        # Swap manifest to PQ recipient + PQ identity: without --identity, sync cannot read the SSH-encrypted file.
        self.change_manifest(recipients=[pq_recipient], identities=[pq_identity])
        failed = self.nstdl("--yes", "secret", "sync")
        self.assertEqual(failed.returncode, 1)
        self.assertIn("no identity here can decrypt it", failed.stderr)

        # Unreadable --identity is rejected before touching any secret.
        bad = self.nstdl("--yes", "secret", "sync", "--identity", str(self.root / "missing-key"))
        self.assertEqual(bad.returncode, 1)
        self.assertIn("identity is not readable", bad.stderr)

        # With --identity pointing at the retired SSH key, sync migrates cleanly to mlkem768x25519.
        migrated = self.nstdl("--yes", "secret", "sync", "--identity", str(ssh_key))
        self.assertEqual(migrated.returncode, 0, migrated.stderr)
        self.assertIn("Re-encrypted 4 secret(s)", migrated.stderr)
        self.assertEqual(self.decrypt("key"), original)
        self.assertEqual(nstdl.header_stanzas((self.root / "secrets" / "key.age").read_bytes()), [("mlkem768x25519", None)])
        self.assertNotIn("recipients changed", self.nstdl("secret", "status").stdout)

    def test_sync_reencrypt_rotates_same_count_post_quantum_recipients(self):
        self.assertEqual(self.nstdl("--yes", "secret", "sync").returncode, 0)
        original = self.decrypt("key")
        second_identity, second_recipient = self.second_administrator()
        first_identity = json.loads(self.manifest.read_text())["identities"][0]

        # Replacing the only PQ recipient keeps stanza count at 1; --identity implies --reencrypt.
        self.change_manifest(recipients=[second_recipient], identities=[second_identity])
        rotated = self.nstdl("--yes", "secret", "sync", "--identity", first_identity)
        self.assertEqual(rotated.returncode, 0, rotated.stderr)
        self.assertIn("Re-encrypted 4 secret(s)", rotated.stderr)
        decrypted = subprocess.run(
            ["rage", "-d", "-i", second_identity, str(self.root / "secrets" / "key.age")],
            check=True, capture_output=True, text=True,
        ).stdout
        self.assertEqual(decrypted, original)
        with self.assertRaises(subprocess.CalledProcessError):
            self.decrypt("key")

        # Replacing a peer PQ recipient keeps stanza count at 2: plain sync sees matching count and skips;
        # --reencrypt forces re-encryption using the existing readable identity.
        third_identity, third_recipient = self.second_administrator("identity3.txt")
        self.change_manifest(recipients=[second_recipient, third_recipient], identities=[second_identity])
        self.assertEqual(self.nstdl("--yes", "secret", "sync").returncode, 0)
        fourth_identity, fourth_recipient = self.second_administrator("identity4.txt")
        self.change_manifest(recipients=[second_recipient, fourth_recipient], identities=[second_identity])
        noop = self.nstdl("--yes", "secret", "sync")
        self.assertEqual(noop.returncode, 0, noop.stderr)
        self.assertNotIn("Re-encrypted", noop.stderr)
        forced = self.nstdl("--yes", "secret", "sync", "--reencrypt")
        self.assertEqual(forced.returncode, 0, forced.stderr)
        self.assertIn("Re-encrypted 4 secret(s)", forced.stderr)
        decrypted_fourth = subprocess.run(
            ["rage", "-d", "-i", fourth_identity, str(self.root / "secrets" / "key.age")],
            check=True, capture_output=True, text=True,
        ).stdout
        self.assertEqual(decrypted_fourth, original)
        with self.assertRaises(subprocess.CalledProcessError):
            subprocess.run(
                ["rage", "-d", "-i", third_identity, str(self.root / "secrets" / "key.age")],
                check=True, capture_output=True, text=True,
            )

    def test_sync_identity_without_new_key_repairs_or_creates_derived_hash_and_defers_rekey(self):
        ssh_key = self.root / "retired-ssh"
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(ssh_key)], check=True)
        ssh_pub = " ".join(ssh_key.with_suffix(".pub").read_text().split()[:2])
        pq_identity, pq_recipient = self.second_administrator("remote-pq.key")

        self.change_manifest(recipients=[ssh_pub], identities=[str(ssh_key)])
        self.assertEqual(self.nstdl("--yes", "secret", "sync").returncode, 0)
        self.assertEqual(self.nstdl("--yes", "secret", "set", "ext-password", input="ext-secret\n").returncode, 0)
        self.assertEqual(self.nstdl("--yes", "secret", "set", "npm-token", input="npm-secret\n").returncode, 0)
        # Make admin-password-hash stale (valid yescrypt hash of a different password)
        # and delete ext-password-hash so sync must both repair and create derived hashes.
        stale_hash = subprocess.run(
            ["mkpasswd", "--method=yescrypt", "--stdin"],
            input=b"different-password\n", check=True, capture_output=True,
        ).stdout
        subprocess.run(
            ["rage", "-e", "-r", ssh_pub, "-o", str(self.root / "secrets/admin-password-hash.age")],
            input=stale_hash, check=True,
        )
        (self.root / "secrets/ext-password-hash.age").unlink()
        self.agenix_log.unlink(missing_ok=True)

        # Swap manifest to the new PQ recipient whose private key is NOT present on this machine (two-machine handoff).
        self.change_manifest(recipients=[pq_recipient], identities=[str(self.root / "unavailable-pq.key")])
        migrated = self.nstdl("--yes", "secret", "sync", "--identity", str(ssh_key))
        self.assertEqual(migrated.returncode, 0, migrated.stderr)
        self.assertIn("Created 1 secret(s).", migrated.stderr)
        self.assertIn("Repaired 1 derived hash(es).", migrated.stderr)
        self.assertIn("Rekey deferred: none of the declared administrator identities is readable", migrated.stderr)
        self.assertFalse(self.agenix_log.exists())

        def decrypt_new(name: str) -> str:
            return subprocess.run(
                ["rage", "-d", "-i", pq_identity, str(self.root / "secrets" / f"{name}.age")],
                check=True, capture_output=True, text=True,
            ).stdout

        admin_pw = decrypt_new("admin-password")
        admin_hash = decrypt_new("admin-password-hash").strip()
        ext_hash = decrypt_new("ext-password-hash").strip()
        self.assertTrue(admin_hash.startswith("$y$"))
        self.assertEqual(
            subprocess.run(["mkpasswd", f"--salt={admin_hash.rsplit('$', 1)[0]}", "--stdin"],
                           input=admin_pw, check=True, capture_output=True, text=True).stdout.strip(),
            admin_hash,
        )
        self.assertEqual(
            subprocess.run(["mkpasswd", f"--salt={ext_hash.rsplit('$', 1)[0]}", "--stdin"],
                           input="ext-secret", check=True, capture_output=True, text=True).stdout.strip(),
            ext_hash,
        )

    def test_an_interactive_value_is_entered_twice(self):
        previous = os.getcwd()
        os.chdir(self.root)
        try:
            commands = nstdl.Secrets(nstdl.Manifest(str(self.manifest)), self.environment["NSTDL_AGENIX"], assume_yes=False)
            item = commands.manifest.items["api-token"]
            with mock.patch("sys.stdin.isatty", return_value=True), \
                    mock.patch("builtins.input") as confirm, \
                    mock.patch("getpass.getpass", side_effect=["first", "first", "second", "second"]):
                commands.set(item)
                commands.set(item, replace=True)
            # Typing the value twice is the confirmation; no name is asked.
            confirm.assert_not_called()
        finally:
            os.chdir(previous)
        self.assertEqual(self.decrypt("api-token"), "second")

    def test_set_replace_corrects_an_entered_value(self):
        self.nstdl("--yes", "secret", "set", "npm-token", input="npm_typo\n")
        fixed = self.nstdl("--yes", "secret", "set", "--replace", "npm-token", input="npm_abc\n")
        self.assertEqual(fixed.returncode, 0, fixed.stderr)
        self.assertEqual(self.decrypt("npm-token"), "npm_abc")

        self.nstdl("--yes", "secret", "set", "ext-password", input="typo\n")
        self.nstdl("--yes", "secret", "set", "--replace", "ext-password", input="right\n")
        self.assert_hash_of("ext-password-hash", "right")

        self.nstdl("--yes", "secret", "sync")
        generated = self.nstdl("--yes", "secret", "set", "--replace", "key", input="x\n")
        self.assertEqual(generated.returncode, 1)
        self.assertIn("is generated", generated.stderr)

    def test_set_only_creates(self):
        created = self.nstdl("--yes", "secret", "set", "npm-token", input="npm_abc\n")
        self.assertEqual(created.returncode, 0, created.stderr)
        self.assertEqual(self.decrypt("npm-token"), "npm_abc")

        refused = self.nstdl("--yes", "secret", "set", "npm-token", input="npm_other\n")
        self.assertEqual(refused.returncode, 1)
        self.assertEqual(self.decrypt("npm-token"), "npm_abc")

        # Without --replace, set never replaces, even where rotate may.
        self.nstdl("--yes", "secret", "set", "api-token", input="first\n")
        again = self.nstdl("--yes", "secret", "set", "api-token", input="second\n")
        self.assertEqual(again.returncode, 1)
        self.assertIn("set --replace", again.stderr)
        self.assertEqual(self.decrypt("api-token"), "first")

        generated = self.nstdl("--yes", "secret", "set", "key", input="x\n")
        self.assertEqual(generated.returncode, 1)
        self.assertIn("is generated", generated.stderr)

    def test_rotate_leaves_an_entered_value_to_set_replace(self):
        self.nstdl("--yes", "secret", "set", "npm-token", input="npm_abc\n")
        before = self.file_bytes("npm-token")
        refused = self.nstdl("--yes", "secret", "rotate", "npm-token", input="npm_new\n")
        self.assertEqual(refused.returncode, 1)
        self.assertIn("replace it with set --replace", refused.stderr)
        self.assertEqual(self.file_bytes("npm-token"), before)

    def edit(self, name, editor_script):
        """Runs `edit` in-process as if from a terminal, with a stub editor."""
        editor = self.root / "bin" / "micro"
        editor.parent.mkdir(exist_ok=True)
        # The file comes last, after the hardening options.
        editor.write_text(f"#!/bin/sh\necho \"$@\" > {self.root}/editor-args\nfor file; do :; done\n{editor_script}\n")
        editor.chmod(0o755)
        plaintext = self.root / "plaintext"
        plaintext.mkdir(exist_ok=True)
        previous = os.getcwd()
        os.chdir(self.root)
        try:
            commands = nstdl.Secrets(nstdl.Manifest(str(self.manifest)), self.environment["NSTDL_AGENIX"], assume_yes=False)
            with mock.patch.dict(os.environ, {"EDITOR": str(editor), "VISUAL": ""}), \
                    mock.patch("sys.stdin.isatty", return_value=True), \
                    mock.patch.object(nstdl, "plaintext_directory", return_value=str(plaintext)):
                commands.edit(commands.manifest.items[name])
        finally:
            os.chdir(previous)
        self.assertEqual(list(plaintext.iterdir()), [], "plaintext left behind")
        return (self.root / "editor-args").read_text()

    def test_edit_round_trips_the_value_exactly(self):
        self.nstdl("--yes", "secret", "sync")
        self.nstdl("--yes", "secret", "set", "npm-token", input="npm_abc\n")
        self.nstdl("--yes", "secret", "set", "api-token", input="first\n")
        self.agenix_log.unlink(missing_ok=True)
        args = self.edit("api-token", 'test "$(cat "$file")" = first || exit 1; printf second > "$file"')
        self.assertEqual(self.decrypt("api-token"), "second")
        self.assertIn("-backup false -eofnewline false", args)
        self.assertEqual(self.agenix_log.read_text(), "rekey -a\n")

    def test_edit_drops_a_final_newline_an_editor_appends(self):
        self.nstdl("--yes", "secret", "set", "api-token", input="first\n")
        self.edit("api-token", 'printf "second\\n" > "$file"')
        self.assertEqual(self.decrypt("api-token"), "second")

    def test_edit_without_changes_writes_nothing(self):
        self.nstdl("--yes", "secret", "set", "api-token", input="first\n")
        before = self.file_bytes("api-token")
        self.agenix_log.unlink(missing_ok=True)
        self.edit("api-token", "true")
        self.assertEqual(self.file_bytes("api-token"), before)
        self.assertFalse(self.agenix_log.exists())

    def test_edit_refuses_generated_values_and_needs_a_terminal(self):
        self.nstdl("--yes", "secret", "sync")
        with self.assertRaisesRegex(nstdl.Failure, "is generated; use rotate"):
            self.edit("token", "true")
        self.nstdl("--yes", "secret", "set", "api-token", input="first\n")
        piped = self.nstdl("--yes", "secret", "edit", "api-token")
        self.assertEqual(piped.returncode, 1)
        self.assertIn("edit needs a terminal", piped.stderr)

    def test_changes_need_a_terminal_or_yes(self):
        result = self.nstdl("secret", "sync", input="")
        self.assertEqual(result.returncode, 1)
        self.assertIn("--yes", result.stderr)
        self.assertFalse((self.root / "secrets").exists())

    def test_status_reports_missing_values_and_pending_rekeys(self):
        missing = self.nstdl("secret", "status", "--check")
        self.assertEqual(missing.returncode, 3)
        self.assertRegex(missing.stdout, r"key\s+missing: run sync")
        self.assertRegex(missing.stdout, r"npm-token\s+missing: run set")

        self.nstdl("--yes", "secret", "sync")
        pending = self.nstdl("secret", "status")
        self.assertEqual(pending.returncode, 0)
        self.assertRegex(pending.stdout, r"key\s+not rekeyed: run sync\s+server \(pending\)")

    def test_unknown_item_is_a_usage_error(self):
        result = self.nstdl("secret", "view", "nope")
        self.assertEqual(result.returncode, 2)


class RotateConfirmationTest(unittest.TestCase):
    """What an interactive replacement asks: a generated value its name, an
    entered value the new value twice."""

    def setUp(self):
        self.nstdl = nstdl
        self.directory = tempfile.TemporaryDirectory()
        self.file = Path(self.directory.name) / "token.age"
        self.file.write_bytes(b"existing")
        manifest = Path(self.directory.name) / "manifest.json"
        manifest.write_text(json.dumps({"recipients": [], "identities": [], "items": {}, "deploy": {"nodes": []}}))
        self.secrets = nstdl.Secrets(nstdl.Manifest(str(manifest)), "true", assume_yes=False)
        self.item = nstdl.Item("token", self.file, rotate=False, generator=None, hosts=[])

    def tearDown(self):
        self.directory.cleanup()

    def test_a_wrong_name_cancels_a_generated_rotation_before_anything_is_written(self):
        random = {"type": "random", "format": "hex", "bytes": 32, "length": None, "words": 6, "from": None}
        generated = nstdl.Item("token", self.file, rotate=True, generator=random, hosts=[])
        with mock.patch("sys.stdin.isatty", return_value=True), \
                mock.patch("builtins.input", return_value="tokn"), \
                mock.patch.object(self.secrets, "generate") as generate:
            with self.assertRaisesRegex(self.nstdl.Failure, "not confirmed"):
                self.secrets.rotate(generated)
        generate.assert_not_called()
        self.assertEqual(self.file.read_bytes(), b"existing")

    def test_a_mismatched_or_empty_entry_cancels_before_anything_is_written(self):
        for entries in (["new", "nwe"], ["", ""]):
            with mock.patch("sys.stdin.isatty", return_value=True), \
                    mock.patch("builtins.input") as confirm, \
                    mock.patch("getpass.getpass", side_effect=entries):
                with self.assertRaisesRegex(self.nstdl.Failure, "empty or do not match"):
                    self.secrets.set(self.item, replace=True)
            confirm.assert_not_called()
            self.assertEqual(self.file.read_bytes(), b"existing")


class EditorHardeningTest(unittest.TestCase):
    def test_vi_resolving_to_vim_is_hardened(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            vim = root / "vim"
            vim.write_text(f'#!/bin/sh\necho "$@" > {root}/args\n')
            vim.chmod(0o755)
            (root / "vi").symlink_to(vim)
            with mock.patch.dict(os.environ, {"EDITOR": str(root / "vi"), "VISUAL": ""}), \
                    mock.patch.object(nstdl, "plaintext_directory", return_value=directory):
                nstdl.edit_in_editor("x", "value")
            self.assertTrue((root / "args").read_text().startswith("-n -i NONE --cmd "))

    def test_vim_resolving_to_a_variant_stays_hardened(self):
        # Debian: vim -> /etc/alternatives/vim -> vim.basic.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            variant = root / "vim.basic"
            variant.write_text(f'#!/bin/sh\necho "$@" > {root}/args\n')
            variant.chmod(0o755)
            (root / "vim").symlink_to(variant)
            with mock.patch.dict(os.environ, {"EDITOR": str(root / "vim"), "VISUAL": ""}), \
                    mock.patch.object(nstdl, "plaintext_directory", return_value=directory):
                nstdl.edit_in_editor("x", "value")
            self.assertTrue((root / "args").read_text().startswith("-n -i NONE --cmd "))


class RandomValueTest(unittest.TestCase):
    def setUp(self):
        self.nstdl = nstdl

    def test_bytes_encodings_decode_to_exactly_those_bytes(self):
        self.assertEqual(len(bytes.fromhex(self.nstdl.random_value("hex", 32, None))), 32)
        self.assertEqual(len(base64.b64decode(self.nstdl.random_value("base64", 32, None), validate=True)), 32)
        self.assertEqual(len(base64.urlsafe_b64decode(self.nstdl.random_value("base64url", 32, None))), 32)

    def test_character_formats_draw_length_characters(self):
        self.assertRegex(self.nstdl.random_value("alphanumeric-lowercase", None, 25), r"^[a-z0-9]{25}$")
        self.assertRegex(self.nstdl.random_value("alphanumeric", None, 40), r"^[A-Za-z0-9]{40}$")


class StoreTest(unittest.TestCase):
    """Publishing semantics, exercised directly."""

    def setUp(self):
        self.nstdl = nstdl
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        identity = self.root / "identity.txt"
        subprocess.run(["rage-keygen", "-o", str(identity)], check=True, stderr=subprocess.DEVNULL)
        recipient = subprocess.run(
            ["rage-keygen", "-y", str(identity)], check=True, capture_output=True, text=True
        ).stdout.strip()
        manifest = self.root / "manifest.json"
        manifest.write_text(json.dumps({"recipients": [recipient], "identities": [str(identity)], "items": {}, "deploy": {"nodes": []}}))
        self.secrets = nstdl.Secrets(nstdl.Manifest(str(manifest)), "true", assume_yes=True)
        self.item = nstdl.Item("x", self.root / "x.age", rotate=False, generator=None, hosts=[])

    def tearDown(self):
        self.directory.cleanup()

    def test_empty_values_are_refused(self):
        with self.assertRaises(self.nstdl.Failure):
            self.secrets.store(self.item, "", replace=False)
        self.assertFalse(self.item.file.exists())

    def test_create_never_overwrites(self):
        self.item.file.write_bytes(b"existing")
        with self.assertRaises(self.nstdl.Failure):
            self.secrets.store(self.item, "value", replace=False)
        self.assertEqual(self.item.file.read_bytes(), b"existing")
        self.assertEqual(sorted(os.listdir(self.root)), ["identity.txt", "manifest.json", "x.age"])


class HeaderTest(unittest.TestCase):
    """Recipients read from an age header, which needs no identity."""

    # A throwaway key: only its public half is used, to encrypt.
    SSH = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPreoKvy4sUQE3UIOa5JjWqpDa2PE7DXSWWKwCcCgPcl"

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        pq_identity = Path(self.directory.name) / "pq-identity.txt"
        subprocess.run(["rage-keygen", "-o", str(pq_identity)], check=True, stderr=subprocess.DEVNULL)
        self.pq = subprocess.run(
            ["rage-keygen", "-y", str(pq_identity)], check=True, capture_output=True, text=True
        ).stdout.strip()
        classic_identity = Path(self.directory.name) / "x25519-identity.txt"
        subprocess.run(["rage-keygen", "--pq=false", "-o", str(classic_identity)], check=True, stderr=subprocess.DEVNULL)
        self.age = subprocess.run(
            ["rage-keygen", "-y", str(classic_identity)], check=True, capture_output=True, text=True
        ).stdout.strip()

    def tearDown(self):
        self.directory.cleanup()

    def encrypt(self, recipients, *options):
        args = [arg for recipient in recipients for arg in ("-r", recipient)]
        return subprocess.run(
            ["rage", "-e", *options, *args], input=b"value", check=True, capture_output=True
        ).stdout

    def test_post_quantum_stanzas_match_their_recipients(self):
        self.assertTrue(self.pq.startswith("age1pq1"), self.pq[:20])
        self.assertEqual(nstdl.recipient_stanza(self.pq), ("mlkem768x25519", None))
        expected = [nstdl.recipient_stanza(self.pq)]
        for options in ([], ["-a"]):
            stanzas = nstdl.header_stanzas(self.encrypt([self.pq], *options))
            self.assertEqual(stanzas, expected, options)

    def test_ssh_tags_and_x25519_stanzas_match_their_recipients(self):
        expected = sorted([nstdl.recipient_stanza(self.SSH), nstdl.recipient_stanza(self.age)], key=str)
        self.assertEqual(nstdl.recipient_stanza(self.SSH + " comment"), nstdl.recipient_stanza(self.SSH))
        for options in ([], ["-a"]):
            stanzas = nstdl.header_stanzas(self.encrypt([self.SSH, self.age], *options))
            self.assertEqual(sorted(stanzas, key=str), expected, options)

    def test_a_file_that_is_not_age_is_refused(self):
        with self.assertRaisesRegex(nstdl.Failure, "not an age file"):
            nstdl.header_stanzas(b"existing")


class DeployArgvTest(unittest.TestCase):
    """Host validation. Nothing here exercises a deployment: the sandbox this
    suite runs in has no host, no network and no store to activate."""

    def setUp(self):
        self.nstdl = nstdl

    def test_host_becomes_a_flake_reference(self):
        self.assertEqual(
            self.nstdl.deploy_argv(["server"], "server", []),
            [".#server"],
        )

    def test_boot_and_test_modes_pass_through_but_target_override_does_not(self):
        self.assertEqual(
            self.nstdl.deploy_argv(["server"], "server", ["--boot"]),
            [".#server", "--boot"],
        )
        self.assertEqual(
            self.nstdl.deploy_argv(["server"], "server", ["--test"]),
            [".#server", "--test"],
        )
        with self.assertRaisesRegex(self.nstdl.Failure, "can change the previewed target or build"):
            self.nstdl.deploy_argv(["server"], "server", ["--hostname=other"])
        for override in ("-f/other", "-sf/other"):
            with self.subTest(override=override), self.assertRaisesRegex(
                self.nstdl.Failure, "can change the previewed target or build"
            ):
                self.nstdl.deploy_argv(["server"], "server", [override])
        with self.assertRaisesRegex(self.nstdl.Failure, "can change the previewed target or build"):
            self.nstdl.deploy_argv(["server"], "server", ["--", "--impure"])

    def test_unknown_host_names_the_deployable_ones(self):
        with self.assertRaises(self.nstdl.Failure) as failure:
            self.nstdl.deploy_argv(["beta", "alpha"], "gamma", [])
        self.assertIn("alpha, beta", str(failure.exception))

    def test_a_flake_without_deployable_hosts_says_so(self):
        with self.assertRaises(self.nstdl.Failure) as failure:
            self.nstdl.deploy_argv([], "server", [])
        self.assertIn("deployment.enable", str(failure.exception))


class InstallCommandTest(unittest.TestCase):
    def test_install_uses_the_same_snapshot_as_its_manifest(self):
        with mock.patch.object(nstdl, "run", return_value='{"path":"/nix/store/snapshot"}'), \
                mock.patch.dict(os.environ, {"NSTDL_SOURCE": "/nix/store/snapshot"}):
            self.assertEqual(
                nstdl.install_config_ref("server"),
                'path:/nix/store/snapshot#nixosConfigurations."server".config',
            )
        with mock.patch.object(nstdl, "run", return_value='{"path":"/nix/store/changed"}'), \
                mock.patch.dict(os.environ, {"NSTDL_SOURCE": "/nix/store/snapshot"}):
            with self.assertRaisesRegex(nstdl.Failure, "flake changed"):
                nstdl.install_config_ref("server")

    def test_install_refuses_a_changed_disk_before_formatting(self):
        plan = nstdl.InstallPlan("server", "config", {"os": "/dev/vda"},
                                 "/etc/ssh/host_key", "ssh-ed25519 AAAA", {}, {},
                                 "/nix/store/disko", "/nix/store/system")
        facts = [{"os": ("/dev/vda", 100, "disk")}, {"os": ("/dev/vda", 200, "disk")}]
        with mock.patch("sys.stdin.isatty", return_value=True), \
                mock.patch("builtins.input", return_value="server /dev/vda"), \
                mock.patch.object(nstdl, "require_installer"), \
                mock.patch.object(nstdl, "require_empty_install_root"), \
                mock.patch.object(nstdl, "install_plan", return_value=plan), \
                mock.patch.object(nstdl, "install_disk_facts", side_effect=facts), \
                mock.patch.object(nstdl, "verify_install"), \
                mock.patch.object(nstdl, "run") as run, \
                mock.patch.dict(os.environ, {"NSTDL_INSTALLER": "/nix/store/installer"}):
            with self.assertRaisesRegex(nstdl.Failure, "disk facts changed after confirmation"):
                nstdl.install_remote_mode(mock.Mock(items={}), "server", "root@installer",
                                          "/key", "admin@installed", "nixos-installer", None, False)
            run.assert_not_called()

    def test_install_refuses_yes_before_evaluating_a_host(self):
        with mock.patch.object(nstdl, "install_plan") as prepare:
            with self.assertRaisesRegex(nstdl.Failure, "typed host/device confirmation"):
                nstdl.install_remote_mode(mock.Mock(items={}), "server", "root@rescue",
                                          "/key", "root@installed", "nixos-installer", None, True)
            prepare.assert_not_called()

    def test_install_plan_stages_post_quantum_age_host_key(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            ssh_key = root / "ssh_host_ed25519_key"
            age_key = root / "age_host_key"
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(ssh_key)], check=True)
            subprocess.run(["rage-keygen", "-o", str(age_key)], check=True, stderr=subprocess.DEVNULL)
            age_key.chmod(0o600)
            age_pub = subprocess.run(["rage-keygen", "-y", str(age_key)], check=True, capture_output=True, text=True).stdout.strip()
            staging = root / "staging"
            roots = root / "roots"
            staging.mkdir()
            roots.mkdir()
            eval_results = [
                {"main": "/dev/vda"},
                "/mnt",
                [{"type": "mldsa44-ed25519", "path": "/etc/ssh/ssh_host_mldsa44_ed25519_key"},
                 {"type": "ed25519", "path": "/etc/ssh/ssh_host_ed25519_key"}],
                True,
                age_pub,
                ["/etc/age/host_key"],
                {},
                {},
            ]
            manifest = mock.Mock(items={"db": mock.Mock(hosts=[{"name": "server", "pubkey": age_pub}])})
            with mock.patch.object(nstdl, "install_config_ref", return_value="config"), \
                    mock.patch.object(nstdl, "install_eval", side_effect=eval_results), \
                    mock.patch.object(nstdl, "build_with_nom", side_effect=["/nix/store/disko", "/nix/store/system"]):
                plan = nstdl.install_plan(manifest, "server", str(ssh_key), staging, roots, str(age_key))
            self.assertEqual(plan.age_key_path, "/etc/age/host_key")
            self.assertTrue((staging / "etc/age/host_key").is_file())
            self.assertEqual(os.stat(staging / "etc/age").st_mode & 0o777, 0o700)
            self.assertNotEqual(os.stat(staging / "etc").st_mode & 0o777, 0o700)
            self.assertTrue((staging / "etc/ssh/ssh_host_ed25519_key").is_file())

    def test_install_plan_rejects_age_host_key_for_ssh_recipient(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            ssh_key = root / "ssh_host_ed25519_key"
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(ssh_key)], check=True)
            ssh_pub = " ".join(ssh_key.with_suffix(".pub").read_text().split()[:2])
            staging = root / "staging"
            roots = root / "roots"
            staging.mkdir()
            roots.mkdir()
            eval_results = [
                {"main": "/dev/vda"},
                "/mnt",
                [{"type": "ed25519", "path": "/etc/ssh/ssh_host_ed25519_key"}],
                True,
                ssh_pub,
            ]
            manifest = mock.Mock(items={})
            with mock.patch.object(nstdl, "install_config_ref", return_value="config"), \
                    mock.patch.object(nstdl, "install_eval", side_effect=eval_results):
                with self.assertRaisesRegex(nstdl.Failure, "--age-host-key is only valid when server uses an age hostPubkey"):
                    nstdl.install_plan(manifest, "server", str(ssh_key), staging, roots, "/tmp/unused-age-key")

    def test_stage_install_age_key_rejects_loose_permissions_and_preserves_etc_mode(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            age_key = root / "age_host_key"
            subprocess.run(["rage-keygen", "-o", str(age_key)], check=True, stderr=subprocess.DEVNULL)
            age_key.chmod(0o644)
            staging = root / "staging"
            staging.mkdir()
            with self.assertRaisesRegex(nstdl.Failure, "readable only by its owner"):
                nstdl.stage_install_age_key(str(age_key), "/etc/age/host_key", staging)

            age_key.chmod(0o600)
            staging_root = root / "staging-direct"
            staging_root.mkdir()
            staged, pub = nstdl.stage_install_age_key(str(age_key), "/etc/host_key", staging_root)
            self.assertTrue(pub.startswith("age1pq1"))
            self.assertEqual(os.stat(staged).st_mode & 0o777, 0o600)
            self.assertNotEqual(os.stat(staging_root / "etc").st_mode & 0o777, 0o700)

    def test_install_local_mode_places_age_host_key(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            mnt = root / "mnt"
            mnt.mkdir()
            ssh_key = root / "ssh_host_ed25519_key"
            age_key = root / "age_host_key"
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(ssh_key)], check=True)
            subprocess.run(["rage-keygen", "-o", str(age_key)], check=True, stderr=subprocess.DEVNULL)
            age_key.chmod(0o600)
            ssh_pub = " ".join(ssh_key.with_suffix(".pub").read_text().split()[:2])
            facts = {"main": ("/dev/vda", "disk", 1000)}

            real_stage_ssh = nstdl.stage_install_key
            real_stage_age = nstdl.stage_install_age_key
            real_run = nstdl.run

            def fake_plan(_manifest, _host, _host_key, staging, _roots, _age_host_key):
                with mock.patch.object(nstdl, "run", real_run):
                    real_stage_ssh(str(ssh_key), "/etc/ssh/ssh_host_ed25519_key", staging)
                    real_stage_age(str(age_key), "/etc/age/host_key", staging)
                return nstdl.InstallPlan(
                    "server", "config", {"main": "/dev/vda"},
                    "/etc/ssh/ssh_host_ed25519_key", ssh_pub, {}, {},
                    "/nix/store/disko", "/nix/store/system", "/etc/age/host_key",
                )

            with mock.patch.object(nstdl, "require_install_confirmation"), \
                    mock.patch.object(nstdl.sys, "platform", "linux"), \
                    mock.patch.object(nstdl.os, "geteuid", return_value=0), \
                    mock.patch.object(nstdl, "require_installer"), \
                    mock.patch.object(nstdl, "install_plan", side_effect=fake_plan), \
                    mock.patch.object(nstdl, "install_disk_facts", return_value=facts), \
                    mock.patch.object(nstdl, "require_empty_install_root"), \
                    mock.patch.object(nstdl, "confirm_install"), \
                    mock.patch.object(nstdl, "install_shell"), \
                    mock.patch.object(nstdl, "run"), \
                    mock.patch.dict(os.environ, {"NSTDL_NIXOS_INSTALL": "/nix/store/nixos-install"}):
                code = nstdl.install_local_mode(mock.Mock(items={}), "server", str(ssh_key), False, str(age_key), target_root=mnt)
            self.assertEqual(code, 0)
            self.assertEqual(os.stat(mnt / "etc/age").st_mode & 0o777, 0o700)
            self.assertEqual(os.stat(mnt / "etc/age/host_key").st_mode & 0o777, 0o600)
            self.assertEqual((mnt / "etc/age/host_key").read_bytes(), age_key.read_bytes())
            self.assertNotEqual(os.stat(mnt / "etc").st_mode & 0o777, 0o700)


class RebuiltTest(unittest.TestCase):
    def test_only_names_in_both_closures_under_a_new_path(self):
        old = ["/nix/store/a-etc", "/nix/store/b-hello-1.0", "/nix/store/c-same"]
        new = ["/nix/store/d-etc", "/nix/store/e-hello-1.1", "/nix/store/c-same", "/nix/store/f-brand-new"]
        self.assertEqual(nstdl.rebuilt(old, new), ["etc"])


class StoppedWantsTest(unittest.TestCase):
    def test_stopped_and_failed_units_whose_condition_passed(self):
        show = "\n\n".join(
            "\n".join(f"{key}={value}" for key, value in zip(("Id", "LoadState", "ActiveState", "ConditionResult"), unit))
            for unit in (
                ("stopped.service", "loaded", "inactive", "yes"),
                ("failed.service", "loaded", "failed", "yes"),
                ("running.service", "loaded", "active", "yes"),
                ("skipped.service", "loaded", "inactive", "no"),
                ("gone.service", "not-found", "inactive", "yes"),
            )
        )
        self.assertEqual(nstdl.stopped_wants(show), ["failed.service", "stopped.service"])


class DeployCommandTest(unittest.TestCase):
    """The command line as typed, through argparse, into stubs of nix, nom,
    ssh and deploy-rs that record their argv — the layer where a `--` is or is
    not consumed, and where the preview runs before activation."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        (self.root / "flake.nix").write_text("{ }\n")
        manifest = self.root / "manifest.json"
        node = {"hostname": "server.example", "sshUser": "admin"}
        manifest.write_text(json.dumps({"recipients": [], "identities": [], "items": {}, "deploy": {"nodes": {"server": node}}}))
        self.log = self.root / "deploy.log"
        self.calls = self.root / "calls.log"
        bin = self.root / "bin"
        bin.mkdir()
        stubs = {
            "deploy-rs": f'printf "%s\\n" "$@" > {self.log}',
            "nix": f"""echo "nix $*" >> {self.calls}
case "$*" in
  *nixosConfigurations.server.pkgs.nvd*)
    case "$1" in
      build) echo /nix/store/aaa-nvd ;;
      path-info) echo /nix/store/nvd.drv ;;
    esac ;;
  *nvd.drv^out*) echo /nix/store/aaa-nvd ;;
  *) case "$1" in
       build) echo /nix/store/new-system ;;
       path-info) echo /nix/store/system.drv ;;
     esac ;;
esac""",
            "nom": f'echo nom >> {self.calls}; cat > /dev/null',
            "ssh": f"""echo "ssh $*" >> {self.calls}
case "$*" in
  *readlink*-f*/run/current-system) echo /nix/store/old-system ;;
  *diff-closures*) echo "hello: 1.0 → 1.1" ;;
  *nvd*diff*) echo "Selected package changes: hello 1.0 → 1.1; closure +1 path" ;;
  *path-info*/nix/store/old-system) echo /nix/store/aaa-etc /nix/store/bbb-hello-1.0 ;;
  *path-info*) echo /nix/store/ccc-etc /nix/store/ddd-hello-1.1 ;;
  *dry-activate) echo "would restart the following units: nginx.service" ;;
  *multi-user.target.wants) echo "app.service nginx.service" ;;
  *"systemctl show"*) printf "Id=app.service\\nLoadState=loaded\\nActiveState=inactive\\nConditionResult=yes\\n\\nId=nginx.service\\nLoadState=loaded\\nActiveState=active\\nConditionResult=yes\\n" ;;
  *"diff -ru"*) echo "-listen 80"; exit 1 ;;
esac""",
        }
        for name, body in stubs.items():
            stub = bin / name
            stub.write_text(f"#!/bin/sh\n{body}\n")
            stub.chmod(0o755)
        self.environment = {
            **os.environ,
            "PATH": f"{bin}:{os.environ['PATH']}",
            "NSTDL_MANIFEST": str(manifest),
            "NSTDL_DEPLOY": str(bin / "deploy-rs"),
            "NSTDL_NVD": "/nix/store/local-nvd/bin/nvd",
        }

    def tearDown(self):
        self.directory.cleanup()

    def invoke(self, *args, yes=True):
        return subprocess.run(
            [sys.executable, str(SCRIPT), *(["--yes"] if yes else []), "deploy", *args],
            cwd=self.root,
            env=self.environment,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
        )

    def deploy(self, *args):
        run = self.invoke(*args)
        self.assertEqual(run.returncode, 0, run.stderr)
        return self.log.read_text().splitlines()

    def test_arguments_after_the_host_pass_through(self):
        self.assertEqual(self.deploy("server", "--dry-activate", "-s"), [".#server", "--dry-activate", "-s"])

    def test_the_separator_is_optional(self):
        self.assertEqual(self.deploy("server", "--", "--dry-activate"), [".#server", "--dry-activate"])

    def test_deploy_rs_build_arguments_are_refused(self):
        run = self.invoke("server", "--", "--", "--impure")
        self.assertEqual(run.returncode, 1)
        self.assertIn("can change the previewed target or build", run.stderr)
        self.assertFalse(self.log.exists())

    def test_no_rollback_disables_both_rollbacks(self):
        self.assertEqual(
            self.deploy("--no-rollback", "server", "-s"),
            [".#server", "--magic-rollback", "false", "--auto-rollback", "false", "-s"],
        )

    def test_no_rollback_after_the_host_is_refused(self):
        run = self.invoke("server", "--no-rollback")
        self.assertEqual(run.returncode, 1)
        self.assertIn("before the host", run.stderr)
        self.assertFalse(self.log.exists())

    def test_the_diff_is_shown_before_activation(self):
        run = self.invoke("server")
        self.assertEqual(run.returncode, 0, run.stderr)
        calls = self.calls.read_text().splitlines()
        # nom runs alongside the build, so its line lands anywhere before the copy.
        self.assertIn("nom", calls[:2])
        self.assertEqual(
            [call for call in calls if call != "nom"],
            [
                "nix build --no-link --print-out-paths .#nixosConfigurations.server.config.system.build.toplevel --log-format internal-json -v",
                "nix build --no-link --print-out-paths .#nixosConfigurations.server.pkgs.nvd --log-format internal-json -v",
                "nix copy --substitute-on-destination --to ssh://admin@server.example /nix/store/new-system /nix/store/aaa-nvd",
                "ssh admin@server.example readlink -f /run/current-system",
                "ssh admin@server.example nix --extra-experimental-features nix-command store diff-closures /nix/store/old-system /nix/store/new-system",
                "ssh admin@server.example /nix/store/aaa-nvd/bin/nvd --color never diff --selected /nix/store/old-system /nix/store/new-system",
                "ssh admin@server.example nix --extra-experimental-features nix-command path-info --recursive /nix/store/old-system",
                "ssh admin@server.example nix --extra-experimental-features nix-command path-info --recursive /nix/store/new-system",
                "ssh admin@server.example sh -s",
                "ssh admin@server.example sh -s",
                "ssh admin@server.example sh -s",
                "ssh admin@server.example sh -s",
                "ssh admin@server.example sudo /nix/store/new-system/bin/switch-to-configuration dry-activate",
                "ssh admin@server.example ls /nix/store/new-system/etc/systemd/system/multi-user.target.wants",
                "ssh admin@server.example systemctl show -p Id,LoadState,ActiveState,ConditionResult app.service nginx.service",
            ],
        )
        self.assertIn("would start again (wanted by multi-user.target, not running): app.service", run.stderr)
        self.assertIn("hello: 1.0 → 1.1", run.stderr)
        self.assertIn("Selected package changes: hello 1.0 → 1.1; closure +1 path", run.stderr)
        self.assertIn("Rebuilt (1):\n  etc\n", run.stderr)
        self.assertIn("System PATH commands: -(none); +(none)", run.stderr)
        self.assertIn("would restart the following units: nginx.service", run.stderr)
        self.assertNotIn("-listen 80", run.stderr)

    def test_diff_files_diffs_etc(self):
        run = self.invoke("--diff-files", "server")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("ssh admin@server.example diff -ru --no-dereference /nix/store/old-system/etc /nix/store/new-system/etc", self.calls.read_text())
        self.assertIn("-listen 80", run.stderr)

    def test_help_all_lists_nested_commands_without_running_anything(self):
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--help-all"],
            cwd=self.root,
            env=self.environment,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        for usage in ("usage: nstdl [-h]", "usage: nstdl secret set", "usage: nstdl install remote"):
            self.assertIn(usage, result.stdout)
        self.assertFalse(self.calls.exists())

    def test_diff_previews_without_deploying(self):
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "diff", "server"],
            cwd=self.root,
            env=self.environment,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Packages:", result.stderr)
        self.assertFalse(self.log.exists())

    def test_a_failed_unit_preview_still_asks(self):
        stub = self.root / "bin" / "ssh"
        stub.write_text(stub.read_text().replace('*dry-activate) echo "would restart the following units: nginx.service" ;;', "*dry-activate) exit 1 ;;"))
        self.assertEqual(self.deploy("server"), [".#server"])

    def test_remote_build_builds_on_the_host(self):
        self.deploy("server", "--remote-build")
        self.assertEqual(
            [call for call in self.calls.read_text().splitlines() if call != "nom"][:6],
            [
                "nix path-info --derivation .#nixosConfigurations.server.config.system.build.toplevel",
                "nix copy --substitute-on-destination --derivation --to ssh-ng://admin@server.example /nix/store/system.drv",
                "nix build --no-link --print-out-paths --store ssh-ng://admin@server.example /nix/store/system.drv^out --log-format internal-json -v",
                "nix path-info --derivation .#nixosConfigurations.server.pkgs.nvd",
                "nix copy --substitute-on-destination --derivation --to ssh-ng://admin@server.example /nix/store/nvd.drv",
                "nix build --no-link --print-out-paths --store ssh-ng://admin@server.example /nix/store/nvd.drv^out --log-format internal-json -v",
            ],
        )

    def test_a_failed_build_never_activates(self):
        (self.root / "bin" / "nix").write_text("#!/bin/sh\nexit 1\n")
        run = self.invoke("server")
        self.assertEqual(run.returncode, 1)
        self.assertIn("build failed", run.stderr)
        self.assertFalse(self.log.exists())

    def test_without_a_terminal_it_needs_yes(self):
        run = self.invoke("server", yes=False)
        self.assertEqual(run.returncode, 1)
        self.assertIn("--yes", run.stderr)
        self.assertFalse(self.calls.exists())


class DiffInventoryTest(unittest.TestCase):
    def test_command_collection_rejects_partial_find_output(self):
        with tempfile.TemporaryDirectory() as root:
            first = Path(root) / "first"
            second = Path(root) / "second"
            first.mkdir()
            second.mkdir()

            def run_shell(_argv, *, input):
                find_stub = f'''find() {{
  case "$2" in
    {first}) return 7 ;;
    {second}) printf 'remaining-tool\\n' ;;
  esac
}}
'''
                result = subprocess.run(["sh", "-s"], input=find_stub + input, capture_output=True, text=True)
                if result.returncode:
                    raise nstdl.Failure("collector failed")
                return result.stdout

            with mock.patch.object(nstdl, "run", side_effect=run_shell):
                with self.assertRaises(nstdl.Failure):
                    nstdl.commands("host", [str(first), str(second)])

    def test_home_generation_uses_user_field_not_escaped_unit_name(self):
        generation = f"/nix/store/{'a' * 32}-home-manager-generation"
        output = f"home-manager-alice\\x2dops.service\talice-ops\t/nix/store/setup-env {generation}\n"
        with mock.patch.object(nstdl, "host_script", return_value=output):
            self.assertEqual(nstdl.home_generations("host", "/run/current-system", "nixos"), {"alice-ops": generation})

    def test_unparseable_home_unit_is_reported(self):
        with mock.patch.object(nstdl, "host_script", return_value="home-manager-admin.service\tadmin\t/no-generation\n"):
            with self.assertRaises(nstdl.Failure):
                nstdl.home_generations("host", "/run/current-system", "nixos")

    def test_system_command_removal_is_visible_even_when_home_keeps_it(self):
        generation = f"/nix/store/{'a' * 32}-home-manager-generation"
        def fake_run(argv, **_kwargs):
            if "readlink" in argv:
                return "/nix/store/old-system\n" if "/run/current-system" in argv else "/nix/store/home-path\n"
            return ""

        def fake_commands(_target, paths):
            if len(paths) == 1:
                return {"tool"} if paths[0].startswith("/nix/store/old-system") else set()
            return {"tool"}

        with mock.patch.object(nstdl, "run", side_effect=fake_run), \
             mock.patch.object(nstdl, "home_generations", return_value={"admin": generation}), \
             mock.patch.object(nstdl, "commands", side_effect=fake_commands), \
             mock.patch.object(nstdl.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)), \
             mock.patch.object(sys, "stderr", new_callable=io.StringIO) as stderr:
            nstdl.show_diff("host", "server", "/nix/store/system", False, "/nix/store/nvd/bin/nvd")
        self.assertIn("System PATH commands: -tool; +(none)", stderr.getvalue())
        self.assertIn("admin: -(none); +(none)", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
