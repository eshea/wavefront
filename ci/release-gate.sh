#!/usr/bin/env bash
# Require the exact qualified checkout to still be main. Run this AGAIN under
# the host lock immediately before deployment or signing. Optional RELEASE_TAG
# binds a version tag (lightweight or annotated) to the same commit.
# Usage: GH_TOKEN=... DEPLOY_SHA=... ./release-gate.sh [command ...]
set -euo pipefail
fail() { echo "::error::Release blocked: $*" >&2; exit 1; }

[ "${GITHUB_REF:-}" = refs/heads/main ] || fail "select the main branch"
[[ "${GITHUB_REPOSITORY:-}" =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ ]] || fail "invalid repository"
[[ "${DEPLOY_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || fail "full qualified SHA required"
[ "$(git rev-parse HEAD)" = "$DEPLOY_SHA" ] || fail "checkout differs from qualified SHA"
[ -n "${GH_TOKEN:-}" ] || fail "read credential unavailable"
refs=(refs/heads/main)
if [ -n "${RELEASE_TAG:-}" ]; then
  [[ "$RELEASE_TAG" =~ ^v[0-9]+(\.[0-9]+){1,3}(-[a-zA-Z0-9.-]+)?$ ]] || fail "invalid version tag"
  refs+=("refs/tags/$RELEASE_TAG" "refs/tags/$RELEASE_TAG^{}")
fi
if [ "${GITHUB_EVENT_NAME:-}" = workflow_run ]; then
  python3 -ISB "$(dirname "$0")/verify-ci.py"
fi
# No persisted credentials, token in argv, floating fetch or redirected auth.
unset GIT_TRACE_CURL GIT_CURL_VERBOSE GIT_TRACE GIT_TRACE_PACKET
auth="$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 | tr -d '\r\n')"
unset GH_TOKEN
remote="$(GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=http.https://github.com/.extraheader \
  GIT_CONFIG_KEY_1=http.followRedirects GIT_CONFIG_VALUE_1=false \
  GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $auth" GIT_TERMINAL_PROMPT=0 \
  git ls-remote --exit-code "https://github.com/$GITHUB_REPOSITORY.git" "${refs[@]}")" ||
  fail "could not verify current refs"
unset auth
ref_sha() { awk -v ref="$1" '$2 == ref {print $1}' <<< "$remote"; }
[ "$(ref_sha refs/heads/main)" = "$DEPLOY_SHA" ] || fail "main has moved. Run CI on the new tip"
if [ -n "${RELEASE_TAG:-}" ]; then
  tag="$(ref_sha "refs/tags/$RELEASE_TAG")"
  peeled="$(ref_sha "refs/tags/$RELEASE_TAG^{}")"
  [ -n "$tag" ] && [ "${peeled:-$tag}" = "$DEPLOY_SHA" ] || fail "tag does not identify the approved commit"
fi
if [ "$#" -gt 0 ]; then exec "$@"; fi
