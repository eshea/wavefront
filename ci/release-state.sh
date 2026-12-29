#!/usr/bin/env bash
# Run under the host lock. These receipts record history, never live identity.
# release-state.sh attempt <app> <sha>
# release-state.sh verified <app> <sha> <immutable-release-directory> [--current|--marker]
set -euo pipefail
umask 077
exec python3 -ISB - "$@" <<'PY'
import os
import re
import secrets
import stat
import sys
import tempfile
from contextlib import ExitStack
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


def regular(path, data):
    # No fallible work after the last os.replace. A same-SHA retry can
    # commit just by replacing the receipt named by the current pointer.
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temp:
        try:
            temp.write(data)
            temp.flush()
            os.fsync(temp.fileno())
            identity = os.fstat(temp.fileno())
            temp.close()
            os.replace(temp.name, path)
            return identity
        except BaseException:
            Path(temp.name).unlink(missing_ok=True)
            raise


def symlink(path, value):
    pending = path.with_name(".current." + secrets.token_hex(16))
    pending.symlink_to(value)
    try:
        identity = pending.lstat()
        os.replace(pending, path)
        return identity
    except BaseException:
        pending.unlink(missing_ok=True)
        raise


def provisional(undo, path, value, *, link=False, create=False):
    # Save the old receipt or link without following it. Restore it only
    # while this transaction still owns the installed directory entry.
    before = None
    try:
        info = path.lstat()
    except FileNotFoundError:
        pass
    else:
        if create or info.st_uid != os.getuid() or info.st_nlink != 1:
            raise ValueError("invalid previous record")
        if link:
            before = os.readlink(path)
        else:
            check(path, stat.S_ISREG)
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
            with os.fdopen(fd, "rb") as stream:
                if not os.path.samestat(info, os.fstat(fd)) or info.st_size > 65536:
                    raise ValueError("invalid previous receipt")
                before = stream.read(65537)
                if len(before) != info.st_size:
                    raise ValueError("changed receipt")
    write = symlink if link else regular
    installed = write(path, value)

    def restore():
        current = path.lstat()
        if not os.path.samestat(installed, current) or installed.st_mtime_ns != current.st_mtime_ns:
            raise ValueError("another writer changed a record")
        if before is None:
            path.unlink()
        else:
            write(path, before)

    undo.callback(restore)


def main(action, app, sha, *args):
    home = Path(os.environ.get("HOMELAB_DIR") or Path.home() / ".homelab")
    if (not home.is_absolute() or not re.fullmatch("[a-z0-9][a-z0-9._-]*", app)
            or not re.fullmatch("[0-9a-f]{40}([0-9a-f]{24})?", sha)
            or len(args) not in {"attempt": (0,), "verified": (1, 2)}.get(action, ())):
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
        regular(attempt, (sha + "\n").encode())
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
    method = args[1] if len(args) == 2 else None
    with ExitStack() as undo:
        if method == "--current":
            if release.parent.name != "releases" or not release.name.startswith(sha + "."):
                raise ValueError("invalid current link destination")
            check(release.parent, stat.S_ISDIR)
            check(release.parent.parent, stat.S_ISDIR)
            provisional(undo, release.parent.parent / "current", args[0], link=True)
        elif method == "--marker":
            if release.name != sha:
                raise ValueError("invalid marker destination")
            provisional(undo, release / f".{app}-release-success", (sha + "\n").encode(), create=True)
        elif method is not None:
            raise ValueError("unknown release method")
        content = (args[0] + "\n").encode()
        if same:
            regular(receipt, content)
        else:
            provisional(undo, receipt, content)
            regular(pointer, (sha + "\n").encode())
        undo.pop_all()


try:
    main(*sys.argv[1:])
except (TypeError, ValueError, OSError):
    sys.exit("Cannot record release. Check the attempt, ownership, paths and available space.")
PY
