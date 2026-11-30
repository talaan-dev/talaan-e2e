#!/usr/bin/env bash
# Throwaway integration test: a running 0.4 Raft cluster upgraded to 0.5 and moved to Raft on its
# own TLS port, without losing data or writes.
#   1. Chart OLD_CHART (Talaan 0.4.x): 3 members, Raft on the HTTP port, some users written.
#   2. Upgrade to NEW_CHART with cluster.raftPort + cluster.raftTlsSecret + cluster.moveRaftPort:
#      Raft on 8080 (plain) and 7946 (TLS) at once.
#   3. `talaan cluster move` every member to https://<pod>.<release>-headless.<ns>.svc:7946.
#   4. moveRaftPort=false: Raft on 7946 only (one election).
#   5. Checks: the Raft port speaks TLS (verified against the CA) and refuses plain http://; /raft is
#      gone from 8080; every user from step 1 is on every member; LDAP writes to EVERY pod succeed
#      (followers forward them to the leader) and land exactly once.
# Everything lives in namespace $NS and is deleted at the end, pass or fail.
# OLD_CHART / NEW_CHART: chart references or packaged .tgz; OLD_VERSION / NEW_VERSION for OCI refs.
set -uo pipefail
NS=${NS:-talaan-upgrade-test}
STORAGE_CLASS=${STORAGE_CLASS:-ceph-rbd-infra-k8s}
OLD_CHART=${OLD_CHART:-oci://ghcr.io/talaan-dev/charts/talaan}
OLD_VERSION=${OLD_VERSION:-0.5.2}
NEW_CHART=${NEW_CHART:-oci://ghcr.io/talaan-dev/charts/talaan}
NEW_VERSION=${NEW_VERSION:-}
RAFT_PORT=${RAFT_PORT:-7946}
SUFFIX="dc=example,dc=org"
ADMIN_PW="upgrade-test-admin-$(date +%s)"
TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
CSECRET="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
PKI=$(mktemp -d)
INNER=$(mktemp)
cleanup() {
  echo "--- member logs (raft/cluster):"
  for p in 0 1 2; do kubectl -n "$NS" logs "talaan-$p" 2>/dev/null | grep -iE "raft|cluster|leader|tls|error" | tail -3 | cut -c1-240; done
  rm -rf "$PKI" "$INNER"
  kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1
  echo "cleanup: namespace $NS deleted"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
# grep -q exits on the first match; under pipefail the writer's SIGPIPE then fails the pipeline.
has() { grep "$@" >/dev/null; }
k() { kubectl -n "$NS" "$@"; }
cli() { k exec "talaan-$1" -- talaan --config /etc/talaan/talaan.toml "${@:2}" 2>&1; }
status() { cli "$1" cluster status; }
hl() { echo "$1-0.talaan-headless.$NS.svc"; }
common=(--set suffix="${SUFFIX//,/\\,}" --set persistence.storageClass="$STORAGE_CLASS"
        --set cluster.enabled=true --set replicaCount=3)

kubectl wait --for=delete "namespace/$NS" --timeout=300s >/dev/null 2>&1
kubectl create namespace "$NS" >/dev/null

# A throwaway CA, and one certificate for every member's headless name (Raft) and the Service.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=talaan-upgrade-test-ca" \
  -keyout "$PKI/ca.key" -out "$PKI/ca.crt" 2>/dev/null || fail "make CA"
openssl req -newkey rsa:2048 -nodes -subj "/CN=talaan.$NS.svc" -keyout "$PKI/tls.key" -out "$PKI/tls.csr" 2>/dev/null
printf 'subjectAltName=DNS:*.talaan-headless.%s.svc,DNS:talaan.%s.svc,DNS:talaan\n' "$NS" "$NS" > "$PKI/san"
openssl x509 -req -in "$PKI/tls.csr" -CA "$PKI/ca.crt" -CAkey "$PKI/ca.key" -CAcreateserial -days 1 \
  -extfile "$PKI/san" -out "$PKI/tls.crt" 2>/dev/null || fail "sign the certificate"
k create secret generic talaan-raft-tls --type=kubernetes.io/tls --from-file=tls.crt="$PKI/tls.crt" \
  --from-file=tls.key="$PKI/tls.key" --from-file=ca.crt="$PKI/ca.crt" >/dev/null
k create configmap test-ca --from-file=ca.crt="$PKI/ca.crt" >/dev/null
k create secret generic talaan --from-literal=admin-password="$ADMIN_PW" \
  --from-literal=api-token="$TOKEN" --from-literal=cluster-secret="$CSECRET" >/dev/null

# 1. The 0.4 cluster.
helm install talaan "$OLD_CHART" ${OLD_VERSION:+--version "$OLD_VERSION"} -n "$NS" "${common[@]}" >/dev/null \
  || fail "helm install $OLD_CHART"
k rollout status statefulset/talaan --timeout=300s >/dev/null || fail "0.4 members did not become ready"
for i in $(seq 1 30); do status 0 | has "voters: \[1, 2, 3\]" && break; sleep 2; done
ok "0.4 cluster: $(k get pod talaan-0 -o jsonpath='{.spec.containers[0].image}'), $(status 0 | head -1)"

# A tester pod for LDAP and HTTPS checks from inside the cluster.
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: { name: tester }
spec:
  containers:
    - name: t
      image: alpine:3.20
      command: ["sh", "-c", "apk add -q --no-cache curl openldap-clients >/dev/null && sleep 3600"]
      volumeMounts: [{ name: ca, mountPath: /ca, readOnly: true }]
  volumes: [{ name: ca, configMap: { name: test-ca } }]
EOF
k wait --for=condition=Ready pod/tester --timeout=120s >/dev/null || fail "tester pod"
until k exec tester -- sh -c 'command -v ldapadd' >/dev/null 2>&1; do sleep 2; done
leader_pod() { status 0 | sed -n 's/.*leader \([0-9]*\).*/\1/p' | awk '{print $1-1}'; }
add_user() { # pod uid -> ldapadd output
  k exec -i tester -- ldapadd -x -H "ldap://talaan-$1.talaan-headless:3389" -D "cn=admin,$SUFFIX" -w "$ADMIN_PW" 2>&1 <<L
dn: uid=$2,ou=people,$SUFFIX
objectClass: inetOrgPerson
uid: $2
cn: $2
sn: $2
L
}
# 0.4 has no forwarding: a write must reach the current leader. A fresh 0.4 cluster can still
# re-elect, so on a failure find the leader again; "Already exists" means an earlier try landed.
for i in $(seq 1 10); do
  for try in 1 2 3 4 5; do
    L=$(leader_pod); out=$(add_user "${L:-0}" "before$i")
    echo "$out" | has -iE "adding new entry|already exists" && ! echo "$out" | has -iE "referral|unavailable" && break
    [ "$try" = 5 ] && fail "write before$i: $out"; sleep 3
  done
done
ok "10 users written on 0.4 (through the leader)"

# 2. Upgrade: Raft on both ports, the new one with TLS.
helm upgrade talaan "$NEW_CHART" ${NEW_VERSION:+--version "$NEW_VERSION"} -n "$NS" "${common[@]}" \
  --set cluster.raftPort="$RAFT_PORT" --set cluster.raftTlsSecret=talaan-raft-tls \
  --set cluster.moveRaftPort=true >/dev/null || fail "helm upgrade to $NEW_CHART (moving)"
k rollout status statefulset/talaan --timeout=420s >/dev/null || fail "0.5 members did not become ready"
for i in $(seq 1 30); do status 0 | has "voters: \[1, 2, 3\]" && break; sleep 2; done
ok "upgraded: $(k get pod talaan-0 -o jsonpath='{.spec.containers[0].image}'), $(status 0 | head -1)"

# 3. Move every member to its TLS Raft address.
for p in 0 1 2; do
  out=$(cli 0 cluster move "$((p + 1))" --raft-url "https://talaan-$p.talaan-headless.$NS.svc:$RAFT_PORT")
  echo "$out" | has -iE "error|refused|fail" && fail "move member $((p + 1)): $out"
done
S=$(status 0)
[ "$(echo "$S" | grep -c "https://talaan-[0-2].talaan-headless.$NS.svc:$RAFT_PORT")" = 3 ] \
  && ok "all 3 members moved to https://…:$RAFT_PORT" || fail "after the move: $S"

# 4. Close the old port.
helm upgrade talaan "$NEW_CHART" ${NEW_VERSION:+--version "$NEW_VERSION"} -n "$NS" "${common[@]}" \
  --set cluster.raftPort="$RAFT_PORT" --set cluster.raftTlsSecret=talaan-raft-tls \
  --set cluster.moveRaftPort=false >/dev/null || fail "helm upgrade (moveRaftPort=false)"
k rollout status statefulset/talaan --timeout=420s >/dev/null || fail "members after closing the old port"
for i in $(seq 1 40); do status 0 | has -E "leader [0-9]" && status 0 | has "voters: \[1, 2, 3\]" && break; sleep 3; done
status 0 | has -E "leader [0-9]" && status 0 | has "voters: \[1, 2, 3\]" \
  && ok "Raft on $RAFT_PORT only: $(status 0 | head -1)" || fail "no leader of 3 voters on $RAFT_PORT: $(status 0 | head -3)"

# 5. Checks.
R=$(k exec tester -- curl -s -o /dev/null -w '%{http_code}' --cacert /ca/ca.crt \
  -H "Authorization: Bearer $CSECRET" "https://talaan-1.talaan-headless.$NS.svc:$RAFT_PORT/raft/status")
[ "$R" = 200 ] && ok "the Raft port speaks TLS, verified against the CA" || fail "TLS /raft/status: $R"
R=$(k exec tester -- curl -s -o /dev/null -w '%{http_code}' -m 5 \
  -H "Authorization: Bearer $CSECRET" "http://talaan-1.talaan-headless.$NS.svc:$RAFT_PORT/raft/status")
[ "$R" != 200 ] && ok "plain http:// to the Raft port is refused ($R)" || fail "plain http:// was answered on the Raft port"
R=$(k exec tester -- curl -s -o /dev/null -w '%{http_code}' -m 5 \
  -H "Authorization: Bearer $CSECRET" "http://talaan-1.talaan-headless:8080/raft/status")
[ "$R" = 404 ] && ok "/raft is gone from the HTTP port" || fail "/raft on 8080 answered $R"

names() { k exec tester -- curl -s -H "Authorization: Bearer $TOKEN" \
  "http://talaan-$1.talaan-headless:8080/scim/v2/Users?count=10000" | grep -o '"userName":"[^"]*"' | sort; }
for p in 0 1 2; do
  N=$(names "$p" | grep -c '"before')
  [ "$N" = 10 ] || fail "talaan-$p has $N of the 10 users written on 0.4"
done
ok "all 10 users written on 0.4 are on every member"

for p in 0 1 2; do
  out=$(add_user "$p" "via$p")
  echo "$out" | has -i "adding new entry" && ! echo "$out" | has -iE "referral|error" \
    || fail "LDAP write through talaan-$p: $out"
done
for i in $(seq 1 20); do
  [ "$(names 0 | grep -c '"via')" = 3 ] && [ "$(names 2 | grep -c '"via')" = 3 ] && break; sleep 1
done
for p in 0 1 2; do
  [ "$(names "$p" | grep -c '"via[0-2]"')" = 3 ] || fail "talaan-$p: $(names "$p" | grep '"via' | tr '\n' ' ')"
done
ok "an LDAP write through each of the 3 pods (followers forward to the leader) landed exactly once, everywhere"
echo "ALL PASSED"
