#!/usr/bin/env bash
# Throwaway integration test: start a Raft cluster on Kubernetes from an existing server's data
# (chart `cluster.seedFrom`, image >= 0.5.0), the docs' "Start a cluster from an existing server".
#   1. A single server (release `talaan`) with users; then stopped (scaled to 0).
#   2. A short-lived pod copies its talaan.redb onto the NEW cluster's first volume
#      (data-talaan2-0, created first) at seed/talaan.redb, before that cluster ever starts.
#   3. Release `talaan2`: 3 members, cluster.seedFrom=/var/lib/talaan/seed/talaan.redb; member 1
#      seeds from it; members 2 and 3 are added with `talaan cluster add`.
#   4. Checks: the same users on all 3 members, a login with an old password, history carried
#      over, new writes replicate, and a restart of member 1 does not seed again.
# Everything lives in namespace $NS and is deleted at the end, pass or fail.
set -uo pipefail
NS=${NS:-talaan-seed-test}
STORAGE_CLASS=${STORAGE_CLASS:-ceph-rbd-infra-k8s}
CHART=${CHART:-oci://ghcr.io/talaan-dev/charts/talaan}
SUFFIX="dc=example,dc=org"
ADMIN_PW="seed-test-admin-$(date +%s)"
TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
CSECRET="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cleanup() {
  echo "--- talaan2-0 log (seed/cluster):"
  kubectl -n "$NS" logs talaan2-0 2>/dev/null | grep -iE "seed|cluster|error" | tail -4 | cut -c1-240
  kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1
  echo "cleanup: namespace $NS deleted"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
# grep -q exits on the first match; under pipefail the writer's SIGPIPE then fails the pipeline.
has() { grep "$@" >/dev/null; }
k() { kubectl -n "$NS" "$@"; }
cli() { k exec "talaan2-$1" -- talaan --config /etc/talaan/talaan.toml "${@:2}" 2>&1; }
base=(--set suffix="${SUFFIX//,/\\,}" --set persistence.storageClass="$STORAGE_CLASS")

kubectl wait --for=delete "namespace/$NS" --timeout=300s >/dev/null 2>&1
kubectl create namespace "$NS" >/dev/null
k create secret generic talaan --from-literal=admin-password="$ADMIN_PW" \
  --from-literal=api-token="$TOKEN" --from-literal=cluster-secret="$CSECRET" >/dev/null

# A tester pod for SCIM and LDAP.
k run tester --image=alpine:3.20 --restart=Never --command -- sh -c \
  "apk add -q --no-cache curl jq openldap-clients >/dev/null && sleep 3600" >/dev/null
k wait --for=condition=Ready pod/tester --timeout=120s >/dev/null || fail "tester"
until k exec tester -- sh -c 'command -v jq' >/dev/null 2>&1; do sleep 2; done
scim() { k exec tester -- sh -c "curl -s -H 'Authorization: Bearer $TOKEN' -H 'content-type: application/scim+json' $*"; }
users() { scim "'http://$1:8080/scim/v2/Users?count=1000'" | k exec -i tester -- jq -r '.Resources[].userName' | sort; }

# 1. The existing server.
helm install talaan "$CHART" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" "${base[@]}" >/dev/null \
  || fail "helm install the single server"
k rollout status statefulset/talaan --timeout=180s >/dev/null || fail "single server not ready"
for i in 1 2 3 4 5; do
  scim "-d '{\"userName\":\"u$i\",\"name\":{\"givenName\":\"U\",\"familyName\":\"u$i\"},\"password\":\"Pass-u$i-123\"}' http://talaan:8080/scim/v2/Users" >/dev/null
done
BEFORE=$(users talaan)
[ "$(echo "$BEFORE" | wc -l)" = 5 ] && ok "single server $(k get pod talaan-0 -o jsonpath='{.spec.containers[0].image}'): 5 users" \
  || fail "users: $BEFORE"
k scale statefulset/talaan --replicas=0 >/dev/null
k wait --for=delete pod/talaan-0 --timeout=120s >/dev/null || fail "stop the single server"

# 2. The new cluster's first volume, with the seed file on it, before the cluster exists.
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: data-talaan2-0 }
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: $STORAGE_CLASS
  resources: { requests: { storage: 1Gi } }
---
apiVersion: v1
kind: Pod
metadata: { name: seed-copy }
spec:
  restartPolicy: Never
  securityContext: { runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532 }
  containers:
    - name: c
      image: alpine:3.20
      command: ["sh", "-c", "mkdir -p /new/seed && cp /old/talaan.redb /new/seed/talaan.redb && ls -l /new/seed"]
      volumeMounts: [{ name: old, mountPath: /old, readOnly: true }, { name: new, mountPath: /new }]
  volumes:
    - { name: old, persistentVolumeClaim: { claimName: data-talaan-0 } }
    - { name: new, persistentVolumeClaim: { claimName: data-talaan2-0 } }
EOF
for i in $(seq 1 60); do [ "$(k get pod seed-copy -o jsonpath='{.status.phase}')" = Succeeded ] && break; sleep 3; done
[ "$(k get pod seed-copy -o jsonpath='{.status.phase}')" = Succeeded ] \
  && ok "copied: $(k logs seed-copy | tail -1 | cut -c1-120)" || fail "seed copy: $(k logs seed-copy 2>&1 | tail -2)"
k delete pod seed-copy >/dev/null

# 3. The cluster, seeded.
helm install talaan2 "$CHART" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" "${base[@]}" \
  --set cluster.enabled=true --set replicaCount=3 --set cluster.insecureRaft=true --set cluster.raftPort=7946 \
  --set cluster.seedFrom=/var/lib/talaan/seed/talaan.redb >/dev/null || fail "helm install the seeded cluster"
for i in $(seq 1 90); do LOG=$(k logs talaan2-0 2>/dev/null); grep -qi "seeded the cluster" <<<"$LOG" && break; sleep 2; done
grep -qi "seeded the cluster" <<<"$LOG" \
  && ok "member 1 seeded: $(grep -i 'seeded the cluster' <<<"$LOG" | grep -o '"replayed":[0-9]*' | head -1)" \
  || fail "member 1 did not seed: $(grep -iE 'error|seed' <<<"$LOG" | tail -2 | cut -c1-200)"
for p in 1 2; do
  id=$((p + 1)); h="talaan2-$p.talaan2-headless.$NS.svc"
  out=$(cli 0 cluster add "$id" --raft-url "http://$h:7946" --ldap-url "ldap://$h:3389" --api-url "http://$h:8080")
  echo "$out" | has -iE "error|refused" && fail "cluster add $id: $out"
done
for i in $(seq 1 60); do cli 0 cluster status | has "voters: \[1, 2, 3\]" && break; sleep 3; done
cli 0 cluster status | has "voters: \[1, 2, 3\]" && ok "3 voters: $(cli 0 cluster status | head -1)" \
  || fail "members: $(cli 0 cluster status | head -3)"

# 4. Checks.
for p in 0 1 2; do
  for i in $(seq 1 20); do [ "$(users talaan2-$p.talaan2-headless)" = "$BEFORE" ] && break; sleep 2; done
  [ "$(users talaan2-$p.talaan2-headless)" = "$BEFORE" ] || fail "talaan2-$p: $(users talaan2-$p.talaan2-headless | tr '\n' ' ')"
done
ok "the 5 users are on all 3 members"
k exec tester -- ldapwhoami -x -H ldap://talaan2-2.talaan2-headless:3389 -D "uid=u3,ou=people,$SUFFIX" -w Pass-u3-123 \
  | has "uid=u3" && ok "u3 logs in on member 3 with its old password" || fail "login u3"
scim "-d '{\"userName\":\"u6\",\"name\":{\"givenName\":\"U\",\"familyName\":\"u6\"}}' http://talaan2-1.talaan2-headless:8080/scim/v2/Users" \
  | has '"userName":"u6"' || fail "write through member 2"
for i in $(seq 1 20); do [ "$(users talaan2-2.talaan2-headless | grep -c '^u6$')" = 1 ] && break; sleep 1; done
[ "$(users talaan2-2.talaan2-headless | grep -c '^u6$')" = 1 ] && ok "a write through a follower lands and replicates" || fail "u6"
UID0=$(k get pod talaan2-0 -o jsonpath='{.metadata.uid}')
k delete pod talaan2-0 >/dev/null
# rollout status can return before the pod is replaced: wait for the new pod itself.
for i in $(seq 1 60); do u=$(k get pod talaan2-0 -o jsonpath='{.metadata.uid}' 2>/dev/null); [ -n "$u" ] && [ "$u" != "$UID0" ] && break; sleep 2; done
k wait --for=condition=Ready pod/talaan2-0 --timeout=300s >/dev/null || fail "member 1 after a restart"
# Logged once Raft has started: poll. No `k logs | grep -q` under pipefail: grep -q exits on the
# first match and kubectl's SIGPIPE then fails the pipeline.
for i in $(seq 1 60); do LOG=$(k logs talaan2-0 2>/dev/null); grep -qi "TALAAN_SEED_FROM ignored" <<<"$LOG" && break; sleep 2; done
grep -qi "seeded the cluster" <<<"$LOG" && fail "restart: member 1 seeded again"
grep -qi "TALAAN_SEED_FROM ignored" <<<"$LOG" \
  && ok "after a restart, member 1 ignores TALAAN_SEED_FROM (Raft state exists)" || fail "restart: $(grep -i seed <<<"$LOG" | tail -1)"
[ "$(users talaan2-0.talaan2-headless | grep -c '^u')" = 6 ] && ok "no data lost or duplicated by the restart" || fail "after restart"
echo "ALL PASSED"
