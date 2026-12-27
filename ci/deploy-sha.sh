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

require_clean_checkout() {
  local status entries makefile
  status="$(git status --porcelain --untracked-files=all --ignore-submodules=none)" || return 1
  if [ -n "$status" ]; then
    echo "::error::Deploy requires a clean checkout" >&2
    return 1
  fi

  # Git status can hide changes to paths marked assume-unchanged or skip-worktree.
  # The flags also cover sparse checkouts, which cannot provide the entire tree.
  entries="$(git ls-files -v)" || return 1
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
      git ls-files --error-unmatch -- "$makefile" >/dev/null 2>&1 || {
        echo "::error::Deploy cannot use untracked makefile $makefile" >&2
        return 1
      }
    fi
  done
}

run_deploy() {
  local root app home releases verified release target=deploy source git_format
  root="$(git -C "$REPO_DIR" rev-parse --show-toplevel)"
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
    git_format="$(git rev-parse --show-object-format)"
    git init --quiet --template= --object-format="$git_format" "$release"
    source="$root"
    if ! GIT_NO_LAZY_FETCH=1 git cat-file -e "$SHA^{commit}" 2>/dev/null; then
      # CI must use the exact local object it just qualified. An operator
      # checkout can also be shallow. Never send a private revision to a
      # different repository, a redirect, or an arbitrary origin helper.
      [ "$mode" != ci ] || { echo "::error::Qualified commit missing locally" >&2; return 1; }
      source="$(git remote get-url origin)"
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
    git -C "$release" -c http.followRedirects=false -c core.hooksPath=/dev/null \
      fetch --quiet --no-tags --depth=1 -- "$source" "$SHA"
    git -C "$release" -c core.hooksPath=/dev/null checkout --quiet --detach "$SHA"
  fi
  cd "$release"
  [ "$(git rev-parse HEAD)" = "$SHA" ] || { echo "::error::Release commit mismatch" >&2; return 1; }
  git ls-files --error-unmatch -- Makefile >/dev/null 2>&1 || {
    echo "::error::Requested commit has no tracked deployment Makefile" >&2
    return 1
  }
  require_clean_checkout || return 1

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
  python3 -ISB ci/activate-pm2.py --save
  make -f Makefile health
  "$SCRIPT_DIR/release-state.sh" verified "$app" "$SHA" "$release"
  echo "[deploy] verified $app @ $SHA"
}

with_host_lock "$LOCK_WAIT" "$LOCK_FILE" run_deploy
