#!/usr/bin/env bash
# Throwaway integration test: Talaan (published Helm chart) + Nextcloud's LDAP user backend.
# Everything lives in namespace $NS and is deleted at the end, pass or fail.
# Run where kubectl and helm reach the cluster. CHART_VERSION picks the chart (default: latest);
# STORAGE_CLASS the volume class. Never point it at a namespace that holds anything real.
set -uo pipefail
NS=${NS:-talaan-nextcloud-test}
STORAGE_CLASS=${STORAGE_CLASS:-ceph-rbd-infra-k8s}
INNER=$(mktemp)
SUFFIX="dc=example,dc=org"
ADMIN_PW="nc-test-admin-$(date +%s)"
TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
NC_PW="Nc-admin-$(date +%s)"
cleanup() {
  echo "--- nextcloud log (LDAP related):"; kubectl -n "$NS" exec deploy/nextcloud -- sh -c 'grep -i ldap /var/www/html/data/nextcloud.log 2>/dev/null | tail -6; true' 2>/dev/null | cut -c1-300
  rm -f "$INNER"
  kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1
  echo "cleanup: namespace $NS deleted"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
# grep -q exits on the first match; under pipefail the writer's SIGPIPE then fails the pipeline.
has() { grep "$@" >/dev/null; }

kubectl wait --for=delete "namespace/$NS" --timeout=300s >/dev/null 2>&1
kubectl create namespace "$NS" >/dev/null
kubectl -n "$NS" create secret generic talaan --from-literal=admin-password="$ADMIN_PW" --from-literal=api-token="$TOKEN" >/dev/null
helm install talaan "${CHART:-oci://ghcr.io/talaan-dev/charts/talaan}" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" \
  --set suffix="${SUFFIX//,/\\,}" --set persistence.storageClass="$STORAGE_CLASS" >/dev/null || fail "helm install"
kubectl -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: { name: nextcloud }
spec:
  replicas: 1
  selector: { matchLabels: { app: nextcloud } }
  template:
    metadata: { labels: { app: nextcloud } }
    spec:
      containers:
        - name: nextcloud
          image: nextcloud:30-apache
          env:
            - { name: SQLITE_DATABASE, value: nextcloud }
            - { name: NEXTCLOUD_ADMIN_USER, value: admin }
            - { name: NEXTCLOUD_ADMIN_PASSWORD, value: "$NC_PW" }
            - { name: NEXTCLOUD_TRUSTED_DOMAINS, value: "nextcloud nextcloud.$NS.svc localhost" }
          ports: [{ containerPort: 80 }]
          volumeMounts: [{ name: html, mountPath: /var/www/html }]
          resources: { requests: { memory: 256Mi }, limits: { memory: 1Gi } }
      volumes: [{ name: html, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: nextcloud }
spec:
  selector: { app: nextcloud }
  ports: [{ port: 80, targetPort: 80 }]
EOF
kubectl -n "$NS" rollout status statefulset/talaan --timeout=180s >/dev/null || fail "talaan did not start"
kubectl -n "$NS" rollout status deploy/nextcloud --timeout=300s >/dev/null || fail "nextcloud did not start"
occ() { kubectl -n "$NS" exec deploy/nextcloud -- runuser -u www-data -- php occ "$@"; }
for i in $(seq 1 90); do occ status --output=json 2>/dev/null | has '"installed":true' && break; sleep 3; done
occ status --output=json | has '"installed":true' || fail "nextcloud did not finish installing"
ok "talaan $(kubectl -n "$NS" get pod talaan-0 -o jsonpath='{.spec.containers[0].image}') and nextcloud installed"

# The LDAP app, configured with occ as an admin would.
occ app:enable user_ldap >/dev/null || fail "enable user_ldap"
C=$(occ ldap:create-empty-config -p) || fail "create LDAP config"
set_ldap() { occ ldap:set-config "$C" "$1" "$2" >/dev/null || fail "ldap:set-config $1"; }
set_ldap ldapHost "talaan.$NS.svc"
set_ldap ldapPort 389
set_ldap ldapAgentName "cn=admin,$SUFFIX"
set_ldap ldapAgentPassword "$ADMIN_PW"
set_ldap ldapBase "$SUFFIX"
set_ldap ldapBaseUsers "ou=people,$SUFFIX"
set_ldap ldapBaseGroups "ou=groups,$SUFFIX"
set_ldap ldapUserFilter "(objectClass=inetOrgPerson)"
set_ldap ldapLoginFilter "(&(objectClass=inetOrgPerson)(uid=%uid))"
set_ldap ldapGroupFilter "(objectClass=groupOfNames)"
set_ldap ldapGroupMemberAssocAttr member
set_ldap ldapUserDisplayName cn
set_ldap ldapEmailAttribute mail
set_ldap ldapExpertUsernameAttr uid
set_ldap ldapExpertUUIDUserAttr entryUUID
set_ldap ldapExpertUUIDGroupAttr entryUUID
set_ldap turnOnPasswordChange 0
set_ldap ldapConfigurationActive 1
T=$(occ ldap:test-config "$C") ; echo "  $T"
echo "$T" | has -i "valid" && ok "occ ldap:test-config: $T" || fail "test-config: $T"

cat > "$INNER" <<'INNER'
T=http://talaan:8080; N=http://nextcloud
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
scim() { curl -sf -H "Authorization: Bearer $TOKEN" -H 'content-type: application/scim+json' "$@"; }
JUAN=$(scim -d '{"userName":"juan","name":{"givenName":"Juan","familyName":"Dela Cruz"},"emails":[{"value":"juan@example.org"}],"password":"Juan-pass-123"}' $T/scim/v2/Users | jq -r .id) || fail "seed juan"
MARIA=$(scim -d '{"userName":"maria","name":{"givenName":"Maria","familyName":"Clara"},"emails":[{"value":"maria@example.org"}],"password":"Maria-pass-123"}' $T/scim/v2/Users | jq -r .id) || fail "seed maria"
scim -d "{\"displayName\":\"engineers\",\"members\":[{\"value\":\"$JUAN\"}]}" $T/scim/v2/Groups >/dev/null || fail "seed group"
ok "seeded juan (engineers) and maria over SCIM"
ocs() { curl -s -H 'OCS-APIRequest: true' -H 'Accept: application/json' "$@"; }
U=$(ocs -u juan:Juan-pass-123 "$N/ocs/v2.php/cloud/user")
[ "$(echo "$U" | jq -r .ocs.data.id)" = juan ] && ok "login as juan; Nextcloud user name is the uid" || fail "login juan: $(echo "$U" | head -c 300)"
[ "$(echo "$U" | jq -r .ocs.data.email)" = juan@example.org ] && ok "mail mapped" || fail "email: $(echo "$U" | jq -c .ocs.data.email)"
[ "$(echo "$U" | jq -r '.ocs.data["display-name"]')" = "Juan Dela Cruz" ] && ok "display name from cn" || echo "NOTE: display name '$(echo "$U" | jq -r '.ocs.data["display-name"]')'"
[ "$(ocs -o /dev/null -w '%{http_code}' -u juan:wrong-password "$N/ocs/v2.php/cloud/user")" = 401 ] && ok "wrong password refused" || fail "wrong password accepted"
GR=$(ocs -u "admin:$NC_PW" "$N/ocs/v2.php/cloud/users/juan/groups" | jq -r '.ocs.data.groups[]?')
echo "$GR" | grep -qx engineers && ok "juan is in group 'engineers' from Talaan" || fail "groups: $GR"
# Nextcloud's LDAP search matches the start of names (medial search is off by default).
L=$(ocs -u "admin:$NC_PW" "$N/ocs/v2.php/cloud/users?search=Mar" | jq -r '.ocs.data.users[]?' | tr '\n' ' ')
echo "$L" | grep -q maria && ok "admin search finds maria in Talaan before her first login: $L" || fail "user search: $L"
# Disabled in Talaan: Nextcloud's login (a bind as the user) fails.
scim -X PATCH -d '{"schemas":["urn:ietf:params:scim:api:messages:2.0:PatchOp"],"Operations":[{"op":"replace","path":"active","value":false}]}' "$T/scim/v2/Users/$MARIA" >/dev/null || fail "deactivate maria"
[ "$(ocs -o /dev/null -w '%{http_code}' -u maria:Maria-pass-123 "$N/ocs/v2.php/cloud/user")" = 401 ] && ok "maria deactivated in Talaan can't log in to Nextcloud" || fail "maria still logs in"
echo "ALL PASSED"
INNER
kubectl -n "$NS" run tester --image=nicolaka/netshoot:v0.13 --restart=Never -i --rm --quiet \
  --env="TOKEN=$TOKEN" --env="NC_PW=$NC_PW" --env="SUFFIX=$SUFFIX" \
  --command -- bash -s < "$INNER"
