#!/usr/bin/env bash
# Run a command under the cross-repository Straylight host lock.
#
# Uses atomic mkdir and records the owner's PID, so every caller contends on the same
# primitive even when their PATHs differ. It requires no external lock utility
# and refuses to run when the lock cannot be acquired.
#
# Usage: with-host-lock.sh <wait-seconds> <lock-file> <command> [args...]

# A supervisor owns the directory until the complete command group drains.
# A missing or dead owner alone never authorizes reclaim. After an unclean
# shutdown drain ALL users of the host lock before manual recovery.
_armitage_with_host_lock() {
  local wait_seconds="${1:-}" lock_file="${2:-}" lock_dir holder deadline
  local owner_pid="" child_pid="" command_group="" code=0
  local command_starting=0 pending_code="" pending_signal=""
  shift 2 || true

  [[ "$wait_seconds" =~ ^[0-9]+$ ]] \
    || { echo "ERROR: lock wait must be a non-negative integer" >&2; exit 2; }
  [ -n "$lock_file" ] \
    || { echo "ERROR: lock file is required" >&2; exit 2; }
  [ "$#" -gt 0 ] \
    || { echo "ERROR: command is required" >&2; exit 2; }

  case "$lock_file" in
    /*) ;;
    *) lock_file="$PWD/$lock_file" ;;
  esac
  lock_dir="${lock_file}.d"
  deadline=$((SECONDS + 10#$wait_seconds))
  # Older Freeside jobs publish a separate metadata guard. Never pass a
  # leftover guard even when an interrupted launch left no final directory.
  while [ -e "$lock_file.guard" ] || [ -L "$lock_file.guard" ] ||
        ! mkdir -m 700 "$lock_dir" 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      # The path can be replaced by another caller at any time. Reading a dead
      # PID does not establish ownership of the directory we would delete.
      holder=""
      if [ ! -L "$lock_dir" ]; then
        local record
        for record in "$lock_dir/owner" "$lock_dir/pid"; do
          if [ -f "$record" ] && [ ! -L "$record" ]; then
            { IFS= read -r holder < "$record"; } 2>/dev/null || true
            [[ "$holder" =~ ^[0-9]+$ ]] && break
            holder=""
          fi
        done
      fi
      echo "ERROR: timed out waiting for $lock_file${holder:+ (recorded PID $holder)}" >&2
      echo "If the lock is stale, drain all callers before inspecting and clearing $lock_dir or $lock_file.guard." >&2
      exit 1
    fi
    sleep 1
  done

  # Freeze these values because stock macOS Bash unwinds function locals
  # before EXIT. A direct child's PPID works on Bash 3 without BASHPID.
  /bin/sh -c 'printf "%s\n" "$PPID"' > "$lock_dir/owner" || exit 1
  IFS= read -r owner_pid < "$lock_dir/owner" || exit 1
  refresh_cleanup_trap() {
    local cleanup_command
    printf -v cleanup_command 'cleanup_host_lock "$?" %q %q %q' "$lock_dir" "$owner_pid" "$command_group"
    # shellcheck disable=SC2064
    trap "$cleanup_command" EXIT
  }
  group_alive() {
    local members pgid state extra zombie=0
    [[ "$1" =~ ^[1-9][0-9]*$ ]] && kill -0 -- "-$1" 2>/dev/null || return 1
    # A successful signal probe takes precedence over missing or truncated ps
    # output. Only a positively identified zombie-only group can be ignored.
    members="$(ps -axo pgid=,stat= 2>/dev/null)" || return 0
    while read -r pgid state extra; do
      [ "$pgid" = "$1" ] || continue
      [[ "$state" = Z* && -z "$extra" ]] || return 0
      zombie=1
    done <<< "$members"
    [ "$zombie" -eq 0 ]
  }
  stop_host_command() {
    local stop_deadline
    if [ "$command_starting" -eq 1 ]; then
      pending_code="$1"; pending_signal="$2"
      return
    fi
    trap '' INT TERM
    # make/recipe shells can fork while handling the first group signal. Reap
    # the complete owned group before waiting on its leader, including children
    # forked during signal handling and processes that ignore the initial signal.
    stop_deadline=$((SECONDS + 2))
    while group_alive "$command_group"; do
      kill -s "$2" -- "-$command_group" 2>/dev/null || true
      [ "$SECONDS" -lt "$stop_deadline" ] || break
      sleep 0.05
    done
    stop_deadline=$((SECONDS + 2))
    while group_alive "$command_group"; do
      kill -s KILL -- "-$command_group" 2>/dev/null || true
      [ "$SECONDS" -lt "$stop_deadline" ] || break
      sleep 0.05
    done
    if [ -n "$child_pid" ]; then wait "$child_pid" 2>/dev/null || true; fi
    exit "$1"
  }
  # shellcheck disable=SC2329 # Called by EXIT.
  cleanup_host_lock() {
    local result="$1" dir="$2" owner="$3" group="$4" recorded="" settle=$((SECONDS + 2))
    trap - EXIT
    trap '' INT TERM
    while group_alive "$group" && [ "$SECONDS" -lt "$settle" ]; do sleep 0.05; done
    if group_alive "$group" || [ -L "$dir" ] || [ ! -f "$dir/owner" ] || [ -L "$dir/owner" ] ||
       ! IFS= read -r recorded < "$dir/owner" || [ "$recorded" != "$owner" ] ||
       ! rm -f "$dir/owner" "$dir/pgid" || ! rmdir "$dir"; then
      echo "ERROR: could not safely release $dir. Inspect ownership and remaining processes." >&2
      if [ "$result" -eq 0 ]; then result=1; fi
    fi
    exit "$result"
  }
  refresh_cleanup_trap
  trap 'stop_host_command 130 INT' INT
  trap 'stop_host_command 143 TERM' TERM
  command_starting=1
  set -m
  # Disable monitor mode inside the child too. A protected shell function must
  # not create fresh foreground groups when it invokes make/xcodebuild.
  (
    set +m
    if [ "$(type -t "$1")" = file ]; then exec "$@"; fi
    "$@"
  ) &
  child_pid=$!
  command_group="$child_pid"
  set +m
  refresh_cleanup_trap
  printf '%s\n' "$command_group" > "$lock_dir/pgid"
  command_starting=0
  if [ -n "$pending_code" ]; then stop_host_command "$pending_code" "$pending_signal"; fi
  echo "[host-lock] acquired $lock_file with portable host lock"
  wait "$child_pid" || code=$?
  exit "$code"
}

with_host_lock() {
  local supervisor_pid="" code=0 signal_code="" pending_signal=""
  local previous_int previous_term monitor_was_enabled=0
  previous_int="$(trap -p INT)"
  previous_term="$(trap -p TERM)"
  # Wait on an asynchronous supervisor so Bash runs these traps immediately.
  # A synchronous foreground subshell would defer the caller's TERM trap until
  # the protected work had already finished.
  trap 'signal_code=130; pending_signal=INT; if [ -n "$supervisor_pid" ]; then kill -s INT "$supervisor_pid" 2>/dev/null || true; fi' INT
  trap 'signal_code=143; pending_signal=TERM; if [ -n "$supervisor_pid" ]; then kill -s TERM "$supervisor_pid" 2>/dev/null || true; fi' TERM
  # Without monitor mode, Bash starts asynchronous jobs with INT ignored; that
  # inherited disposition would defeat Ctrl-C forwarding to the supervisor.
  case "$-" in *m*) monitor_was_enabled=1 ;; esac
  set -m
  _armitage_with_host_lock "$@" &
  supervisor_pid=$!
  if [ "$monitor_was_enabled" -eq 0 ]; then set +m; fi
  if [ -n "$pending_signal" ]; then kill -s "$pending_signal" "$supervisor_pid" 2>/dev/null || true; fi
  while :; do
    wait "$supervisor_pid" || code=$?
    kill -0 "$supervisor_pid" 2>/dev/null || break
  done
  trap - INT TERM
  if [ -n "$previous_int" ]; then eval "$previous_int"; fi
  if [ -n "$previous_term" ]; then eval "$previous_term"; fi
  if [ -n "$signal_code" ]; then code="$signal_code"; fi
  return "$code"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
  [ "$#" -ge 3 ] || {
    echo "usage: $0 <wait-seconds> <lock-file> <command> [args...]" >&2
    exit 2
  }
  with_host_lock "$@"
fi
