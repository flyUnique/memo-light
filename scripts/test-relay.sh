#!/usr/bin/env bash
# Run the native backup flow through the actual relay using a process-local test CA.
# MEMOLIGHT_TEST_RELAY_DELAY_MS optionally adds this latency per direction on each relay connection.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
fixture=$(mktemp -d "${TMPDIR:-/tmp}/memolight-relay.XXXXXXXX")
relay_pid=
proxy_pid=
cleanup() {
    local pid
    for pid in "$proxy_pid" "$relay_pid"; do
        if [[ -n "$pid" ]]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    rm -rf "$fixture"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

wait_for_port() {
    local pid=$1 log=$2 prefix=$3 port attempt
    for ((attempt=0; attempt<100; attempt++)); do
        if ! kill -0 "$pid" 2>/dev/null; then cat "$log" >&2; return 1; fi
        port=$(awk -v prefix="$prefix" 'index($0, prefix) == 1 && $NF ~ /^[0-9]+$/{print $NF; exit}' "$log")
        if [[ -n "$port" ]]; then printf '%s\n' "$port"; return; fi
        sleep 0.1
    done
    echo "Test relay or delay proxy did not become ready." >&2
    cat "$log" >&2
    return 1
}

cat > "$fixture/ca.cnf" <<'CONF'
[req]
distinguished_name = dn
x509_extensions = ca
prompt = no
[dn]
CN = Memolight temporary test CA
[ca]
basicConstraints = critical,CA:true
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
CONF
cat > "$fixture/server.cnf" <<'CONF'
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:localhost
CONF
openssl req -new -x509 -newkey rsa:2048 -nodes -days 1 -config "$fixture/ca.cnf" \
    -keyout "$fixture/ca.key" -out "$fixture/ca.pem" 2>"$fixture/openssl.log"
openssl req -new -newkey rsa:2048 -nodes -subj /CN=localhost -keyout "$fixture/server.key" \
    -out "$fixture/server.csr" 2>>"$fixture/openssl.log"
openssl x509 -req -in "$fixture/server.csr" -CA "$fixture/ca.pem" -CAkey "$fixture/ca.key" \
    -set_serial 2 -days 1 -sha256 -extfile "$fixture/server.cnf" -out "$fixture/server.pem" 2>>"$fixture/openssl.log"
export MEMOLIGHT_TEST_RELAY_CA="$fixture/ca.der"
openssl x509 -in "$fixture/ca.pem" -outform der -out "$MEMOLIGHT_TEST_RELAY_CA"
MEMOLIGHT_RELAY_ACCESS_KEY=$(openssl rand -hex 32)
export MEMOLIGHT_RELAY_ACCESS_KEY
python3 -B Relay/server.py --cert "$fixture/server.pem" --key "$fixture/server.key" \
    --bind 127.0.0.1 --port 0 >"$fixture/relay.log" 2>&1 &
relay_pid=$!
MEMOLIGHT_TEST_RELAY_PORT=$(wait_for_port "$relay_pid" "$fixture/relay.log" "光影拾记中继正在监听 TCP 端口 ")
if [[ -n "${MEMOLIGHT_TEST_RELAY_DELAY_MS:-}" ]]; then
    python3 -B scripts/delay-test-relay.py "$MEMOLIGHT_TEST_RELAY_PORT" "$MEMOLIGHT_TEST_RELAY_DELAY_MS" \
        >"$fixture/proxy.log" 2>&1 &
    proxy_pid=$!
    MEMOLIGHT_TEST_RELAY_PORT=$(wait_for_port "$proxy_pid" "$fixture/proxy.log" "Test relay delay listening on ")
    printf 'Test relay delay is %s ms one-way per relay connection.\n' "$MEMOLIGHT_TEST_RELAY_DELAY_MS"
fi
export MEMOLIGHT_TEST_RELAY_PORT
if [[ ${1:-} == --android ]]; then
    shift
    MEMOLIGHT_ANDROID_INTEROP_CHANNEL=relay scripts/test-android-interop.sh "$@"
elif [[ ${1:-} == --windows ]]; then
    shift
    MEMOLIGHT_ANDROID_INTEROP_CHANNEL=relay scripts/test-windows-interop.sh "$@"
elif [[ ${1:-} == --ubuntu ]]; then
    shift
    [[ "$(uname -s)" == Linux ]] || { printf '%s\n' 'Ubuntu 中继测试需在 Linux 上运行。' >&2; exit 1; }
    android/gradlew -p android -PdesktopOnly :desktop:test \
        --tests com.memolight.desktop.pairing.UbuntuBackupTest --rerun "$@"
else
    if [[ $# == 0 ]]; then set -- --filter 'BackupReplayTests|RelayInterruptionTests'; fi
    swift test "$@"
fi
if [[ -n "$proxy_pid" ]] && ! kill -0 "$proxy_pid" 2>/dev/null; then
    echo "Test relay delay proxy exited during the run." >&2
    cat "$fixture/proxy.log" >&2
    exit 1
fi
