#!/usr/bin/env bash
# Stage an exact, already-qualified commit outside both the running tree and
# the disposable Actions checkout. No automatic rollback across migrations.
#
# deploy-sha.sh [--ci] <full-sha> [source]  (--ci also checks current main)
# After DB review: SCHEMA_COMPATIBLE_SHA=<sha> deploy-sha.sh --rollback <sha> [source]
# DEPLOY_APP selects the registry slug. HOMELAB_DIR defaults to ~/.homelab.
# The app supplies deploy, health and (for rollback) activate. Activation
# never builds or migrates. Only a healthy release is eligible for rollback.
set -euo pipefail
umask 077
export PM2_PROGRAMMATIC=true PM2_DISCRETE_MODE=true PM2_NO_INTERACTION=true PM2_DISABLE_VERSION_CHECK=1

mode=deploy
case "${1:-}" in
  --ci) mode=ci; shift ;;
  --rollback) mode=rollback; shift ;;
esac
SHA="${1:-}"
REPO_DIR="${2:-$PWD}"
[[ "$SHA" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] ||
  { echo "usage: $0 <full-commit-sha> [repo-dir]" >&2; exit 2; }

LOCK_FILE="${LOCK_FILE:-/tmp/straylight-machine.lock}"
LOCK_WAIT="${LOCK_WAIT:-1800}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=with-host-lock.sh
. "$SCRIPT_DIR/with-host-lock.sh"

# A local path must stay local. Do not pass release secrets, URL rewrites,
# hooks, monitor commands, lazy fetches or user filters to staging.
release_git() {
  env -i PATH="$PATH" HOME="$HOME" LANG="${LANG:-C}" TMPDIR="${TMPDIR:-/tmp}" \
    GIT_ALLOW_PROTOCOL="${GIT_ALLOW_PROTOCOL-file:https:ssh}" GIT_TERMINAL_PROMPT=0 \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_NO_LAZY_FETCH=1 GIT_NO_REPLACE_OBJECTS=1 \
    SSH_AUTH_SOCK="${SSH_AUTH_SOCK:-}" \
    GIT_SSH_COMMAND='ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=yes -o ClearAllForwardings=yes' \
    git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c http.followRedirects=false \
      -c submodule.recurse=false -c fetch.recurseSubmodules=false "$@"
}

require_clean_checkout() {
  local status entries makefile
  status="$(release_git status --porcelain --untracked-files=all --ignore-submodules=none)" || return 1
  if [ -n "$status" ]; then
    echo "::error::Deploy requires a clean checkout" >&2
    return 1
  fi

  # Git status can hide changes to paths marked assume-unchanged or skip-worktree.
  # The flags also cover sparse checkouts, which cannot provide the entire tree.
  entries="$(release_git ls-files -v)" || return 1
  if LC_ALL=C grep -q '^[a-zS] ' <<< "$entries"; then
    echo "::error::Deploy requires all tracked paths to be checked out and checked for changes" >&2
    return 1
  fi

  # GNU make prefers these names over the contract's Makefile, including
  # during recursive make calls. A locally ignored override can hide from status.
  for makefile in GNUmakefile makefile; do
    if [ -e "$makefile" ] || [ -L "$makefile" ]; then
      # On case-insensitive macOS volumes, makefile can be the tracked Makefile.
      if [ "$makefile" -ef Makefile ]; then
        continue
      fi
      release_git ls-files --error-unmatch -- "$makefile" >/dev/null 2>&1 || {
        echo "::error::Deploy cannot use untracked makefile $makefile" >&2
        return 1
      }
    fi
  done
}

run_deploy() {
  local root app home releases verified release target=deploy source git_format
  root="$(release_git -C "$REPO_DIR" rev-parse --show-toplevel)"
  cd "$root"
  require_clean_checkout || return 1
  app="${DEPLOY_APP:-${GITHUB_REPOSITORY:-${root##*/}}}"
  app="$(printf '%s' "${app##*/}" | tr '[:upper:]' '[:lower:]')"
  [[ "$app" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || { echo "::error::Invalid application name" >&2; return 2; }
  home="${HOMELAB_DIR:-$HOME/.homelab}"
  case "$home" in /*) ;; *) echo "HOMELAB_DIR must be absolute" >&2; return 2 ;; esac
  releases="$home/releases/$app"
  verified="$home/verified-releases/$app/$SHA"
  export DEPLOY_SHA="$SHA" DEPLOY_APP="$app"
  if [ "$mode" = ci ]; then
    "$SCRIPT_DIR/release-gate.sh"
  fi
  unset GH_TOKEN
  if [ "$mode" = rollback ]; then
    [ "${SCHEMA_COMPATIBLE_SHA:-}" = "$SHA" ] ||
      { echo "::error::Review schema compatibility and set SCHEMA_COMPATIBLE_SHA to this exact SHA" >&2; return 1; }
    [ -s "$verified" ] && [ ! -L "$verified" ] || { echo "::error::No verified release for the requested SHA" >&2; return 1; }
    IFS= read -r release < "$verified"
    [ "$(dirname "$release")" = "$releases" ] && [[ "${release##*/}" == "$SHA".* ]] &&
      [ -d "$release/.git" ] && [ ! -L "$release" ] ||
      { echo "::error::Invalid saved release" >&2; return 1; }
    python3 -ISB "$SCRIPT_DIR/release_seal.py" check "$app" "$SHA" "$release" "$home"
    target=activate
  else
    mkdir -p "$releases"
    release="$(mktemp -d "$releases/$SHA.XXXXXXXX")"
    git_format="$(release_git rev-parse --show-object-format)"
    release_git init --quiet --template= --object-format="$git_format" "$release"
    source="$root"
    if ! release_git cat-file -e "$SHA^{commit}" 2>/dev/null; then
      # CI must use the exact local object it just qualified. An operator
      # checkout can also be shallow. Never send a private revision to a
      # different repository, a redirect, or an arbitrary origin helper.
      [ "$mode" != ci ] || { echo "::error::Qualified commit missing locally" >&2; return 1; }
      source="$(release_git config --get remote.origin.url)"
      case "$source" in
        /*) [ -d "$source" ] || { echo "::error::Missing local release origin" >&2; return 1; } ;;
        *)
          case "$(printf '%s' "${source%.git}" | tr '[:upper:]' '[:lower:]')" in
            "https://github.com/eshea/$app"|"git@github.com:eshea/$app"|"ssh://git@github.com/eshea/$app") ;;
            *) echo "::error::Unapproved release origin" >&2; return 1 ;;
          esac
          ;;
      esac
    fi
    release_git -C "$release" fetch --quiet --no-tags --no-recurse-submodules --depth=1 -- "$source" "$SHA"
    release_git -C "$release" checkout --quiet --detach "$SHA"
  fi
  cd "$release"
  [ "$(release_git rev-parse HEAD)" = "$SHA" ] || { echo "::error::Release commit mismatch" >&2; return 1; }
  release_git ls-files --error-unmatch -- Makefile >/dev/null 2>&1 || {
    echo "::error::Requested commit has no tracked deployment Makefile" >&2
    return 1
  }
  require_clean_checkout || return 1

  # Operator deployments and rollbacks can select an older sealed tree.
  # Use the current controller before the candidate can run any Make target.
  if [ "$mode" != ci ]; then
    python3 -ISB "$SCRIPT_DIR/pm2_manifest.py" --check-daemon
  fi
  "$SCRIPT_DIR/release-state.sh" attempt "$app" "$SHA"
  export ARMITAGE_DEFER_SAVE=1 PYTHONDONTWRITEBYTECODE=1
  make -f Makefile "$target"
  make -f Makefile health
  if [ "$mode" = rollback ]; then
    python3 -ISB "$SCRIPT_DIR/release_seal.py" check "$app" "$SHA" "$release" "$home"
  else
    require_clean_checkout || return 1
    python3 -ISB "$SCRIPT_DIR/release_seal.py" seal "$app" "$SHA" "$release" "$home"
  fi
  # Always finalize with the current controller, including a rollback to
  # an older sealed app. Its final probe and receipt can still veto promotion.
  python3 -ISB "$SCRIPT_DIR/activate-pm2.py" --finalize
  echo "[deploy] verified $app @ $SHA"
}

with_host_lock "$LOCK_WAIT" "$LOCK_FILE" run_deploy
