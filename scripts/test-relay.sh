#!/usr/bin/env bash
# Run the native backup flow through the actual relay using a process-local test CA.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
fixture=$(mktemp -d "${TMPDIR:-/tmp}/memolight-relay.XXXXXXXX")
relay_pid=
cleanup() {
    if [[ -n "$relay_pid" ]]; then
        kill "$relay_pid" 2>/dev/null || true
        wait "$relay_pid" 2>/dev/null || true
    fi
    rm -rf "$fixture"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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
for ((attempt=0; attempt<100; attempt++)); do
    if ! kill -0 "$relay_pid" 2>/dev/null; then cat "$fixture/relay.log" >&2; exit 1; fi
    MEMOLIGHT_TEST_RELAY_PORT=$(awk '/^光影拾记中继正在监听 TCP 端口 [0-9]+$/{print $NF; exit}' "$fixture/relay.log")
    if [[ -n "$MEMOLIGHT_TEST_RELAY_PORT" ]]; then break; fi
    sleep 0.1
done
if [[ -z "$MEMOLIGHT_TEST_RELAY_PORT" ]]; then echo "Test relay did not become ready." >&2; exit 1; fi
export MEMOLIGHT_TEST_RELAY_PORT
if [[ ${1:-} == --android ]]; then
    shift
    MEMOLIGHT_ANDROID_INTEROP_CHANNEL=relay scripts/test-android-interop.sh "$@"
else
    if [[ $# == 0 ]]; then set -- --filter 'BackupReplayTests|RelayInterruptionTests'; fi
    swift test "$@"
fi
