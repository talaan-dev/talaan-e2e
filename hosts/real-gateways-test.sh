#!/usr/bin/env bash
# Talaan's forward auth behind real gateways: Traefik forwardAuth, nginx auth_request and Envoy ext_authz (HTTP),
# each in front of an app (traefik/whoami, which echoes the headers it gets). Two Talaan servers: `talaan` (a must-change
# user gets 403 + X-Talaan-Reason) and `talaan-r` (with [gateway] change_password_url: a 303 there).
# Users: alice (in cn=devs), bob (not), rita (reset with pwdReset: TRUE). The group is named by DN, as the docs say.
#   IMAGE: a Talaan image with the gateway module (0.6.0+). Needs docker, curl, ldap-utils.
# The gateway images are pinned by version and digest (multi-arch index), so a run means the same thing next month.
set -uo pipefail
IMAGE=${IMAGE:?}
OUT=${OUT:-./real-gateways-out}
TAG=gw$$ NET=gw$$-net
SUFFIX=dc=example,dc=org ADMIN="cn=admin,dc=example,dc=org"
ADMIN_PW="gw-admin-$(head -c 9 /dev/urandom | od -An -tx1 | tr -d ' \n')"
DEVS="cn=devs,ou=groups,$SUFFIX"
CHANGE_URL=https://id.example.org/ui/change-password
WORK=$(mktemp -d)
mkdir -p "$OUT"; : > "$OUT/report.md"
cleanup() {
  for c in talaan talaan-r app traefik nginx envoy; do docker rm -f "$TAG-$c" >/dev/null 2>&1; done
  docker network rm "$NET" >/dev/null 2>&1; rm -rf "$WORK"
}
trap cleanup EXIT
fails=0
ok() { echo "PASS $*" | tee -a "$OUT/report.md"; }
bad() { echo "FAIL $*" | tee -a "$OUT/report.md"; fails=$((fails + 1)); }
die() { echo "SETUP FAILED: $*"; for c in talaan talaan-r traefik nginx envoy; do echo "--- $c"; docker logs "$TAG-$c" 2>&1 | tail -15; done; exit 1; }
docker network create "$NET" >/dev/null || die network

# ---- Talaan x2 ----
talaan() { # name ldap-port extra-toml
  cat > "$WORK/$1.toml" <<EOF2
suffix = "$SUFFIX"
[ldap]
listen = "0.0.0.0:3389"
[http]
listen = "0.0.0.0:8080"
[modules]
gateway = true
[gateway]
$3
EOF2
  chmod 644 "$WORK/$1.toml"
  docker run -d --name "$TAG-$1" --network "$NET" --network-alias "$1" -p "127.0.0.1:$2:3389" \
    -e TALAAN_ADMIN_PASSWORD="$ADMIN_PW" --tmpfs /var/lib/talaan:rw,mode=1777 -e TALAAN_DATA_DIR=/var/lib/talaan \
    -v "$WORK/$1.toml:/etc/talaan/talaan.toml:ro" "$IMAGE" --config /etc/talaan/talaan.toml >/dev/null || die "start $1"
  for _ in $(seq 60); do ldapwhoami -x -H "ldap://127.0.0.1:$2" -D "$ADMIN" -w "$ADMIN_PW" >/dev/null 2>&1 && break; sleep 1; done
  ldapwhoami -x -H "ldap://127.0.0.1:$2" -D "$ADMIN" -w "$ADMIN_PW" >/dev/null 2>&1 || die "$1 not answering"
  ldapadd -x -H "ldap://127.0.0.1:$2" -D "$ADMIN" -w "$ADMIN_PW" >/dev/null <<EOF2 || die "seed $1"
dn: uid=alice,ou=people,$SUFFIX
objectClass: inetOrgPerson
uid: alice
cn: Alice
sn: A
userPassword: Alice-pw-1

dn: uid=bob,ou=people,$SUFFIX
objectClass: inetOrgPerson
uid: bob
cn: Bob
sn: B
userPassword: Bob-pw-1

dn: uid=rita,ou=people,$SUFFIX
objectClass: inetOrgPerson
uid: rita
cn: Rita
sn: R
userPassword: Rita-pw-1

dn: $DEVS
objectClass: groupOfNames
cn: devs
member: uid=alice,ou=people,$SUFFIX
member: uid=rita,ou=people,$SUFFIX
EOF2
  # An admin reset that asks for a new password at the next login.
  ldapmodify -x -H "ldap://127.0.0.1:$2" -D "$ADMIN" -w "$ADMIN_PW" >/dev/null <<EOF2 || die "reset rita on $1"
dn: uid=rita,ou=people,$SUFFIX
changetype: modify
replace: userPassword
userPassword: Rita-reset-1
-
replace: pwdReset
pwdReset: TRUE
EOF2
}
talaan talaan 13389 ""
talaan talaan-r 13390 "change_password_url = \"$CHANGE_URL\""
docker run -d --name "$TAG-app" --network "$NET" --network-alias app docker.io/traefik/whoami:v1.10.3@sha256:43a68d10b9dfcfc3ffbfe4dd42100dc9aeaf29b3a5636c856337a5940f1b4f1c >/dev/null || die app

# ---- Traefik: :18081 -> talaan, :18082 -> talaan-r ----
cat > "$WORK/traefik.yml" <<EOF2
http:
  routers:
    a: { entryPoints: [a], rule: "PathPrefix(\`/\`)", service: app, middlewares: [devs] }
    b: { entryPoints: [b], rule: "PathPrefix(\`/\`)", service: app, middlewares: [devs-r] }
  middlewares:
    devs:
      forwardAuth:
        address: "http://talaan:8080/gateway/auth?group=$DEVS"
        authResponseHeaders: ["X-Talaan-User", "X-Talaan-Group-Dns"]
    devs-r:
      forwardAuth:
        address: "http://talaan-r:8080/gateway/auth?group=$DEVS"
        authResponseHeaders: ["X-Talaan-User", "X-Talaan-Group-Dns"]
  services:
    app: { loadBalancer: { servers: [ { url: "http://app:80" } ] } }
EOF2
chmod 644 "$WORK/traefik.yml"
docker run -d --name "$TAG-traefik" --network "$NET" -p 127.0.0.1:18081:81 -p 127.0.0.1:18082:82 \
  -v "$WORK/traefik.yml:/etc/traefik/dyn.yml:ro" docker.io/library/traefik:v3.3.6@sha256:83f3c843133530e4aa45e6ddc415488583a8a01c88adc5022d415c6e97ceeaae \
  --entrypoints.a.address=:81 --entrypoints.b.address=:82 --providers.file.filename=/etc/traefik/dyn.yml >/dev/null || die traefik

# ---- nginx: :18083 -> talaan, the documented example (only a must-change 403 becomes a 303) ----
cat > "$WORK/nginx.conf" <<EOF2
server {
    listen 80;
    location = /_auth {
        internal;
        proxy_pass http://talaan:8080/gateway/auth?group=$DEVS;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
    }
    location / {
        auth_request /_auth;
        auth_request_set \$talaan_user \$upstream_http_x_talaan_user;
        auth_request_set \$talaan_reason \$upstream_http_x_talaan_reason;
        error_page 403 = @talaan_denied;
        proxy_set_header X-Talaan-User \$talaan_user;
        proxy_pass http://app;   # the app must be proxied: a \`return\` here would skip auth_request
    }
    location @talaan_denied {
        if (\$talaan_reason = "password-change-required") { return 303 $CHANGE_URL; }
        return 403;
    }
}
EOF2
chmod 644 "$WORK/nginx.conf"
docker run -d --name "$TAG-nginx" --network "$NET" -p 127.0.0.1:18083:80 \
  -v "$WORK/nginx.conf:/etc/nginx/conf.d/default.conf:ro" docker.io/library/nginx:1.27.5-alpine@sha256:65645c7bb6a0661892a8b03b89d0743208a18dd2f3f17a54ef4b76fb8e2f2a10 >/dev/null || die nginx

# ---- Envoy: :18084 -> talaan, ext_authz (login only: the group shows in X-Talaan-Group-Dns) ----
cat > "$WORK/envoy.yaml" <<'EOF2'
static_resources:
  listeners:
    - name: in
      address: { socket_address: { address: 0.0.0.0, port_value: 10000 } }
      filter_chains:
        - filters:
            - name: envoy.filters.network.http_connection_manager
              typed_config:
                "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
                stat_prefix: in
                route_config:
                  virtual_hosts:
                    - name: app
                      domains: ["*"]
                      routes: [ { match: { prefix: "/" }, route: { cluster: app } } ]
                http_filters:
                  - name: envoy.filters.http.ext_authz
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.ext_authz.v3.ExtAuthz
                      transport_api_version: V3
                      http_service:
                        server_uri: { uri: "http://talaan:8080", cluster: talaan, timeout: 3s }
                        path_prefix: /gateway/auth
                        authorization_request:
                          allowed_headers: { patterns: [ { exact: authorization } ] }
                        authorization_response:
                          allowed_upstream_headers:
                            patterns: [ { exact: x-talaan-user }, { exact: x-talaan-group-dns } ]
                          allowed_client_headers:
                            patterns: [ { exact: x-talaan-reason }, { exact: location }, { exact: www-authenticate } ]
                  - name: envoy.filters.http.router
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
  clusters:
    - name: talaan
      type: STRICT_DNS
      load_assignment:
        cluster_name: talaan
        endpoints: [ { lb_endpoints: [ { endpoint: { address: { socket_address: { address: talaan, port_value: 8080 } } } } ] } ]
    - name: app
      type: STRICT_DNS
      load_assignment:
        cluster_name: app
        endpoints: [ { lb_endpoints: [ { endpoint: { address: { socket_address: { address: app, port_value: 80 } } } } ] } ]
EOF2
chmod 644 "$WORK/envoy.yaml"
docker run -d --name "$TAG-envoy" --network "$NET" -p 127.0.0.1:18084:10000 \
  -v "$WORK/envoy.yaml:/etc/envoy/envoy.yaml:ro" docker.io/envoyproxy/envoy:v1.33.2@sha256:e2baf0b155d0f54881b54621fdd997e3ec81dc6454f299d4e590afe18256a176 >/dev/null || die envoy

for p in 18081 18082 18083 18084; do
  for _ in $(seq 60); do [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$p/")" != 000 ] && break; sleep 1; done
done

# ---- Checks ----
# req port user:pw -> "<status> <location>" and the body in $WORK/body, the head in $WORK/head
req() {
  local auth=(); [ -n "$2" ] && auth=(-u "$2")
  curl -s -o "$WORK/body" -D "$WORK/head" -w '%{http_code} %{redirect_url}' "${auth[@]}" "http://127.0.0.1:$1/hello"
}
expect() { # name port creds want-status [want-location]
  local got; got=$(req "$2" "$3"); local st=${got%% *} loc=${got#* }
  if [ "$st" = "$4" ] && [ "$loc" = "${5:-}" ]; then ok "$1: $st${5:+ -> $5}"; return 0; fi
  bad "$1: got $st ${loc:-(no location)}, want $4 ${5:-}"; return 1
}
body_has() { if grep -qi "$2" "$WORK/body"; then ok "$1"; else bad "$1: '$2' not in the app's view: $(tr '\n' ' ' < "$WORK/body" | cut -c1-300)"; fi; }
body_lacks() { if grep -qi "$2" "$WORK/body"; then bad "$1: '$2' reached the app"; else ok "$1"; fi; }
head_has() { if grep -qi "$2" "$WORK/head"; then ok "$1"; else bad "$1: '$2' not in: $(tr '\r\n' '  ' < "$WORK/head" | cut -c1-300)"; fi; }

for gw in "traefik 18081" "nginx 18083"; do
  set -- $gw
  echo "## $1 (group policy by DN)" | tee -a "$OUT/report.md"
  expect "$1 no credentials" "$2" "" 401
  expect "$1 alice (in devs)" "$2" alice:Alice-pw-1 200 && body_has "$1 the app sees X-Talaan-User: alice" 'X-Talaan-User: alice'
  expect "$1 alice, wrong password" "$2" alice:wrong 401
  expect "$1 bob (not in devs)" "$2" bob:Bob-pw-1 403 && body_lacks "$1 bob never reaches the app" 'X-Talaan-User'
done
echo "## must change at next login" | tee -a "$OUT/report.md"
expect "traefik rita (no change_password_url)" 18081 rita:Rita-reset-1 403 && head_has "traefik passes X-Talaan-Reason" 'X-Talaan-Reason: password-change-required'
expect "traefik rita (talaan-r: change_password_url)" 18082 rita:Rita-reset-1 303 "$CHANGE_URL"
expect "traefik alice through talaan-r" 18082 alice:Alice-pw-1 200
expect "nginx rita (the documented 403 -> 303 mapping)" 18083 rita:Rita-reset-1 303 "$CHANGE_URL"

echo "## envoy ext_authz (login only)" | tee -a "$OUT/report.md"
expect "envoy no credentials" 18084 "" 401
expect "envoy alice" 18084 alice:Alice-pw-1 200 && { body_has "envoy: the app sees X-Talaan-User: alice" 'X-Talaan-User: alice'; body_has "envoy: the app sees alice's group DN" "X-Talaan-Group-Dns: $DEVS"; }
expect "envoy alice, wrong password" 18084 alice:wrong 401
expect "envoy bob (login only: allowed, no devs DN)" 18084 bob:Bob-pw-1 200 && body_lacks "envoy: bob has no devs DN" "$DEVS"
expect "envoy rita (must change)" 18084 rita:Rita-reset-1 403 && head_has "envoy passes X-Talaan-Reason" 'X-Talaan-Reason: password-change-required'

[ "$fails" = 0 ] && echo "ALL PASSED" | tee -a "$OUT/report.md" || { echo "$fails FAILED" | tee -a "$OUT/report.md"; die "checks failed"; }
