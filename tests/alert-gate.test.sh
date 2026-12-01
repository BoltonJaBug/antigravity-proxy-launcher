#!/bin/zsh
# Regression test: the alert de-duplication rule must actually suppress.
#
# The menu bar itself has no test harness, and the sibling
# menubar-alert-dedup.test.sh can only grep the source -- deleting the guard
# `guard presentedFailureReason != reason` left that whole suite green. A
# grep can prove a symbol exists; it cannot prove the behaviour.
#
# AlertGate is therefore a pure function, compiled straight out of main.swift and
# executed here. Mutation-tested: making shouldPresent() always return true, or
# always false, or dropping the empty-reason guard, each turns this red.

set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MAIN="$ROOT_DIR/src/MenuBar/main.swift"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/alert-gate-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

failures=0
fail() {
  printf '%s\n' "$1" >&2
  failures=$(( failures + 1 ))
}

# --- slice the enum out of the app source -------------------------------
/usr/bin/awk '
  /^enum AlertGate \{/ { capture = 1 }
  capture { print }
  capture && /^\}/ { exit }
' "$MAIN" > "$WORK/AlertGate.swift"

if ! /usr/bin/grep -q 'static func shouldPresent' "$WORK/AlertGate.swift"; then
  printf 'could not extract AlertGate from %s\n' "$MAIN" >&2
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

// First failure is always presented.
expect(AlertGate.shouldPresent(reason: "no proxy", lastPresented: nil),
       "first failure is presented")

// The same failure again is suppressed -- this is the whole point.
expect(!AlertGate.shouldPresent(reason: "no proxy", lastPresented: "no proxy"),
       "repeating the same failure is suppressed")

// A different failure is news again.
expect(AlertGate.shouldPresent(reason: "unsupported region", lastPresented: "no proxy"),
       "a changed reason is presented")

// After a success the latch is nil, so the same reason may present again.
expect(AlertGate.shouldPresent(reason: "no proxy", lastPresented: nil),
       "a re-armed latch presents again")

// An empty reason must never open a dialog.
expect(!AlertGate.shouldPresent(reason: "", lastPresented: nil),
       "an empty reason is never presented")

// Whitespace-only is treated as empty by the caller's trim; the gate rejects it.
expect(!AlertGate.shouldPresent(reason: "", lastPresented: "previous"),
       "an empty reason stays silent even with history")

print("Alert gate behaviour verified.")
SWIFT

if ! /usr/bin/xcrun swiftc -O -swift-version 5 \
    "$WORK/AlertGate.swift" "$WORK/main.swift" -o "$WORK/gate-test" 2>"$WORK/err"; then
  cat "$WORK/err" >&2
  fail 'could not compile the extracted AlertGate with the test harness'
fi

if [[ -x "$WORK/gate-test" ]]; then
  "$WORK/gate-test" || fail 'alert gate behaviour assertions failed'
fi

if (( failures > 0 )); then
  printf 'Alert gate: %d failure(s).\n' "$failures" >&2
  exit 1
fi
