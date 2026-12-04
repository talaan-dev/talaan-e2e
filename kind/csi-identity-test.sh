#!/usr/bin/env bash
# 0.7.0 (c) per-member certificates: what cert-manager's csi-driver and approver-policy really do. The design note's
# spike left three gaps that only a cluster answers. Each is checked here and reported:
#   1. Which identity creates the csi-driver's CertificateRequests in its default mode (no --use-token-request)?
#      The design binds the member policy to that identity only.
#   2. Can a pod that isn't a member get a member's certificate by writing a literal SAN (a ${POD_NAME} "override")?
#      The design states the boundary "pod create in the namespace = member issuance"; this measures it. A SAN outside
#      the policy's pattern must be denied.
#   3. Renewal: the certificate on disk is replaced before expiry; how the files are swapped, and that the
#      certificate and key on disk match after the swap.
# Needs a kind cluster (current kubectl context), helm, openssl, jq. CM_VERSION, CSI_VERSION, AP_VERSION pin the
# charts; the workflow sets them.
set -uo pipefail
CM_VERSION=${CM_VERSION:?} CSI_VERSION=${CSI_VERSION:?} AP_VERSION=${AP_VERSION:?}
OUT=${OUT:-./csi-identity-out}
NS=talaan CID=00000000-0000-4000-8000-00000000c51d
WORK=$(mktemp -d)
mkdir -p "$OUT"
: > "$OUT/report.md"
fails=0
ok() { echo "PASS $*" | tee -a "$OUT/report.md"; }
bad() { echo "FAIL $*" | tee -a "$OUT/report.md"; fails=$((fails + 1)); }
note() { echo "NOTE $*" | tee -a "$OUT/report.md"; }
trap 'rm -rf "$WORK"' EXIT

# --- cert-manager without its own approver, approver-policy, csi-driver --------------------------------------------
helm repo add jetstack https://charts.jetstack.io >/dev/null && helm repo update >/dev/null
helm install cert-manager jetstack/cert-manager -n cert-manager --create-namespace --version "$CM_VERSION" \
  --set crds.enabled=true --set disableAutoApproval=true --wait >/dev/null || { bad "cert-manager install"; exit 1; }
helm install approver-policy jetstack/cert-manager-approver-policy -n cert-manager --version "$AP_VERSION" \
  --wait >/dev/null || { bad "approver-policy install"; exit 1; }
helm install csi-driver jetstack/cert-manager-csi-driver -n cert-manager --version "$CSI_VERSION" \
  --wait >/dev/null || { bad "csi-driver install"; exit 1; }
CSI_SA=$(kubectl -n cert-manager get daemonset -l app.kubernetes.io/name=cert-manager-csi-driver \
  -o jsonpath='{.items[0].spec.template.spec.serviceAccountName}')
echo "csi-driver ServiceAccount: cert-manager/$CSI_SA" | tee -a "$OUT/report.md"

# --- the member CA (made here: with auto-approval off, a cert-manager-made CA would need its own policy) ------------
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=talaan-raft-member-ca" \
  -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
  -keyout "$WORK/ca.key" -out "$WORK/ca.crt" 2>/dev/null
kubectl create namespace "$NS" >/dev/null
kubectl -n "$NS" create secret tls member-ca --cert="$WORK/ca.crt" --key="$WORK/ca.key" >/dev/null
kubectl apply -f - >/dev/null <<EOF
apiVersion: cert-manager.io/v1
kind: Issuer
metadata: { name: talaan-member, namespace: $NS }
spec: { ca: { secretName: member-ca } }
---
apiVersion: policy.cert-manager.io/v1alpha1
kind: CertificateRequestPolicy
metadata: { name: talaan-member }
spec:
  allowed:
    uris: { values: ["urn:talaan:$CID:member-pod:talaan-*"] }
    dnsNames: { values: ["*.talaan-headless.$NS.svc"] }
    usages: ["digital signature", "key encipherment", "server auth", "client auth"]
  constraints: { maxDuration: 168h }
  selector:
    issuerRef: { name: talaan-member, kind: Issuer, group: cert-manager.io }
    namespace: { matchNames: ["$NS"] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: talaan-member-policy }
rules:
  - apiGroups: ["policy.cert-manager.io"]
    resources: ["certificaterequestpolicies"]
    verbs: ["use"]
    resourceNames: ["talaan-member"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: talaan-member-policy }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: talaan-member-policy }
subjects:
  - { kind: ServiceAccount, name: $CSI_SA, namespace: cert-manager }
EOF
kubectl wait -n "$NS" --for=condition=Ready issuer/talaan-member --timeout=60s >/dev/null || bad "issuer not ready"

# A pod that mounts a certificate; $1 name, $2 the URI SAN, $3 the DNS SAN (single-quoted: the driver expands them).
csi_pod() {
  cat <<EOF
apiVersion: v1
kind: Pod
metadata: { name: $1, namespace: $NS }
spec:
  automountServiceAccountToken: false
  containers:
    - name: c
      image: busybox:1.37
      command: ["sleep", "3600"]
      volumeMounts: [{ name: tls, mountPath: /tls, readOnly: true }]
  volumes:
    - name: tls
      csi:
        driver: csi.cert-manager.io
        readOnly: true
        volumeAttributes:
          csi.cert-manager.io/issuer-name: talaan-member
          csi.cert-manager.io/issuer-kind: Issuer
          csi.cert-manager.io/uri-sans: '$2'
          csi.cert-manager.io/dns-names: '$3'
          csi.cert-manager.io/key-usages: "digital signature,key encipherment,server auth,client auth"
          csi.cert-manager.io/duration: 1h
          csi.cert-manager.io/renew-before: 59m15s
EOF
}

# --- the members: one StatefulSet, the SANs templated from the pod name ---------------------------------------------
kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Service
metadata: { name: talaan-headless, namespace: $NS }
spec: { clusterIP: None, selector: { app: talaan }, ports: [{ port: 7946 }] }
---
apiVersion: apps/v1
kind: StatefulSet
metadata: { name: talaan, namespace: $NS }
spec:
  serviceName: talaan-headless
  replicas: 2
  selector: { matchLabels: { app: talaan } }
  template:
    metadata: { labels: { app: talaan } }
$(csi_pod x 'urn:talaan:'"$CID"':member-pod:${POD_NAME}' '${POD_NAME}.talaan-headless.'"$NS"'.svc' |
  sed -n '/^spec:/,$p' | sed 's/^/    /')
EOF
if kubectl -n "$NS" rollout status statefulset/talaan --timeout=180s >/dev/null; then
  ok "both members got a certificate through the policy"
else
  bad "members not ready"
  kubectl -n "$NS" describe pods > "$OUT/pods.txt" 2>&1
fi

# Each CertificateRequest: who asked, the outcome, the SANs it asked for.
requests() {
  kubectl -n "$NS" get certificaterequests -o json | jq -r '.items[] | [
      .metadata.name, .spec.username,
      ((.status.conditions // []) | map(select(.type == "Approved" or .type == "Denied") | .type) | join(",")),
      .spec.request ] | @tsv' |
    while IFS=$'\t' read -r name user outcome req; do
      sans=$(echo "$req" | base64 -d | openssl req -noout -text 2>/dev/null |
        grep -A1 'Subject Alternative Name' | tail -1 | tr -d ' ')
      printf '%s\t%s\t%s\t%s\n' "$name" "$user" "${outcome:-pending}" "$sans"
    done
}
requests > "$OUT/requests.tsv"

# --- gap 1: the requester -------------------------------------------------------------------------------------------
want="system:serviceaccount:cert-manager:$CSI_SA"
members=$(grep -c 'member-pod:talaan-' "$OUT/requests.tsv")
by_driver=$(awk -F'\t' -v u="$want" '$4 ~ /member-pod:talaan-/ && $2 == u' "$OUT/requests.tsv" | wc -l)
if [ "$members" -ge 2 ] && [ "$by_driver" = "$members" ]; then
  ok "gap 1: every member request is made by the csi-driver ($want), not the pod's ServiceAccount"
else
  bad "gap 1: requesters were: $(cut -f2 "$OUT/requests.tsv" | sort -u | tr '\n' ' ')"
fi

# --- gap 2: a non-member pod asking for a member's identity, and one outside the pattern --------------------------
csi_pod evil "urn:talaan:$CID:member-pod:talaan-0" "talaan-0.talaan-headless.$NS.svc" | kubectl apply -f - >/dev/null
csi_pod outsider "urn:talaan:$CID:member-pod:other-0" "other-0.talaan-headless.$NS.svc" | kubectl apply -f - >/dev/null
sleep 45
requests > "$OUT/requests.tsv"
evil=$(kubectl -n "$NS" get pod evil -o jsonpath='{.status.phase}')
outsider_outcome=$(awk -F'\t' '$4 ~ /member-pod:other-0/ {print $3}' "$OUT/requests.tsv" | sort -u | tr '\n' ' ')
case "$outsider_outcome" in
  *Denied*) ok "gap 2: a SAN outside the policy pattern (member-pod:other-0) is denied" ;;
  *) bad "gap 2: member-pod:other-0 was not denied (outcome: ${outsider_outcome:-none})" ;;
esac
if [ "$evil" = Running ]; then
  note "gap 2: a pod named 'evil' writing the literal SAN member-pod:talaan-0 GOT talaan-0's certificate:" \
    "the approver can't see the pod name, so pod create in the namespace = member issuance (as the design states)"
else
  note "gap 2: the pod 'evil' with a literal talaan-0 SAN did NOT get a certificate (phase $evil):" \
    "stricter than the design assumes; see requests.tsv"
fi

# --- gap 3: renewal and the file swap -------------------------------------------------------------------------------
serial() { kubectl -n "$NS" exec talaan-0 -- cat /tls/tls.crt | openssl x509 -noout -serial; }
first=$(serial)
kubectl -n "$NS" exec talaan-0 -- ls -la /tls > "$OUT/tls-before.txt" 2>&1
renewed=
for _ in $(seq 1 30); do
  sleep 5
  now=$(serial)
  [ -n "$now" ] && [ "$now" != "$first" ] && renewed=$now && break
done
kubectl -n "$NS" exec talaan-0 -- ls -la /tls > "$OUT/tls-after.txt" 2>&1
if [ -n "$renewed" ]; then
  ok "gap 3: the certificate on disk was renewed before expiry ($first -> $renewed)"
else
  bad "gap 3: no renewal seen within 150 s ($first)"
fi
crt_pub=$(kubectl -n "$NS" exec talaan-0 -- cat /tls/tls.crt | openssl x509 -noout -pubkey | sha256sum)
key_pub=$(kubectl -n "$NS" exec talaan-0 -- cat /tls/tls.key | openssl pkey -pubout 2>/dev/null | sha256sum)
[ "$crt_pub" = "$key_pub" ] && ok "gap 3: tls.crt and tls.key match after the renewal" ||
  bad "gap 3: tls.crt and tls.key don't match after the renewal"
note "gap 3: the mount before and after renewal (how files are swapped):"
sed 's/^/    /' "$OUT/tls-before.txt" "$OUT/tls-after.txt" | tee -a "$OUT/report.md"

kubectl -n "$NS" get certificaterequests -o wide > "$OUT/certificaterequests.txt" 2>&1
echo "--- $fails failure(s)" | tee -a "$OUT/report.md"
exit $((fails > 0))
