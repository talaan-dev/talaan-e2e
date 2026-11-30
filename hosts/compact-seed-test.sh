#!/usr/bin/env bash
# The documented workaround for compacting (or restoring) a cluster's data before cluster-wide
# compaction exists: compact an OFFLINE COPY of a server's talaan.redb, then start a NEW cluster
# seeded from it (`talaan serve --seed-from`), the other members added with `talaan cluster add`.
# Runs on a host with podman and the released image (no Kubernetes: the chart can't seed yet).
# Data lives at /var/lib/talaan: the image sets TALAAN_DATA_DIR, which overrides data_dir in a file.
#   1. A single server: 6 users with passwords, one changed after time T.
#   2. Stop it; copy talaan.redb; `talaan compact --before T --yes` on the copy (offline).
#   3. Member 1 `serve --seed-from` the copy; members 2 and 3 start empty (join) and are added.
#   4. Checks: the same users on all 3 members, the change after T kept, logins with the old
#      passwords, fewer events than before (history before T compacted), writes still work.
# Everything (containers, network, data under $WORK) is removed at the end, pass or fail.
set -uo pipefail
TAG=${TAG:-0.4.4}
# MODE=restore (default): back up, restore to point-in-time T, seed a cluster from that.
# MODE=compact: compact a copy; seeding must REFUSE it (a compacted log has gaps).
MODE=${MODE:-restore}
SEED_DIR=copy
IMAGE=${IMAGE:-ghcr.io/talaan-dev/talaan:$TAG}
WORK=$(mktemp -d /tmp/talaan-compact-seed.XXXXXX)
NET=talaan-cs-$$
SUFFIX="dc=example,dc=org"
ADMIN_PW="cs-admin-$(date +%s)"
TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
CSECRET="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cleanup() {
  for c in single m1 m2 m3 tester compact; do podman rm -f "cs-$c-$$" >/dev/null 2>&1; done
  podman network rm "$NET" >/dev/null 2>&1
  podman unshare rm -rf "$WORK" 2>/dev/null || rm -rf "$WORK"
  echo "cleanup: containers, network and $WORK removed"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; for c in single m1 m2 m3; do podman logs "cs-$c-$$" 2>&1 | tail -3 | cut -c1-220; done; exit 1; }
ok() { echo "PASS: $*"; }
# grep -q exits on the first match; under pipefail the writer's SIGPIPE then fails the pipeline.
has() { grep "$@" >/dev/null; }

podman network create "$NET" >/dev/null || fail "network"
for d in single copy restored m1 m2 m3 etc; do mkdir -p "$WORK/$d"; done
chmod 777 "$WORK"/single "$WORK"/copy "$WORK"/restored "$WORK"/m1 "$WORK"/m2 "$WORK"/m3
printf '%s' "$ADMIN_PW" > "$WORK/etc/admin-password"
printf '%s' "$TOKEN" > "$WORK/etc/api-token"
printf '%s' "$CSECRET" > "$WORK/etc/cluster-secret"
chmod 644 "$WORK"/etc/*

base() { cat <<EOF
suffix = "$SUFFIX"
admin_password_file = "/etc/talaan/admin-password"
api_token_file = "/etc/talaan/api-token"
[ldap]
listen = "0.0.0.0:3389"
[http]
listen = "0.0.0.0:8080"
EOF
}
base > "$WORK/etc/single.toml"
for id in 1 2 3; do
  { base; cat <<EOF
[cluster]
id = $id
secret_file = "/etc/talaan/cluster-secret"
$( [ "$id" != 1 ] && echo "join = true" )
[cluster.members]
1 = { raft_url = "http://m1:8080", ldap_url = "ldap://m1:3389", api_url = "http://m1:8080" }
EOF
  } > "$WORK/etc/m$id.toml"
done

run() { # name data-dir config args...
  local n=$1 d=$2 cfg=$3; shift 3
  podman run -d --name "cs-$n-$$" --network "$NET" --network-alias "$n" \
    -v "$WORK/$d:/var/lib/talaan:Z" -v "$WORK/etc:/etc/talaan:ro,Z" -v "$WORK/$SEED_DIR:/seed:Z" \
    "$IMAGE" --config "/etc/talaan/$cfg" "$@" >/dev/null || fail "start $n"
}
podman run -d --name "cs-tester-$$" --network "$NET" docker.io/library/alpine:3.20 \
  sh -c "apk add -q --no-cache curl openldap-clients jq >/dev/null && sleep 3600" >/dev/null || fail "tester"
t() { podman exec "cs-tester-$$" sh -c "$*"; }
ready() { for i in $(seq 1 60); do t "curl -sf http://$1:8080/readyz" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
scim() { t "curl -s -H 'Authorization: Bearer $TOKEN' -H 'content-type: application/scim+json' $*"; }
user() { echo "{\"userName\":\"$1\",\"name\":{\"givenName\":\"U\",\"familyName\":\"$2\"},\"password\":\"Pass-$1-123\"}"; }
users() { scim "'http://$1:8080/scim/v2/Users?count=1000'" | jq -r '.Resources[] | "\(.userName)=\(.name.familyName)"' | sort; }
events() { t "curl -s -H 'Authorization: Bearer $TOKEN' 'http://$1:8080/api/v1/backup?after=0&limit=100000'" | grep -o '"seq"' | wc -l; }
until t "command -v jq" >/dev/null 2>&1; do sleep 1; done

# 1. A single server with history.
run single single single.toml serve
ready single || fail "single server not ready"
for i in 1 2 3 4 5; do scim "-d '$(user u$i Before)' http://single:8080/scim/v2/Users" >/dev/null; done
sleep 2; T=$(date -u +%Y-%m-%dT%H:%M:%SZ); sleep 2
ID1=$(scim "'http://single:8080/scim/v2/Users?filter=userName%20eq%20%22u1%22'" | jq -r '.Resources[0].id')
scim "-X PATCH -d '{\"schemas\":[\"urn:ietf:params:scim:api:messages:2.0:PatchOp\"],\"Operations\":[{\"op\":\"replace\",\"path\":\"name.familyName\",\"value\":\"After\"}]}' http://single:8080/scim/v2/Users/$ID1" >/dev/null
scim "-d '$(user u6 After)' http://single:8080/scim/v2/Users" >/dev/null
BEFORE=$(users single); N0=$(events single)
echo "$BEFORE" | has "^u1=After$" && [ "$(echo "$BEFORE" | wc -l)" = 6 ] \
  && ok "single server $IMAGE: 6 users, u1 changed after T=$T, $N0 events" || fail "seed data: $BEFORE"

# 2. Stop it, copy the data, compact the copy offline.
podman stop -t 10 "cs-single-$$" >/dev/null
podman unshare cp -a "$WORK/single/." "$WORK/copy/" || fail "copy the data"
podman unshare test -s "$WORK/copy/talaan.redb" || fail "the copy has no talaan.redb"
one() { podman run --rm -v "$WORK/$1:/var/lib/talaan:Z" -v "$WORK/copy:/in:Z" -v "$WORK/etc:/etc/talaan:ro,Z" \
  "$IMAGE" --config /etc/talaan/single.toml "${@:2}"; }
if [ "$MODE" = compact ]; then
  SEED_DIR=copy
  one copy compact --before "$T" --yes > "$WORK/step.log" 2>&1 \
    && ok "compacted the copy before $T: $(tail -1 "$WORK/step.log" | cut -c1-120)" || fail "compact: $(tail -3 "$WORK/step.log")"
else
  SEED_DIR=restored
  one copy backup --offline -o /in/backup.jsonl > "$WORK/step.log" 2>&1 || fail "backup: $(tail -3 "$WORK/step.log")"
  one restored restore --backup-file /in/backup.jsonl --until "$T" >> "$WORK/step.log" 2>&1 \
    && ok "backed up, restored to $T: $(tail -1 "$WORK/step.log" | cut -c1-120)" || fail "restore: $(tail -3 "$WORK/step.log")"
  # As of T: u1 not yet changed, u6 not yet there.
  BEFORE=$(echo "$BEFORE" | grep -v '^u6=' | sed 's/^u1=After$/u1=Before/')
fi

# 3. A new cluster seeded from the compacted copy.
run m1 m1 m1.toml serve --seed-from /seed/talaan.redb
if [ "$MODE" = compact ]; then
  for i in $(seq 1 30); do podman logs "cs-m1-$$" 2>&1 | has "compacted log" && break; sleep 1; done
  podman logs "cs-m1-$$" 2>&1 | has "compacted log" \
    && ok "seeding REFUSES a compacted copy: $(podman logs "cs-m1-$$" 2>&1 | grep -o 'the source skips[^"]*' | head -1)" \
    || fail "seeding a compacted copy was not refused"
  echo "ALL PASSED (compact: refused, as expected)"; exit 0
fi
ready m1 || fail "m1 (seeded) not ready"
run m2 m2 m2.toml serve; run m3 m3 m3.toml serve
ready m2 && ready m3 || fail "m2/m3 not ready"
for id in 2 3; do
  out=$(podman exec "cs-m1-$$" talaan --config /etc/talaan/m1.toml cluster add "$id" \
    --raft-url "http://m$id:8080" --ldap-url "ldap://m$id:3389" --api-url "http://m$id:8080" 2>&1)
  echo "$out" | has -iE "error|refused" && fail "cluster add $id: $out"
done
for i in $(seq 1 30); do podman exec "cs-m1-$$" talaan --config /etc/talaan/m1.toml cluster status 2>&1 | has "voters: \[1, 2, 3\]" && break; sleep 2; done
S=$(podman exec "cs-m1-$$" talaan --config /etc/talaan/m1.toml cluster status 2>&1)
echo "$S" | has "voters: \[1, 2, 3\]" && ok "seeded cluster: $(echo "$S" | head -1)" || fail "cluster: $S"

# 4. Checks.
for m in m1 m2 m3; do
  for i in $(seq 1 20); do [ "$(users $m)" = "$BEFORE" ] && break; sleep 1; done
  [ "$(users $m)" = "$BEFORE" ] || fail "$m users differ: $(users $m | tr '\n' ' ') vs $(echo "$BEFORE" | tr '\n' ' ')"
done
ok "all 3 members hold the same $(echo "$BEFORE" | wc -l) users as the restored point in time ($(echo "$BEFORE" | tr '\n' ' '))"
N1=$(events m1)
[ "$N1" -lt "$N0" ] && ok "history up to T only: $N0 events on the old server, $N1 in the new cluster" || fail "events: before $N0, after $N1"
for m in m1 m2 m3; do
  t "ldapwhoami -x -H ldap://$m:3389 -D 'uid=u3,ou=people,$SUFFIX' -w Pass-u3-123" | has "uid=u3" \
    || fail "login u3 on $m"
done
ok "u3 logs in with its old password on every member"
L=$(echo "$S" | sed -n 's/.*leader \([0-9]\).*/\1/p')
scim "-d '$(user u7 New)' http://m$L:8080/scim/v2/Users" | has '"userName":"u7"' || fail "write to the seeded cluster"
for i in $(seq 1 20); do [ "$(users m2 | grep -c '^u7=')" = 1 ] && [ "$(users m3 | grep -c '^u7=')" = 1 ] && break; sleep 1; done
[ "$(users m2 | grep -c '^u7=')" = 1 ] && [ "$(users m3 | grep -c '^u7=')" = 1 ] \
  && ok "new writes replicate in the seeded cluster" || fail "u7 not replicated"
echo "ALL PASSED"
