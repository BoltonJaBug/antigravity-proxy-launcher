#!/bin/zsh
# Regression test: a launch that produces no process is retried once.
#
# In the 09:08 recovery round the engine quit the app, ran `open --env ...` and
# five seconds later reported:
#
#   AUTO_RECOVER_ERROR_BEGIN
#   Antigravity 主程序启动后已退出，界面未能正常打开。
#   AUTO_RECOVER_ERROR_END
#
# LaunchServices had accepted the request while the previous instance was still
# tearing down, so no new process ever appeared -- the app was simply gone and
# the menu bar was left in a failed state. The monitor now measures a missing
# window from the last sighting, relaunches once, and only then reports.
#
# diagnose_startup() is sliced out of the engine and executed, with main_pid and
# the launch action stubbed, so the retry policy is asserted rather than grepped.

set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENGINE="$ROOT_DIR/src/AntigravityProxy"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/startup-relaunch-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

failures=0
fail() {
  printf '%s\n' "$1" >&2
  failures=$(( failures + 1 ))
}

ANTIGRAVITY_APP='/Applications/Antigravity.app'

# The log helpers sit directly above the monitor and are part of its contract,
# so slice them in as well (same range test.sh uses).
eval "$(/usr/bin/awk '
  /^log_line_count\(\)/ { capture = 1 }
  /^main_pid\(\)/ { capture = 0 }
  capture { print }
' "$ENGINE")"

if ! typeset -f diagnose_startup >/dev/null 2>&1; then
  printf 'could not slice diagnose_startup() from %s\n' "$ENGINE" >&2
  exit 1
fi

make_logs() {
  local home="$1"
  mkdir -p "$home/Library/Logs/Antigravity"
  printf 'Starting app (v2.38.0)\n' > "$home/Library/Logs/Antigravity/main.log"
  printf 'old server log\n' > "$home/Library/Logs/Antigravity/language_server.log"
}

# --- 1. no process, one relaunch, then the app appears --------------------
CASE1="$WORK/case1"
make_logs "$CASE1"
LAUNCH1="$WORK/launch1"
: > "$LAUNCH1"
(
  HOME="$CASE1"
  STARTUP_CHECK_SECONDS=5
  STARTUP_MISSING_SECONDS=1
  main_pid() {
    # Mirrors the real sequence: nothing appears until the relaunch was issued.
    [[ -s "$LAUNCH1" ]] && printf '12345\n'
    return 0
  }
  launch_antigravity() { printf 'relaunch\n' >> "$LAUNCH1"; }
  notify() { :; }
  show_error() { printf 'unexpected startup error: %s\n' "$1" >&2; return 1; }

  diagnose_startup 0 '' 0 ''
)
case1_status=$?
[[ $case1_status -eq 0 ]] || fail 'a launch that came up after the relaunch was reported as a failure'
case1_launches=$(/usr/bin/wc -l < "$LAUNCH1" | /usr/bin/tr -d ' ')
[[ "$case1_launches" == '1' ]] \
  || fail "the monitor must relaunch exactly once when no process appears (relaunched ${case1_launches}x)"

# --- 2. still nothing: report after the single retry ----------------------
CASE2="$WORK/case2"
make_logs "$CASE2"
LAUNCH2="$WORK/launch2"
: > "$LAUNCH2"
case2_output=$(
  HOME="$CASE2"
  STARTUP_CHECK_SECONDS=10
  STARTUP_MISSING_SECONDS=1
  main_pid() { return 0; }
  launch_antigravity() { printf 'relaunch\n' >> "$LAUNCH2"; }
  notify() { :; }
  show_error() { printf '%s\n' "$1"; return 1; }

  diagnose_startup 0 '' 0 ''
)
case2_status=$?
[[ $case2_status -eq 1 ]] || fail 'an app that never appeared must be reported as a failure'
printf '%s\n' "$case2_output" | /usr/bin/grep -q '主程序启动后已退出' \
  || fail 'the launch failure reason disappeared'
case2_launches=$(/usr/bin/wc -l < "$LAUNCH2" | /usr/bin/tr -d ' ')
[[ "$case2_launches" == '1' ]] \
  || fail "a broken install must not loop; expected one retry, saw ${case2_launches}"

# --- 3. a handover gap is not a failure ----------------------------------
# Electron replaces its main process during startup. A short gap between two
# sightings used to be indistinguishable from a crash because the window ran
# from the start of the launch.
CASE3="$WORK/case3"
make_logs "$CASE3"
LAUNCH3="$WORK/launch3"
: > "$LAUNCH3"
(
  HOME="$CASE3"
  STARTUP_CHECK_SECONDS=6
  STARTUP_MISSING_SECONDS=3
  main_pid() {
    local now=$SECONDS
    if (( now == 2 || now == 3 )); then
      return 0
    fi
    printf '12345\n'
  }
  launch_antigravity() { printf 'relaunch\n' >> "$LAUNCH3"; }
  notify() { :; }
  show_error() { printf 'handover reported as a failure: %s\n' "$1" >&2; return 1; }

  diagnose_startup 0 '' 0 ''
)
case3_status=$?
[[ $case3_status -eq 0 ]] || fail 'a process handover during startup was reported as a failure'
[[ ! -s "$LAUNCH3" ]] || fail 'a process handover triggered a relaunch'

if (( failures > 0 )); then
  printf 'Startup relaunch: %d failure(s).\n' "$failures" >&2
  exit 1
fi

printf 'A missing process window is retried once and measured from the last sighting.\n'
