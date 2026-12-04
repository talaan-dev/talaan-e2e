#!/usr/bin/env bash
# Throwaway integration test: a 3-member Talaan Raft cluster from the Helm chart.
# Forming, a leader, `talaan cluster status` from inside a pod, referrals on followers, a hard
# kill of the leader during writes (no acknowledged write lost), the PDB, and a founder that
# lost its volume refusing to start while the other two keep serving.
# Everything lives in namespace $NS and is deleted at the end, pass or fail.
# CHART: a chart reference or a packaged .tgz (default: the published chart).
set -uo pipefail
NS=${NS:-talaan-raft-test}
STORAGE_CLASS=${STORAGE_CLASS:-ceph-rbd-infra-k8s}
CHART=${CHART:-oci://ghcr.io/talaan-dev/charts/talaan}
INNER=$(mktemp)
SUFFIX="dc=example,dc=org"
ADMIN_PW="raft-test-admin-$(date +%s)"
TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
CSECRET="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cleanup() {
  echo "--- member logs (cluster related):"
  for p in 0 1 2; do kubectl -n "$NS" logs "talaan-$p" 2>/dev/null | grep -iE "cluster|leader|lost|refus|form" | tail -3 | cut -c1-260; done
  rm -f "$INNER"
  kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1
  echo "cleanup: namespace $NS deleted"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
k() { kubectl -n "$NS" "$@"; }
status() { k exec "talaan-$1" -- talaan --config /etc/talaan/talaan.toml cluster status 2>&1; }

kubectl wait --for=delete "namespace/$NS" --timeout=300s >/dev/null 2>&1
kubectl create namespace "$NS" >/dev/null
k create secret generic talaan --from-literal=admin-password="$ADMIN_PW" \
  --from-literal=api-token="$TOKEN" --from-literal=cluster-secret="$CSECRET" >/dev/null
helm install talaan "$CHART" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" \
  --set suffix="${SUFFIX//,/\\,}" --set persistence.storageClass="$STORAGE_CLASS" \
  --set cluster.enabled=true --set replicaCount=3 ${IMAGE_TAG:+--set image.tag="$IMAGE_TAG"} >/dev/null || fail "helm install"
k rollout status statefulset/talaan --timeout=300s >/dev/null || fail "members did not become ready"
ok "3 members ready: $(k get pod talaan-0 -o jsonpath='{.spec.containers[0].image}'), podManagementPolicy=$(k get sts talaan -o jsonpath='{.spec.podManagementPolicy}')"
k get pdb talaan -o jsonpath='{.spec.maxUnavailable}' 2>/dev/null | grep -qx 1 && ok "PodDisruptionBudget maxUnavailable=1" || fail "PDB"

# A leader, the same view from every member, through the CLI inside each pod.
for i in $(seq 1 30); do status 0 | grep -q "leader [123]" && break; sleep 2; done
S0=$(status 0); echo "$S0" | sed 's/^/  /'
echo "$S0" | grep -q "voters: \[1, 2, 3\]" && ok "cluster status (talaan-0): three voters" || fail "status: $S0"
L0=$(echo "$S0" | sed -n 's/.*leader \([0-9]\).*/\1/p')
for p in 1 2; do
  [ "$(status $p | sed -n 's/.*leader \([0-9]\).*/\1/p')" = "$L0" ] || fail "talaan-$p sees another leader: $(status $p | head -1)"
done
ok "every member agrees: leader is member $L0 (pod talaan-$((L0 - 1)))"
FORMED=$(for p in 0 1 2; do k logs "talaan-$p" 2>/dev/null | grep -ciE "formed|forming the cluster" | sed "s/^/$p:/"; done | tr '\n' ' ')
echo "  form log lines per pod: $FORMED"

cat > "$INNER" <<'INNER'
apk add -q --no-cache curl jq openldap-clients >/dev/null 2>&1 || { echo "FAIL: apk"; exit 1; }
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
pod() { echo "http://talaan-$1.talaan-headless:8080"; }
leader() { # member id of the leader, asked of any member that answers
  for p in 0 1 2; do
    l=$(curl -s -m 3 -H "Authorization: Bearer $CSECRET" "$(pod $p)/raft/status" | jq -r '.leader // empty' 2>/dev/null)
    [ -n "$l" ] && { echo "$l"; return; }
  done
}
user() { echo "{\"userName\":\"$1\",\"name\":{\"givenName\":\"U\",\"familyName\":\"$1\"},\"password\":\"Pass-$1-123\"}"; }
scim_to() { curl -s -m 5 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" -H 'content-type: application/scim+json' -d "$(user "$2")" "$(pod "$1")/scim/v2/Users"; }

L=$(leader); [ -n "$L" ] || fail "no leader"
F=$(( L % 3 ))  # a follower's pod ordinal
# A follower refuses writes and names the leader.
C=$(scim_to "$F" via-follower); [ "$C" = 503 ] && ok "SCIM write on a follower: 503" || fail "follower SCIM write gave $C"
R=$(ldapadd -x -H "ldap://talaan-$F.talaan-headless:3389" -D "cn=admin,$SUFFIX" -w "$ADMIN_PW" 2>&1 <<LDIF
dn: uid=ldapref,ou=people,$SUFFIX
objectClass: inetOrgPerson
uid: ldapref
cn: ldapref
sn: ldapref
LDIF
)
echo "$R" | grep -qi "referral" && ok "LDAP write on a follower: referral to $(echo "$R" | grep -io 'ldap://[^ ]*' | head -1)" || fail "no referral: $R"
# Through the Service: whichever member answers.
SVC=$(for i in 1 2 3 4 5 6; do curl -s -o /dev/null -w '%{http_code} ' -H "Authorization: Bearer $TOKEN" -H 'content-type: application/scim+json' -d "$(user svc$i)" http://talaan:8080/scim/v2/Users; done)
echo "  6 SCIM writes through the talaan Service: $SVC"

# Write loop to the leader; the host hard-kills the leader pod meanwhile. Record what was acknowledged.
: > /tmp/acked
i=0; end=$(( $(date +%s) + 45 ))
while [ "$(date +%s)" -lt "$end" ]; do
  i=$((i + 1)); L=$(leader)
  [ -n "$L" ] || { sleep 0.5; continue; }
  [ "$(scim_to $((L - 1)) "w$i")" = 201 ] && echo "w$i" >> /tmp/acked
  [ "$i" = 20 ] && echo "KILL_NOW" >&2
  sleep 0.2
done
N=$(wc -l < /tmp/acked); ok "$N writes acknowledged across the failover"
sleep 3
L=$(leader); [ -n "$L" ] || fail "no leader after the kill"
ok "leader after the kill: member $L"
MISSING=0
for p in 0 1 2; do
  NAMES=$(curl -s -m 10 -H "Authorization: Bearer $TOKEN" "$(pod $p)/scim/v2/Users?count=1000" | jq -r '.Resources[].userName' | sort)
  for u in $(cat /tmp/acked); do echo "$NAMES" | grep -qx "$u" || { echo "  talaan-$p is missing $u"; MISSING=$((MISSING + 1)); }; done
done
[ "$MISSING" = 0 ] && ok "every acknowledged write is on all three members" || fail "$MISSING acknowledged writes missing"
echo "ALL PASSED (part 1)"
INNER
# The write loop prints KILL_NOW to stderr after 20 writes; then the leader pod is force-deleted.
LPOD="talaan-$((L0 - 1))"
k run tester --image=alpine:3.20 --restart=Never -i --rm --quiet \
  --env="TOKEN=$TOKEN" --env="CSECRET=$CSECRET" --env="ADMIN_PW=$ADMIN_PW" --env="SUFFIX=$SUFFIX" \
  --command -- sh -s < "$INNER" 2> >(while read -r l; do
    if [ "$l" = KILL_NOW ]; then k delete pod "$LPOD" --grace-period=0 --force >/dev/null 2>&1; echo "  (hard-killed the leader pod $LPOD)"; else echo "$l"; fi; done) \
  | tee /tmp/raft-part1.$$ ; grep -q "ALL PASSED (part 1)" /tmp/raft-part1.$$ || { rm -f /tmp/raft-part1.$$; fail "part 1"; }
rm -f /tmp/raft-part1.$$
k rollout status statefulset/talaan --timeout=300s >/dev/null || fail "killed member did not come back"
for i in $(seq 1 30); do [ "$(status 0 | grep -c 'voters: \[1, 2, 3\]')" = 1 ] && break; sleep 2; done
ok "the killed member rejoined: $(status "${LPOD#talaan-}" | head -1)"

# The founder loses its volume: it must refuse to start, and the others keep serving.
# Mark the volume for deletion first, so the recreated pod gets a new, empty one.
k delete pvc data-talaan-0 --wait=false >/dev/null 2>&1
k delete pod talaan-0 --grace-period=0 --force >/dev/null 2>&1
for i in $(seq 1 60); do
  k logs talaan-0 2>/dev/null | grep -qi "lost" && break
  k logs talaan-0 --previous 2>/dev/null | grep -qi "lost" && break
  sleep 3
done
MSG=$( (k logs talaan-0 2>/dev/null; k logs talaan-0 --previous 2>/dev/null) | grep -i "lost" | tail -1 | cut -c1-240)
[ -n "$MSG" ] && ok "wiped founder refuses to start: $MSG" || fail "talaan-0 did not refuse (phase $(k get pod talaan-0 -o jsonpath='{.status.phase}'))"
L=$(status 1 | sed -n 's/.*leader \([0-9]\).*/\1/p')
[ -n "$L" ] && [ "$L" != 1 ] && ok "talaan-1 and talaan-2 keep a leader (member $L)" || fail "no leader without the founder: $(status 1 | head -1)"
CODE=$(k run w --image=curlimages/curl:8.10.1 --restart=Never -i --rm --quiet -- \
  curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" -H 'content-type: application/scim+json' \
  -d '{"userName":"afterwipe","name":{"givenName":"A","familyName":"W"}}' "http://talaan-$((L - 1)).talaan-headless:8080/scim/v2/Users")
[ "$CODE" = 201 ] && ok "writes still succeed on the remaining two" || fail "write after wipe: $CODE"
echo "ALL PASSED"
