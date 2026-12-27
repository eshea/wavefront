#!/usr/bin/env bash
# Run under the host lock. These receipts record history, never live identity.
# release-state.sh attempt <app> <sha>
# release-state.sh verified <app> <sha> <immutable-release-directory>
set -euo pipefail
umask 077
exec python3 -ISB - "$@" <<'PY'
import os
import re
import stat
import sys
import tempfile
from pathlib import Path


def check(path, kind, *, optional=False):
    try:
        info = path.lstat()
    except FileNotFoundError:
        if optional:
            return
        raise
    if not kind(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise ValueError("unsafe record")


def record(path, value):
    # os.replace never treats an existing directory as a destination folder.
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temp:
        try:
            temp.write((value + "\n").encode())
            temp.flush()
            os.fsync(temp.fileno())
            temp.close()
            os.replace(temp.name, path)
        finally:
            Path(temp.name).unlink(missing_ok=True)


def main(action, app, sha, *args):
    home = Path(os.environ.get("HOMELAB_DIR") or Path.home() / ".homelab")
    if (not home.is_absolute() or not re.fullmatch("[a-z0-9][a-z0-9._-]*", app)
            or not re.fullmatch("[0-9a-f]{40}([0-9a-f]{24})?", sha)
            or {"attempt": 0, "verified": 1}.get(action) != len(args)):
        raise ValueError("invalid invocation")
    attempt = home / "attempted-sha" / app
    receipt = home / "verified-releases" / app / sha
    pointer = home / "last-good-sha" / app
    # Inspect all destinations before even starting preparation. Repeat before
    # promotion so a replaced path cannot redirect a later write.
    for directory in (home, attempt.parent, receipt.parent.parent, receipt.parent, pointer.parent):
        directory.mkdir(parents=directory == home, exist_ok=True, mode=0o700)
        check(directory, stat.S_ISDIR)
    for path in (attempt, receipt, pointer):
        check(path, stat.S_ISREG, optional=True)
    if action == "attempt":
        record(attempt, sha)
        return
    release = Path(args[0])
    if (not release.is_absolute() or "\r" in args[0] or "\n" in args[0]
            or attempt.read_bytes() != (sha + "\n").encode()):
        raise ValueError("invalid release")
    check(release, stat.S_ISDIR)
    # On a same-SHA retry the pointer already names this receipt. Replacing
    # the receipt is itself the commit point. Never follow it with a second
    # fallible write that can spuriously trigger recovery.
    same = (pointer.exists() and pointer.stat().st_size == len(sha) + 1
            and pointer.read_bytes() == (sha + "\n").encode())
    record(receipt, args[0])
    if not same:
        record(pointer, sha)


try:
    main(*sys.argv[1:])
except (TypeError, ValueError, OSError):
    sys.exit("Cannot record release. Check the attempt, ownership, paths and available space.")
PY
