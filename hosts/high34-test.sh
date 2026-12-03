#!/usr/bin/env bash
# HIGH-34 (GHSA-g898-9h32-wpw2) against a release image, with real clients: a filter on
# userPassword must match nothing on every path that searches, plain, paged and as of a past
# point, for an ordinary user and for the admin; compare must refuse userPassword with any option,
# and storing an option on it must be refused. Release gate for talaan 0.5.2 (Kyle).
#   H34_VERBOSE=1 prints every result.
#   ACCOUNT_STATE=1 (default; image >= 0.5.2): also [access] admin_only_account_state. A non-admin
#          whose rule writes pwdAccountLockedTime disables an account over SCIM (active=false) with
#          the switch off (0.5.1's behaviour), gets 403 with it on; the API token may either way.
#   IMAGE: the image to test (default ghcr.io/talaan-dev/talaan:$TAG, TAG default 0.5.2); pin a
#          digest for a release candidate (IMAGE=ghcr.io/talaan-dev/talaan@sha256:...).
# One podman pod: Talaan (api, web, mcp on) and a tools container (ldap-utils, curl, jq) on its
# network, nothing published on the host. Everything is removed at the end, pass or fail.
# Paths: LDAP search (plain, paged pr=2, as-of control), LDAP compare and modify, /api/v1/search
# (plus asOf), the web UI's /ui/search, and MCP search_entries (plus as_of). SCIM is covered by
# its filter allowlist (unit tested in talaan-scim).
set -uo pipefail
TAG=${TAG:-0.5.2}
ACCOUNT_STATE=${ACCOUNT_STATE:-1}
IMAGE=${IMAGE:-ghcr.io/talaan-dev/talaan:$TAG}
TOOLS=docker.io/library/alpine:3.20
POD=talaan-h34-$$
WORK=$(mktemp -d /tmp/talaan-h34.XXXXXX)
SUFFIX=dc=example,dc=org
ADMIN="cn=admin,$SUFFIX"
cleanup() { podman pod rm -f "$POD" >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
fail() { echo "FAIL: $*"; podman logs "$POD-talaan" 2>&1 | tail -5 | cut -c1-220; exit 1; }
pass=0 failed=0
check() { # name expected actual
  [ -n "${H34_VERBOSE:-}" ] && echo "  $1 -> $3"
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else echo "FAIL: $1: expected $2, got $3"; failed=$((failed + 1)); fi
}
t() { podman exec -i "$POD-tools" "$@"; }

mkdir -p "$WORK/etc" "$WORK/data" && chmod 777 "$WORK/data"
# Random secrets per run, kept in files (mode 644 so the image's user can read them).
head -c 18 /dev/urandom | base64 | tr -d '/+=' > "$WORK/etc/admin-password"
head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$WORK/etc/api-token"
printf '%s' eve-pw-$$-1 > "$WORK/eve-pw"
cat > "$WORK/etc/talaan.toml" <<EOF
suffix = "$SUFFIX"
data_dir = "/var/lib/talaan"
admin_password_file = "/etc/talaan/admin-password"
api_token_file = "/etc/talaan/api-token"
[ldap]
listen = "0.0.0.0:3389"
[http]
listen = "0.0.0.0:8080"
[modules]
api = true
scim = true
web = true
mcp = true
# A helpdesk-style rule: eve may write the disable attribute of people (the ACCOUNT_STATE case).
[[acl]]
subtree = "ou=people,$SUFFIX"
who = "dn:uid=eve,ou=people,$SUFFIX"
allow = ["write"]
attributes = ["pwdAccountLockedTime"]
EOF
chmod 644 "$WORK"/etc/*
ADMIN_PW=$(cat "$WORK/etc/admin-password")
TOKEN=$(cat "$WORK/etc/api-token")
EVE_PW=$(cat "$WORK/eve-pw")

podman pod create --name "$POD" >/dev/null || fail "pod"
podman run -d --pod "$POD" --name "$POD-talaan" -v "$WORK/etc:/etc/talaan:ro,Z" -v "$WORK/data:/var/lib/talaan:Z" "$IMAGE" \
  --config /etc/talaan/talaan.toml >/dev/null || fail "start $IMAGE"
podman run -d --pod "$POD" --name "$POD-tools" -v "$WORK:/work:Z" "$TOOLS" \
  sh -c "apk add -q --no-cache bash openldap-clients curl jq >/dev/null && sleep 3600" >/dev/null || fail "tools"
for _ in $(seq 1 60); do
  t sh -c 'command -v ldapsearch && command -v jq && curl -sf localhost:8080/readyz' >/dev/null 2>&1 && break
  sleep 1
done
t sh -c 'curl -sf localhost:8080/readyz' >/dev/null 2>&1 || fail "server or tools not ready"
echo "image: $(podman inspect -f '{{.ImageDigest}}' "$POD-talaan" 2>/dev/null) ($IMAGE)"
printf '%s' "$ADMIN_PW" > "$WORK/admin-pw" && chmod 600 "$WORK/admin-pw" "$WORK/eve-pw"

# Two users with passwords (stored hashed).
t ldapadd -x -H ldap://localhost:3389 -D "$ADMIN" -y /work/admin-pw >/dev/null <<EOF || fail "seed"
dn: uid=alice,ou=people,$SUFFIX
objectClass: inetOrgPerson
uid: alice
cn: Alice
sn: A
userPassword: alice-pw-$$-1

dn: uid=eve,ou=people,$SUFFIX
objectClass: inetOrgPerson
uid: eve
cn: Eve
sn: E
userPassword: $EVE_PW
EOF
# A past point, then a later change, so as-of reads the past.
THEN=$(t curl -sf -H "Authorization: Bearer $TOKEN" 'localhost:8080/api/v1/events?after=0&limit=1000' | jq 'map(.seq) | max')
[[ "$THEN" =~ ^[0-9]+$ ]] || fail "head seq: $THEN"
t ldapmodify -x -H ldap://localhost:3389 -D "$ADMIN" -y /work/admin-pw >/dev/null <<EOF || fail "later change"
dn: uid=alice,ou=people,$SUFFIX
changetype: modify
replace: description
description: changed after $THEN
EOF
ASOF_B64=$(printf %s "$THEN" | base64)
ASOF="2.25.203361157072571637504597907948600948491=$ASOF_B64"

PROBES=(
  '(userPassword=*)'
  '(userPassword={ARGON2}*)'
  '(userPassword=*argon2id*)'
  '(userPassword>={)'
  '(userPassword<={ZZZ)'
  '(&(uid=alice)(userPassword=*))'
  '(|(uid=nobody)(userPassword=*))'
  '(userPassword;x=*)'
)
EVE="uid=eve,ou=people,$SUFFIX"
declare -A PWFILE=([eve]=/work/eve-pw [admin]=/work/admin-pw)
declare -A BINDDN=([eve]="$EVE" [admin]="$ADMIN")

# ---- LDAP search: plain, paged and as-of; ordinary filters still find alice in each mode ----
ldap_count() { # who filter mode
  local extra=()
  case $3 in paged) extra=(-E pr=2/noprompt) ;; asof) extra=(-e "$ASOF") ;; esac
  local out
  out=$(t ldapsearch -x -LLL -H ldap://localhost:3389 -D "${BINDDN[$1]}" -y "${PWFILE[$1]}" \
    -b "ou=people,$SUFFIX" "${extra[@]}" "$2" dn 2>&1) || { echo "rc$?"; return; }
  grep -c '^dn:' <<<"$out"
}
for who in eve admin; do
  for mode in plain paged asof; do
    for f in "${PROBES[@]}"; do check "ldap $who $mode $f" 0 "$(ldap_count "$who" "$f" "$mode")"; done
    check "ldap $who $mode (uid=alice) still found" 1 "$(ldap_count "$who" '(uid=alice)' "$mode")"
  done
done

# ---- LDAP compare refuses userPassword with any option (50 insufficientAccessRights) ----
for who in eve admin; do
  for a in "userPassword:alice-pw-$$-1" "userPassword;x:plain" "USERPASSWORD;binary:x"; do
    t ldapcompare -x -H ldap://localhost:3389 -D "${BINDDN[$who]}" -y "${PWFILE[$who]}" \
      "uid=alice,ou=people,$SUFFIX" "$a" >/dev/null 2>&1
    check "ldapcompare $who $a" 50 "$?"
  done
done

# ---- No userPassword with an option is ever stored ----
# LDAP: talaan-ldap drops attribute options on the way in, so `userPassword;x` arrives as a plain
# userPassword value, which is hashed: refused (53), or accepted and then a working password.
t ldapmodify -x -H ldap://localhost:3389 -D "$ADMIN" -y /work/admin-pw >/dev/null 2>&1 <<EOF
dn: uid=alice,ou=people,$SUFFIX
changetype: modify
add: userPassword;x
userPassword;x: plain-text-$$
EOF
rc=$?
if [ "$rc" = 0 ]; then
  t ldapwhoami -x -H ldap://localhost:3389 -D "uid=alice,ou=people,$SUFFIX" -w "plain-text-$$" >/dev/null 2>&1
  check "LDAP userPassword;x: option dropped, stored as a hashed password (alice binds with it)" 0 "$?"
else
  check "LDAP userPassword;x refused" 53 "$rc"
fi

# ---- /api/v1/search (Basic user, Bearer token), plus asOf ----
api_count() { # auth filter asof?
  local q
  q="filter=$(jq -rn --arg f "$2" '$f|@uri')${3:+&asOf=$3}"
  t curl -s -H "Authorization: $1" "localhost:8080/api/v1/search?$q" \
    | jq 'if type == "array" then length elif .entries then (.entries | length) else "error: \(.)" end'
}
EVE_BASIC="Basic $(printf '%s' "uid=eve,ou=people,$SUFFIX:$EVE_PW" | base64 | tr -d '\n')"
for auth in "Bearer $TOKEN" "$EVE_BASIC"; do
  name=${auth%% *}
  for f in "${PROBES[@]}"; do
    check "api $name $f" 0 "$(api_count "$auth" "$f")"
    check "api $name asOf $f" 0 "$(api_count "$auth" "$f" "$THEN")"
  done
  check "api $name (uid=alice) still found" 1 "$(api_count "$auth" '(uid=alice)')"
done

# ---- The web UI's search page (signed in as eve and as the admin) ----
ui_search() { # user password-file filter → "empty" | "found" | error
  t bash -s "$1" "$2" "$3" <<'SH'
set -u
jar=$(mktemp); trap 'rm -f "$jar"' EXIT
page=$(curl -s -c "$jar" localhost:8080/ui/login)
csrf=$(sed -n 's/.*name="csrf" value="\([^"]*\)".*/\1/p' <<<"$page" | head -1)
code=$(curl -s -o /dev/null -w '%{http_code}' -b "$jar" -c "$jar" \
  --data-urlencode "user=$1" --data-urlencode "password@$2" --data-urlencode "csrf=$csrf" \
  --data-urlencode "next=/ui/entry" localhost:8080/ui/login)
[ "$code" = 303 ] || { echo "login $code"; exit; }
body=$(curl -s -b "$jar" -G --data-urlencode "filter=$3" localhost:8080/ui/search)
if grep -q 'No entries match' <<<"$body"; then echo empty
elif grep -q 'uid=alice' <<<"$body"; then echo found
else echo "unexpected page"; fi
SH
}
for who in eve admin; do
  user=${BINDDN[$who]}
  for f in "${PROBES[@]}"; do check "ui $who $f" empty "$(ui_search "$user" "${PWFILE[$who]}" "$f")"; done
  check "ui $who (uid=alice) still found" found "$(ui_search "$user" "${PWFILE[$who]}" '(uid=alice)')"
done

# The classic web UI's editor takes `name: value` lines as typed: the admin adding
# `userPassword;x` there must be refused (0.5.1 stored it unhashed).
ui_edit_option() {
  t bash -s "$ADMIN" /work/admin-pw "uid=alice,ou=people,$SUFFIX" <<'SH'
set -u
jar=$(mktemp); trap 'rm -f "$jar"' EXIT
page=$(curl -s -c "$jar" localhost:8080/ui/login)
csrf=$(sed -n 's/.*name="csrf" value="\([^"]*\)".*/\1/p' <<<"$page" | head -1)
code=$(curl -s -o /dev/null -w '%{http_code}' -b "$jar" -c "$jar" --data-urlencode "user=$1" \
  --data-urlencode "password@$2" --data-urlencode "csrf=$csrf" --data-urlencode "next=/ui/entry" localhost:8080/ui/login)
[ "$code" = 303 ] || { echo "login $code"; exit; }
page=$(curl -s -b "$jar" -G --data-urlencode "dn=$3" localhost:8080/ui/edit)
csrf=$(sed -n 's/.*name="csrf" value="\([^"]*\)".*/\1/p' <<<"$page" | head -1)
text=$(tr '\n' '\r' <<<"$page" | sed -n 's/.*<textarea[^>]*>\([^<]*\)<\/textarea>.*/\1/p' | tr '\r' '\n' \
  | sed 's/&lt;/</g; s/&gt;/>/g; s/&quot;/"/g; s/&#39;/'"'"'/g; s/&amp;/\&/g')
[ -n "$text" ] || { echo "no editor text"; exit; }
code=$(curl -s -o /dev/null -w '%{http_code}' -b "$jar" --data-urlencode "dn=$3" \
  --data-urlencode "text=$text
userPassword;x: plain-web-x" --data-urlencode "csrf=$csrf" localhost:8080/ui/edit)
[ "$code" = 303 ] && echo stored || echo refused
SH
}
check "web editor: admin adding userPassword;x" refused "$(ui_edit_option)"

# ---- MCP search_entries (Bearer token, Basic user), plus as_of ----
mcp_count() { # auth filter asof?
  local body
  body=$(jq -cn --arg f "$2" --arg a "${3:-}" \
    '{jsonrpc:"2.0",id:1,method:"tools/call",params:{name:"search_entries",
      arguments:({filter:$f} + (if $a == "" then {} else {as_of:$a} end))}}')
  t curl -s -H "Authorization: $1" -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' -d "$body" localhost:8080/mcp \
    | jq '.result.structuredContent.count // "error: \(.)"'
}
for auth in "Bearer $TOKEN" "$EVE_BASIC"; do
  name=${auth%% *}
  for f in "${PROBES[@]}"; do
    check "mcp $name $f" 0 "$(mcp_count "$auth" "$f")"
    check "mcp $name as_of $f" 0 "$(mcp_count "$auth" "$f" "$THEN")"
  done
  check "mcp $name (uid=alice) still found" 1 "$(mcp_count "$auth" '(uid=alice)')"
done

# ---- [access] admin_only_account_state (image >= 0.5.2) ----
if [ "$ACCOUNT_STATE" = 1 ]; then
  ID=$(t curl -s -H "Authorization: Bearer $TOKEN" -G --data-urlencode 'filter=userName eq "alice"' \
    localhost:8080/scim/v2/Users | jq -r '.Resources[0].id // empty')
  [ -n "$ID" ] || fail "SCIM id of alice"
  active() { # auth true|false -> 2xx or the status
    local c
    c=$(t curl -s -o /dev/null -w '%{http_code}' -X PATCH -H "Authorization: $1" \
      -H 'Content-Type: application/scim+json' \
      -d "{\"schemas\":[\"urn:ietf:params:scim:api:messages:2.0:PatchOp\"],\"Operations\":[{\"op\":\"replace\",\"path\":\"active\",\"value\":$2}]}" \
      "localhost:8080/scim/v2/Users/$ID")
    [[ "$c" =~ ^20[04]$ ]] && echo 2xx || echo "$c"
  }
  check "account state off (default): eve's rule disables alice over SCIM" 2xx "$(active "$EVE_BASIC" false)"
  check "account state off: the token re-enables alice" 2xx "$(active "Bearer $TOKEN" true)"
  printf '[access]\nadmin_only_account_state = true\n' >> "$WORK/etc/talaan.toml"
  podman restart "$POD-talaan" >/dev/null || fail "restart with admin_only_account_state"
  for _ in $(seq 1 60); do t sh -c 'curl -sf localhost:8080/readyz' >/dev/null 2>&1 && break; sleep 1; done
  t sh -c 'curl -sf localhost:8080/readyz' >/dev/null 2>&1 || fail "not ready with admin_only_account_state = true"
  check "account state on: eve's rule no longer disables (403)" 403 "$(active "$EVE_BASIC" false)"
  check "account state on: the token still disables" 2xx "$(active "Bearer $TOKEN" false)"
  check "account state on: the token re-enables" 2xx "$(active "Bearer $TOKEN" true)"
fi

echo "== $pass passed, $failed failed ($IMAGE)"
[ "$failed" = 0 ] && echo "ALL PASSED"
[ "$failed" = 0 ]
