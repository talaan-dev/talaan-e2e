#!/usr/bin/env bash
# A slow follower and a black-holed follower must not cause leader churn (0.6.1 append-timeout work, Kyle):
#   slow:  netem DELAY ms (default 150: above the 75 ms heartbeat RPC timeout, below the 400 ms append one) on one
#          follower while writes run. The leader and term must not change, and the members must agree afterwards.
#   black: that follower's packets dropped (no "connection refused", so every RPC to it times out) for HOLE s
#          while writes run. The leader and term must not change, the leader's log lines about that member are
#          reported per second (does it hammer it?), and after the rules are removed it must catch up.
#   IMAGE: a Talaan image with raft. Needs docker, ldap-utils, curl, jq.
set -uo pipefail
IMAGE=${IMAGE:?} DELAY=${DELAY:-150} HOLE=${HOLE:-20} N=${N:-600}
OUT=${OUT:-./raft-slow-follower-out}; mkdir -p "$OUT"; : > "$OUT/report.md"
TAG=sf$$ NET=sf$$-net SUFFIX=dc=example,dc=org ADMIN="cn=admin,dc=example,dc=org"
ADMIN_PW="sf-admin-$(head -c 9 /dev/urandom | od -An -tx1 | tr -d ' \n')"
SECRET="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TOKEN="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
WORK=$(mktemp -d)
cleanup() { for i in 1 2 3; do docker logs "$TAG-t$i" > "$OUT/$(basename "$OUT")-t$i.log" 2>&1; docker rm -f "$TAG-t$i" >/dev/null 2>&1; done
            docker network rm "$NET" >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
fails=0
note() { echo "$*" | tee -a "$OUT/report.md"; }
ok() { note "PASS $*"; }
bad() { note "FAIL $*"; fails=$((fails + 1)); }
die() { note "SETUP FAILED: $*"; exit 1; }
# A tiny image with tc and iptables, run inside a member's network namespace.
docker build -q -t netctl - >/dev/null <<'DF' || die "netctl image"
FROM docker.io/library/alpine:3.20
RUN apk add --no-cache iproute2-tc iptables
DF
docker network create "$NET" >/dev/null || die network
for i in 1 2 3; do
  cat > "$WORK/t$i.toml" <<EOF2
suffix = "$SUFFIX"
api_token = "$TOKEN"
[ldap]
listen = "0.0.0.0:3389"
[http]
listen = "0.0.0.0:8080"
[cluster]
id = $i
secret = "$SECRET"
raft_listen = "0.0.0.0:7946"
insecure_raft = true
[cluster.members]
1 = { raft_url = "http://t1:7946", ldap_url = "ldap://t1:3389", api_url = "http://t1:8080" }
2 = { raft_url = "http://t2:7946", ldap_url = "ldap://t2:3389", api_url = "http://t2:8080" }
3 = { raft_url = "http://t3:7946", ldap_url = "ldap://t3:3389", api_url = "http://t3:8080" }
EOF2
  chmod 644 "$WORK/t$i.toml"; mkdir -p "$WORK/d$i"; chmod 1777 "$WORK/d$i"
  docker run -d --name "$TAG-t$i" --network "$NET" --network-alias "t$i" -p "127.0.0.1:1338$i:3389" -p "127.0.0.1:1794$i:7946" \
    -e TALAAN_ADMIN_PASSWORD="$ADMIN_PW" -e TALAAN_DATA_DIR=/var/lib/talaan -v "$WORK/d$i:/var/lib/talaan" \
    -v "$WORK/t$i.toml:/etc/talaan/talaan.toml:ro" "$IMAGE" --config /etc/talaan/talaan.toml >/dev/null || die "start t$i"
done
h() { echo "ldap://127.0.0.1:1338$1"; }
st() { curl -s -m 2 -H "Authorization: Bearer $SECRET" "http://127.0.0.1:1794$1/raft/status"; }
count() { ldapsearch -x -LLL -H "$(h "$1")" -D "$ADMIN" -w "$ADMIN_PW" -b "ou=people,$SUFFIX" -z 0 '(uid=w*)' dn 2>/dev/null | grep -c '^dn:'; }
for _ in $(seq 90); do
  printf 'dn: uid=probe,ou=people,%s\nobjectClass: inetOrgPerson\nuid: probe\ncn: P\nsn: P\n' "$SUFFIX" |
    ldapadd -x -H "$(h 1)" -D "$ADMIN" -w "$ADMIN_PW" >/dev/null 2>&1 && break; sleep 2
done
L=$(st 1 | jq -r .leader); T0=$(st "$L" | jq -r .term)
[ -n "$L" ] && [ "$L" != null ] || die "no leader"
F=$(( L % 3 + 1 ))   # a follower
note "# Slow and black-holed follower ($IMAGE): leader $L, term $T0, follower $F"
writes() { # prefix count -> writes through the leader in the background
  for k in $(seq "$2"); do printf 'dn: uid=w%s%s,ou=people,%s\nobjectClass: inetOrgPerson\nuid: w%s%s\ncn: W\nsn: W\n\n' "$1" "$k" "$SUFFIX" "$1" "$k"; done |
    ldapadd -c -x -H "$(h "$L")" -D "$ADMIN" -w "$ADMIN_PW" > "$WORK/$1.out" 2>&1
}
watch_terms() { # seconds -> max term and the set of leaders seen on all members, sampled every 0.5 s
  local end=$(( $(date +%s) + $1 )) maxt=0 leaders=""
  while [ "$(date +%s)" -lt "$end" ]; do
    for i in 1 2 3; do
      s=$(st "$i"); [ -n "$s" ] || continue   # a sample that timed out (a delayed or cut-off member) says nothing
      t=$(jq -r '.term // empty' <<<"$s" 2>/dev/null); l=$(jq -r '.leader // empty' <<<"$s" 2>/dev/null)
      [ -n "$t" ] && [ "$t" -gt "$maxt" ] 2>/dev/null && maxt=$t
      [ -n "$l" ] || continue
      case " $leaders " in *" $l "*) ;; *) leaders="$leaders $l";; esac
    done
    sleep 0.5
  done
  echo "$maxt|${leaders# }"
}
lines_about() { docker logs --since "$1" "$TAG-t$L" 2>&1 | grep -c "t$F:7946"; }
# agree WANT: the three members hold exactly WANT test entries (polled up to 60 s).
agree() { for _ in $(seq 60); do a=$(count 1); b=$(count 2); c=$(count 3); [ "$a" = "$1" ] && [ "$b" = "$1" ] && [ "$c" = "$1" ] && { echo "$a"; return 0; }; sleep 1; done; echo "$a/$b/$c of $1"; return 1; }
errors() { grep -c '^ldap_add:' "$WORK/$1.out" 2>/dev/null || true; }
netctl() { docker run --rm --net "container:$TAG-t$F" --cap-add NET_ADMIN netctl sh -c "$1"; }

# ---- slow follower ----
netctl "tc qdisc add dev eth0 root netem delay ${DELAY}ms" || die "netem"
t0=$(date -u +%Y-%m-%dT%H:%M:%SZ); s0=$(date +%s.%N)
writes s "$N" & wp=$!
r=$(watch_terms 20); wait $wp; s1=$(date +%s.%N)
netctl "tc qdisc del dev eth0 root" || true
note "## Follower $F delayed ${DELAY} ms: $N writes in $(echo "$s1 - $s0" | bc | cut -c1-5) s; leader log lines about t$F: $(lines_about "$t0")"
[ "${r%%|*}" = "$T0" ] && ok "slow: term stayed $T0" || bad "slow: term moved to ${r%%|*}"
[ "${r#*|}" = "$L" ] && ok "slow: leader stayed $L" || bad "slow: leaders seen: ${r#*|}"
note "- ldapadd errors during the slow phase: $(errors s)"
n=$(agree "$N") && ok "slow: every write landed on every member ($n entries)" || bad "slow: writes missing or members disagree ($n)"

# ---- black-holed follower ----
netctl "iptables -A INPUT -j DROP && iptables -A OUTPUT -j DROP" || die "iptables"
t0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
writes b "$N" & wp=$!
r=$(watch_terms "$HOLE"); wait $wp
lines=$(lines_about "$t0")
netctl "iptables -F" || true
note "## Follower $F black-holed for ${HOLE} s: leader log lines about t$F: $lines ($(echo "scale=1; $lines / $HOLE" | bc)/s)"
[ "${r%%|*}" = "$T0" ] && ok "black: term stayed $T0 on the connected members" || note "info: black: max term seen ${r%%|*} (the isolated follower may campaign)"
case " ${r#*|} " in *" $L "*) ok "black: leader $L kept leading";; *) bad "black: leaders seen: ${r#*|}";; esac
sleep 3
T1=$(st "$L" | jq -r .term); L1=$(st "$L" | jq -r .leader)
[ "$L1" = "$L" ] && [ "$T1" = "$T0" ] && ok "black: after reconnecting, leader $L and term $T0 unchanged" || bad "black: after reconnecting: leader $L1 term $T1 (was $L, $T0)"
note "- ldapadd errors during the black-hole phase: $(errors b)"
n=$(agree $((2 * N))) && ok "black: every write landed and the follower caught up ($n entries on every member)" || bad "black: writes missing or members disagree ($n)"
[ "$fails" = 0 ] && note "ALL PASSED" || { note "$fails FAILED"; exit 1; }
