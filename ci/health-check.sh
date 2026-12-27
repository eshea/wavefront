#!/usr/bin/env bash
# Verify a single JSON readiness endpoint with Python 3 (standard library).
# Usage: HEALTH_EXPECT='{"ok":true}' HEALTH_SERVICE=api DEPLOY_SHA=<full SHA>
#        ./health-check.sh [http://127.0.0.1:8080/healthz]
# DEPLOY_SHA and HEALTH_SERVICE require matching response headers from the
# running process. The probe never follows redirects, logs bodies or uses proxies.
set -euo pipefail
exec python3 -ISB - "${1:-${HEALTH_URL:-http://127.0.0.1:${APP_PORT:-8080}${HEALTH_PATH:-/healthz}}}" <<'PY'
import http.client
import json
import math
import os
import re
import sys
import time
from urllib.parse import urlsplit


def unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate key")
    return result


def invalid_constant(_):
    raise ValueError("invalid number")


def parse(raw):
    return json.loads(raw, object_pairs_hook=unique, parse_constant=invalid_constant)


def valid(value):
    if isinstance(value, dict):
        return bool(value) and all(valid(child) for child in value.values())
    return type(value) in (str, bool, int) or (type(value) is float and math.isfinite(value))


def matches(body, expected):
    if type(body) is not type(expected):
        return False
    if isinstance(expected, dict):
        return all(matches(body.get(k), v) for k, v in expected.items())
    return body == expected


try:
    url = urlsplit(sys.argv[1])
    if url.scheme not in ("http", "https") or not url.hostname or url.username is not None or url.fragment:
        raise ValueError
    port = url.port
    retries = int(os.getenv("HEALTH_RETRIES", "10"))
    timeout = float(os.getenv("HEALTH_TIMEOUT", "5"))
    interval = float(os.getenv("HEALTH_INTERVAL", "2"))
    if not 1 <= retries <= 600 or not 0 < timeout <= 120 or not 0 <= interval <= 120:
        raise ValueError
    expected = parse(os.getenv("HEALTH_EXPECT", '{"status":"ok"}'))
    if not isinstance(expected, dict) or not valid(expected):
        raise ValueError
    service = os.getenv("HEALTH_SERVICE", "")
    sha = os.getenv("DEPLOY_SHA", "")
    if sha and not re.fullmatch(r"[a-f0-9]{40}(?:[a-f0-9]{24})?", sha):
        raise ValueError
except (ValueError, RecursionError):
    sys.exit(2)


def ready():
    connection = http.client.HTTPSConnection if url.scheme == "https" else http.client.HTTPConnection
    client = connection(url.hostname, port, timeout=timeout)
    try:
        client.request("GET", (url.path or "/") + ("?" + url.query if url.query else ""),
                       headers={"Accept": "application/json", "Cache-Control": "no-cache"})
        response = client.getresponse()
        if response.status != 200:
            return False
        if service and response.getheader("X-Armitage-Service") != service:
            return False
        if sha and response.getheader("X-Armitage-Revision") != sha:
            return False
        raw = response.read(65537)
        if len(raw) > 65536:
            return False
        body = parse(raw.decode("utf-8"))
        return matches(body, expected)
    except (OSError, http.client.HTTPException, ValueError, RecursionError):
        return False
    finally:
        client.close()


for attempt in range(1, retries + 1):
    if ready():
        print(f"[health] verified readiness on attempt {attempt}")
        sys.exit(0)
    if attempt < retries:
        time.sleep(interval)
print(f"::error::Readiness or release identity failed after {retries} attempts", file=sys.stderr)
sys.exit(1)
PY
