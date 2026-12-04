#!/bin/zsh
# Regression test: a short-lived relaunch helper must not end a launch session.
#
# 2026-12-04, right after Antigravity updated itself to 2.38.0, the menu bar
# logged:
#
#   09:08:48.828  Antigravity launch detected
#   09:08:48.953  Antigravity exit detected            (125 ms later)
#   09:08:48.953  Antigravity startup failed: ...完成网络接管前退出...
#   09:08:54.756  Starting automatic recovery          (kills the healthy app)
#
# The app, its Squirrel update relay and Electron helpers all share
# com.google.antigravity, so one terminate notification says nothing about the
# app under that bundle id. The previous code failed the session on the first
# terminate and auto-recovery then killed the process the user was waiting for,
# six times in two minutes.
#
# LaunchLifecycle is compiled straight out of main.swift and executed here:
# deleting the transient filter or the grace window turns this red, which a grep
# on the source cannot prove.

set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MAIN="$ROOT_DIR/src/MenuBar/main.swift"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/launch-lifecycle-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

failures=0
fail() {
  printf '%s\n' "$1" >&2
  failures=$(( failures + 1 ))
}

# --- slice the enum out of the app source -------------------------------
# Foundation is not implied in a fragment: the enum reasons about Date and
# TimeInterval, so the harness supplies the import the app file has at its top.
printf 'import Foundation\n' > "$WORK/LaunchLifecycle.swift"
/usr/bin/awk '
  /^enum LaunchLifecycle \{/ { capture = 1 }
  capture { print }
  capture && /^\}/ { exit }
' "$MAIN" >> "$WORK/LaunchLifecycle.swift"

if ! /usr/bin/grep -q 'static func confirmsExit' "$WORK/LaunchLifecycle.swift"; then
  printf 'could not extract LaunchLifecycle from %s\n' "$MAIN" >&2
  exit 1
fi

cat > "$WORK/main.swift" <<'SWIFT'
import Foundation

func expect(_ condition: Bool, _ label: String) {
    if condition {
        print("ok   \(label)")
    } else {
        print("FAIL \(label)")
        exit(1)
    }
}

let t0 = Date(timeIntervalSinceReferenceDate: 0)
let timeout: TimeInterval = 6

// --- a relaunch helper is not the app -----------------------------------
expect(LaunchLifecycle.isTransient(lifetime: 0.12),
       "the reported 120 ms process is a relaunch helper")
expect(LaunchLifecycle.isTransient(lifetime: 0.95),
       "a sub-second process is still a helper")
expect(!LaunchLifecycle.isTransient(lifetime: 1),
       "a full second is not treated as transient")
expect(!LaunchLifecycle.isTransient(lifetime: 30),
       "a long-lived process is the app")
expect(!LaunchLifecycle.isTransient(lifetime: -1),
       "an impossible lifetime is not called transient")

// --- an exit alone never ends the session -------------------------------
expect(!LaunchLifecycle.confirmsExit(
        launchStartedAt: t0,
        exitObservedAt: t0.addingTimeInterval(0.12),
        now: t0.addingTimeInterval(0.12 + 1.9),
        observationTimeout: timeout),
       "no failure inside the grace window")

expect(!LaunchLifecycle.confirmsExit(
        launchStartedAt: t0,
        exitObservedAt: t0.addingTimeInterval(1),
        now: t0.addingTimeInterval(4),
        observationTimeout: timeout),
       "no failure while the app still has observation time left")

// --- but a confirmed exit still fails -----------------------------------
expect(LaunchLifecycle.confirmsExit(
        launchStartedAt: t0,
        exitObservedAt: t0.addingTimeInterval(1),
        now: t0.addingTimeInterval(timeout),
        observationTimeout: timeout),
       "a confirmed exit fails once both windows elapsed")

// A late exit must still get its own grace period rather than failing on the
// very next poll.
expect(!LaunchLifecycle.confirmsExit(
        launchStartedAt: t0,
        exitObservedAt: t0.addingTimeInterval(5.9),
        now: t0.addingTimeInterval(6.4),
        observationTimeout: timeout),
       "a late exit still gets its grace window")
expect(LaunchLifecycle.confirmsExit(
        launchStartedAt: t0,
        exitObservedAt: t0.addingTimeInterval(5.9),
        now: t0.addingTimeInterval(5.9 + LaunchLifecycle.terminationGrace),
        observationTimeout: timeout),
       "the late exit fails after its grace window")

print("Launch lifecycle behaviour verified.")
SWIFT

if ! /usr/bin/xcrun swiftc -O -swift-version 5 \
    "$WORK/LaunchLifecycle.swift" "$WORK/main.swift" -o "$WORK/lifecycle-test" 2>"$WORK/err"; then
  cat "$WORK/err" >&2
  fail 'could not compile the extracted LaunchLifecycle with the test harness'
fi

if [[ -x "$WORK/lifecycle-test" ]]; then
  "$WORK/lifecycle-test" || fail 'launch lifecycle behaviour assertions failed'
fi

# --- static contract: the notification path must not decide on its own ---
# The crash loop existed because handleWorkspaceNotification() called
# recordFailure() straight from the terminate notification. Slice the body and
# assert the decision moved to the status probe.
slice_function() {
  /usr/bin/awk -v name="$1" '
    index($0, name) && depth == 0 && !started { started = 1 }
    started {
      print
      opens = gsub(/\{/, "{")
      closes = gsub(/\}/, "}")
      depth += opens - closes
      if (depth == 0 && seen_brace) exit
      if (opens > 0) seen_brace = 1
    }
  ' "$MAIN"
}

notification_body=$(slice_function "func handleWorkspaceNotification(")
[[ -n "$notification_body" ]] || fail 'could not slice handleWorkspaceNotification() from main.swift'
if printf '%s\n' "$notification_body" | /usr/bin/grep -q 'recordFailure'; then
  fail 'the terminate notification still records a failure directly; it must wait for the status probe'
fi
printf '%s\n' "$notification_body" | /usr/bin/grep -q 'LaunchLifecycle.isTransient' \
  || fail 'the terminate path no longer filters transient relaunch helpers'
printf '%s\n' "$notification_body" | /usr/bin/grep -q 'startupTerminationObservedAt = now' \
  || fail 'the terminate path no longer defers the decision to the status probe'

status_body=$(slice_function "func handleStatusOutput(")
[[ -n "$status_body" ]] || fail 'could not slice handleStatusOutput() from main.swift'
printf '%s\n' "$status_body" | /usr/bin/grep -q 'LaunchLifecycle.confirmsExit' \
  || fail 'the status probe no longer shares the confirmation rule for observed exits'
printf '%s\n' "$status_body" | /usr/bin/grep -q '在完成网络接管前退出' \
  || fail 'the exit-during-startup failure reason disappeared'

if (( failures > 0 )); then
  printf 'Launch lifecycle: %d failure(s).\n' "$failures" >&2
  exit 1
fi

printf 'A helper exit no longer ends a launch session; the probe confirms real exits.\n'
