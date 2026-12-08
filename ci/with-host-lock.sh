#!/usr/bin/env bash
# Run a command under the cross-repository Straylight host lock.
#
# Uses atomic mkdir plus a supervisor PID and command process group, so every caller contends on the same
# primitive even when their PATHs differ. A short-lived guard serializes owner
# changes, including stale recovery. It requires no external lock utility.
# An abandoned .guard fails closed; inspect it before removing it manually.
#
# Usage: with-host-lock.sh <wait-seconds> <lock-file> <command> [args...]

_armitage_with_host_lock() {
  local wait_seconds="${1:-}" lock_file="${2:-}" lock_dir guard_dir holder deadline
  local guard_held=0 lock_owned=0
  local owner_pid="" child_pid="" command_group="" held_group="" code=0
  local command_starting=0 pending_code="" pending_signal=""
  shift 2 || true

  [[ "$wait_seconds" =~ ^[0-9]+$ ]] \
    || { echo "ERROR: lock wait must be a non-negative integer" >&2; exit 2; }
  [ -n "$lock_file" ] \
    || { echo "ERROR: lock file is required" >&2; exit 2; }
  [ "$#" -gt 0 ] \
    || { echo "ERROR: command is required" >&2; exit 2; }

  lock_dir="${lock_file}.d"
  guard_dir="${lock_file}.guard"
  deadline=$((SECONDS + wait_seconds))

  release_guard() {
    if [ "$guard_held" -eq 1 ]; then
      rmdir "$guard_dir" 2>/dev/null \
        || { echo "ERROR: could not release metadata guard $guard_dir" >&2; return 1; }
      guard_held=0
      refresh_cleanup_trap
    fi
  }
  refresh_cleanup_trap() {
    local cleanup_command
    # Bash 3 unwinds a background function's locals before its EXIT trap runs.
    # Freeze ownership as quoted arguments while those values are still in scope.
    printf -v cleanup_command 'cleanup_host_lock "$?" %q %q %q %q %q %q' \
      "$lock_dir" "$guard_dir" "$lock_owned" "$guard_held" "$owner_pid" "$command_group"
    # shellcheck disable=SC2064 # Ownership must be frozen before Bash unwinds locals.
    trap "$cleanup_command" EXIT
  }
  group_alive() {
    local members
    [[ "$1" =~ ^[1-9][0-9]*$ ]] && kill -0 -- "-$1" 2>/dev/null || return 1
    # kill -0 also sees zombies. They cannot execute protected work and may
    # remain until an orphan-reaping parent runs; do not strand a finished lock.
    members="$(ps -axo pgid=,stat= 2>/dev/null)" || return 0
    printf '%s\n' "$members" | awk -v group="$1" '
      $1 == group && $2 !~ /^Z/ { live=1 }
      END { exit !live }
    '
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
  # shellcheck disable=SC2329 # Invoked by the EXIT trap.
  cleanup_host_lock() {
    local cleanup_code="$1" lock_dir="$2" guard_dir="$3" lock_owned="$4" guard_held="$5"
    local owner_pid="$6" command_group="$7" cleanup_deadline holder settle_deadline
    trap - EXIT
    if [ "$lock_owned" -eq 1 ]; then
      cleanup_deadline=$((SECONDS + 5))
      while [ "$guard_held" -eq 0 ]; do
        if mkdir "$guard_dir" 2>/dev/null; then
          guard_held=1
        elif [ "$SECONDS" -ge "$cleanup_deadline" ]; then
          echo "ERROR: could not release $lock_dir; inspect $guard_dir" >&2
          if [ "$cleanup_code" -eq 0 ]; then cleanup_code=1; fi
          exit "$cleanup_code"
        else
          sleep 1
        fi
      done
      holder=""
      if [ -r "$lock_dir/pid" ]; then IFS= read -r holder < "$lock_dir/pid" || true; fi
      if [ -n "$owner_pid" ] && [ "$holder" = "$owner_pid" ]; then
        # A terminated shell function can exit just before its signalled child.
        # Give that group a bounded chance to finish before retaining ownership.
        settle_deadline=$((SECONDS + 1))
        while group_alive "$command_group" && [ "$SECONDS" -lt "$settle_deadline" ]; do
          sleep 0.05
        done
        if group_alive "$command_group"; then
          echo "[host-lock] retaining $lock_dir for surviving command group $command_group" >&2
          if [ "$cleanup_code" -eq 0 ]; then cleanup_code=1; fi
        else
          if ! rm -f "$lock_dir/pid" "$lock_dir/pgid" || ! rmdir "$lock_dir" 2>/dev/null; then
            echo "ERROR: could not remove owned lock metadata $lock_dir" >&2
            if [ "$cleanup_code" -eq 0 ]; then cleanup_code=1; fi
          fi
        fi
      else
        echo "ERROR: lock ownership changed before cleanup: $lock_dir" >&2
        if [ "$cleanup_code" -eq 0 ]; then cleanup_code=1; fi
      fi
    fi
    if [ "$guard_held" -eq 1 ] && ! rmdir "$guard_dir" 2>/dev/null; then
      echo "ERROR: could not release metadata guard $guard_dir" >&2
      if [ "$cleanup_code" -eq 0 ]; then cleanup_code=1; fi
    fi
    exit "$cleanup_code"
  }
  refresh_cleanup_trap
  trap 'stop_host_command 130 INT' INT
  trap 'stop_host_command 143 TERM' TERM

  while :; do
    holder=""
    if mkdir "$guard_dir" 2>/dev/null; then
      guard_held=1
      refresh_cleanup_trap
      if [ -r "$lock_dir/pid" ]; then IFS= read -r holder < "$lock_dir/pid" || true; fi
      held_group=""
      if [ -r "$lock_dir/pgid" ]; then IFS= read -r held_group < "$lock_dir/pgid" || true; fi
      if [[ "$holder" =~ ^[0-9]+$ ]] && ! kill -0 "$holder" 2>/dev/null; then
        # Old copies wrote only pid. New copies also retain the protected group:
        # a killed supervisor does not make its still-running children disposable.
        if [ ! -e "$lock_dir/pgid" ] || { [[ "$held_group" =~ ^[1-9][0-9]*$ ]] && ! group_alive "$held_group"; }; then
          echo "[host-lock] removing stale lock held by dead PID $holder"
          rm -f "$lock_dir/pid" "$lock_dir/pgid"
          rmdir "$lock_dir" 2>/dev/null || true
        fi
      fi
      if mkdir "$lock_dir" 2>/dev/null; then
        lock_owned=1
        refresh_cleanup_trap
        # Unlike $$, a direct child's PPID identifies THIS function subshell on
        # stock Bash 3 as well. Avoid command substitution, which adds a parent.
        /bin/sh -c 'printf "%s\n" "$PPID"' > "$lock_dir/pid"
        IFS= read -r owner_pid < "$lock_dir/pid"
        refresh_cleanup_trap
        break
      fi
      release_guard
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "ERROR: timed out waiting for $lock_file${holder:+ (held by PID $holder)}; inspect $lock_dir and $guard_dir" >&2
      exit 1
    fi
    sleep 1
  done

  # Hold the metadata guard through launch/publication. A crash in that short
  # window leaves the guard behind and fails closed instead of losing a child.
  command_starting=1
  set -m
  # Disable monitor mode inside the child too. A protected shell function must
  # not create fresh foreground groups when it invokes make/xcodebuild.
  ( set +m; "$@" ) &
  child_pid=$!
  command_group="$child_pid"
  set +m
  refresh_cleanup_trap
  printf '%s\n' "$command_group" > "$lock_dir/pgid"
  command_starting=0
  release_guard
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
