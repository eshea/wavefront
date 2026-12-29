#!/usr/bin/env bash
# Require the exact qualified checkout to still be main. Run this AGAIN under
# the host lock immediately before deployment or signing. Optional RELEASE_TAG
# binds a version tag (lightweight or annotated) to the same commit.
# Usage: GH_TOKEN=... DEPLOY_SHA=... ./release-gate.sh [command ...]
set -euo pipefail
fail() { echo "::error::Release blocked: $*" >&2; exit 1; }

gate_mode=""
case "${1:-}" in
  --manual|--apple) gate_mode="$1"; shift ;;
esac
# Keep app secrets out of the GitHub evidence and ref lookup subprocesses.
# Only the requested command receives the original runtime environment.
(
  # Allowlist process inputs. Application settings can contain credentials
  # without "token", "secret" or "key" anywhere in their names.
  for key in $(compgen -e); do
    case "$key" in
      PATH|HOME|TMPDIR|LANG|LC_ALL|LC_CTYPE|RUNNER_TEMP|GIT_ALLOW_PROTOCOL|DEPLOY_SHA|REQUIRED_CI_JOBS|\
      GITHUB_REPOSITORY|GITHUB_EVENT_NAME|GITHUB_EVENT_PATH) ;;
      *) export -n "${key?}" ;;
    esac
  done
  [ "${GITHUB_REF:-}" = refs/heads/main ] || fail "select the main branch"
  [[ "${GITHUB_REPOSITORY:-}" =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ ]] || fail "invalid repository"
  [[ "${DEPLOY_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || fail "full qualified SHA required"
  # HEAD alone does not establish which code make or Xcode will use.
  # Migrations may have installed ignored dependencies. The signing
  # checkout must be pristine, including ignored build inputs.
  checkout_git() {
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_NO_LAZY_FETCH=1 GIT_NO_REPLACE_OBJECTS=1 \
      git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.filemode=true "$@" 2>/dev/null
  }
  actual="$(checkout_git rev-parse --verify HEAD)" || fail "cannot inspect checkout revision"
  [ "$actual" = "$DEPLOY_SHA" ] || fail "checkout differs from qualified SHA"
  options=(--porcelain --untracked-files=normal --ignore-submodules=none)
  if [ "$gate_mode" = --apple ]; then options+=(--ignored); fi
  changes="$(checkout_git status "${options[@]}")" || fail "cannot inspect release inputs"
  [ -z "$changes" ] || fail "release inputs changed after checkout"
  entries="$(checkout_git ls-files -v)" || fail "cannot inspect index flags"
  if LC_ALL=C grep -q '^[a-zS] ' <<< "$entries"; then
    fail "incomplete or unchecked release inputs"
  fi
  # GNU make prefers these names, even when locally ignored. On a
  # case-insensitive volume makefile can be the tracked Makefile.
  for buildfile in GNUmakefile makefile; do
    if { [ -e "$buildfile" ] || [ -L "$buildfile" ]; } && [ ! "$buildfile" -ef Makefile ]; then
      checkout_git ls-files --error-unmatch -- "$buildfile" >/dev/null || fail "untracked makefile override"
    fi
  done
  [ -n "${GH_TOKEN:-}" ] || fail "read credential unavailable"
  refs=(refs/heads/main)
  if [ -n "${RELEASE_TAG:-}" ]; then
    [[ "$RELEASE_TAG" =~ ^v[0-9]+(\.[0-9]+){1,3}(-[a-zA-Z0-9.-]+)?$ ]] || fail "invalid version tag"
    refs+=("refs/tags/$RELEASE_TAG" "refs/tags/$RELEASE_TAG^{}")
  fi
  if [ -n "$gate_mode" ] || [ "${GITHUB_EVENT_NAME:-}" = workflow_dispatch ]; then
    [ "${GITHUB_EVENT_NAME:-}" = workflow_dispatch ] && [ "${GITHUB_RUN_ATTEMPT:-}" = 1 ] &&
      [ "${GITHUB_SHA:-}" = "$DEPLOY_SHA" ] &&
      [ "${GITHUB_ACTOR:-}" = "${GITHUB_REPOSITORY%/*}" ] &&
      [ "${GITHUB_TRIGGERING_ACTOR:-}" = "${GITHUB_REPOSITORY%/*}" ] ||
      fail "fresh owner dispatch on the exact commit required"
  fi
  if [ "$gate_mode" = --apple ]; then
    [ -n "${RELEASE_TAG:-}" ] || fail "version tag required for signing"
    GH_TOKEN="$GH_TOKEN" python3 -ISB "$(dirname "$0")/verify-ci.py" --apple
  elif [ "$gate_mode" = --manual ] || [ "${GITHUB_EVENT_NAME:-}" = workflow_dispatch ]; then
    GH_TOKEN="$GH_TOKEN" python3 -ISB "$(dirname "$0")/verify-ci.py" --manual
  elif [ "${GITHUB_EVENT_NAME:-}" = workflow_run ]; then
    GH_TOKEN="$GH_TOKEN" python3 -ISB "$(dirname "$0")/verify-ci.py"
  else
    fail "missing or unsupported release trigger"
  fi
  # Web releases and migrations must not touch a database or service if
  # the PID file and either PM2 control socket disagree. Check without the
  # auto-starting PM2 CLI or any application / GitHub credentials.
  if [ "$gate_mode" != --apple ]; then
    [ -z "${OVER_HOME:-}${PM2_INTERACTOR_RPC_PORT:-}" ] &&
      [ -z "${PM2_DAEMON_RPC_PORT:-}${PM2_DAEMON_PUB_PORT:-}${PM2_PID_FILE_PATH:-}" ] &&
      [ -z "${PM2_DUMP_FILE_PATH:-}${PM2_DUMP_BACKUP_FILE_PATH:-}" ] ||
      fail "PM2 path overrides do not identify the supervised instance"
    PM2_HOME="${PM2_HOME:-$HOME/.pm2}" python3 -ISB "$(dirname "$0")/pm2_manifest.py" --check-daemon ||
      fail "cannot establish PM2 daemon ownership"
  fi
  # No persisted credentials, token in argv, floating fetch or redirected auth.
  unset GIT_TRACE_CURL GIT_CURL_VERBOSE GIT_TRACE GIT_TRACE_PACKET
  auth="$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 | tr -d '\r\n')"
  unset GH_TOKEN
  # Ignore URL rewrites, credential helpers and inherited git configuration.
  cd /
  unset GIT_DIR GIT_WORK_TREE GIT_CONFIG_PARAMETERS GIT_CONFIG GIT_ASKPASS
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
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
)
unset GH_TOKEN
if [ "$#" -gt 0 ]; then exec "$@"; fi
