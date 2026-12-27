"""Update just one app in a shared PM2 restart manifest, under the host lock.

A plain PM2 save captures *every* live process, including failed cutovers
in other projects. Ask the existing daemon for its native dump in a private
directory. The app must verify its staged rows and live identities before
leaving the context. Preserve other roles in each file. Seed a missing or empty fallback
from the primary, never from the live process list.
"""
import json
import math
import os
import re
import stat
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


@contextmanager
def stage(names, save):
    owned = set(names)
    require(owned and all(re.fullmatch(r"[a-zA-Z][a-zA-Z0-9_.-]*", name) for name in owned))
    home = Path(os.environ.get("PM2_HOME") or Path.home() / ".pm2")
    info = home.lstat()
    require(home.is_absolute() and stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid()
            and not info.st_mode & 0o022)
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
        require(read(path) == candidate)
        require(read(primary, optional=True) == original
                and read(backup, optional=True) == fallback)
        # PM2 can fall back to .bak after an unreadable primary. Never let
        # that restore a removed worker, revoked grant or older credential.
        try:
            replace(backup, recovery)
            require(read(primary, optional=True) == original and read(backup) == recovery)
            replace(primary, data)
            require(read(primary) == data and read(backup) == recovery)
        except (OSError, ValueError):
            if read(primary, optional=True) == original and read(backup, optional=True) == recovery:
                if fallback is None:
                    backup.unlink()
                else:
                    replace(backup, fallback)
            raise


def main(owned, *verify):
    require(verify)

    def save(env):
        subprocess.run(["pm2", "save"], env={**os.environ, **env}, check=True,
                       stdin=subprocess.DEVNULL, timeout=90, capture_output=True)

    with stage(owned.split(","), save) as path:
        subprocess.run([*verify, path], check=True, timeout=300, capture_output=True)


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (OSError, TypeError, ValueError, RecursionError, subprocess.SubprocessError):
        sys.exit("Could not verify and persist the app's PM2 restart entries.")
