#!/usr/bin/env python3
"""Start or verify an exact set of PM2 processes in a prepared release.

Use from the release root inside the host lock. Do not persist PM2 until
HTTP readiness, application-specific smoke and a second --verify all pass.
"""
import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path


def pm2(*args):
    # Neither diagnostics nor jlist (which contains credentials) belong in CI logs.
    return subprocess.run(
        ["pm2", *args], timeout=90, check=True, capture_output=True,
        # A cold pm2 jlist otherwise writes its installation banner ahead
        # of the JSON and tries to contact the version reporting service.
        env=dict(os.environ, RUNNER_TRACKING_ID="", PM2_PROGRAMMATIC="true",
                 PM2_DISCRETE_MODE="true", PM2_NO_INTERACTION="true", PM2_DISABLE_VERSION_CHECK="1"),
    ).stdout


def managed(names):
    rows = json.loads(pm2("jlist"))
    if not isinstance(rows, list):
        raise TypeError
    selected = {}
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get("name"), str):
            raise TypeError
        name = row["name"]
        if name in names:
            if name in selected:
                raise ValueError
            selected[name] = row
    return selected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify", action="store_true")
    parser.add_argument("names", nargs="+")
    args = parser.parse_args()
    sha = os.environ.get("DEPLOY_SHA", "")
    names = args.names
    if (not re.fullmatch(r"[a-f0-9]{40}", sha) or len(set(names)) != len(names)
            or not all(re.fullmatch(r"[a-zA-Z][a-zA-Z0-9_.-]*", name) for name in names)
            or not Path("ecosystem.config.cjs").is_file()):
        parser.error("expected a qualified revision, process names and a release configuration")
    if not args.verify:
        for name in managed(names):
            pm2("delete", name)
        if managed(names):
            raise ValueError
        pm2("start", "ecosystem.config.cjs", "--only", ",".join(names), "--update-env")
    current = managed(names)
    for name in names:
        env = current[name]["pm2_env"]
        if env["status"] != "online" or env["ARMITAGE_RELEASE_SHA"] != sha:
            raise ValueError
        # Some services run below the release root, e.g. backend/ or apps/web/.
        cwd = Path(env["pm_cwd"])
        if not cwd.is_absolute() or not cwd.is_dir():
            raise ValueError
        cwd.resolve().relative_to(Path.cwd())


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError, RecursionError):
        sys.exit("PM2 operation or identity check failed. Inspect the host before recovery.")
