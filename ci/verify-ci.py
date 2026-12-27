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


def qualify(repo, sha, run_id, attempt, required, run, page):
    owner = repo.split("/")[0]
    require(run["id"] == run_id and run["run_attempt"] == attempt and passed(run))
    require(run["repository"]["full_name"] == run["head_repository"]["full_name"] == repo)
    require(run["head_branch"] == "main" and run["head_sha"] == sha)
    require(run["event"] in ("push", "workflow_dispatch") and run["path"] == ".github/workflows/ci.yml")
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


def main():
    repo, sha = os.environ["GITHUB_REPOSITORY"], os.environ["DEPLOY_SHA"]
    require(re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo) and re.fullmatch("[0-9a-f]{40}", sha))
    require(os.environ["GITHUB_EVENT_NAME"] == "workflow_run")
    with open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8") as event:
        trigger = json.load(event)["workflow_run"]
    run_id, attempt = trigger["id"], trigger["run_attempt"]
    require(type(run_id) is int and run_id > 0 and type(attempt) is int and attempt > 0)
    require(trigger["head_sha"] == sha and passed(trigger))
    endpoint = f"/repos/{repo}/actions/runs/{run_id}"
    jobs = github(f"{endpoint}/attempts/{attempt}/jobs?per_page=100")
    qualify(repo, sha, run_id, attempt, json.loads(os.environ["REQUIRED_CI_JOBS"]), github(endpoint), jobs)
    print(f"Verified CI run {run_id}, attempt {attempt}, commit {sha}")


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, TypeError, OSError, http.client.HTTPException, RecursionError):
        sys.exit("::error::Required CI evidence is incomplete or unsuccessful. Rerun full CI on main.")
