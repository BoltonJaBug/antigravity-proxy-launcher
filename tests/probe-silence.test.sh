#!/bin/zsh
# Regression test: machine-readable probe modes (--status, --ip-info,
# --print-config, --check-region) must never touch the UI.
#
# Root cause this guards: the menu bar polls `AntigravityProxy --status` every
# 1-20 seconds. configure_proxy() runs before the mode dispatch, and on failure
# it called show_error(), which in interactive mode opens
# `osascript display dialog`. Every single poll therefore queued another modal
# dialog, and the waiting osascript processes stole focus so the menu itself
# could not be clicked.
#
# A probe must fail silently with a non-zero exit code: the menu bar reports
# the failure in its own status line. Only a user-initiated launch or check may
# present a dialog.
#
# Mutation-tested: dropping PROBE_MODE from the mode dispatch, removing the
# PROBE_MODE short-circuit in show_error(), or suppressing the dialog for
# --dry-run too, each turns this test red.

set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT_DIR/src/AntigravityProxy"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/probe-silence-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

UI_LOG="$WORK/ui.log"
: > "$UI_LOG"

# Records every UI invocation with its argv *and* the AppleScript it fed to
# stdin, so the assertions can tell a dialog apart from a notification.
cat > "$WORK/fake-osascript" <<WRAPPER
#!/bin/zsh
printf 'ARGV=%s\n' "\$*" >> "$UI_LOG"
script=\$(cat)
if [[ "\$script" == *'display dialog'* ]]; then
  printf 'KIND=dialog\n' >> "$UI_LOG"
elif [[ "\$script" == *'display notification'* ]]; then
  printf 'KIND=notification\n' >> "$UI_LOG"
else
  printf 'KIND=other\n' >> "$UI_LOG"
fi
exit 0
WRAPPER
chmod +x "$WORK/fake-osascript"

ui_calls() {
  /usr/bin/grep -c '^ARGV=' "$UI_LOG" 2>/dev/null | /usr/bin/tr -d ' '
}

failures=0
fail() {
  printf '%s\n' "$1" >&2
  failures=$(( failures + 1 ))
}

run_probe() {
  # No system proxy and no override: configure_proxy() must fail.
  ANTIGRAVITY_CONFIG_FILE="$WORK/nonexistent.conf" \
  ANTIGRAVITY_NO_AUTO_DETECT=1 \
  ANTIGRAVITY_PROXY_URL='' \
  ANTIGRAVITY_OSASCRIPT_BIN="$WORK/fake-osascript" \
    "$SCRIPT" "$@" 2>/dev/null
}

# --- probes must be silent ----------------------------------------------
for probe in --status --ip-info --print-config --check-region; do
  : > "$UI_LOG"
  started=$SECONDS
  output=$(run_probe "$probe")
  probe_status=$?
  elapsed=$(( SECONDS - started ))

  [[ $probe_status -ne 0 ]] || fail "$probe reported success with no proxy available"
  [[ "$(ui_calls)" == '0' ]] || fail "$probe opened UI: $(cat "$UI_LOG")"
  (( elapsed < 5 )) || fail "$probe blocked for ${elapsed}s waiting on a dialog"
  printf '%s\n' "$output" | /usr/bin/grep -q '未检测到有效的 HTTP/HTTPS 代理' \
    || fail "$probe did not report the missing-proxy reason on stdout"
done

# --status must still be diagnosable: the failure reason has to reach stdout so
# the menu bar can show it instead of a generic "状态检查失败".
: > "$UI_LOG"
status_output=$(run_probe --status)
printf '%s\n' "$status_output" | /usr/bin/grep -qx 'STATUS_ERROR=未检测到有效的 HTTP/HTTPS 代理。' \
  || fail "--status did not emit STATUS_ERROR for the menu bar"

# --ip-info must stay parseable even when the proxy is missing.
: > "$UI_LOG"
ip_output=$(run_probe --ip-info)
printf '%s\n' "$ip_output" | /usr/bin/grep -qx 'IP_INFO_STATUS=error' \
  || fail "--ip-info did not emit IP_INFO_STATUS=error"
printf '%s\n' "$ip_output" | /usr/bin/grep -q '^IP_INFO_ERROR=' \
  || fail "--ip-info did not emit IP_INFO_ERROR"

# A probe must stay diagnosable even when a proxy is configured but the port is
# dead: silence must not mean "no reason at all".
# --status is a status reporter: for a dead port it must succeed and say
# PROXY_READY=0, never fail and never open UI.
: > "$UI_LOG"
dead_status_output=$(ANTIGRAVITY_CONFIG_FILE="$WORK/nonexistent.conf" \
  ANTIGRAVITY_NO_AUTO_DETECT=1 \
  ANTIGRAVITY_PROXY_URL='http://127.0.0.1:1' \
  ANTIGRAVITY_OSASCRIPT_BIN="$WORK/fake-osascript" \
  "$SCRIPT" --status 2>/dev/null)
[[ "$(ui_calls)" == '0' ]] || fail "--status opened UI for a dead proxy"
printf '%s\n' "$dead_status_output" | /usr/bin/grep -qx 'PROXY_READY=0' \
  || fail "--status did not report PROXY_READY=0 for a dead proxy"

for probe in --check-region; do
  : > "$UI_LOG"
  dead_output=$(ANTIGRAVITY_CONFIG_FILE="$WORK/nonexistent.conf" \
    ANTIGRAVITY_NO_AUTO_DETECT=1 \
    ANTIGRAVITY_PROXY_URL='http://127.0.0.1:1' \
    ANTIGRAVITY_OSASCRIPT_BIN="$WORK/fake-osascript" \
    "$SCRIPT" "$probe" 2>/dev/null)
  dead_status=$?

  [[ $dead_status -ne 0 ]] || fail "$probe reported success for a dead proxy port"
  [[ "$(ui_calls)" == '0' ]] || fail "$probe opened UI for a dead proxy: $(cat "$UI_LOG")"
  [[ -n "$dead_output" ]] || fail "$probe printed nothing for a dead proxy port"
  printf '%s\n' "$dead_output" | /usr/bin/grep -q '未运行\|不可用\|ERROR=' \
    || fail "$probe did not explain the dead proxy: $dead_output"
done

# Automatic recovery is started by the 1-20s status poll, so its failure path
# must stay silent too. It used to post one system notification per cycle.
: > "$UI_LOG"
for _ in 1 2 3; do
  ANTIGRAVITY_CONFIG_FILE="$WORK/nonexistent.conf" \
  ANTIGRAVITY_NO_AUTO_DETECT=1 \
  ANTIGRAVITY_PROXY_URL='http://127.0.0.1:1' \
  ANTIGRAVITY_OSASCRIPT_BIN="$WORK/fake-osascript" \
    "$SCRIPT" --auto-recover >/dev/null 2>&1
done
[[ "$(ui_calls)" == '0' ]] \
  || fail "--auto-recover posted UI on every background cycle: $(cat "$UI_LOG")"

# ... but it must still hand the reason back to the menu bar.
: > "$UI_LOG"
auto_output=$(ANTIGRAVITY_CONFIG_FILE="$WORK/nonexistent.conf" \
  ANTIGRAVITY_NO_AUTO_DETECT=1 \
  ANTIGRAVITY_PROXY_URL='http://127.0.0.1:1' \
  ANTIGRAVITY_OSASCRIPT_BIN="$WORK/fake-osascript" \
  "$SCRIPT" --auto-recover 2>&1)
printf '%s\n' "$auto_output" | /usr/bin/grep -qx 'AUTO_RECOVER_ERROR_BEGIN' \
  || fail "--auto-recover lost its machine-readable error block"

# --- a user-initiated launch still gets exactly one dialog --------------
# These are the two modes the menu bar actually runs for user actions, so the
# engine must stay silent for both; Swift is the single presenter. Counting only
# engine UI is deliberate: any call here becomes a second interruption on top of
# the menu bar's own dialog.

# 检查代理 -> --dry-run
: > "$UI_LOG"
ANTIGRAVITY_CONFIG_FILE="$WORK/nonexistent.conf" \
ANTIGRAVITY_NO_AUTO_DETECT=1 \
ANTIGRAVITY_PROXY_URL='' \
ANTIGRAVITY_OSASCRIPT_BIN="$WORK/fake-osascript" \
  "$SCRIPT" --dry-run >/dev/null 2>&1
dry_run_status=$?
[[ $dry_run_status -ne 0 ]] || fail "--dry-run reported success with no proxy"
[[ "$(ui_calls)" == '0' ]] \
  || fail "menu-bar proxy check double-alerts: engine UI on --dry-run: $(cat "$UI_LOG")"

# 启动/重启 -> --noninteractive
: > "$UI_LOG"
ANTIGRAVITY_CONFIG_FILE="$WORK/nonexistent.conf" \
ANTIGRAVITY_NO_AUTO_DETECT=1 \
ANTIGRAVITY_PROXY_URL='' \
ANTIGRAVITY_OSASCRIPT_BIN="$WORK/fake-osascript" \
  "$SCRIPT" --noninteractive >/dev/null 2>&1
[[ "$(ui_calls)" == '0' ]] \
  || fail "menu-bar launch also notifies: engine UI on --noninteractive: $(cat "$UI_LOG")"

# A truly direct run (no menu bar in front of it) still gets its dialog.
: > "$UI_LOG"
ANTIGRAVITY_CONFIG_FILE="$WORK/nonexistent.conf" \
ANTIGRAVITY_NO_AUTO_DETECT=1 \
ANTIGRAVITY_PROXY_URL='' \
ANTIGRAVITY_OSASCRIPT_BIN="$WORK/fake-osascript" \
  "$SCRIPT" >/dev/null 2>&1
[[ "$(ui_calls)" == '1' ]] \
  || fail "standalone launch lost its one dialog: $(cat "$UI_LOG")"
/usr/bin/grep -qx 'KIND=dialog' "$UI_LOG" \
  || fail "standalone launch did not open a dialog: $(cat "$UI_LOG")"


# --- non-interactive automation stays quiet but machine readable --------
: > "$UI_LOG"
noninteractive_output=$(ANTIGRAVITY_CONFIG_FILE="$WORK/nonexistent.conf" \
  ANTIGRAVITY_NO_AUTO_DETECT=1 \
  ANTIGRAVITY_PROXY_URL='' \
  ANTIGRAVITY_OSASCRIPT_BIN="$WORK/fake-osascript" \
  "$SCRIPT" --noninteractive 2>&1)
printf '%s\n' "$noninteractive_output" | /usr/bin/grep -qx 'AUTO_RECOVER_ERROR_BEGIN' \
  || fail "--noninteractive lost its machine-readable error block"
[[ "$(ui_calls)" == '0' ]] || fail "--noninteractive used the UI: $(cat "$UI_LOG")"

if (( failures > 0 )); then
  printf 'Probe silence: %d failure(s).\n' "$failures" >&2
  exit 1
fi

printf 'Probe modes stay silent; user-initiated launches still get one dialog.\n'
