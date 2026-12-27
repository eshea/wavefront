#!/usr/bin/env python3
"""Bind rollback eligibility to a verified local build, including ignored executables."""
import hashlib
import os
import re
import stat
import sys
from pathlib import Path


def require(condition):
    if not condition:
        raise ValueError("release verification failed")


def file_hash(path):
    digest = hashlib.sha256()
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        before = os.fstat(fd)
        require(stat.S_ISREG(before.st_mode))
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
        after = os.fstat(fd)
        require(before.st_size == after.st_size and before.st_ctime_ns == after.st_ctime_ns
                and os.path.samestat(after, path.lstat()))
    return digest.digest()


def fingerprint(root, app, sha):
    digest = hashlib.sha256()
    # Mutable credentials and persistent user data live outside the build.
    # Verify these bindings without reading or copying their contents.
    external = {
        ("herc", "backend/.env"): "herc-runtime/.env",
        ("familiar", ".env.local"): "familiar-runtime/.env.local",
        ("keystone", ".env"): ".local/share/keystone/runtime.env",
        ("hushloop", "generated"): ".local/share/hushloop/generated",
    }

    def field(value):
        digest.update(os.fsencode(value) + b"\0")

    def visit(path):
        info = path.lstat()
        relative = path.relative_to(root).as_posix()
        field(relative)
        field(str(info.st_mode))
        if stat.S_ISLNK(info.st_mode):
            field(os.readlink(path))
            destination = path.resolve(strict=True)
            if root in destination.parents:
                require(not any(part == ".git" for part in destination.relative_to(root).parts))
                require("/.next/cache/" not in f"/{destination.relative_to(root)}/")
            elif (app, relative) in external:
                expected = Path.home() / external[app, relative]
                require(destination == expected and destination.stat().st_uid == os.getuid())
                if app == "hushloop":
                    require(destination.is_dir())
                else:
                    require(destination.is_file() and not destination.stat().st_mode & 0o077)
            else:
                # A venv commonly links all Python entry points to a managed
                # interpreter. Include the resolved executable bytes as well.
                require(path.parent.name == "bin" and path.parent.parent.name == ".venv"
                        and re.fullmatch(r"python(?:3(?:\.\d+)?)?", path.name)
                        and re.fullmatch(r"python(?:3(?:\.\d+)?)?", destination.name)
                        and os.access(destination, os.X_OK))
                field(str(destination))
                digest.update(file_hash(destination))
        elif stat.S_ISDIR(info.st_mode):
            for item in sorted(path.iterdir()):
                if ((path == root and item.name == ".git") or
                        (path.name == ".next" and item.name == "cache")):
                    require(item.is_dir() and not item.is_symlink())
                    continue
                if app == "freeside" and path == root and item.name == ".freeside-release-success":
                    require(stat.S_ISREG(item.lstat().st_mode) and item.read_text() == sha + "\n")
                    continue
                visit(item)
        else:
            require(stat.S_ISREG(info.st_mode))
            digest.update(file_hash(path))

    for value in ("armitage-release-v1", app, sha, str(root)):
        field(value)
    visit(root)
    return digest.hexdigest() + "\n"


def verify(action, app, sha, directory, history):
    require(action in ("seal", "check") and re.fullmatch(r"[a-z0-9][a-z0-9._-]*", app)
            and re.fullmatch(r"[0-9a-f]{40}(?:[0-9a-f]{24})?", sha))
    raw = Path(directory)
    require(raw.is_absolute() and not raw.is_symlink() and raw.is_dir())
    root = raw.resolve(strict=True)
    info = root.stat()
    require(info.st_uid == os.getuid() and not info.st_mode & 0o022)
    require(root.name == sha or re.fullmatch(sha + r"\.[a-zA-Z0-9]+", root.name))
    base = Path(history)
    require(base.is_absolute())
    folder = base / "release-seals" / app
    if action == "seal":
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    require(folder.resolve(strict=True) == base.resolve(strict=True) / "release-seals" / app
            and folder.stat().st_uid == os.getuid() and not folder.stat().st_mode & 0o077)
    record = folder / f"{root.name}.{info.st_dev}-{info.st_ino}"
    if action == "check":
        saved = record.lstat()
        require(stat.S_ISREG(saved.st_mode) and saved.st_nlink == 1 and saved.st_uid == os.getuid()
                and not saved.st_mode & 0o077 and saved.st_size == 65)
        require(record.read_text() == fingerprint(root, app, sha))
    else:
        value = fingerprint(root, app, sha)
        with record.open("x") as stream:
            os.fchmod(stream.fileno(), 0o600)
            stream.write(value)
            stream.flush()
            os.fsync(stream.fileno())


if __name__ == "__main__":
    try:
        os.umask(0o077)
        verify(*sys.argv[1:])
    except (OSError, ValueError, TypeError, RuntimeError):
        sys.exit("Missing or changed release evidence. Activation is held.")
