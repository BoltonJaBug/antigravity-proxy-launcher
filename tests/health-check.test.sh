#!/bin/zsh
# Regression test: proxy_healthy_once() must not give up on a slow-but-working
# proxy path.
#
# Root cause this guards: curl's --connect-timeout covers DNS, TCP *and* the
# TLS handshake, including the wait after a proxy CONNECT tunnel is
# established. Measured on a healthy node, the TLS handshake alone took
# 5.2-5.5s, so the original `--connect-timeout 4` aborted legitimate
# connections with curl exit 28 ("SSL connection timeout") and the launcher
# reported "代理已监听，但无法连接 Google", refusing to start Antigravity.
#
# This test calls the real proxy_healthy_once() — it does not re-implement the
# probe. A local HTTPS origin answers 404 after a deliberate stall longer than
# the old 4s budget, and self-signed TLS is trusted through a curl wrapper
# injected via ANTIGRAVITY_CURL_BIN. That makes the outcome deterministic:
#
#   pre-fix  -> curl aborts at 4s (exit 28), function returns 1 (unhealthy)
#   post-fix -> curl waits out the stall, gets 404, function returns 0
#
# Mutation-tested: hard-coding the old 4/8 back into the function body, or
# dropping the configured budget, turns this test red.

set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT_DIR/src/AntigravityProxy"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/health-check-test.XXXXXX")"
SERVER_PID=''
cleanup() {
  [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

# Stall must exceed the pre-fix 4s budget and fit inside the post-fix one.
STALL_SECONDS=7

# --- a slow local HTTPS origin -------------------------------------------
# The stall happens *before* the TLS handshake: on accept, the server sleeps,
# then wraps the socket. That is what makes curl's --connect-timeout the
# deciding factor, exactly as a distant proxy hop delays the real handshake.
# After the stall it completes TLS and answers 404 (inside the 200..499 window
# that proxy_healthy_once() treats as "reachable").
cat > "$WORK/slow_origin.py" <<'PY'
import http.server, socket, ssl, subprocess, sys, threading, time

stall = float(sys.argv[1])
port_file = sys.argv[2]
cert, key = sys.argv[3], sys.argv[4]

subprocess.run(
    ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
     "-keyout", key, "-out", cert, "-days", "1",
     "-subj", "/CN=127.0.0.1",
     "-addext", "subjectAltName=IP:127.0.0.1"],
    check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)

hits = {"n": 0}

def serve(conn):
    try:
        # Hold the connection before the handshake so the delay lands inside
        # curl's connect-timeout window (DNS + TCP + TLS).
        time.sleep(stall)
        hits["n"] += 1
        with open(port_file + ".count", "w") as fh:
            fh.write(str(hits["n"]))
        tls = ctx.wrap_socket(conn, server_side=True)
        tls.recv(4096)
        tls.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n"
                    b"Connection: close\r\n\r\n")
        tls.close()
    except Exception:
        pass
    finally:
        try:
            conn.close()
        except Exception:
            pass

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(16)
with open(port_file, "w") as fh:
    fh.write(str(srv.getsockname()[1]))

while True:
    try:
        conn, _ = srv.accept()
    except Exception:
        break
    threading.Thread(target=serve, args=(conn,), daemon=True).start()
PY

python3 "$WORK/slow_origin.py" "$STALL_SECONDS" "$WORK/port" \
  "$WORK/cert.pem" "$WORK/key.pem" &
SERVER_PID=$!

for _ in {1..100}; do
  [[ -s "$WORK/port" ]] && break
  sleep 0.1
done
if [[ ! -s "$WORK/port" ]]; then
  printf 'slow origin failed to start\n' >&2
  exit 1
fi
ORIGIN_PORT="$(cat "$WORK/port")"

# --- curl wrapper that trusts the self-signed test certificate -----------
cat > "$WORK/curl-insecure" <<WRAPPER
#!/bin/zsh
exec /usr/bin/curl --insecure "\$@"
WRAPPER
chmod +x "$WORK/curl-insecure"

# --- load only the unit under test --------------------------------------
# Sourcing the whole launcher would run it, so slice the function out.
eval "$(/usr/bin/awk '
  /^proxy_healthy_once\(\)/ { capture = 1 }
  /^proxy_country\(\)/ { capture = 0 }
  capture { print }
' "$SCRIPT")"

if ! typeset -f proxy_healthy_once >/dev/null 2>&1; then
  printf 'could not load proxy_healthy_once() from %s\n' "$SCRIPT" >&2
  exit 1
fi

# Use the shipped budget. The pre-fix version had no such variables (limits
# were inline 4 and 8), so fall back to those historical values to keep
# reproducing the original failure.
eval "$(/usr/bin/grep -E '^HEALTH_(CONNECT_TIMEOUT|MAX_TIME)_SECONDS=' "$SCRIPT" || true)"
: "${HEALTH_CONNECT_TIMEOUT_SECONDS:=4}"
: "${HEALTH_MAX_TIME_SECONDS:=8}"

# --- drive the real function --------------------------------------------
HEALTH_URL="https://127.0.0.1:${ORIGIN_PORT}/"
HTTPS_PROXY_URL=''          # direct to the stub; no proxy needed
ANTIGRAVITY_CURL_BIN="$WORK/curl-insecure"

started=$SECONDS
if proxy_healthy_once; then
  result='healthy'
else
  result='unhealthy'
fi
elapsed=$(( SECONDS - started ))
kill "$SERVER_PID" 2>/dev/null
SERVER_PID=''

# The decisive assertion: the function must report healthy once the budget can
# outlast the stall. A pre-fix budget aborts mid-handshake, so the origin is
# never reached and the function returns unhealthy.
if [[ "$result" != 'healthy' ]]; then
  printf 'proxy_healthy_once() returned unhealthy after %ss, but the slow path\n' \
    "$elapsed" >&2
  printf 'answers at %ss with 404 (inside the 200..499 window).\n' "$STALL_SECONDS" >&2
  printf 'curl --connect-timeout covers DNS+TCP+TLS (including the post-CONNECT\n' >&2
  printf 'wait); it must exceed the real TLS handshake latency.\n' >&2
  printf 'Effective budget: connect=%s max=%s\n' \
    "$HEALTH_CONNECT_TIMEOUT_SECONDS" "$HEALTH_MAX_TIME_SECONDS" >&2
  exit 1
fi

# Guard against a green that never reached the origin.
if [[ ! -s "$WORK/port.count" ]]; then
  printf 'reported healthy without the origin answering; the stub is not exercising\n' >&2
  printf 'the slow path.\n' >&2
  exit 1
fi

printf 'proxy_healthy_once() waited %ss through a %ss slow path and reported healthy.\n' \
  "$elapsed" "$STALL_SECONDS"
printf 'Slow-proxy health-check regression passed.\n'
