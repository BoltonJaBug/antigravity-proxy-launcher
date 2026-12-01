#!/bin/zsh
# Regression test: the HEALTH_* tuning keys must be configurable through the
# documented config file, not only through environment variables.
#
# Every other tunable in this launcher (ANTIGRAVITY_REGION_CHECK_TIMEOUT,
# ANTIGRAVITY_STARTUP_CHECK_SECONDS, ANTIGRAVITY_IP_INFO_TIMEOUT) is wired in
# three symmetric places: read via config_value() in configure_proxy(), echoed
# by --print-config, and documented in config/antigravity-proxy.conf.example.
# The HEALTH_* keys added for the slow-proxy fix skipped all three, so a user
# writing ANTIGRAVITY_HEALTH_CONNECT_TIMEOUT in ~/.config/antigravity-proxy.conf
# had it silently ignored. The launcher --config example path went unhonored.

set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT_DIR/src/AntigravityProxy"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/health-config-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

CONF="$WORK/test.conf"
cat > "$CONF" <<'CONFIG'
ANTIGRAVITY_HEALTH_CONNECT_TIMEOUT='20'
ANTIGRAVITY_HEALTH_MAX_TIME='40'
ANTIGRAVITY_HEALTH_ATTEMPTS='9'
ANTIGRAVITY_HEALTH_DELAY='3'
CONFIG

# --- the keys must appear in --print-config -----------------------------
output=$(ANTIGRAVITY_CONFIG_FILE="$CONF" \
  ANTIGRAVITY_NO_AUTO_DETECT=1 \
  ANTIGRAVITY_PROXY_URL='http://127.0.0.1:7897' \
  "$SCRIPT" --print-config 2>&1)

failures=0
check() {
  local label="$1" expected="$2"
  if printf '%s\n' "$output" | /usr/bin/grep -qx "$expected"; then
    return 0
  fi
  printf 'missing from --print-config: %s (expected "%s")\n' "$label" "$expected" >&2
  failures=$(( failures + 1 ))
}

check 'HEALTH_CONNECT_TIMEOUT' 'HEALTH_CONNECT_TIMEOUT=20'
check 'HEALTH_MAX_TIME' 'HEALTH_MAX_TIME=40'
check 'HEALTH_ATTEMPTS' 'HEALTH_ATTEMPTS=9'
check 'HEALTH_DELAY' 'HEALTH_DELAY=3'

# --- an explicit environment variable must still win --------------------
env_output=$(ANTIGRAVITY_CONFIG_FILE="$CONF" \
  ANTIGRAVITY_NO_AUTO_DETECT=1 \
  ANTIGRAVITY_PROXY_URL='http://127.0.0.1:7897' \
  ANTIGRAVITY_HEALTH_CONNECT_TIMEOUT=31 \
  "$SCRIPT" --print-config 2>&1)
if printf '%s\n' "$env_output" | /usr/bin/grep -qx 'HEALTH_CONNECT_TIMEOUT=31'; then
  :
else
  printf 'environment must override the config file for HEALTH_CONNECT_TIMEOUT\n' >&2
  failures=$(( failures + 1 ))
fi

# --- the documented example must mention the keys -----------------------
EXAMPLE="$ROOT_DIR/config/antigravity-proxy.conf.example"
for key in ANTIGRAVITY_HEALTH_CONNECT_TIMEOUT ANTIGRAVITY_HEALTH_MAX_TIME \
           ANTIGRAVITY_HEALTH_ATTEMPTS ANTIGRAVITY_HEALTH_DELAY; do
  if ! /usr/bin/grep -q "$key" "$EXAMPLE" 2>/dev/null; then
    printf 'config/antigravity-proxy.conf.example does not document %s\n' "$key" >&2
    failures=$(( failures + 1 ))
  fi
done

if (( failures > 0 )); then
  printf 'HEALTH_* config-file wiring is incomplete (%d problem(s)).\n' "$failures" >&2
  exit 1
fi

printf 'HEALTH_* keys are readable from the config file and echoed by --print-config.\n'
printf 'Health-check config wiring passed.\n'
