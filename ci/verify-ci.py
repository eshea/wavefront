#!/usr/bin/env python3
"""Require one completed attempt with all explicitly named jobs and steps."""
import http.client
import json
import os
import re
import sys


def require(condition):
    if not condition:
        raise ValueError("missing or mismatched CI evidence")


def passed(row):
    return row["status"] == "completed" and row["conclusion"] == "success"


def qualify(repo, sha, run_id, attempt, required, run, page, workflow="ci.yml"):
    owner = repo.split("/")[0]
    require(run["id"] == run_id and run["run_attempt"] == attempt and passed(run))
    require(run["repository"]["full_name"] == run["head_repository"]["full_name"] == repo)
    require(run["head_branch"] == "main" and run["head_sha"] == sha)
    require(workflow in ("ci.yml", "apple-ci.yml"))
    require(run["event"] in ("push", "workflow_dispatch")
            and run["path"] == ".github/workflows/" + workflow)
    require(run["actor"]["login"] == run["triggering_actor"]["login"] == owner)
    require(isinstance(required, dict) and required)
    jobs = page["jobs"]
    # Partial results, unexpected matrix jobs and partial reruns need fresh full CI.
    require(isinstance(jobs, list) and len(jobs) == page["total_count"] == len(required))
    require({job["name"] for job in jobs} == set(required))
    for job in jobs:
        require(job["run_id"] == run_id and job["run_attempt"] == attempt)
        require(job["head_sha"] == sha and passed(job))
        steps = required[job["name"]]
        require(isinstance(steps, list) and steps)
        for name in steps:
            matches = [row for row in job["steps"] if row["name"] == name]
            require(len(matches) == 1 and passed(matches[0]))


def github(path):
    # Use only the fixed GitHub API host. Do not follow redirects or log bodies.
    client = http.client.HTTPSConnection("api.github.com", timeout=20)
    try:
        client.request("GET", path, headers={
            "Accept": "application/vnd.github+json",
            "User-Agent": "armitage-release-gate",
            "Authorization": "Bearer " + os.environ["GH_TOKEN"],
        })
        response = client.getresponse()
        require(response.status == 200)
        payload = response.read(4_194_305)
        require(len(payload) <= 4_194_304)
        return json.loads(payload)
    finally:
        client.close()


def main(*, apple=False, manual=False):
    repo, sha = os.environ["GITHUB_REPOSITORY"], os.environ["DEPLOY_SHA"]
    require(re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo)
            and re.fullmatch("[0-9a-f]{40}", sha))
    workflow = "apple-ci.yml" if apple else "ci.yml"
    require(os.environ["GITHUB_EVENT_NAME"] ==
            ("workflow_dispatch" if apple or manual else "workflow_run"))
    # Do not filter by success. A queued, failed or superseding run on the
    # same commit must hold an older event, including while the lock waits.
    latest, = github(f"/repos/{repo}/actions/workflows/{workflow}/runs?"
                     f"branch=main&head_sha={sha}&per_page=1")["workflow_runs"]
    require(latest["head_sha"] == sha and passed(latest))
    trigger = latest
    if not apple and not manual:
        with open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8") as event:
            trigger = json.load(event)["workflow_run"]
        require(trigger["id"] == latest["id"] and trigger["run_attempt"] == latest["run_attempt"])
    run_id, attempt = trigger["id"], trigger["run_attempt"]
    require(type(run_id) is int and run_id > 0 and type(attempt) is int and attempt > 0)
    require(trigger["head_sha"] == sha and passed(trigger))
    endpoint = f"/repos/{repo}/actions/runs/{run_id}"
    current = github(endpoint)
    require(current["id"] == run_id and current["run_attempt"] == attempt)
    jobs = github(f"{endpoint}/attempts/{attempt}/jobs?per_page=100")
    qualify(repo, sha, run_id, attempt, json.loads(os.environ["REQUIRED_CI_JOBS"]),
            current, jobs, workflow)
    print(f"Verified CI run {run_id}, attempt {attempt}, commit {sha}")


if __name__ == "__main__":
    try:
        require(sys.argv[1:] in ([], ["--apple"], ["--manual"]))
        main(apple=sys.argv[1:] == ["--apple"], manual=sys.argv[1:] == ["--manual"])
    except (KeyError, ValueError, TypeError, OSError, http.client.HTTPException, RecursionError):
        sys.exit("::error::Incomplete or unsuccessful CI evidence. Rerun full CI on main.")
