#!/usr/bin/env bash
# Raft write throughput on local storage (no Ceph): three Talaan members in containers on one host, writes over
# LDAP, and how many Raft append/heartbeat timeouts the members log while doing it. A measurement for the 0.6.1
# append-timeout item: the report is the result; it fails only if the cluster doesn't form or the members still disagree after 60 s.
#   IMAGE: a Talaan image with raft (0.6.0+). N: entries per run (default 2000). STREAMS: parallel writers (4).
#   Needs docker and ldap-utils.
set -uo pipefail
IMAGE=${IMAGE:?} N=${N:-2000} STREAMS=${STREAMS:-4}
OUT=${OUT:-./raft-throughput-out}
TAG=rt$$ NET=rt$$-net SUFFIX=dc=example,dc=org ADMIN="cn=admin,dc=example,dc=org"
ADMIN_PW="rt-admin-$(head -c 9 /dev/urandom | od -An -tx1 | tr -d ' \n')"
SECRET="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TOKEN="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"   # members report failed logins to the leader with it
WORK=$(mktemp -d); mkdir -p "$OUT"; : > "$OUT/report.md"
cleanup() { for i in 1 2 3; do docker logs "$TAG-t$i" > "$OUT/t$i.log" 2>&1; docker rm -f "$TAG-t$i" >/dev/null 2>&1; done
            docker network rm "$NET" >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
note() { echo "$*" | tee -a "$OUT/report.md"; }
die() { note "FAIL: $*"; exit 1; }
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
  chmod 644 "$WORK/t$i.toml"
  # Data on the runner's local disk (a bind mount, not tmpfs: the point is real fsyncs).
  mkdir -p "$WORK/d$i"; chmod 1777 "$WORK/d$i"
  docker run -d --name "$TAG-t$i" --network "$NET" --network-alias "t$i" -p "127.0.0.1:1338$i:3389" \
    -e TALAAN_ADMIN_PASSWORD="$ADMIN_PW" -e TALAAN_DATA_DIR=/var/lib/talaan -v "$WORK/d$i:/var/lib/talaan" \
    -v "$WORK/t$i.toml:/etc/talaan/talaan.toml:ro" "$IMAGE" --config /etc/talaan/talaan.toml >/dev/null || die "start t$i"
done
h() { echo "ldap://127.0.0.1:1338$1"; }
count() { ldapsearch -x -LLL -H "$(h "$1")" -D "$ADMIN" -w "$ADMIN_PW" -b "ou=people,$SUFFIX" -z 0 '(uid=u*)' dn 2>/dev/null | grep -c '^dn:'; }
# The cluster has formed once a write through member 1 is readable on all three.
formed=0
for _ in $(seq 90); do
  if printf 'dn: uid=probe,ou=people,%s\nobjectClass: inetOrgPerson\nuid: probe\ncn: P\nsn: P\n' "$SUFFIX" |
     ldapadd -x -H "$(h 1)" -D "$ADMIN" -w "$ADMIN_PW" >/dev/null 2>&1; then formed=1; break; fi
  sleep 2
done
[ "$formed" = 1 ] || die "the cluster didn't take a write in 3 minutes"
note "# Raft write throughput, 3 members on local disk ($IMAGE)"
note ""
note "| run | entries | seconds | writes/s |"
note "|---|---|---|---|"
ldif() { # prefix from to
  for k in $(seq "$2" "$3"); do printf 'dn: uid=u%s%s,ou=people,%s\nobjectClass: inetOrgPerson\nuid: u%s%s\ncn: U\nsn: U\n\n' "$1" "$k" "$SUFFIX" "$1" "$k"; done
}
run() { # name member prefix streams
  local per=$((N / $4)) t0 t1 s
  t0=$(date +%s.%N)
  for s in $(seq "$4"); do
    ldif "$3$s-" 1 "$per" | ldapadd -c -x -H "$(h "$2")" -D "$ADMIN" -w "$ADMIN_PW" > "$WORK/$3$s.out" 2>&1 &
  done
  wait
  t1=$(date +%s.%N)
  local n=$((per * $4)) secs; secs=$(echo "$t1 - $t0" | bc)
  note "| $1 | $n | $secs | $(echo "scale=1; $n / $secs" | bc) |"
  grep -hiE 'error|timeout|unavailable|busy' "$WORK/$3"*.out | sort | uniq -c | head -3 | sed 's/^/    ldapadd: /' >> "$OUT/report.md"
}
run "sequential, through member 1" 1 a 1
run "sequential, through member 2" 2 b 1
run "$STREAMS streams, through member 3" 3 c "$STREAMS"
# The members must agree with each other (polled, up to 60 s); how many of the attempted writes they hold is data:
# writes refused under load are part of what's measured.
want=$(( (N) + (N) + (N / STREAMS) * STREAMS ))
for _ in $(seq 30); do
  c1=$(count 1); c2=$(count 2); c3=$(count 3)
  [ "$c1" = "$c2" ] && [ "$c2" = "$c3" ] && break
  sleep 2
done
note ""
note "- members hold $c1 / $c2 / $c3 entries; $want writes were attempted"
# 0/0/0 "agrees" too: a failed search counts 0, so a dead cluster must not pass.
[ "$c1" -gt 0 ] || die "member 1 holds no entries (searches failing, or no write landed)"
[ "$c1" = "$c2" ] && [ "$c2" = "$c3" ] || bad=1
note ""
note "Timeouts in the members' logs (append / heartbeat / RPC):"
for i in 1 2 3; do
  n=$(docker logs "$TAG-t$i" 2>&1 | grep -ciE 'timeout|timed out|deadline')
  note "- member $i: $n lines"; docker logs "$TAG-t$i" 2>&1 | grep -iE 'timeout|timed out|deadline' | sed -E 's/[0-9]{4}-[0-9-]+T[0-9:.]+Z//' | cut -c1-160 | sort | uniq -c | sort -rn | head -3 | sed 's/^/    /' >> "$OUT/report.md"
done
[ -z "${bad:-}" ] || die "the members disagree on the entry count"
note ""
note "MEASURED"
