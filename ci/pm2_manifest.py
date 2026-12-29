"""Update just one app in a shared PM2 restart manifest, under the host lock.

A plain PM2 save captures *every* live process, including failed cutovers
in other projects. Ask the existing daemon for its native dump in a private
directory. The app must verify its staged rows and live identities before
leaving the context. Preserve other roles in each file. Seed a missing or empty fallback
from the primary, never from the live process list.
"""
import hashlib
import json
import math
import os
import re
import socket
import stat
import struct
import subprocess
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path

LIMIT = 16 * 1024 * 1024


def require(condition):
    if not condition:
        raise ValueError("unsafe PM2 restart state")


def read(path, *, optional=False):
    try:
        info = path.lstat()
    except FileNotFoundError:
        if optional:
            return None
        raise
    require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1
            and not info.st_mode & 0o022 and 0 < info.st_size <= LIMIT)
    # Bind the bytes to the file we checked. A replacement must not
    # make this read follow a link, wait on a pipe or allocate unbounded data.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        require(os.path.samestat(info, os.fstat(fd)))
        data = stream.read(info.st_size + 1)
        require(len(data) == info.st_size and os.fstat(fd).st_ctime_ns == info.st_ctime_ns)
        require(os.path.samestat(info, path.lstat()))
        return data


def peer_pid(channel):
    if sys.platform == "darwin":
        # sys/un.h defines the local options. sys/ucred.h starts xucred
        # version 0 with two native 32-bit fields, layout and effective UID.
        level = getattr(socket, "SOL_LOCAL", 0)
        raw = channel.getsockopt(level, getattr(socket, "LOCAL_PEERCRED", 1), 256)
        require(len(raw) >= 8 and struct.unpack_from("=II", raw) == (0, os.getuid()))
        return channel.getsockopt(level, getattr(socket, "LOCAL_PEERPID", 2))
    if sys.platform.startswith("linux") and hasattr(socket, "SO_PEERCRED"):
        credentials = struct.Struct("=iII")
        raw = channel.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, credentials.size)
        require(len(raw) == credentials.size)
        pid, uid, _ = credentials.unpack(raw)
        require(uid == os.getuid())
        return pid
    raise ValueError("cannot verify the local PM2 socket peer on this platform")


@contextmanager
def observation_connection(home):
    """Read without starting a daemon. This is never authority to mutate PM2."""
    # The release CLI must address the very same PID file, sockets and
    # restart records as the verifier. Overrides belong only to the staged
    # save subprocess, never its caller.
    require(not any(os.getenv(key) for key in (
        "OVER_HOME", "PM2_DAEMON_RPC_PORT", "PM2_DAEMON_PUB_PORT", "PM2_INTERACTOR_RPC_PORT",
        "PM2_PID_FILE_PATH",
        "PM2_DUMP_FILE_PATH", "PM2_DUMP_BACKUP_FILE_PATH",
    )))
    info = home.lstat()
    require(
        home.is_absolute() and stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid()
        and not info.st_mode & 0o022
    )
    pid = None
    identity = [(info.st_dev, info.st_ino)]
    with socket.socket(socket.AF_UNIX) as rpc, socket.socket(socket.AF_UNIX) as pub:
        for name, channel in (("rpc.sock", rpc), ("pub.sock", pub)):
            endpoint = home / name
            info = endpoint.lstat()
            require(stat.S_ISSOCK(info.st_mode) and info.st_uid == os.getuid())
            channel.settimeout(3)
            channel.connect(str(endpoint))
            owner = peer_pid(channel)
            if pid is None:
                pid = owner
                require(1 < pid <= 2**31 - 1)
                os.kill(pid, 0)
            require(owner == pid and os.path.samestat(info, endpoint.lstat()))
            identity.append((info.st_dev, info.st_ino, info.st_ctime_ns))
        yield (pid, tuple(identity)), rpc


def recorded_pid(home):
    raw = read(home / "pm2.pid")
    require(re.fullmatch(rb"[1-9][0-9]{0,9}\n?", raw))
    pid = int(raw)
    require(1 < pid <= 2**31 - 1)
    os.kill(pid, 0)
    return pid


@contextmanager
def daemon_connection(home):
    """The pidfile and both control sockets must identify the same server."""
    pid = recorded_pid(home)
    with observation_connection(home) as (identity, rpc):
        require(identity[0] == pid and recorded_pid(home) == pid)
        yield identity, rpc


def daemon_identity(home):
    with daemon_connection(home) as (identity, _):
        return identity


def supervisor_guard():
    """Bind an activation and its recovery to the original supervisor."""
    home = Path(os.environ.get("PM2_HOME") or Path.home() / ".pm2")
    initial = daemon_identity(home)

    def confirm():
        require(daemon_identity(home) == initial)

    return confirm


def distinct_fields(pairs):
    fields = dict(pairs)
    require(len(fields) == len(pairs))
    return fields


def finite_number(value):
    number = float(value)
    require(math.isfinite(number))
    return number


def parse(data):
    # A duplicate name or environment key could silently change ownership
    # when an unrelated process is read, filtered and serialized again.
    rows = json.loads(data.decode("utf-8"), object_pairs_hook=distinct_fields,
                      parse_float=finite_number, parse_constant=finite_number)
    require(isinstance(rows, list))
    for row in rows:
        require(isinstance(row, dict) and isinstance(row.get("name"), str) and row["name"])
    return rows


def unique(rows):
    names = [row["name"] for row in rows]
    require(len(names) == len(set(names)))


def merge(prior, staged, owned):
    # Clustered services outside this release can have duplicate names.
    # The managed roles are singletons, including those being retired.
    prior = parse(prior) if prior is not None else []
    incoming = [row for row in parse(staged) if row["name"] in owned]
    unique(incoming)
    unique([row for row in prior if row["name"] in owned])
    unchanged = [row for row in prior if row["name"] not in owned]
    data = json.dumps(unchanged + incoming, allow_nan=False, indent=2).encode()
    require(len(data) <= LIMIT)
    return data


def replace(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        pending = Path(stream.name)
        try:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
            stream.close()
            require(read(pending) == data)
            os.replace(pending, path)
            require(read(path) == data)
        finally:
            pending.unlink(missing_ok=True)


def restore(path, before):
    if before is None:
        path.unlink()
    else:
        replace(path, before)
    require(read(path, optional=True) == before)


@contextmanager
def stage(names, save, *, verify=None, commit=None, expected=None):
    require(commit is None or verify is not None)
    owned = set(names)
    require(owned and all(re.fullmatch(r"[a-zA-Z][a-zA-Z0-9_.-]*", name) for name in owned))
    home = Path(os.environ.get("PM2_HOME") or Path.home() / ".pm2")
    supervisor = daemon_identity(home)
    require(expected is None or token(supervisor) == expected)
    primary, backup = home / "dump.pm2", home / "dump.pm2.bak"
    original = read(primary, optional=True)
    fallback = read(backup, optional=True)
    require(original is not None or fallback is None)
    if original is not None:
        unique([row for row in parse(original) if row["name"] in owned])
    fallback_source = original
    if fallback is not None and parse(fallback):
        unique([row for row in parse(fallback) if row["name"] in owned])
        fallback_source = fallback

    with tempfile.TemporaryDirectory(prefix=".restart-", dir=home) as directory:
        path = Path(directory) / "dump.pm2"
        # Only the save client sees this PM2_HOME. The daemon and all live
        # checks keep their original homes and sockets. Never aim a save at
        # either shared file, even if an older CLI ignores the dump override.
        env = {
            "PM2_HOME": directory, "OVER_HOME": directory,
            "PM2_DUMP_FILE_PATH": str(path),
            "PM2_DUMP_BACKUP_FILE_PATH": str(path) + ".bak",
            "PM2_DAEMON_RPC_PORT": str(home / "rpc.sock"),
            "PM2_DAEMON_PUB_PORT": str(home / "pub.sock"),
            "PM2_INTERACTOR_RPC_PORT": str(home / "interactor.sock"),
            "PM2_PROGRAMMATIC": "true", "PM2_DISCRETE_MODE": "true",
            "PM2_NO_INTERACTION": "true", "PM2_DISABLE_VERSION_CHECK": "1",
        }
        save(env)
        require(not (path.parent / "pm2.pid").exists())
        candidate = read(path)
        data = merge(original, candidate, owned)
        recovery = merge(fallback_source, candidate, owned)
        yield path
        require(daemon_identity(home) == supervisor and read(path) == candidate)
    # Remove the private save directory before publishing. Its cleanup must
    # never turn a completed release receipt into a failed deployment.
    require(daemon_identity(home) == supervisor)
    require(read(primary, optional=True) == original and read(backup, optional=True) == fallback)

    def published():
        require(read(primary) == data and read(backup) == recovery)
        require(daemon_identity(home) == supervisor)

    # PM2 can fall back to .bak after an unreadable primary. Never let
    # that restore a removed worker, revoked grant or older credential.
    try:
        replace(backup, recovery)
        require(read(primary, optional=True) == original and read(backup) == recovery)
        require(daemon_identity(home) == supervisor)
        replace(primary, data)
        published()
        if verify is not None:
            verify(primary)
            published()
        if commit is not None:
            # Last fallible step. The receipt writer must promote its own
            # last-good pointer only after all other work has succeeded.
            commit()
    except BaseException:
        # This restores the restart plan only. Do not restart the previous
        # app or reverse a migration. Never overwrite an independent change.
        current = read(primary, optional=True)
        if current in (original, data) and read(backup, optional=True) == recovery:
            if current != original:
                restore(primary, original)
            if (fallback != recovery and read(primary, optional=True) == original
                    and read(backup, optional=True) == recovery):
                restore(backup, fallback)
        raise


def token(identity):
    return hashlib.sha256(repr(identity).encode("ascii")).hexdigest()


def main(owned, *args):
    """Run the app's verifier against the private dump and installed primary.

    Packaged releases pass --supervisor ID [--record APP SHA DIR METHOD] --
    before their verifier. The verifier receives a path, never a dump on stdin.
    """
    require(args)
    expected = commit = None
    if args[0] == "--supervisor":
        require(len(args) >= 4 and re.fullmatch("[0-9a-f]{64}", args[1]))
        expected, args = args[1], args[2:]
        if args[0] == "--record":
            require(len(args) >= 7 and args[4] in ("--current", "--marker"))
            record, args = args[1:5], args[5:]

            def commit():
                writer = Path(__file__).with_name("release-state.sh")
                subprocess.run([writer, "verified", *record], check=True, stdin=subprocess.DEVNULL)

        require(args[0] == "--" and len(args) > 1)
        args = args[1:]
    require(args[0] and not args[0].startswith("-"))

    def save(env):
        subprocess.run(["pm2", "save"], env={**os.environ, **env}, check=True,
                       stdin=subprocess.DEVNULL, timeout=90, capture_output=True)

    def check(path):
        subprocess.run([*args, path], check=True, stdin=subprocess.DEVNULL,
                       timeout=300, capture_output=True)

    with stage(owned.split(","), save, verify=check, commit=commit, expected=expected) as path:
        check(path)


if __name__ == "__main__":
    try:
        if sys.argv[1:] in (["--check-daemon"], ["--daemon-id"]):
            key = daemon_identity(Path(os.environ.get("PM2_HOME") or Path.home() / ".pm2"))
            if sys.argv[1] == "--daemon-id":
                # Give shell and Node controllers a stable comparison value.
                print(token(key))
        else:
            main(*sys.argv[1:])
    except (OSError, TypeError, ValueError, RecursionError, subprocess.SubprocessError):
        sys.exit("Cannot confirm the PM2 supervisor or restart records. Hold cutover.")
