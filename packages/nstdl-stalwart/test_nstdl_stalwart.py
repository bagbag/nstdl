import io
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import nstdl_stalwart as mod


class FakeCli:
    def __init__(self, domains, accounts):
        self.domains = {d["id"]: dict(d) for d in domains}
        self.accounts = {a["id"]: dict(a) for a in accounts}
        self.calls = []
        self.next_id = 100

    def query(self, obj):
        self.calls.append(("query", obj))
        if obj == "Domain":
            return [dict(d) for d in self.domains.values()]
        if obj == "Account":
            return [
                {"id": a["id"], "emailAddress": a["emailAddress"]}
                for a in self.accounts.values()
            ]
        raise AssertionError(f"unexpected query {obj}")

    def get(self, obj, obj_id):
        self.calls.append(("get", obj, obj_id))
        if obj == "Account":
            return dict(self.accounts[obj_id])
        raise AssertionError(f"unexpected get {obj} {obj_id}")

    def update(self, obj, obj_id, patch):
        self.calls.append(("update", obj, obj_id, patch))
        if obj == "Domain":
            self.domains[obj_id].update(patch)
            return
        if obj == "Account":
            acct = self.accounts[obj_id]
            for k, v in patch.items():
                if "/" in k:
                    parts = k.split("/")
                    if parts[0] == "credentials":
                        creds = dict(acct.get("credentials") or {})
                        if len(parts) == 2:
                            if v is None:
                                creds.pop(parts[1], None)
                            else:
                                creds[parts[1]] = v
                        elif len(parts) == 3:
                            entry = dict(creds.get(parts[1]) or {})
                            entry[parts[2]] = v
                            creds[parts[1]] = entry
                        acct["credentials"] = creds
                else:
                    acct[k] = v
            return
        raise AssertionError(f"unexpected update {obj}")

    def apply(self, operations):
        self.calls.append(("apply", operations))
        for op in operations:
            if op.get("object") == "Account" and op.get("@type") == "upsert":
                domain_map = {
                    f"#domain-{d['name']}": d["id"] for d in self.domains.values()
                }
                for val in op["value"].values():
                    dom_id = domain_map.get(val["domainId"], "dom-1")
                    dom_name = self.domains[dom_id]["name"]
                    email = f"{val['name']}@{dom_name}"
                    existing = next(
                        (a for a in self.accounts.values() if a["emailAddress"] == email),
                        None,
                    )
                    if existing is None:
                        aid = f"a{self.next_id}"
                        self.next_id += 1
                        self.accounts[aid] = {
                            "id": aid,
                            "@type": val["@type"],
                            "emailAddress": email,
                            "name": val["name"],
                            "domainId": dom_id,
                            "aliases": val.get("aliases", {}),
                            "credentials": {},
                        }
                    else:
                        existing["aliases"] = val.get("aliases", {})
        return "Done"


class TestBuildPasswordPatch(unittest.TestCase):
    def test_updates_only_secret_preserving_otp_and_secondary_factors(self):
        creds = {
            "0": {"@type": "Passkey", "keyId": "pk1"},
            "1": {"@type": "Password", "secret": "$old", "otpUrl": "otpauth://totp/x"},
            "2": {"@type": "AppPassword", "description": "Mail.app"},
            "3": {"@type": "ApiKey", "description": "CI"},
        }
        patch = mod.build_password_patch(creds, "$new")
        self.assertEqual(patch, {"credentials/1/secret": "$new"})

    def test_removes_duplicate_passwords_while_preserving_other_types(self):
        creds = {
            "0": {"@type": "Password", "secret": "$a"},
            "1": {"@type": "AppPassword", "description": "App"},
            "2": {"@type": "Password", "secret": "$b"},
        }
        patch = mod.build_password_patch(creds, "$new")
        self.assertEqual(
            patch,
            {"credentials/0/secret": "$new", "credentials/2": None},
        )

    def test_inserts_at_first_unused_index_when_no_password_exists(self):
        creds = {
            "0": {"@type": "Passkey", "keyId": "pk1"},
            "2": {"@type": "AppPassword", "description": "App"},
        }
        patch = mod.build_password_patch(creds, "$new")
        self.assertEqual(
            patch,
            {"credentials/1": {"@type": "Password", "secret": "$new"}},
        )

    def test_removes_only_password_when_secret_is_none(self):
        creds = {
            "0": {"@type": "Password", "secret": "$a"},
            "1": {"@type": "Passkey", "keyId": "pk1"},
        }
        patch = mod.build_password_patch(creds, None)
        self.assertEqual(patch, {"credentials/0": None})

    def test_noop_when_passwordless_and_no_password_exists(self):
        creds = {"0": {"@type": "Passkey", "keyId": "pk1"}}
        self.assertIsNone(mod.build_password_patch(creds, None))

    def test_always_patches_secret_even_when_redacted(self):
        creds = {
            "0": {"@type": "Password", "secret": "****", "otpUrl": "****"},
            "1": {"@type": "AppPassword", "description": "App"},
        }
        self.assertEqual(mod.build_password_patch(creds, "****"), {"credentials/0/secret": "****"})


class TestStalwartCli(unittest.TestCase):
    def test_timeout_raises_failure(self):
        def timeout_runner(*_args, **_kwargs):
            raise subprocess.TimeoutExpired(cmd=["stalwart-cli"], timeout=120)

        cli = mod.StalwartCli("stalwart-cli", "http://127.0.0.1:8080", "u", "p", runner=timeout_runner)
        with self.assertRaises(mod.Failure):
            cli.query("Domain")


class TestWaitForStalwart(unittest.TestCase):
    def test_retries_until_probe_succeeds(self):
        results = iter([False, False, True])
        sleeps = []
        mod.wait_for_stalwart(
            "http://127.0.0.1:8080",
            timeout_seconds=10,
            sleep_fn=sleeps.append,
            probe_fn=lambda _url: next(results),
        )
        self.assertEqual(sleeps, [1, 1])

    def test_raises_on_timeout(self):
        with self.assertRaises(mod.Failure):
            mod.wait_for_stalwart(
                "http://127.0.0.1:8080",
                timeout_seconds=0,
                sleep_fn=lambda _s: None,
                probe_fn=lambda _url: False,
            )


class TestProvisionFlow(unittest.TestCase):
    def _write_creds(self, tmp: Path, mapping: dict[str, str]):
        for k, v in mapping.items():
            (tmp / k).write_text(v, encoding="utf-8")

    def test_empty_credential_fails_before_touching_stalwart(self):
        with tempfile.TemporaryDirectory() as td:
            cdir = Path(td)
            self._write_creds(cdir, {"provision-password": "prov\n", "pw-1": "\n"})
            spec = {
                "provisionUser": "provision@example.com",
                "domains": ["example.com"],
                "groups": {},
                "users": {"alice@example.com": {"credentialId": "pw-1", "aliases": []}},
                "plan": [],
            }
            called = []
            with self.assertRaises(mod.Failure):
                mod.provision(
                    spec,
                    cdir,
                    "http://127.0.0.1:8080",
                    "stalwart-cli",
                    wait_fn=lambda url: called.append(url),
                )
            self.assertEqual(called, [])

    def test_lockout_alias_transfer_resource_preservation_and_domain_disable(self):
        with tempfile.TemporaryDirectory() as td:
            cdir = Path(td)
            self._write_creds(
                cdir,
                {
                    "provision-password": "prov-pw\n",
                    "pw-alice": "$argon2id$alice\n",
                },
            )
            fake = FakeCli(
                domains=[
                    {"id": "d1", "name": "example.com", "enable": True},
                    {"id": "d2", "name": "retired.example", "enable": True},
                ],
                accounts=[
                    {
                        "id": "p1",
                        "@type": "User",
                        "emailAddress": "provision@example.com",
                        "credentials": {"0": {"@type": "Password", "secret": "prov-pw"}},
                    },
                    {
                        "id": "u-old",
                        "@type": "User",
                        "emailAddress": "old@example.com",
                        "roles": {"@type": "Admin"},
                        "aliases": {"0": {"name": "postmaster", "domainId": "d1"}},
                        "credentials": {
                            "0": {"@type": "Password", "secret": "$old"},
                            "1": {"@type": "Passkey", "keyId": "k"},
                        },
                    },
                    {
                        "id": "u-alice",
                        "@type": "User",
                        "emailAddress": "alice@example.com",
                        "aliases": {},
                        "credentials": {
                            "0": {"@type": "Password", "secret": "$prev", "otpUrl": "otpauth://totp/alice"},
                            "1": {"@type": "AppPassword", "description": "Phone"},
                        },
                    },
                    {
                        "id": "u-oidc",
                        "@type": "User",
                        "emailAddress": "oidc@example.com",
                        "aliases": {},
                        "credentials": {
                            "0": {"@type": "Password", "secret": "$remove-me"},
                            "1": {"@type": "Passkey", "keyId": "pk-oidc"},
                        },
                    },
                    {
                        "id": "g-old",
                        "@type": "Group",
                        "emailAddress": "oldgrp@example.com",
                        "aliases": {"0": {"name": "legacy", "domainId": "d1"}},
                    },
                    {
                        "id": "r-room",
                        "@type": "Resource",
                        "emailAddress": "room1@example.com",
                    },
                ],
            )
            spec = {
                "provisionUser": "provision@example.com",
                "domains": ["example.com"],
                "groups": {},
                "users": {
                    "alice@example.com": {
                        "credentialId": "pw-alice",
                        "aliases": ["postmaster@example.com"],
                    },
                    "oidc@example.com": {
                        "credentialId": None,
                        "aliases": [],
                    },
                },
                "plan": [
                    {
                        "@type": "upsert",
                        "object": "Account",
                        "matchOn": ["name", "domainId"],
                        "value": {
                            "user-alice": {
                                "@type": "User",
                                "name": "alice",
                                "domainId": "#domain-example.com",
                                "aliases": {"0": {"name": "postmaster", "domainId": "#domain-example.com"}},
                            },
                            "user-oidc": {
                                "@type": "User",
                                "name": "oidc",
                                "domainId": "#domain-example.com",
                                "aliases": {},
                            },
                        },
                    }
                ],
            }
            logs = io.StringIO()
            mod.provision(
                spec,
                cdir,
                "http://127.0.0.1:8080",
                "stalwart-cli",
                wait_fn=lambda _url: None,
                cli_factory=lambda *_args: fake,
                log_stream=logs,
            )

            # 1. Undeclared user locked out BEFORE apply; mailbox not deleted.
            lock_idx = next(
                i for i, c in enumerate(fake.calls)
                if c[0] == "update" and c[1] == "Account" and c[2] == "u-old"
            )
            apply_idx = next(i for i, c in enumerate(fake.calls) if c[0] == "apply")
            self.assertLess(lock_idx, apply_idx)
            self.assertEqual(fake.accounts["u-old"]["credentials"], {})
            self.assertEqual(fake.accounts["u-old"]["roles"], {"@type": "User"})
            self.assertEqual(fake.accounts["u-old"]["aliases"], {})

            # 2. Undeclared group had aliases cleared; Resource untouched; provision untouched.
            self.assertEqual(fake.accounts["g-old"]["aliases"], {})
            self.assertFalse(any(c[0] == "update" and c[2] == "r-room" for c in fake.calls))
            self.assertFalse(any(c[0] == "update" and c[2] == "p1" for c in fake.calls))

            # 3. Alice's password rotated while preserving otpUrl & AppPassword.
            self.assertEqual(fake.accounts["u-alice"]["credentials"]["0"]["secret"], "$argon2id$alice")
            self.assertEqual(fake.accounts["u-alice"]["credentials"]["0"]["otpUrl"], "otpauth://totp/alice")
            self.assertEqual(fake.accounts["u-alice"]["credentials"]["1"]["@type"], "AppPassword")

            # 4. OIDC user's old password removed while preserving Passkey.
            self.assertNotIn("0", fake.accounts["u-oidc"]["credentials"])
            self.assertEqual(fake.accounts["u-oidc"]["credentials"]["1"]["@type"], "Passkey")

            # 5. Undeclared domain disabled, not deleted.
            self.assertFalse(fake.domains["d2"]["enable"])
            self.assertTrue(fake.domains["d1"]["enable"])

            # 6. Final operation is ReloadSettings.
            self.assertEqual(fake.calls[-1][0], "apply")
            self.assertEqual(
                fake.calls[-1][1],
                [{"@type": "create", "object": "Action", "value": {"reload": {"@type": "ReloadSettings"}}}],
            )

    def test_declared_to_declared_alias_transfer_clears_previous_holder_before_apply(self):
        with tempfile.TemporaryDirectory() as td:
            cdir = Path(td)
            self._write_creds(cdir, {"provision-password": "prov-pw\n"})
            fake = FakeCli(
                domains=[{"id": "d1", "name": "example.com", "enable": True}],
                accounts=[
                    {
                        "id": "p1",
                        "@type": "User",
                        "emailAddress": "provision@example.com",
                        "credentials": {"0": {"@type": "Password", "secret": "prov-pw"}},
                    },
                    {
                        "id": "u-a",
                        "@type": "User",
                        "emailAddress": "alice@example.com",
                        "aliases": {"0": {"name": "support", "domainId": "d1"}},
                        "credentials": {},
                    },
                    {
                        "id": "u-b",
                        "@type": "User",
                        "emailAddress": "bob@example.com",
                        "aliases": {},
                        "credentials": {},
                    },
                ],
            )
            spec = {
                "provisionUser": "provision@example.com",
                "domains": ["example.com"],
                "groups": {},
                "users": {
                    "alice@example.com": {"credentialId": None, "aliases": []},
                    "bob@example.com": {"credentialId": None, "aliases": ["support@example.com"]},
                },
                "plan": [
                    {
                        "@type": "upsert",
                        "object": "Account",
                        "matchOn": ["name", "domainId"],
                        "value": {
                            "user-a": {
                                "@type": "User",
                                "name": "alice",
                                "domainId": "#domain-example.com",
                                "aliases": {},
                            },
                            "user-b": {
                                "@type": "User",
                                "name": "bob",
                                "domainId": "#domain-example.com",
                                "aliases": {"0": {"name": "support", "domainId": "#domain-example.com"}},
                            },
                        },
                    }
                ],
            }
            mod.provision(
                spec,
                cdir,
                "http://127.0.0.1:8080",
                "stalwart-cli",
                wait_fn=lambda _url: None,
                cli_factory=lambda *_args: fake,
                log_stream=io.StringIO(),
            )
            clear_idx = next(
                i for i, c in enumerate(fake.calls)
                if c == ("update", "Account", "u-a", {"aliases": {}})
            )
            apply_idx = next(i for i, c in enumerate(fake.calls) if c[0] == "apply")
            self.assertLess(clear_idx, apply_idx)
            self.assertEqual(fake.accounts["u-a"]["aliases"], {})
            self.assertEqual(
                fake.accounts["u-b"]["aliases"],
                {"0": {"name": "support", "domainId": "#domain-example.com"}},
            )

    def test_idempotent_rerun_skips_already_locked_user(self):
        with tempfile.TemporaryDirectory() as td:
            cdir = Path(td)
            self._write_creds(cdir, {"provision-password": "prov-pw\n", "pw-alice": "$argon2id$same\n"})
            fake = FakeCli(
                domains=[{"id": "d1", "name": "example.com", "enable": True}],
                accounts=[
                    {
                        "id": "p1",
                        "@type": "User",
                        "emailAddress": "provision@example.com",
                        "credentials": {"0": {"@type": "Password", "secret": "****"}},
                    },
                    {
                        "id": "u-locked",
                        "@type": "User",
                        "emailAddress": "retired@example.com",
                        "credentials": {},
                        "aliases": {},
                        "memberGroupIds": {},
                        "roles": {"@type": "User"},
                        "permissions": {"@type": "Inherit"},
                    },
                    {
                        "id": "u-alice",
                        "@type": "User",
                        "emailAddress": "alice@example.com",
                        "aliases": {},
                        "credentials": {"0": {"@type": "Password", "secret": "****", "otpUrl": "****"}},
                    },
                ],
            )
            spec = {
                "provisionUser": "provision@example.com",
                "domains": ["example.com"],
                "groups": {},
                "users": {"alice@example.com": {"credentialId": "pw-alice", "aliases": []}},
                "plan": [],
            }
            mod.provision(
                spec,
                cdir,
                "http://127.0.0.1:8080",
                "stalwart-cli",
                wait_fn=lambda _url: None,
                cli_factory=lambda *_args: fake,
                log_stream=io.StringIO(),
            )
            self.assertFalse(any(c[0] == "update" and c[2] == "u-locked" for c in fake.calls))
            self.assertEqual(
                fake.accounts["u-alice"]["credentials"]["0"],
                {"@type": "Password", "secret": "$argon2id$same", "otpUrl": "****"},
            )

    def test_unmanaged_password_leaves_user_password_untouched(self):
        with tempfile.TemporaryDirectory() as td:
            cdir = Path(td)
            self._write_creds(cdir, {"provision-password": "prov-pw\n"})
            fake = FakeCli(
                domains=[{"id": "d1", "name": "example.com", "enable": True}],
                accounts=[
                    {
                        "id": "p1",
                        "@type": "User",
                        "emailAddress": "provision@example.com",
                        "credentials": {"0": {"@type": "Password", "secret": "****"}},
                    },
                    {
                        "id": "u-self",
                        "@type": "User",
                        "emailAddress": "self@example.com",
                        "aliases": {},
                        "credentials": {
                            "0": {"@type": "Password", "secret": "$user-chosen", "otpUrl": "****"},
                        },
                    },
                ],
            )
            spec = {
                "provisionUser": "provision@example.com",
                "domains": ["example.com"],
                "groups": {},
                "users": {
                    "self@example.com": {
                        "managePassword": False,
                        "credentialId": None,
                        "aliases": [],
                    }
                },
                "plan": [],
            }
            mod.provision(
                spec,
                cdir,
                "http://127.0.0.1:8080",
                "stalwart-cli",
                wait_fn=lambda _url: None,
                cli_factory=lambda *_args: fake,
                log_stream=io.StringIO(),
            )
            self.assertFalse(any(c[0] == "update" and c[2] == "u-self" for c in fake.calls))
            self.assertEqual(
                fake.accounts["u-self"]["credentials"]["0"]["secret"],
                "$user-chosen",
            )


class TestMainCli(unittest.TestCase):
    def test_fails_when_neither_flag_nor_env_provides_credentials_dir(self):
        with tempfile.TemporaryDirectory() as td:
            spec_path = Path(td) / "spec.json"
            spec_path.write_text("{}", encoding="utf-8")
            with mock.patch.dict(os.environ, {}, clear=True):
                rc = mod.main(["provision", "--spec", str(spec_path), "--url", "http://127.0.0.1:8080"])
            self.assertEqual(rc, mod.EXIT_FAILURE)

    def test_reads_credentials_directory_from_env(self):
        with tempfile.TemporaryDirectory() as td:
            spec_path = Path(td) / "spec.json"
            spec_path.write_text("{}", encoding="utf-8")
            seen = []
            with mock.patch.dict(os.environ, {"CREDENTIALS_DIRECTORY": td}, clear=True):
                with mock.patch.object(mod, "provision", side_effect=lambda spec, cdir, url, cli: seen.append((cdir, url))):
                    rc = mod.main(["provision", "--spec", str(spec_path), "--url", "http://127.0.0.1:8080"])
            self.assertEqual(rc, 0)
            self.assertEqual(seen, [(Path(td), "http://127.0.0.1:8080")])


if __name__ == "__main__":
    unittest.main()
