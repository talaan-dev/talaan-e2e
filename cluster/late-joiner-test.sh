#!/usr/bin/env bash
# Throwaway integration test: a member added late to a 3-member cluster that already holds data
# (ENTRIES users, default 300) after Raft took snapshots (cluster.snapshotEvery=SNAPSHOT_EVERY,
# default 100, so the log is compacted and a new member must be sent a snapshot). The chart keeps a cluster
# odd, so it grows 3 -> 5: `helm upgrade --set replicaCount=5`, then `talaan cluster add 4` and
# `cluster add 5`, one at a time. Each new member must catch up (by snapshot when the log was
# compacted), hold every entry, become a voter and receive writes made after it joined.
# Everything lives in namespace $NS and is deleted at the end, pass or fail.
# CHART / CHART_VERSION / IMAGE_TAG as in raft-test.sh. RAFT_PORT (default 7946, chart >= 0.6.1):
# Raft on its own port, plain (insecureRaft: a throwaway test).
set -uo pipefail
RAFT_PORT=${RAFT_PORT-7946}
NS=${NS:-talaan-latejoin-test}
STORAGE_CLASS=${STORAGE_CLASS:-ceph-rbd-infra-k8s}
CHART=${CHART:-oci://ghcr.io/talaan-dev/charts/talaan}
ENTRIES=${ENTRIES:-300}
SNAPSHOT_EVERY=${SNAPSHOT_EVERY:-100}
# EXPECT_NO_RESTART=1 (chart >= 0.6.3): scaling must not restart talaan-0..2 (same pod UIDs).
EXPECT_NO_RESTART=${EXPECT_NO_RESTART:-0}
SUFFIX="dc=example,dc=org"
ADMIN_PW="late-join-admin-$(date +%s)"
TOKEN="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
CSECRET="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cleanup() {
  echo "--- member logs (cluster related):"
  for p in 0 1 2 3 4; do kubectl -n "$NS" logs "talaan-$p" 2>/dev/null | grep -iE "snapshot|join|added|learner|leader" | tail -3 | cut -c1-260; done
  kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1
  echo "cleanup: namespace $NS deleted"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
has() { grep "$@" >/dev/null; }
k() { kubectl -n "$NS" "$@"; }
status() { k exec "talaan-$1" -- talaan --config /etc/talaan/talaan.toml cluster status 2>&1; }
leader() { status 0 | sed -n 's/.*leader \([0-9]\).*/\1/p' | head -1; }
c() { k exec client -- "$@"; }
# Entries under ou=people on member $1 (its own local view), paged so no size limit cuts it.
people_on() {
  c ldapsearch -x -LLL -H "ldap://talaan-$1.talaan-headless:3389" -D "cn=admin,$SUFFIX" -w "$ADMIN_PW" \
    -E pr=1000/noprompt -b "ou=people,$SUFFIX" -s one '(objectClass=*)' dn 2>/dev/null | grep -c '^dn:'
}
HOST() { echo "talaan-$1.talaan-headless.$NS.svc"; }

kubectl wait --for=delete "namespace/$NS" --timeout=300s >/dev/null 2>&1
kubectl create namespace "$NS" >/dev/null
k create secret generic talaan --from-literal=admin-password="$ADMIN_PW" \
  --from-literal=api-token="$TOKEN" --from-literal=cluster-secret="$CSECRET" >/dev/null
helm install talaan "$CHART" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" \
  --set suffix="${SUFFIX//,/\\,}" --set persistence.storageClass="$STORAGE_CLASS" \
  --set cluster.enabled=true --set replicaCount=3 ${IMAGE_TAG:+--set image.tag="$IMAGE_TAG"} \
  --set cluster.snapshotEvery="$SNAPSHOT_EVERY" \
  ${RAFT_PORT:+--set cluster.raftPort="$RAFT_PORT" --set cluster.insecureRaft=true} >/dev/null || fail "helm install"
k rollout status statefulset/talaan --timeout=300s >/dev/null || fail "members did not become ready"
for _ in $(seq 1 30); do [ -n "$(leader)" ] && break; sleep 2; done
L=$(leader); [ -n "$L" ] || fail "no leader: $(status 0)"
ok "3 members, leader is member $L ($(k get pod talaan-0 -o jsonpath='{.spec.containers[0].image}'))"

k run client --image=docker.io/library/alpine:3.20 --restart=Never --command -- sleep 3600 >/dev/null
k wait --for=condition=Ready pod/client --timeout=120s >/dev/null || fail "client pod"
c apk add -q --no-cache openldap-clients >/dev/null 2>&1 || fail "apk in the client"

# Data before the new member exists, written through the leader.
c sh -c "i=0; while [ \$i -lt $ENTRIES ]; do i=\$((i+1)); printf 'dn: uid=u%05d,ou=people,$SUFFIX\nobjectClass: inetOrgPerson\nuid: u%05d\ncn: User %05d\nsn: %05d\nmail: u%05d@example.org\ndescription: seeded before member 4 joined, entry %05d of $ENTRIES\n\n' \$i \$i \$i \$i \$i \$i; done > /tmp/seed.ldif"
start=$(date +%s)
# -c skips entries that already exist, so a pass after a failed one (an election on slow storage)
# adds only what's missing.
for _ in 1 2 3 4 5; do
  L=$(leader)
  OUT=$(c ldapadd -x -c -H "ldap://talaan-$((L - 1)).talaan-headless:3389" -D "cn=admin,$SUFFIX" -w "$ADMIN_PW" \
    -f /tmp/seed.ldif 2>&1 | grep -viE '^adding new entry|^$' | sort | uniq -c | sort -rn | head -3)
  [ -n "$OUT" ] && echo "  seed pass (leader $L): $(echo "$OUT" | tr '\n' ' ' | cut -c1-300)"
  [ "$(people_on $((L - 1)))" -ge "$ENTRIES" ] && break
done
N0=$(people_on $((L - 1)))
[ "$N0" -ge "$ENTRIES" ] && ok "seeded $N0 entries in $(( $(date +%s) - start ))s" || fail "seeded only $N0 of $ENTRIES"
for p in 0 1 2; do
  for _ in $(seq 1 60); do [ "$(people_on $p)" = "$N0" ] && break; sleep 2; done
  [ "$(people_on $p)" = "$N0" ] || fail "talaan-$p holds $(people_on $p) of $N0"
done
ok "all three members hold $N0"

# Two more pods (the chart refuses an even member count), then `cluster add` for each, in turn.
UIDS_UP=$(k get pod talaan-0 talaan-1 talaan-2 -o jsonpath='{.items[*].metadata.uid}')
helm upgrade talaan "$CHART" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" --reuse-values \
  --set replicaCount=5 >/dev/null || fail "helm upgrade to 5 replicas"
# The new member list changes the config, so talaan-0..2 restart (one at a time) as well: wait
# until every pod runs the new revision, the old members are Ready and the new ones Running.
REV=$(k get sts talaan -o jsonpath='{.status.updateRevision}')
on_rev() { [ "$(k get pod "talaan-$1" -o jsonpath='{.metadata.labels.controller-revision-hash}' 2>/dev/null)" = "$REV" ]; }
ready() { [ "$(k get pod "talaan-$1" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)" = true ]; }
running() { [ "$(k get pod "talaan-$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ]; }
start=$(date +%s)
for _ in $(seq 1 180); do
  all=1
  for p in 0 1 2; do on_rev $p && ready $p || all=0; done
  for p in 3 4; do on_rev $p && running $p || all=0; done
  [ "$all" = 1 ] && break; sleep 2
done
[ "$all" = 1 ] || fail "pods after the upgrade: $(k get pods -o wide --no-headers | awk '{print $1,$2,$3}' | tr '\n' ' ')"
ok "after the upgrade talaan-0..2 restarted on the new config and are Ready, talaan-3/-4 Running ($(( $(date +%s) - start ))s)"
# The docs' wait step: the rollout covers the restarts and the new pods.
k rollout status statefulset/talaan --timeout=600s >/dev/null && ok "kubectl rollout status returns (the docs' wait step)" || fail "rollout status"
if [ "$(k get pod talaan-0 talaan-1 talaan-2 -o jsonpath='{.items[*].metadata.uid}')" = "$UIDS_UP" ]; then
  ok "scaling up kept talaan-0..2 running (no restart)"
elif [ "$EXPECT_NO_RESTART" = 1 ]; then
  fail "scaling up restarted talaan-0..2"
else
  echo "  scaling up restarted talaan-0..2 (the member list is in checksum/config, charts <= 0.6.2)"
fi
for _ in $(seq 1 30); do [ -n "$(leader)" ] && break; sleep 2; done
[ -n "$(leader)" ] || fail "no leader after the restarts"
SCHEME=http # insecureRaft (a throwaway test); with raftTlsSecret it would be https
RPORT=${RAFT_PORT:-8080}
VOTERS="1, 2, 3"
sleep 20 # long enough for a readiness probe to have run
for p in 3 4; do
  echo "  talaan-$p before its add: phase $(k get pod talaan-$p -o jsonpath='{.status.phase}'), ready $(k get pod talaan-$p -o jsonpath='{.status.containerStatuses[0].ready}')"
done
for p in 3 4; do
  id=$((p + 1)); VOTERS="$VOTERS, $id"
  L=$(leader); start=$(date +%s)
  OUT=$(k exec "talaan-$((L - 1))" -- talaan --config /etc/talaan/talaan.toml cluster add "$id" \
    --raft-url "$SCHEME://$(HOST $p):$RPORT" --ldap-url "ldap://$(HOST $p):3389" --api-url "http://$(HOST $p):8080" 2>&1) \
    || fail "cluster add $id: $OUT"
  ok "cluster add $id answered in $(( $(date +%s) - start ))s: $(echo "$OUT" | tail -1 | cut -c1-160)"
  for _ in $(seq 1 300); do [ "$(people_on $p)" = "$N0" ] && break; sleep 2; done
  N=$(people_on $p)
  [ "$N" = "$N0" ] && ok "member $id caught up: $N entries, $(( $(date +%s) - start ))s after cluster add" \
    || fail "member $id holds $N of $N0 after $(( $(date +%s) - start ))s"
  for _ in $(seq 1 30); do status $p | has "voters: \[$VOTERS\]" && break; sleep 2; done
  status $p | has "voters: \[$VOTERS\]" && ok "member $id is a voter: $(status $p | grep -m1 voters)" || fail "voters: $(status $p)"
  k logs "talaan-$p" 2>/dev/null | has -i "snapshot" && ok "member $id was sent a snapshot (log line present)" \
    || echo "  note: no snapshot line in talaan-$p's log (caught up from the log)"
done

# A write after the joins reaches every member.
L=$(leader)
# -i: the LDIF comes on stdin (without it ldapadd reads nothing and exits 0).
k exec -i client -- ldapadd -x -H "ldap://talaan-$((L - 1)).talaan-headless:3389" -D "cn=admin,$SUFFIX" -w "$ADMIN_PW" >/dev/null 2>&1 <<LDIF || fail "write after join"
dn: uid=after-join,ou=people,$SUFFIX
objectClass: inetOrgPerson
uid: after-join
cn: After join
sn: J
LDIF
for p in 0 1 2 3 4; do
  for _ in $(seq 1 30); do [ "$(people_on $p)" = "$((N0 + 1))" ] && break; sleep 1; done
  [ "$(people_on $p)" = "$((N0 + 1))" ] || fail "talaan-$p: $(people_on $p), want $((N0 + 1))"
done
ok "a write made after the joins reached all five members ($((N0 + 1)) entries each)"

# Back down to 3, as the guide says: remove the members first, then the pods.
for id in 5 4; do
  L=$(leader)
  OUT=$(k exec "talaan-$((L - 1))" -- talaan --config /etc/talaan/talaan.toml cluster remove "$id" 2>&1) || fail "cluster remove $id: $OUT"
done
for _ in $(seq 1 30); do status 0 | has "voters: \[1, 2, 3\]" && break; sleep 2; done
status 0 | has "voters: \[1, 2, 3\]" && ok "members 5 and 4 removed: $(status 0 | grep -m1 voters)" || fail "after remove: $(status 0)"
UIDS0=$(k get pod talaan-0 talaan-1 talaan-2 -o jsonpath='{.items[*].metadata.uid}')
helm upgrade talaan "$CHART" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" --reuse-values \
  --set replicaCount=3 >/dev/null || fail "helm upgrade to 3 replicas"
k rollout status statefulset/talaan --timeout=600s >/dev/null || fail "rollout status after scaling down"
if [ "$(k get pod talaan-0 talaan-1 talaan-2 -o jsonpath='{.items[*].metadata.uid}')" = "$UIDS0" ]; then
  ok "scaling down kept talaan-0..2 running (no restart)"
elif [ "$EXPECT_NO_RESTART" = 1 ]; then
  fail "scaling down restarted talaan-0..2"
else
  echo "  scaling down restarted talaan-0..2 (the member list is in checksum/config, charts <= 0.6.2)"
fi
for _ in $(seq 1 30); do [ -n "$(leader)" ] && break; sleep 2; done
for p in 0 1 2; do [ "$(people_on $p)" = "$((N0 + 1))" ] || fail "after scaling down, talaan-$p: $(people_on $p)"; done
ok "back to three members, voters [1, 2, 3], all holding $((N0 + 1))"
echo "ALL PASSED"
