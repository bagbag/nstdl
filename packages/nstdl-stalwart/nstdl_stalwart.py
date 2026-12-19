"""Declarative Stalwart Mail Server provisioner (`services.nstdl.stalwart`).

Reconciles a Stalwart 1.3+ instance against a declarative spec without ever
deleting data-bearing domains or mailboxes:

1. Validates all credential files are non-empty before touching Stalwart, and
   verifies the target loopback endpoint is Stalwart (`GET /.well-known/jmap`
   returning 307 -> `/jmap/session`) before sending authentication.
2. Locks undeclared User accounts (clearing credentials, roles, permissions,
   memberships, and aliases) and clears aliases on undeclared Group accounts
   before upserts so alias handoffs succeed in one run. Resource accounts are
   left untouched.
3. Applies the declarative plan via `stalwart-cli apply --stdin` (`reconcile`
   on stateless infrastructure, `upsert` on domains/groups/users without
   touching credentials).
4. Patches only `@type == "Password"` entries in each declared User's
   `credentials` map via JSON-pointer stdin updates so user-managed 2FA
   (`otpUrl`), passkeys, app passwords, and API keys survive every deploy.
5. Disables undeclared domains (`enable: false`) without deleting mailboxes.
6. Triggers a final `ReloadSettings` action.
"""

import argparse
import http.client
import json
import os
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path

EXIT_FAILURE = 1


class Failure(Exception):
    pass


def read_credential(credentials_dir: Path, cred_id: str) -> str:
    path = credentials_dir / cred_id
    if not path.is_file():
        raise Failure(f"missing credential file '{cred_id}'")
    value = path.read_text(encoding="utf-8").rstrip("\r\n")
    if not value:
        raise Failure(f"credential '{cred_id}' is empty")
    return value


def probe_stalwart_jmap(url: str, timeout: float = 2.0) -> bool:
    parsed = urllib.parse.urlparse(url)
    host = parsed.hostname
    if not host:
        raise Failure(f"invalid Stalwart URL: {url}")
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    conn_cls = (
        http.client.HTTPSConnection
        if parsed.scheme == "https"
        else http.client.HTTPConnection
    )
    conn = conn_cls(host, port, timeout=timeout)
    try:
        conn.request("GET", "/.well-known/jmap")
        resp = conn.getresponse()
        resp.read()
        location = resp.getheader("Location") or ""
        return resp.status == 307 and location == "/jmap/session"
    except OSError:
        return False
    finally:
        conn.close()


def wait_for_stalwart(url: str, timeout_seconds: int = 60, sleep_fn=time.sleep, probe_fn=probe_stalwart_jmap) -> None:
    deadline = time.monotonic() + timeout_seconds
    while True:
        if probe_fn(url):
            return
        if time.monotonic() >= deadline:
            raise Failure(
                f"{url}/.well-known/jmap did not return Stalwart's expected "
                f"307 -> /jmap/session within {timeout_seconds}s"
            )
        sleep_fn(1)


class StalwartCli:
    def __init__(self, binary: str, url: str, user: str, password: str, runner=subprocess.run):
        self.binary = binary
        self.url = url
        self.user = user
        self.password = password
        self.runner = runner

    def _run(self, args: list[str], stdin_text: str | None = None) -> str:
        env = dict(os.environ)
        env["STALWART_URL"] = self.url
        env["STALWART_USER"] = self.user
        env["STALWART_PASSWORD"] = self.password
        try:
            result = self.runner(
                [self.binary, "--no-color", *args],
                input=stdin_text,
                text=True,
                capture_output=True,
                env=env,
                timeout=120,
            )
        except subprocess.TimeoutExpired as exc:
            raise Failure(f"stalwart-cli {' '.join(args)} timed out after {exc.timeout}s") from exc
        if result.returncode != 0:
            detail = (result.stderr or result.stdout or "").strip()
            raise Failure(f"stalwart-cli {' '.join(args)} failed (exit {result.returncode}): {detail}")
        return result.stdout

    def query(self, obj: str) -> list[dict]:
        out = self._run(["query", obj, "--json"])
        items = []
        for line in out.splitlines():
            line = line.strip()
            if line:
                items.append(json.loads(line))
        return items

    def get(self, obj: str, obj_id: str) -> dict:
        out = self._run(["get", obj, obj_id, "--json"])
        return json.loads(out)

    def update(self, obj: str, obj_id: str, patch: dict) -> None:
        self._run(["update", obj, obj_id, "--stdin"], stdin_text=json.dumps(patch))

    def apply(self, operations: list[dict]) -> str:
        ndjson = "\n".join(json.dumps(op, separators=(",", ":")) for op in operations) + "\n"
        return self._run(["apply", "--stdin"], stdin_text=ndjson)


def extract_alias_emails(account: dict, domain_id_to_name: dict[str, str]) -> set[str]:
    aliases = account.get("aliases") or {}
    result: set[str] = set()
    if isinstance(aliases, dict):
        entries = aliases.values()
    elif isinstance(aliases, list):
        entries = aliases
    else:
        return result
    for alias in entries:
        if not isinstance(alias, dict):
            continue
        local = alias.get("name")
        dom_id = alias.get("domainId")
        if local and dom_id and dom_id in domain_id_to_name:
            result.add(f"{local.lower()}@{domain_id_to_name[dom_id]}")
    return result


def build_password_patch(credentials: dict | None, new_secret: str | None) -> dict | None:
    """Return a targeted JSON-pointer patch for `@type == "Password"` entries
    only, leaving `otpUrl`, `Passkey`, `AppPassword`, and `ApiKey` untouched."""
    creds = credentials if isinstance(credentials, dict) else {}
    password_keys = sorted(
        (k for k, v in creds.items() if isinstance(v, dict) and v.get("@type") == "Password"),
        key=lambda k: (0, int(k)) if k.isdigit() else (1, k),
    )

    if new_secret is None:
        if not password_keys:
            return None
        return {f"credentials/{k}": None for k in password_keys}

    if password_keys:
        primary = password_keys[0]
        patch: dict[str, object] = {f"credentials/{primary}/secret": new_secret}
        for dup in password_keys[1:]:
            patch[f"credentials/{dup}"] = None
        return patch

    used_indices = {int(k) for k in creds if k.isdigit()}
    next_idx = 0
    while next_idx in used_indices:
        next_idx += 1
    return {
        f"credentials/{next_idx}": {
            "@type": "Password",
            "secret": new_secret,
        }
    }


def provision(spec: dict, credentials_dir: Path, url: str, cli_binary: str, *, wait_fn=wait_for_stalwart, cli_factory=StalwartCli, log_stream=sys.stderr) -> None:
    provision_user = spec["provisionUser"].lower()
    declared_domains = {d.lower() for d in spec["domains"]}
    declared_groups: dict[str, dict] = {k.lower(): v for k, v in spec["groups"].items()}
    declared_users: dict[str, dict] = {k.lower(): v for k, v in spec["users"].items()}

    # Pre-flight: load and validate every credential file before contacting Stalwart.
    provision_password = read_credential(credentials_dir, "provision-password")
    user_passwords: dict[str, str | None] = {}
    for email, user_cfg in sorted(declared_users.items()):
        if not user_cfg.get("managePassword", True):
            continue
        cred_id = user_cfg.get("credentialId")
        if cred_id is not None:
            user_passwords[email] = read_credential(credentials_dir, cred_id)
        else:
            user_passwords[email] = None

    # Verify the target endpoint is Stalwart before sending Basic Auth.
    wait_fn(url)

    cli = cli_factory(cli_binary, url, provision_user, provision_password)

    # Pre-fetch domains so we can resolve alias domainIds for alias-transfer detection.
    existing_domains = cli.query("Domain")
    domain_id_to_name = {
        d["id"]: d["name"].lower()
        for d in existing_domains
        if "id" in d and "name" in d
    }

    declared_aliases_by_account: dict[str, set[str]] = {}
    for email, grp_cfg in declared_groups.items():
        declared_aliases_by_account[email] = {a.lower() for a in grp_cfg.get("aliases", [])}
    for email, usr_cfg in declared_users.items():
        declared_aliases_by_account[email] = {a.lower() for a in usr_cfg.get("aliases", [])}
    all_claimed_emails = (
        set(declared_users)
        | set(declared_groups)
        | {provision_user}
        | set().union(*declared_aliases_by_account.values())
    )

    # Step 1: Lock undeclared User/Group accounts and clear moving aliases BEFORE upsert.
    for summary in cli.query("Account"):
        acct_id = summary.get("id")
        email = (summary.get("emailAddress") or "").lower()
        if not acct_id or email == provision_user:
            continue
        full = cli.get("Account", acct_id)
        acct_type = full.get("@type")

        if acct_type == "User" and email not in declared_users:
            already_locked = (
                not full.get("credentials")
                and not full.get("aliases")
                and not full.get("memberGroupIds")
                and full.get("roles") == {"@type": "User"}
                and full.get("permissions") in (None, {"@type": "Inherit"})
            )
            if not already_locked:
                cli.update(
                    "Account",
                    acct_id,
                    {
                        "credentials": {},
                        "roles": {"@type": "User"},
                        "permissions": {"@type": "Inherit"},
                        "memberGroupIds": {},
                        "aliases": {},
                    },
                )
                print(
                    f"nstdl-stalwart: locked undeclared user {email} (id={acct_id}; "
                    f"mailbox preserved — delete manually with 'stalwart-cli delete Account {acct_id}' if retired)",
                    file=log_stream,
                )
        elif acct_type == "Group" and email not in declared_groups:
            if full.get("aliases"):
                cli.update("Account", acct_id, {"aliases": {}})
                print(
                    f"nstdl-stalwart: cleared aliases on undeclared group {email} (id={acct_id}; mailbox preserved)",
                    file=log_stream,
                )
        elif acct_type in ("User", "Group"):
            existing_aliases = extract_alias_emails(full, domain_id_to_name)
            target_aliases = declared_aliases_by_account.get(email, set())
            moving_aliases = (existing_aliases - target_aliases) & all_claimed_emails
            if moving_aliases:
                cli.update("Account", acct_id, {"aliases": {}})

    # Step 2: Apply declarative plan (stateless reconciles + Domain/Account upserts without credentials).
    apply_out = cli.apply(spec["plan"])
    if apply_out.strip():
        print(apply_out.strip(), file=log_stream)

    # Step 3: Reconcile Password credentials only (preserving otpUrl, Passkey, AppPassword, ApiKey).
    accounts_by_email = {
        (item.get("emailAddress") or "").lower(): item["id"]
        for item in cli.query("Account")
        if item.get("id") and item.get("emailAddress")
    }
    for email in sorted(declared_users):
        if not declared_users[email].get("managePassword", True):
            continue
        acct_id = accounts_by_email.get(email)
        if not acct_id:
            raise Failure(f"declared user '{email}' not found after apply")
        full = cli.get("Account", acct_id)
        patch = build_password_patch(full.get("credentials"), user_passwords[email])
        if patch is not None:
            cli.update("Account", acct_id, patch)

    # Step 4: Disable undeclared domains without deleting stored mailboxes.
    for dom in cli.query("Domain"):
        dom_id = dom.get("id")
        dom_name = (dom.get("name") or "").lower()
        if not dom_id or dom_name in declared_domains:
            continue
        if dom.get("enable", True):
            cli.update("Domain", dom_id, {"enable": False})
            print(
                f"nstdl-stalwart: disabled undeclared domain {dom_name} (id={dom_id}; mailboxes preserved)",
                file=log_stream,
            )

    # Step 5: Final ReloadSettings action.
    cli.apply([{"@type": "create", "object": "Action", "value": {"reload": {"@type": "ReloadSettings"}}}])


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="nstdl-stalwart")
    sub = parser.add_subparsers(dest="command", required=True)
    prov = sub.add_parser("provision", help="Apply declarative Stalwart spec")
    prov.add_argument("--spec", required=True, type=Path)
    prov.add_argument("--url", required=True)
    prov.add_argument("--credentials-dir", type=Path, default=None)
    args = parser.parse_args(argv)

    cli_binary = os.environ.get("NSTDL_STALWART_CLI", "stalwart-cli")
    try:
        creds_dir = args.credentials_dir
        if creds_dir is None:
            env_dir = os.environ.get("CREDENTIALS_DIRECTORY")
            if not env_dir:
                raise Failure("CREDENTIALS_DIRECTORY is not set and --credentials-dir was not provided")
            creds_dir = Path(env_dir)
        spec = json.loads(args.spec.read_text(encoding="utf-8"))
        provision(spec, creds_dir, args.url, cli_binary)
    except Failure as exc:
        print(f"nstdl-stalwart: {exc}", file=sys.stderr)
        return EXIT_FAILURE
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
