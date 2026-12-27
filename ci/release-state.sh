#!/usr/bin/env bash
# Atomic, private receipts for a release attempt and the last verified release.
# Call under the host lock. No receipt is a claim about the live process.
# release-state.sh attempt <app> <sha>
# release-state.sh verified <app> <sha> <immutable-release-directory>
set -euo pipefail
umask 077
action="${1:-}" app="${2:-}" sha="${3:-}" release="${4:-}"
home="${HOMELAB_DIR:-$HOME/.homelab}"
[[ "$home" = /* && "$app" =~ ^[a-z0-9][a-z0-9._-]*$ && "$sha" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] ||
  { echo "Invalid release identity" >&2; exit 2; }
record() {
  local file="$1" value="$2" tmp
  mkdir -p "$(dirname "$file")"
  tmp="$(mktemp "$file.XXXXXXXX")"
  printf '%s\n' "$value" > "$tmp"
  mv -f "$tmp" "$file"
}
case "$action" in
  attempt) record "$home/attempted-sha/$app" "$sha" ;;
  verified)
    [ "$sha" = "$(cat "$home/attempted-sha/$app")" ] &&
      [[ "$release" = /* ]] && [ -d "$release" ] && [ ! -L "$release" ] ||
      { echo "No matching attempt or release directory" >&2; exit 1; }
    record "$home/verified-releases/$app/$sha" "$release"
    record "$home/last-good-sha/$app" "$sha"
    ;;
  *) echo "Usage: release-state.sh {attempt|verified} app sha [release]" >&2; exit 2 ;;
esac
