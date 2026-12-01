#!/bin/zsh
# Regression test: the menu bar must not re-present the same failure alert.
#
# Root cause this guards: recordFailure() is reached from both user-initiated
# launches and automatic recovery cycles, and refreshStatus() runs every 1-20
# seconds. Each reached failure called showAlert(), so a persistent problem
# (missing proxy, unsupported region) re-opened a modal dialog on every cycle.
# The dialogs stacked and stole focus, making every other menu item unusable.
#
# The contract: an alert is presented at most once per distinct failure reason,
# and the suppression resets when a later check succeeds or the reason changes.
#
# This is a static contract test: the menu bar is a Swift binary without a test
# harness, so the test asserts on the source that the alert gate exists and that
# polling paths never call showAlert directly.

set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MAIN="$ROOT_DIR/src/MenuBar/main.swift"

failures=0
fail() {
  printf '%s\n' "$1" >&2
  failures=$(( failures + 1 ))
}

# --- the gate must exist --------------------------------------------------
/usr/bin/grep -q 'private var presentedFailureReason' "$MAIN" \
  || fail 'missing presentedFailureReason de-duplication state'
/usr/bin/grep -q 'private func presentFailureAlert' "$MAIN" \
  || fail 'missing presentFailureAlert gate'
/usr/bin/grep -q 'presentedFailureReason = nil' "$MAIN" \
  || fail 'de-duplication state is never reset after a success'

# --- polling paths must never alert --------------------------------------
# refreshStatus() / handleStatusOutput() / refreshIPInfoIfNeeded() are polled.
# Slice each body and assert no showAlert appears inside.
# Slice one function by brace depth. A regex "next function" boundary breaks on
# @objc members, which would silently fold a neighbouring function into the body
# and produce a false failure.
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

for fn in 'handleStatusOutput' 'refreshIPInfoIfNeeded' 'refreshStatus'; do
  body=$(slice_function "func ${fn}(")

  if [[ -z "$body" ]]; then
    fail "could not slice ${fn}() from main.swift"
    continue
  fi
  if printf '%s\n' "$body" | /usr/bin/grep -q 'showAlert'; then
    fail "${fn}() is polled but calls showAlert; polling must stay silent"
  fi
  if printf '%s\n' "$body" | /usr/bin/grep -q 'presentFailureAlert'; then
    fail "${fn}() is polled but presents a failure alert"
  fi
  # A modal is a modal whether it comes from showAlert() or a bespoke NSAlert.
  # confirmSafeRestart() ends in NSApp.activate + runModal, so polling it steals
  # focus exactly like the dialogs this task set out to remove. Comments are
  # stripped first: prose explaining why a modal is forbidden is not a call.
  code_only=$(printf '%s\n' "$body" | /usr/bin/grep -v '^[[:space:]]*//')
  for modal in 'confirmSafeRestart' 'runModal' 'NSAlert' 'NSApp.activate'; do
    if printf '%s\n' "$code_only" | /usr/bin/grep -q "$modal"; then
      fail "${fn}() is polled but opens a modal via ${modal}"
    fi
  done
done

# --- the launch path must go through the gate ----------------------------
record_failure=$(slice_function "func recordFailure(")
[[ -n "$record_failure" ]] || fail 'could not slice recordFailure() from main.swift'
if printf '%s\n' "$record_failure" | /usr/bin/grep -q 'showAlert'; then
  fail 'recordFailure() bypasses the de-duplication gate'
fi
printf '%s\n' "$record_failure" | /usr/bin/grep -q 'presentFailureAlert' \
  || fail 'recordFailure() does not report through the de-duplication gate'

# --- user actions present exactly one interruption, through the gate ------
# 检查代理 runs the engine and then reports the outcome itself. If the engine is
# allowed to show its own dialog (--dry-run is interactive) the click produces
# two sequential modals, and the raw showAlert bypasses de-duplication.
checkproxy_body=$(slice_function "func checkProxy(")
[[ -n "$checkproxy_body" ]] || fail 'could not slice checkProxy() from main.swift'
if printf '%s\n' "$checkproxy_body" | /usr/bin/grep -q 'presentedFailureReason = nil'; then
  fail 'checkProxy() clears the de-duplication latch before every check'
fi

proxycheck_outcome=$(/usr/bin/awk '
  /if isProxyCheck \{/ { capture = 1 }
  capture { print }
  capture && /^                }/ { exit }
' "$MAIN")
[[ -n "$proxycheck_outcome" ]] || fail 'could not find the proxy-check outcome branch'
if printf '%s\n' "$proxycheck_outcome" | /usr/bin/grep -q 'showAlert'; then
  fail 'proxy-check failure bypasses the de-duplication gate'
fi

# --- background recovery must never present a dialog ---------------------
# handleStatusOutput() starts --auto-recover on its own when it sees an
# unproxied Antigravity, so its failure path is a background path even though it
# runs an operation process. It must not open a modal dialog.
begin_operation=$(slice_function "func beginOperation(")
[[ -n "$begin_operation" ]] || fail 'could not slice beginOperation() from main.swift'
recovery_line=$(printf '%s\n' "$begin_operation" | /usr/bin/grep 'recordFailure(reason')
if [[ -z "$recovery_line" ]]; then
  fail 'beginOperation() does not record its failure at all'
elif ! printf '%s\n' "$recovery_line" | /usr/bin/grep -q 'announce: !automatic'; then
  fail "automatic recovery presents a dialog: $recovery_line"
fi

for call in '在完成网络接管前退出' '秒内未检测到官方主进程' '不可用，未执行自动接管'; do
  line=$(/usr/bin/grep "$call" "$MAIN" || true)
  [[ -n "$line" ]] || fail "missing failure call site: $call"
  printf '%s\n' "$line" | /usr/bin/grep -q 'announce: false' \
    || fail "polling-triggered failure still announces a dialog: $call"
done

# recordFailure must therefore carry an explicit announce decision.
/usr/bin/grep -q 'private func recordFailure(_ reason: String, announce:' "$MAIN" \
  || fail 'recordFailure() has no announce parameter; background failure is indistinguishable from a user action'

# --- the reason must be visible in the menu without a dialog -------------
/usr/bin/grep -q 'lastStatusError' "$MAIN" \
  || fail 'status failure reason is no longer tracked for the menu'
/usr/bin/grep -q 'failureDetailMenuItem' "$MAIN" \
  || fail 'failure detail menu entry disappeared'

if (( failures > 0 )); then
  printf 'Menu bar alert de-duplication: %d failure(s).\n' "$failures" >&2
  exit 1
fi

printf 'Polling paths stay silent; failures alert once per distinct reason.\n'
