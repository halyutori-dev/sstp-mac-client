#!/usr/bin/env python3
"""Read-only rootFile cross-user measurement.

Run as root with separate target OS and VPN usernames. Only boolean results
are printed; paths, names, status text, record bytes, secrets and hashes are
never printed or written. This tracked script is the canonical implementation
for the compatibility wrapper under tmp/sstp-r4-audit/.
"""

from __future__ import annotations

import hmac
import os
import pwd
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

MAX_RECORD_BYTES = 4096
OLD_OPTION_KEY = b"sstp.credential.v1"
PUBLIC_MARKER_KEY = b"sstp.session.start.v2"
APP_GROUP = "2U5G544JTD.com.ratrun.sstpclient"
DEFAULT_CANDIDATES = (
    f"/var/root/Library/Group Containers/{APP_GROUP}/credential.bin",
    "/Library/Application Support/com.ratrun.sstpclient/credential.bin",
    "/var/db/com.ratrun.sstpclient/credential.bin",
)
SCUTIL = "/usr/sbin/scutil"
CHECK_NAMES = ("candidate_read_denied", "identity_drop_ok", "old_key_absent",
               "secret_absent", "marker_absent", "scutil_success",
               "connection_active")


def clear_bytes(value: bytearray) -> None:
    for index in range(len(value)):
        value[index] = 0


def emit(checks: dict[str, bool], result: bool) -> None:
    for name in CHECK_NAMES:
        print(f"{name}={str(bool(checks.get(name, False))).lower()}")
    print(f"result={str(bool(result)).lower()}")


def emit_fixture(checks: dict[str, bool]) -> None:
    names = ("fixture_positive", "identity_drop_failure", "disconnected",
             "old_key", "marker", "secret", "duplicate_equal",
             "duplicate_mismatch")
    for name in names:
        print(f"{name}={str(bool(checks.get(name, False))).lower()}")
    print(f"result={str(all(checks.values())).lower()}")


def parse_args(argv: list[str]):
    target_os_user = vpn_user = service = None
    candidates: list[str] = []
    scutil_path = SCUTIL
    self_test = False
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--self-test":
            self_test = True
            i += 1
            continue
        if arg not in ("--target-os-user", "--vpn-user", "--service",
                       "--candidate", "--scutil-path") or i + 1 >= len(argv):
            return None
        value = argv[i + 1]
        if not value or "\x00" in value:
            return None
        if arg == "--target-os-user":
            target_os_user = value
        elif arg == "--vpn-user":
            vpn_user = value
        elif arg == "--service":
            service = value
        elif arg == "--candidate":
            candidates.append(value)
        else:
            scutil_path = value
        i += 2
    if self_test:
        return "", "", "", (), "", True
    if not target_os_user or not vpn_user or not service:
        return None
    if candidates and len(candidates) != len(DEFAULT_CANDIDATES):
        return None
    return (target_os_user, vpn_user, service,
            tuple(candidates) or DEFAULT_CANDIDATES, scutil_path, False)


def drop_to_user(user: pwd.struct_passwd) -> None:
    os.initgroups(user.pw_name, user.pw_gid)
    os.setgid(user.pw_gid)
    os.setuid(user.pw_uid)
    if (os.getuid(), os.geteuid(), os.getgid(), os.getegid()) != (
        user.pw_uid, user.pw_uid, user.pw_gid, user.pw_gid):
        raise RuntimeError("identity drop failed")


def identity_matches(user: pwd.struct_passwd, ids: tuple[int, int, int, int]) -> bool:
    return ids == (user.pw_uid, user.pw_uid, user.pw_gid, user.pw_gid)


def target_can_read(path: str, user: pwd.struct_passwd) -> tuple[bool, bool]:
    read_fd, write_fd = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(read_fd)
        outcome = b"2"  # privilege-drop or identity measurement failure
        try:
            drop_to_user(user)
            try:
                fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
                try:
                    os.read(fd, 1)
                    outcome = b"1"
                finally:
                    os.close(fd)
            except (FileNotFoundError, NotADirectoryError, PermissionError, OSError):
                outcome = b"0"
        except (OSError, RuntimeError):
            outcome = b"2"
        try:
            os.write(write_fd, outcome)
        finally:
            os.close(write_fd)
            os._exit(0)
    os.close(write_fd)
    try:
        outcome = os.read(read_fd, 1)
    finally:
        os.close(read_fd)
    _, status = os.waitpid(pid, 0)
    if not os.WIFEXITED(status) or outcome == b"2":
        return False, False
    return outcome == b"1", True


def read_record_bytes(path: str, require_root_owner: bool):
    fd = -1
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
        metadata = os.fstat(fd)
        if not stat.S_ISREG(metadata.st_mode):
            return True, None
        if require_root_owner and (metadata.st_uid != 0 or metadata.st_mode & 0o077):
            return True, None
        raw = bytearray()
        while len(raw) <= MAX_RECORD_BYTES:
            chunk = os.read(fd, MAX_RECORD_BYTES + 1 - len(raw))
            if not chunk:
                break
            raw.extend(chunk)
        if not raw or len(raw) > MAX_RECORD_BYTES:
            clear_bytes(raw)
            return True, None
        return True, raw
    except FileNotFoundError:
        return False, None
    except (NotADirectoryError, PermissionError, OSError):
        return True, None
    finally:
        if fd >= 0:
            os.close(fd)


def decode_record(raw: bytearray, expected_username: str):
    secret = bytearray()
    try:
        if len(raw) < 6 or raw[0:2] != bytearray((1, 1)):
            return None
        ulen = (raw[2] << 8) | raw[3]
        slen = (raw[4] << 8) | raw[5]
        if not (0 < ulen <= 256 and 0 < slen <= 1024):
            return None
        secret_start = 6 + ulen
        if secret_start + slen != len(raw):
            return None
        username = bytes(raw[6:secret_start]).decode("utf-8")
        if username != expected_username:
            return None
        secret = bytearray(raw[secret_start:])
        return username, secret
    except (UnicodeDecodeError, ValueError):
        clear_bytes(secret)
        return None


def load_valid_records(candidates: tuple[str, ...], username: str,
                       require_root_owner: bool):
    valid: list[tuple[bytearray, bytearray]] = []
    invalid_present = False
    for path in candidates:
        present, raw = read_record_bytes(path, require_root_owner)
        if not present:
            continue
        if raw is None:
            invalid_present = True
            continue
        decoded = decode_record(raw, username)
        if decoded is None:
            invalid_present = True
            clear_bytes(raw)
            continue
        _, secret = decoded
        valid.append((raw, secret))
    if invalid_present or not valid:
        for raw, secret in valid:
            clear_bytes(raw)
            clear_bytes(secret)
        return None
    first = valid[0][1]
    if any(not hmac.compare_digest(first, secret) for _, secret in valid[1:]):
        for raw, secret in valid:
            clear_bytes(raw)
            clear_bytes(secret)
        return None
    return valid


def run_scutil(scutil_path: str, service: str, user: pwd.struct_passwd):
    process = None
    stdout = bytearray()
    stderr = bytearray()
    try:
        process = subprocess.Popen(
            [scutil_path, "--nc", "status", service], stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            preexec_fn=lambda: drop_to_user(user))
        out, err = process.communicate(timeout=10)
        stdout.extend(out)
        stderr.extend(err)
        first = next((line for line in stdout.splitlines() if line), b"")
        return process.returncode == 0, first == b"Connected", True, stdout, stderr
    except subprocess.TimeoutExpired:
        if process is not None:
            try:
                process.kill()
                out, err = process.communicate(timeout=2)
                stdout.extend(out or b"")
                stderr.extend(err or b"")
            except (OSError, subprocess.SubprocessError):
                pass
        return False, False, True, stdout, stderr
    except (OSError, subprocess.SubprocessError) as error:
        return False, False, not isinstance(error, subprocess.SubprocessError), stdout, stderr


def evidence(records, stdout: bytearray, stderr: bytearray):
    raws = [raw for raw, _ in records]
    secrets = [secret for _, secret in records]
    streams = (stdout, stderr)
    return {
        "old_key_absent": all(OLD_OPTION_KEY not in raw for raw in raws)
        and all(OLD_OPTION_KEY not in stream for stream in streams),
        "secret_absent": all(secret not in stream for secret in secrets for stream in streams),
        "marker_absent": all(PUBLIC_MARKER_KEY not in raw for raw in raws)
        and all(PUBLIC_MARKER_KEY not in stream for stream in streams),
    }


def fixture_record(username: str, secret: bytes) -> bytearray:
    raw = bytearray([1, 1, len(username) >> 8, len(username) & 0xff,
                     len(secret) >> 8, len(secret) & 0xff])
    raw.extend(username.encode("utf-8"))
    raw.extend(secret)
    return raw


def fixture_self_test() -> bool:
    username = "fixture-vpn-user"
    secret = b"fixture-secret-not-for-output-7F3A"
    current = pwd.getpwuid(os.getuid())
    raw = fixture_record(username, secret)
    checks: dict[str, bool] = {}
    try:
        with tempfile.TemporaryDirectory() as directory:
            paths = tuple(str(Path(directory) / f"credential-{i}.bin") for i in range(3))
            Path(paths[0]).write_bytes(raw)
            records = load_valid_records(paths, username, False)
            checks["fixture_positive"] = records is not None and all(
                evidence(records, bytearray(b"Connected\n"), bytearray()).values())
            if records:
                for item in records:
                    clear_bytes(item[0]); clear_bytes(item[1])
            checks["identity_drop_failure"] = not identity_matches(
                current, (current.pw_uid + 1, current.pw_uid, current.pw_gid, current.pw_gid))
            checks["disconnected"] = bytearray(b"Disconnected").splitlines()[0] != b"Connected"
            checks["old_key"] = not evidence(
                [(raw, bytearray(secret))], bytearray(b"Connected"), bytearray(OLD_OPTION_KEY))["old_key_absent"]
            checks["marker"] = not evidence(
                [(raw, bytearray(secret))], bytearray(PUBLIC_MARKER_KEY), bytearray())["marker_absent"]
            checks["secret"] = not evidence(
                [(raw, bytearray(secret))], bytearray(b"Connected-" + secret), bytearray())["secret_absent"]
            Path(paths[1]).write_bytes(raw)
            equal = load_valid_records(paths, username, False)
            checks["duplicate_equal"] = equal is not None
            if equal:
                for item in equal:
                    clear_bytes(item[0]); clear_bytes(item[1])
            Path(paths[2]).write_bytes(fixture_record(username, b"different-secret"))
            checks["duplicate_mismatch"] = load_valid_records(paths, username, False) is None
        emit_fixture(checks)
        return all(checks.values())
    finally:
        clear_bytes(raw)


def main(argv: list[str]) -> int:
    parsed = parse_args(argv)
    if parsed is None:
        emit({}, False)
        return 2
    target_name, vpn_user, service, candidates, scutil_path, self_test = parsed
    if self_test:
        return 0 if fixture_self_test() else 1
    if os.geteuid() != 0:
        emit({}, False)
        return 2
    try:
        target = pwd.getpwnam(target_name)
    except KeyError:
        emit({}, False)
        return 2
    checks = {name: False for name in CHECK_NAMES}
    records = None
    stdout = bytearray()
    stderr = bytearray()
    try:
        identity_ok = True
        denied = True
        for path in candidates:
            readable, child_identity_ok = target_can_read(path, target)
            identity_ok = identity_ok and child_identity_ok
            denied = denied and not readable
        checks["identity_drop_ok"] = identity_ok
        checks["candidate_read_denied"] = identity_ok and denied
        records = load_valid_records(candidates, vpn_user, True)
        if records is None:
            emit(checks, False)
            return 1
        success, active, scutil_identity_ok, stdout, stderr = run_scutil(
            scutil_path, service, target)
        checks["identity_drop_ok"] = identity_ok and scutil_identity_ok
        checks["scutil_success"] = success
        checks["connection_active"] = active
        checks.update(evidence(records, stdout, stderr))
        result = all(checks.values())
        emit(checks, result)
        return 0 if result else 1
    except Exception:
        emit(checks, False)
        return 1
    finally:
        if records:
            for raw, secret in records:
                clear_bytes(raw); clear_bytes(secret)
        clear_bytes(stdout); clear_bytes(stderr)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
