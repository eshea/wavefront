#!/usr/bin/env python3
"""Switch or verify the exact processes declared by this staged release.

Use under the host lock. Run --save only after health and app-specific
probes. The deployment controller uses --finalize to commit its last-good
receipt inside the guarded restart update.
"""
import argparse
import json
import os
import re
import runpy
import shlex
import stat
import subprocess
import sys
from pathlib import Path


def require(ok):
    if not ok:
        raise ValueError


def pm2(*args, overrides=None):
    # Neither diagnostics nor jlist (which contains credentials) belong in CI logs.
    return subprocess.run(
        ["pm2", *args], timeout=90, check=True, capture_output=True,
        env={**os.environ, "RUNNER_TRACKING_ID": "", "PM2_PROGRAMMATIC": "true",
             "PM2_DISCRETE_MODE": "true", "PM2_NO_INTERACTION": "true",
             "PM2_DISABLE_VERSION_CHECK": "1", **(overrides or {})},
    ).stdout


def configuration(sha):
    # PM2 already evaluates this same checked CJS file. Extract only the
    # executable contract. Never export the application's environment.
    query = """
const {apps} = require("./ecosystem.config.cjs");
process.stdout.write(JSON.stringify(apps.map(({name, cwd, script, args, interpreter, env}) =>
  ({name, cwd, script, args, interpreter, sha: env.ARMITAGE_RELEASE_SHA}))));
"""
    result = subprocess.run(["node", "-e", query], capture_output=True, check=True, timeout=15)
    specs = {}
    for app in json.loads(result.stdout):
        name = app["name"]
        require(re.fullmatch(r"[a-zA-Z][a-zA-Z0-9_.-]*", name)
                and name not in specs and app["sha"] == sha)
        cwd = Path(app["cwd"]).resolve(strict=True)
        cwd.relative_to(Path.cwd())
        script = Path(os.path.abspath(cwd / app["script"]))
        script.relative_to(cwd)
        require(script.is_file())
        args = app.get("args") or []
        if isinstance(args, str):
            args = shlex.split(args)
        require(isinstance(args, list) and all(isinstance(item, str) for item in args))
        specs[name] = (cwd, script, args, app.get("interpreter"))
    require(specs)
    return specs


def managed(specs, *, dump=None):
    if dump:
        file = dump
        info = file.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid()
                and 0 < info.st_size <= 16 * 1024 * 1024)
        rows = json.loads(file.read_bytes())
    else:
        rows = json.loads(pm2("jlist"))
    require(isinstance(rows, list))
    selected = {}
    for row in rows:
        require(isinstance(row, dict) and isinstance(row.get("name"), str))
        name = row["name"]
        if name in specs:
            require(name not in selected)
            selected[name] = row
    return selected


def check(specs, sha, *, dump=None):
    current = managed(specs, dump=dump)
    require(current.keys() == specs.keys())
    for name, (cwd, script, args, interpreter) in specs.items():
        row = current[name]
        if not dump:
            require(type(row.get("pid")) is int and row["pid"] > 1)
        env = row if dump else row["pm2_env"]
        require(env["status"] == "online" and env["ARMITAGE_RELEASE_SHA"] == sha
                and env["pm_cwd"] == str(cwd) and env["pm_exec_path"] == str(script)
                and (env.get("args") or []) == args)
        if interpreter:
            require(env["exec_interpreter"] == interpreter or (
                interpreter != "none" and os.path.isabs(env["exec_interpreter"])
                and Path(env["exec_interpreter"]) == cwd / interpreter))


def owned_directory(prior, cwd, env):
    # A common script suffix (e.g. .venv/bin/python) is not proof of
    # ownership. Permit the exact current tree, a release with a matching
    # process SHA, or the registered app-specific pre-migration checkout.
    require(prior.is_absolute() and prior.resolve(strict=True) == prior and prior.is_dir())
    if prior == cwd:
        return
    app = os.environ.get("DEPLOY_APP", "")
    require(re.fullmatch(r"[a-z0-9][a-z0-9._-]*", app))
    subdir = cwd.relative_to(Path.cwd())
    legacy = Path.home() / "actions-runners" / ("deploy-" + app) / "_work" / app / app
    if prior == legacy / subdir:
        return
    home = Path(os.environ.get("HOMELAB_DIR") or Path.home() / ".homelab")
    parent = (home / "releases" / app).resolve(strict=True)
    relative = prior.relative_to(parent)
    require(relative.parts)
    release = relative.parts[0]
    sha = env.get("ARMITAGE_RELEASE_SHA")
    require(isinstance(sha, str) and re.fullmatch(r"[a-f0-9]{40}(?:[a-f0-9]{24})?", sha)
            and re.fullmatch(sha + r"\.[A-Za-z0-9]+", release)
            and prior == parent / release / subdir)


def replace(specs, confirm):
    existing = managed(specs)
    # Detect a name collision before stopping any process, even the first.
    for name, row in existing.items():
        env = row["pm2_env"]
        cwd, script, *_ = specs[name]
        prior = Path(env["pm_cwd"])
        owned_directory(prior, cwd, env)
        require(Path(env["pm_exec_path"]) == prior / script.relative_to(cwd))
    for name in existing:
        confirm()
        pm2("delete", name)
    confirm()
    require(not managed(specs))
    confirm()
    pm2("start", "ecosystem.config.cjs", "--only", ",".join(specs), "--update-env")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--verify", action="store_true")
    action.add_argument("--save", action="store_true")
    action.add_argument("--finalize", action="store_true")
    parser.add_argument("names", nargs="*")
    args = parser.parse_args()
    sha = os.environ.get("DEPLOY_SHA", "")
    require(re.fullmatch(r"[a-f0-9]{40}(?:[a-f0-9]{24})?", sha))
    specs = configuration(sha)
    if args.names or not (args.save or args.finalize):
        require(len(args.names) == len(specs) and set(args.names) == specs.keys())
    helper = runpy.run_path(str(Path(__file__).with_name("pm2_manifest.py")))
    confirm = helper["supervisor_guard"]()
    if not (args.verify or args.save or args.finalize):
        replace(specs, confirm)
        confirm()
    check(specs, sha)
    confirm()
    if args.save or args.finalize:
        deferred = os.environ.get("ARMITAGE_DEFER_SAVE") == "1"
        if args.finalize:
            require(deferred and not args.names and os.environ.get("DEPLOY_APP"))

        def verify(path):
            check(specs, sha, dump=path)
            if deferred:
                subprocess.run(["make", "-f", "Makefile", "health"], timeout=240, check=True)
            confirm()
            check(specs, sha)
            confirm()

        def record():
            writer = Path(__file__).with_name("release-state.sh")
            # Keep the controller's original path when a volume has an
            # alias (for example /tmp on macOS). Require the same directory.
            directory = Path(os.environ.get("PWD", os.getcwd()))
            require(directory.is_absolute() and directory.samefile(Path.cwd()))
            app = os.environ["DEPLOY_APP"]
            subprocess.run([writer, "verified", app, sha, directory], check=True)

        # Check once against the private candidate, then again against the
        # installed state. A late probe failure leaves the old restart pair.
        with helper["stage"](specs, lambda env: pm2("save", overrides=env),
                             verify=verify, commit=record if args.finalize else None) as path:
            verify(path)


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError, RecursionError):
        sys.exit("PM2 operation or identity check failed. Inspect the host before recovery.")
