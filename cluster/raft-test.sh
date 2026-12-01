#!/usr/bin/env bash
# Throwaway integration test: a 3-member Talaan Raft cluster from the Helm chart.
# Forming, a leader, `talaan cluster status` from inside a pod, referrals on followers, a hard
# kill of the leader during writes (no acknowledged write lost), the PDB, and a founder that
# lost its volume refusing to start while the other two keep serving, then its replacement
# under a new id (cluster.ordinalIds) joining with `talaan cluster add`.
# Everything lives in namespace $NS and is deleted at the end, pass or fail.
# CHART: a chart reference or a packaged .tgz (default: the published chart).
# FORWARD_WRITES=true|false (chart >= 0.6.0): sets cluster.forwardWrites; the follower-write checks
# follow the rendered config (on: 201/added, once everywhere; off: 503/referral, nothing written).
# PARTITION=1 (image >= 0.4.3): also cut the wiped founder off from its peers first.
# RAFT_PORT (default 7946; image >= 0.5.0, needed from chart 0.6.1): Raft on its own port, plain
# (insecureRaft: a throwaway test). Empty: the 0.4 layout on the HTTP port (charts up to 0.6.0).
set -uo pipefail
RAFT_PORT=${RAFT_PORT-7946}
NS=${NS:-talaan-raft-test}
STORAGE_CLASS=${STORAGE_CLASS:-ceph-rbd-infra-k8s}
# PARTITION=1 lets the cut-off pod reach DNS only: the node-local DNS cache (NodeLocal DNSCache's
# usual address) and kube-dns. Set DNS_IP if your cluster's node-local cache uses another address.
DNS_IP=${DNS_IP:-169.254.25.10}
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
# grep -q exits on the first match; under pipefail the writer's SIGPIPE then fails the pipeline.
has() { grep "$@" >/dev/null; }
k() { kubectl -n "$NS" "$@"; }
status() { k exec "talaan-$1" -- talaan --config /etc/talaan/talaan.toml cluster status 2>&1; }

kubectl wait --for=delete "namespace/$NS" --timeout=300s >/dev/null 2>&1
kubectl create namespace "$NS" >/dev/null
k create secret generic talaan --from-literal=admin-password="$ADMIN_PW" \
  --from-literal=api-token="$TOKEN" --from-literal=cluster-secret="$CSECRET" >/dev/null
helm install talaan "$CHART" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" \
  --set suffix="${SUFFIX//,/\\,}" --set persistence.storageClass="$STORAGE_CLASS" \
  --set cluster.enabled=true --set replicaCount=3 ${IMAGE_TAG:+--set image.tag="$IMAGE_TAG"} \
  ${FORWARD_WRITES:+--set cluster.forwardWrites="$FORWARD_WRITES"} \
  ${RAFT_PORT:+--set cluster.raftPort="$RAFT_PORT" --set cluster.insecureRaft=true} >/dev/null || fail "helm install"
k rollout status statefulset/talaan --timeout=300s >/dev/null || fail "members did not become ready"
ok "3 members ready: $(k get pod talaan-0 -o jsonpath='{.spec.containers[0].image}'), podManagementPolicy=$(k get sts talaan -o jsonpath='{.spec.podManagementPolicy}')"
k get pdb talaan -o jsonpath='{.spec.maxUnavailable}' 2>/dev/null | has -x 1 && ok "PodDisruptionBudget maxUnavailable=1" || fail "PDB"

# A leader, the same view from every member, through the CLI inside each pod.
for i in $(seq 1 30); do status 0 | has "leader [123]" && break; sleep 2; done
S0=$(status 0); echo "$S0" | sed 's/^/  /'
echo "$S0" | has "voters: \[1, 2, 3\]" && ok "cluster status (talaan-0): three voters" || fail "status: $S0"
L0=$(echo "$S0" | sed -n 's/.*leader \([0-9]\).*/\1/p')
# A member that joined last may still be a learner for a moment: wait for it to agree.
for p in 1 2; do
  for _ in $(seq 1 30); do [ "$(status $p | sed -n 's/.*leader \([0-9]\).*/\1/p')" = "$L0" ] && break; sleep 2; done
  [ "$(status $p | sed -n 's/.*leader \([0-9]\).*/\1/p')" = "$L0" ] || fail "talaan-$p sees another leader: $(status $p | head -1)"
done
ok "every member agrees: leader is member $L0 (pod talaan-$((L0 - 1)))"
FORMED=$(for p in 0 1 2; do k logs "talaan-$p" 2>/dev/null | grep -ciE "formed|forming the cluster" | sed "s/^/$p:/"; done | tr '\n' ' ')
echo "  form log lines per pod: $FORMED"

# Followers forward writes when the rendered config says so (chart >= 0.6.0, cluster.forwardWrites).
FORWARD=$(k get configmap -o yaml | grep -cE 'forward_writes *= *true' | sed 's/^[1-9][0-9]*$/1/')
echo "  write forwarding: $([ "$FORWARD" = 1 ] && echo on || echo off)"
cat > "$INNER" <<'INNER'
apk add -q --no-cache curl jq openldap-clients >/dev/null 2>&1 || { echo "FAIL: apk"; exit 1; }
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
pod() { echo "http://talaan-$1.talaan-headless:8080"; }
# /raft/* is on the Raft port when Raft has its own (RAFT_PORT), else on the HTTP port.
rpod() { echo "http://talaan-$1.talaan-headless:${RAFT_PORT:-8080}"; }
leader() { # member id of the leader, asked of any member that answers
  for p in 0 1 2; do
    l=$(curl -s -m 3 -H "Authorization: Bearer $CSECRET" "$(rpod $p)/raft/status" | jq -r '.leader // empty' 2>/dev/null)
    [ -n "$l" ] && { echo "$l"; return; }
  done
}
user() { echo "{\"userName\":\"$1\",\"name\":{\"givenName\":\"U\",\"familyName\":\"$1\"},\"password\":\"Pass-$1-123\"}"; }
# How many users named $2 member $1 holds (by its own local view).
count_on() { curl -s -m 5 -H "Authorization: Bearer $TOKEN" "$(pod "$1")/scim/v2/Users?filter=userName%20eq%20%22$2%22" | jq -r '.totalResults // 0'; }
counts() { echo "$(count_on 0 "$1")$(count_on 1 "$1")$(count_on 2 "$1")"; }
scim_to() { curl -s -m 5 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" -H 'content-type: application/scim+json' -d "$(user "$2")" "$(pod "$1")/scim/v2/Users"; }

L=$(leader); [ -n "$L" ] || fail "no leader"
F=$(( L % 3 ))  # a follower's pod ordinal
# 0.4 (or forwardWrites=false): a follower refuses writes and names the leader. 0.5: it forwards them.
C=$(scim_to "$F" via-follower)
if [ "$FORWARD" = 1 ]; then
  [ "$C" = 201 ] && ok "SCIM write on a follower: forwarded, 201" || fail "follower SCIM write gave $C (forwarding on)"
  [ "$(count_on "$F" via-follower)" = 1 ] && ok "the follower reads its forwarded write back at once" || fail "read-your-writes on talaan-$F"
  for i in $(seq 1 20); do [ "$(counts via-follower)" = 111 ] && break; sleep 1; done
  [ "$(counts via-follower)" = 111 ] && ok "the forwarded SCIM write landed exactly once on every member" || fail "via-follower per member: $(counts via-follower)"
else
  [ "$C" = 503 ] && ok "SCIM write on a follower: 503" || fail "follower SCIM write gave $C"
fi
R=$(ldapadd -x -H "ldap://talaan-$F.talaan-headless:3389" -D "cn=admin,$SUFFIX" -w "$ADMIN_PW" 2>&1 <<LDIF
dn: uid=ldapref,ou=people,$SUFFIX
objectClass: inetOrgPerson
uid: ldapref
cn: ldapref
sn: ldapref
LDIF
)
if [ "$FORWARD" = 1 ]; then
  echo "$R" | grep -qi "adding new entry" && ! echo "$R" | grep -qiE "referral|error" \
    && ok "LDAP write on a follower: forwarded" || fail "LDAP write on a follower (forwarding on): $R"
  for i in $(seq 1 20); do [ "$(counts ldapref)" = 111 ] && break; sleep 1; done
  [ "$(counts ldapref)" = 111 ] && ok "the forwarded LDAP write landed exactly once on every member" || fail "ldapref per member: $(counts ldapref)"
else
  LURL="ldap://talaan-$((L - 1)).talaan-headless"
  echo "$R" | grep -qi "referral" && echo "$R" | grep -qi "$LURL" \
    && ok "LDAP write on a follower: referral to the leader ($LURL)" || fail "no referral to $LURL: $R"
  sleep 3
  [ "$(counts via-follower)$(counts ldapref)" = 000000 ] && ok "forwarding off: the refused writes were applied nowhere" \
    || fail "refused writes landed: via-follower $(counts via-follower), ldapref $(counts ldapref)"
fi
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
# From chart 0.6.1 a NetworkPolicy closes the Raft port to anything outside the release; this test's
# client reads /raft/status there, so it gets its own allowance (policies add up; the chart's stays).
k apply -f - >/dev/null <<'NP' || fail "test NetworkPolicy"
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: raft-test-client }
spec:
  podSelector: { matchLabels: { app.kubernetes.io/name: talaan } }
  policyTypes: [Ingress]
  ingress: [{ from: [{ podSelector: { matchLabels: { run: tester } } }] }]
NP
k run tester --image=alpine:3.20 --restart=Never -i --rm --quiet \
  --env="TOKEN=$TOKEN" --env="CSECRET=$CSECRET" --env="ADMIN_PW=$ADMIN_PW" --env="SUFFIX=$SUFFIX" --env="FORWARD=$FORWARD" --env="RAFT_PORT=$RAFT_PORT" \
  --command -- sh -s < "$INNER" 2> >(while read -r l; do
    if [ "$l" = KILL_NOW ]; then k delete pod "$LPOD" --grace-period=0 --force >/dev/null 2>&1; echo "  (hard-killed the leader pod $LPOD)"; else echo "$l"; fi; done) \
  | tee /tmp/raft-part1.$$ ; grep -q "ALL PASSED (part 1)" /tmp/raft-part1.$$ || { rm -f /tmp/raft-part1.$$; fail "part 1"; }
rm -f /tmp/raft-part1.$$
k rollout status statefulset/talaan --timeout=300s >/dev/null || fail "killed member did not come back"
for i in $(seq 1 30); do [ "$(status 0 | grep -c 'voters: \[1, 2, 3\]')" = 1 ] && break; sleep 2; done
status 0 | has 'voters: \[1, 2, 3\]' || fail "the killed member did not rejoin: $(status 0 | head -2 | tr '\n' ' ')"
ok "the killed member rejoined: $(status "${LPOD#talaan-}" | head -1)"

# The founder loses its volume: it must refuse to start, and the others keep serving.
# PARTITION=1 (Talaan >= 0.4.3): first cut talaan-0 off from the other members (DNS only), so
# its questions time out like in a real partition. It must wait ("only 1 of 3"), never form,
# and refuse as usual once the partition ends.
if [ "${PARTITION:-0}" = 1 ]; then
  k apply -f - >/dev/null <<NP || fail "partition NetworkPolicy"
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: partition-talaan-0 }
spec:
  podSelector: { matchLabels: { statefulset.kubernetes.io/pod-name: talaan-0 } }
  policyTypes: [Egress]
  egress:
    - to:
        - ipBlock: { cidr: ${DNS_IP}/32 }
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } }
          podSelector: { matchLabels: { k8s-app: kube-dns } }
      ports: [{ port: 53, protocol: UDP }, { port: 53, protocol: TCP }]
NP
fi
# Mark the volume for deletion first, so the recreated pod gets a new, empty one.
k delete pvc data-talaan-0 --wait=false >/dev/null 2>&1
k delete pod talaan-0 --grace-period=0 --force >/dev/null 2>&1
if [ "${PARTITION:-0}" = 1 ]; then
  # Always 0: `--previous` fails when the container never restarted, and pipefail would carry that.
  logs0() { k logs talaan-0 2>/dev/null; k logs talaan-0 --previous 2>/dev/null; true; }
  for i in $(seq 1 60); do logs0 | has "only 1 of 3 members" && break; sleep 3; done
  logs0 | has "only 1 of 3 members" \
    && ok "partitioned wiped founder waits: $(logs0 | grep -o 'only 1 of 3 members[^"]*' | tail -1 | cut -c1-90)" \
    || fail "partitioned wiped founder did not wait for a majority: $(logs0 | grep -iE 'error|form|leader' | tail -2 | cut -c1-200)"
  logs0 | has -iE "id=1 becomes leader|forming the cluster" && fail "the partitioned wiped founder formed a cluster"
  S1=$(status 1)
  echo "$S1" | has "voters: \[1, 2, 3\]" && ! echo "$S1" | has "leader 1;" \
    && ok "no second cluster: talaan-1 still sees voters [1, 2, 3] and a leader other than 1" \
    || fail "cluster view changed during the partition: $(echo "$S1" | head -2 | tr '\n' ' ')"
  k delete networkpolicy partition-talaan-0 >/dev/null 2>&1
  ok "partition removed: from now on talaan-0 can ask the others"
fi
# The refusal itself: a member answers that it is in a cluster (not the partition's "only N of M",
# whose text also says "a lost founder").
REFUSED="already belongs to a cluster"
for i in $(seq 1 60); do
  k logs talaan-0 2>/dev/null | has "$REFUSED" && break
  k logs talaan-0 --previous 2>/dev/null | has "$REFUSED" && break
  sleep 3
done
MSG=$( (k logs talaan-0 2>/dev/null; k logs talaan-0 --previous 2>/dev/null) | grep "$REFUSED" | tail -1 | grep -o "$REFUSED[^\"]*" | cut -c1-160)
[ -n "$MSG" ] && ok "wiped founder refuses to start: $MSG" || fail "talaan-0 did not refuse (phase $(k get pod talaan-0 -o jsonpath='{.status.phase}'))"
# It must keep refusing on every restart, not only the first (a refused start must leave no Raft state).
for i in $(seq 1 60); do [ "$(k get pod talaan-0 -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo 0)" -ge 2 ] && break; sleep 5; done
R=$(k get pod talaan-0 -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null)
LAST=$( (k logs talaan-0 2>/dev/null; k logs talaan-0 --previous 2>/dev/null) | grep -ciE "lost its data|startup failed")
READY=$(k get pod talaan-0 -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)
[ "${R:-0}" -ge 2 ] && [ "$READY" != true ] && [ "$LAST" -ge 1 ] \
  && ok "the wiped founder still refuses after $R restarts" \
  || fail "the wiped founder stopped refusing (restarts ${R:-0}, ready $READY): it would run as member 1 with empty data"
L=$(status 1 | sed -n 's/.*leader \([0-9]\).*/\1/p')
[ -n "$L" ] && [ "$L" != 1 ] && ok "talaan-1 and talaan-2 keep a leader (member $L)" || fail "no leader without the founder: $(status 1 | head -1)"
CODE=$(k run w --image=curlimages/curl:8.10.1 --restart=Never -i --rm --quiet -- \
  curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" -H 'content-type: application/scim+json' \
  -d '{"userName":"afterwipe","name":{"givenName":"A","familyName":"W"}}' "http://talaan-$((L - 1)).talaan-headless:8080/scim/v2/Users")
[ "$CODE" = 201 ] && ok "writes still succeed on the remaining two" || fail "write after wipe: $CODE"

# Part 3: replace the wiped founder under a NEW id (cluster.ordinalIds), the documented flow.
CLI() { k exec "talaan-$1" -- talaan --config /etc/talaan/talaan.toml "${@:2}" 2>&1; }
CLI 1 cluster remove 1 | tail -1
for i in $(seq 1 30); do status 1 | has "voters: \[2, 3\]" && break; sleep 2; done
status 1 | has "voters: \[2, 3\]" && ok "member 1 removed: $(status 1 | head -1)" || fail "remove 1: $(status 1 | head -3)"
# A prober writes every second to whichever member takes it, so the write pause is measured.
k run probe --image=curlimages/curl:8.10.1 --restart=Never --env="TOKEN=$TOKEN" --command -- sh -c '
  i=0; while true; do i=$((i+1)); r=fail
    for p in 0 1 2; do c=$(curl -s -m 2 -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN" \
      -H "content-type: application/scim+json" -d "{\"userName\":\"p$i\",\"name\":{\"givenName\":\"P\",\"familyName\":\"p\"}}" \
      "http://talaan-$p.talaan-headless:8080/scim/v2/Users"); [ "$c" = 201 ] && { r=ok; break; }; done
    echo "$(date +%s) $r"; sleep 1; done' >/dev/null
k wait --for=condition=Ready pod/probe --timeout=60s >/dev/null || fail "probe pod"
T0=$(date +%s)
helm upgrade talaan "$CHART" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" --reuse-values \
  --set-json 'cluster.ordinalIds={"0":7}' >/dev/null || fail "helm upgrade ordinalIds"
# talaan-0 is crash-looping, which can stall a rolling update: recreate it on the new revision.
sleep 5; k delete pod talaan-0 --grace-period=0 --force >/dev/null 2>&1
for i in $(seq 1 60); do k logs talaan-0 2>/dev/null | has -iE "waiting|join|cluster add" && break; sleep 3; done
echo "  talaan-0 now: $(k logs talaan-0 2>/dev/null | grep -iE 'cluster|join|wait' | tail -1 | cut -c1-200)"
CLI 1 cluster add 7 --raft-url "http://talaan-0.talaan-headless:${RAFT_PORT:-8080}" \
  --ldap-url ldap://talaan-0.talaan-headless:3389 --api-url http://talaan-0.talaan-headless:8080 | tail -1
for i in $(seq 1 60); do status 1 | has "voters: \[2, 3, 7\]" && break; sleep 3; done
status 1 | has "voters: \[2, 3, 7\]" && ok "talaan-0 is back as member 7: $(status 1 | head -1)" || fail "add 7: $(status 1 | head -3)"
k rollout status statefulset/talaan --timeout=300s >/dev/null || fail "rollout after ordinalIds"
P=$(k logs probe 2>/dev/null | awk -v t0="$T0" '$1>=t0{ if($2=="fail"){ if(!s)s=$1; e=$1 } else if(s){ g=e-s+1; if(g>m)m=g; tot+=g; s=0 } } END{ if(s){g=e-s+1; if(g>m)m=g; tot+=g} printf "longest write pause %ds, %ds without writes in total", m, tot }')
k delete pod probe --grace-period=0 --force >/dev/null 2>&1
ok "during the replacement: $P (reads were not measured)"
ok "replacement took $(( $(date +%s) - T0 ))s (helm upgrade to voter)"
# Member 7 must hold exactly what the others hold (everything, including what was written while it was gone).
names() { k run "n$1" --image=curlimages/curl:8.10.1 --restart=Never -i --rm --quiet -- \
  curl -s -H "Authorization: Bearer $TOKEN" "http://talaan-$1.talaan-headless:8080/scim/v2/Users?count=10000" \
  | grep -o '"userName":"[^"]*"' | sort; }
for i in $(seq 1 20); do N0=$(names 0); N1=$(names 1); [ -n "$N0" ] && [ "$N0" = "$N1" ] && break; sleep 3; done
[ -n "$N0" ] && [ "$N0" = "$N1" ] && echo "$N0" | has '"afterwipe"' \
  && ok "member 7 holds the same $(echo "$N0" | wc -l) users as member 2, afterwipe included" \
  || fail "member 7 differs: $(diff <(echo "$N0") <(echo "$N1") | head -5 | tr '\n' ' ')"
echo "ALL PASSED"
