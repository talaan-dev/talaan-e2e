#!/usr/bin/env bash
# talaan#29 / 0.5.3: the CLI on a host without CA certificates. A plain http:// server works; an
# https:// one gives a clear "no CA certificates found … install ca-certificates or SSL_CERT_FILE"
# error, never a panic; SSL_CERT_FILE pointing at a CA bundle makes https work.
#   IMAGE: the Talaan image (default ghcr.io/talaan-dev/talaan:$TAG, TAG default 0.5.3)
# One podman pod: Talaan over HTTP (8080), Talaan over HTTPS with a throwaway CA (8443), and a
# Debian container WITHOUT ca-certificates running the image's own `talaan` binary. All removed
# at the end, pass or fail.
set -uo pipefail
TAG=${TAG:-0.5.3}
IMAGE=${IMAGE:-ghcr.io/talaan-dev/talaan:$TAG}
TOOLS=docker.io/library/debian:trixie-slim
POD=talaan-noca-$$
WORK=$(mktemp -d /tmp/talaan-noca.XXXXXX)
cleanup() { podman pod rm -f "$POD" >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
pass=0 failed=0
check() { if [ "$2" = "$3" ]; then echo "PASS: $1"; pass=$((pass + 1)); else echo "FAIL: $1: expected $2, got $3"; failed=$((failed + 1)); fi; }

mkdir -p "$WORK/etc" "$WORK/bin"
ADMIN_PW=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
TOKEN=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
# A throwaway CA and a certificate for the name "talaan" (the docs' host name, mapped to the pod).
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=noca-test-ca" \
  -keyout "$WORK/etc/ca.key" -out "$WORK/etc/ca.crt" 2>/dev/null || fail "CA"
openssl req -newkey rsa:2048 -nodes -subj "/CN=talaan" -keyout "$WORK/etc/tls.key" -out "$WORK/tls.csr" 2>/dev/null
printf 'subjectAltName=DNS:talaan\n' > "$WORK/san"
openssl x509 -req -in "$WORK/tls.csr" -CA "$WORK/etc/ca.crt" -CAkey "$WORK/etc/ca.key" -CAcreateserial -days 1 \
  -extfile "$WORK/san" -out "$WORK/etc/tls.crt" 2>/dev/null || fail "server certificate"
rm -f "$WORK/etc/ca.key"
chmod 644 "$WORK"/etc/*

podman pod create --name "$POD" --add-host talaan:127.0.0.1 >/dev/null || fail "pod"
run() { # name port extra-env...
  local n=$1 port=$2; shift 2
  podman run -d --pod "$POD" --name "$POD-$n" -v "$WORK/etc:/etc/t:ro,Z" -e TALAAN_ADMIN_PASSWORD="$ADMIN_PW" \
    -e TALAAN_API_TOKEN="$TOKEN" -e TALAAN_HTTP_LISTEN="0.0.0.0:$port" -e TALAAN_LDAP_LISTEN="0.0.0.0:$((port + 10000))" \
    -e TALAAN_DATA_DIR=/tmp/data "$@" "$IMAGE" >/dev/null || fail "start $n"
}
run plain 8080
run tls 8443 -e TALAAN_HTTP_TLS_CERT=/etc/t/tls.crt -e TALAAN_HTTP_TLS_KEY=/etc/t/tls.key
podman cp "$POD-plain:/usr/local/bin/talaan" "$WORK/bin/talaan" || fail "copy the talaan CLI"
# No ca-certificates: the point of the test.
podman run -d --pod "$POD" --name "$POD-cli" -v "$WORK:/work:Z" "$TOOLS" sleep 3600 >/dev/null || fail "cli container"
for _ in $(seq 1 60); do
  podman logs "$POD-plain" 2>&1 | grep -q 'listen' && podman logs "$POD-tls" 2>&1 | grep -q 'listen' && break; sleep 1
done
sleep 2
echo "image: $(podman inspect -f '{{.ImageDigest}}' "$POD-plain" 2>/dev/null) ($IMAGE)"
cli() { podman exec -e HOME=/tmp/home -e TALAAN_API_TOKEN="$TOKEN" "$@"; }
podman exec "$POD-cli" sh -c 'ls /etc/ssl/certs/ca-certificates.crt 2>/dev/null' >/dev/null && fail "the CLI container has a CA store"
echo "  CLI container: no /etc/ssl/certs/ca-certificates.crt"

# http:// works without any CA store.
out=$(cli "$POD-cli" /work/bin/talaan login http://talaan:8080 --token "$TOKEN" 2>&1); rc=$?
check "login http:// without a CA store" 0 "$rc"; grep -qi panicked <<<"$out" && echo "    | $out"
out=$(cli "$POD-cli" /work/bin/talaan backup --url http://talaan:8080 --token "$TOKEN" -o /tmp/b-http.jsonl 2>&1); rc=$?
check "backup --url http:// without a CA store" 0 "$rc"
check "the http backup holds events" yes "$(podman exec "$POD-cli" sh -c '[ -s /tmp/b-http.jsonl ] && echo yes || echo no')"

# https:// without a CA store: a clear error, never a panic.
for cmd in "login https://talaan:8443 --token $TOKEN" "backup --url https://talaan:8443 --token $TOKEN -o /tmp/b-x.jsonl"; do
  out=$(cli "$POD-cli" sh -c "/work/bin/talaan $cmd" 2>&1); rc=$?
  name="${cmd%% *} https:// without a CA store"
  check "$name: fails" 1 "$([ "$rc" != 0 ] && echo 1 || echo 0)"
  check "$name: no panic (exit $rc)" 0 "$(grep -ciE 'panicked|core dumped' <<<"$out")"
  check "$name: says what to install" 1 "$(grep -q 'no CA certificates found' <<<"$out" && grep -q 'ca-certificates' <<<"$out" && grep -q 'SSL_CERT_FILE' <<<"$out" && echo 1 || echo 0)"
  [ "$rc" != 0 ] && echo "    | $(head -2 <<<"$out")"
done

# SSL_CERT_FILE at a bundle (the throwaway CA): https works.
out=$(cli -e SSL_CERT_FILE=/work/etc/ca.crt "$POD-cli" /work/bin/talaan login https://talaan:8443 --token "$TOKEN" 2>&1); rc=$?
check "login https:// with SSL_CERT_FILE" 0 "$rc"; [ "$rc" != 0 ] && echo "    | $out"
out=$(cli -e SSL_CERT_FILE=/work/etc/ca.crt "$POD-cli" /work/bin/talaan backup --url https://talaan:8443 --token "$TOKEN" -o /tmp/b-https.jsonl 2>&1); rc=$?
check "backup --url https:// with SSL_CERT_FILE" 0 "$rc"; [ "$rc" != 0 ] && echo "    | $out"
check "the https backup holds events" yes "$(podman exec "$POD-cli" sh -c '[ -s /tmp/b-https.jsonl ] && echo yes || echo no')"

echo "== $pass passed, $failed failed ($IMAGE)"
[ "$failed" = 0 ] && echo "ALL PASSED"
[ "$failed" = 0 ]
