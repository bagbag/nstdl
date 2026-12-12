"""Host-local generated secrets for NixOS (`nstdl.secrets.local`).

Reads the host's manifest ($NSTDL_LOCAL_SECRETS_MANIFEST), creates missing
secret files atomically under `/var/lib/nstdl-secrets` without overwriting
existing values, checks format/length drift without printing secret values,
and rotates secrets declaring `rotate = true` followed by `systemctl
try-restart` on their declared `restartServices`.
"""

import argparse
import base64
import grp
import json
import os
import pwd
import secrets
import stat
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

EXIT_FAILURE = 1
EXIT_DRIFT = 3

DIGITS = "0123456789"
HEX_CHARS = set(DIGITS + "abcdefABCDEF")
LOWER = "abcdefghijklmnopqrstuvwxyz"
UPPER = LOWER.upper()
ALPHABETS = {
    "alphanumeric": UPPER + LOWER + DIGITS,
    "alphanumeric-lowercase": LOWER + DIGITS,
}


class Failure(Exception):
    pass


@dataclass(frozen=True)
class LocalSecret:
    name: str
    format: str
    bytes: int | None
    length: int | None
    owner: str
    group: str
    mode: str
    rotate: bool
    restart_services: tuple[str, ...]

    @property
    def mode_int(self) -> int:
        return int(self.mode, 8)


class Manifest:
    def __init__(self, path: str):
        data = json.loads(Path(path).read_text())
        self.directory = Path(data["directory"])
        self.items = {
            name: LocalSecret(
                name=name,
                format=item["format"],
                bytes=item["bytes"],
                length=item["length"],
                owner=item["owner"],
                group=item["group"],
                mode=item["mode"],
                rotate=item["rotate"],
                restart_services=tuple(item["restartServices"]),
            )
            for name, item in sorted(data["items"].items())
        }


def random_value(format: str, byte_count: int | None, length: int | None) -> str:
    """Byte formats encode exactly `byte_count` random bytes; character formats
    draw `length` characters uniformly from their alphabet."""
    match format:
        case "hex":
            return secrets.token_bytes(byte_count).hex()
        case "base64":
            return base64.b64encode(secrets.token_bytes(byte_count)).decode()
        case "base64url":
            return base64.urlsafe_b64encode(secrets.token_bytes(byte_count)).decode()
    return "".join(secrets.choice(ALPHABETS[format]) for _ in range(length))


def matches_declared(value: str, item: LocalSecret) -> bool:
    """Whether an existing secret matches the declared format and size."""
    if not value or value.endswith(("\n", "\r")):
        return False
    match item.format:
        case "hex":
            return len(value) == item.bytes * 2 and all(char in HEX_CHARS for char in value)
        case "base64":
            try:
                decoded = base64.b64decode(value, validate=True)
            except ValueError:
                return False
            return len(decoded) == item.bytes and base64.b64encode(decoded).decode() == value
        case "base64url":
            try:
                decoded = base64.urlsafe_b64decode(value.encode("ascii"))
            except (UnicodeEncodeError, ValueError):
                return False
            return len(decoded) == item.bytes and base64.urlsafe_b64encode(decoded).decode() == value
    alphabet = ALPHABETS[item.format]
    return len(value) == item.length and all(char in alphabet for char in value)


def resolve_ids(owner: str, group: str) -> tuple[int, int]:
    try:
        uid = pwd.getpwnam(owner).pw_uid
    except KeyError:
        raise Failure(f"unknown user '{owner}'") from None
    try:
        gid = grp.getgrnam(group).gr_gid
    except KeyError:
        raise Failure(f"unknown group '{group}'") from None
    return uid, gid


def ensure_directory(directory: Path) -> None:
    if os.path.lexists(directory):
        if not stat.S_ISDIR(directory.lstat().st_mode):
            raise Failure(f"'{directory}' is not a directory")
    else:
        directory.mkdir(mode=0o711, parents=True, exist_ok=True)
    os.chmod(directory, 0o711)
    if os.geteuid() == 0:
        os.chown(directory, 0, 0)


def fsync_directory(directory: Path) -> None:
    fd = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def read_regular_text(path: Path) -> str:
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags)
    with os.fdopen(fd, "rb") as handle:
        return handle.read().decode("ascii")


def permissions_match(st: os.stat_result, item: LocalSecret) -> bool:
    if stat.S_IMODE(st.st_mode) != item.mode_int:
        return False
    if os.geteuid() == 0:
        uid, gid = resolve_ids(item.owner, item.group)
        if st.st_uid != uid or st.st_gid != gid:
            return False
    return True


def converge_permissions(path: Path, item: LocalSecret) -> None:
    if os.geteuid() == 0:
        uid, gid = resolve_ids(item.owner, item.group)
        st = path.lstat()
        if st.st_uid != uid or st.st_gid != gid:
            os.chown(path, uid, gid)
    if stat.S_IMODE(path.lstat().st_mode) != item.mode_int:
        os.chmod(path, item.mode_int)


def write_secret(directory: Path, item: LocalSecret, value: str, *, replace: bool) -> bool:
    """Writes VALUE to a private temporary file beside the target, applies
    ownership and mode on the open descriptor, fsyncs, then publishes atomically.
    When replace=False, returns False if the target already exists."""
    target = directory / item.name
    uid = gid = None
    if os.geteuid() == 0:
        uid, gid = resolve_ids(item.owner, item.group)
    previous_umask = os.umask(0o077)
    try:
        descriptor, temporary = tempfile.mkstemp(dir=directory, prefix=".nstdl-local.")
    finally:
        os.umask(previous_umask)
    try:
        with os.fdopen(descriptor, "wb") as output:
            output.write(value.encode("ascii"))
            output.flush()
            if uid is not None and gid is not None:
                os.fchown(output.fileno(), uid, gid)
            os.fchmod(output.fileno(), item.mode_int)
            os.fsync(output.fileno())
        if replace:
            os.replace(temporary, target)
            fsync_directory(directory)
            return True
        try:
            os.link(temporary, target)
            fsync_directory(directory)
            return True
        except FileExistsError:
            return False
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def sync(manifest: Manifest) -> int:
    ensure_directory(manifest.directory)
    for item in manifest.items.values():
        target = manifest.directory / item.name
        if os.path.lexists(target):
            if not stat.S_ISREG(target.lstat().st_mode):
                raise Failure(f"'{target}' is not a regular file")
            converge_permissions(target, item)
            continue
        value = random_value(item.format, item.bytes, item.length)
        if not write_secret(manifest.directory, item, value, replace=False):
            if not stat.S_ISREG(target.lstat().st_mode):
                raise Failure(f"'{target}' is not a regular file")
            converge_permissions(target, item)
    return 0


def status(manifest: Manifest, check: bool) -> int:
    drift = False
    dir_exists = os.path.lexists(manifest.directory)
    dir_drift = False
    if dir_exists:
        dir_st = manifest.directory.lstat()
        if not stat.S_ISDIR(dir_st.st_mode):
            raise Failure(f"'{manifest.directory}' is not a directory")
        if stat.S_IMODE(dir_st.st_mode) != 0o711 or (
            os.geteuid() == 0 and (dir_st.st_uid != 0 or dir_st.st_gid != 0)
        ):
            dir_drift = True
            drift = True

    rows = [("SECRET", "STATE", "OWNER", "MODE", "ROTATE")]
    for item in manifest.items.values():
        target = manifest.directory / item.name
        try:
            st = target.lstat()
        except FileNotFoundError:
            state = "missing: restart nstdl-local-secrets.service"
        else:
            if not stat.S_ISREG(st.st_mode):
                state = "not a regular file"
            else:
                try:
                    value = read_regular_text(target)
                except PermissionError:
                    raise
                except (OSError, UnicodeDecodeError):
                    value = ""
                if not matches_declared(value, item):
                    state = "out of sync: run rotate" if item.rotate else "out of sync: format changed"
                elif not permissions_match(st, item):
                    state = "permissions out of sync: restart nstdl-local-secrets.service"
                else:
                    state = "ok"
        drift = drift or state != "ok"
        owner_spec = item.owner if item.group == "root" else f"{item.owner}:{item.group}"
        rows.append((item.name, state, owner_spec, f"{item.mode_int:04o}", "yes" if item.rotate else "no"))

    if dir_exists:
        for entry in sorted(manifest.directory.iterdir()):
            if entry.name.startswith(".") or entry.name in manifest.items:
                continue
            drift = True
            rows.append((entry.name, "orphan", "-", "-", "-"))

    if dir_drift:
        print(
            f"warning: {manifest.directory} permissions out of sync: restart nstdl-local-secrets.service",
            file=sys.stderr,
        )

    widths = [max(len(row[index]) for row in rows) + 2 for index in range(4)]
    for name, state, owner_spec, mode, rotate_flag in rows:
        print(
            f"{name:<{widths[0]}}{state:<{widths[1]}}{owner_spec:<{widths[2]}}"
            f"{mode:<{widths[3]}}{rotate_flag}"
        )
    return EXIT_DRIFT if check and drift else 0


def rotate(manifest: Manifest, name: str, *, assume_yes: bool, systemctl: str) -> int:
    if name not in manifest.items:
        known = ", ".join(manifest.items) or "none"
        raise Failure(f"unknown local secret '{name}' (declared: {known})")
    item = manifest.items[name]
    if not item.rotate:
        raise Failure(f"'{item.name}' does not allow rotation (rotate = false)")
    write_probe = manifest.directory if os.path.lexists(manifest.directory) else manifest.directory.parent
    if not os.access(write_probe, os.W_OK):
        raise Failure(f"permission denied: {write_probe} (run with sudo)")
    if not assume_yes and not sys.stdin.isatty():
        raise Failure("refusing to rotate secrets without a terminal; pass --yes to allow it")
    if not assume_yes:
        if input(f"Replace '{item.name}' for good? Type its name to confirm: ") != item.name:
            raise Failure("not confirmed")

    ensure_directory(manifest.directory)
    target = manifest.directory / item.name
    if os.path.lexists(target) and not stat.S_ISREG(target.lstat().st_mode):
        raise Failure(f"'{target}' is not a regular file")
    value = random_value(item.format, item.bytes, item.length)
    write_secret(manifest.directory, item, value, replace=True)
    print(f"Rotated {item.name}.", file=sys.stderr)

    if item.restart_services:
        result = subprocess.run([systemctl, "try-restart", "--", *item.restart_services])
        if result.returncode != 0:
            raise Failure(f"{systemctl} try-restart exited with status {result.returncode}")
        print(f"Triggered try-restart for: {', '.join(item.restart_services)}.", file=sys.stderr)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="nstdl-local-secrets")
    parser.add_argument("--manifest", default=os.environ.get("NSTDL_LOCAL_SECRETS_MANIFEST"))
    parser.add_argument("--systemctl", default=os.environ.get("NSTDL_SYSTEMCTL", "systemctl"))
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("sync", help="create missing host-local secrets and converge permissions")

    status_parser = sub.add_parser("status", help="report declared host-local secrets and orphans")
    status_parser.add_argument("--check", action="store_true", help="exit 3 when any secret has drifted")

    rotate_parser = sub.add_parser("rotate", help="replace a rotatable host-local secret")
    rotate_parser.add_argument("--yes", action="store_true", help="skip the confirmation prompt")
    rotate_parser.add_argument("name", help="name of the declared local secret")

    args = parser.parse_args(argv)
    if not args.manifest:
        raise Failure("NSTDL_LOCAL_SECRETS_MANIFEST is not set")
    manifest = Manifest(args.manifest)

    match args.command:
        case "sync":
            return sync(manifest)
        case "status":
            return status(manifest, check=args.check)
        case "rotate":
            return rotate(manifest, args.name, assume_yes=args.yes, systemctl=args.systemctl)
    raise Failure(f"unknown command {args.command!r}")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except PermissionError as error:
        path = error.filename or "secret store"
        print(f"error: permission denied: {path} (run with sudo)", file=sys.stderr)
        sys.exit(EXIT_FAILURE)
    except Failure as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(EXIT_FAILURE)
