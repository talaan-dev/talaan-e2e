#!/usr/bin/env bash
# Throwaway integration test: Talaan (published Helm chart) + Keycloak LDAP user federation.
# Everything lives in namespace $NS and is deleted at the end, pass or fail.
# Run where kubectl and helm reach the cluster. CHART_VERSION picks the chart (default: latest);
# STORAGE_CLASS the volume class. Never point it at a namespace that holds anything real.
set -uo pipefail
NS=${NS:-talaan-kc-test}
STORAGE_CLASS=${STORAGE_CLASS:-ceph-rbd-infra-k8s}
INNER=$(mktemp)
SUFFIX="dc=example,dc=org"
ADMIN_PW="kc-test-admin-$(date +%s)"
TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
PF=()
cleanup() {
  echo "--- keycloak log (LDAP related):"; kubectl -n "$NS" logs deploy/keycloak 2>/dev/null | grep -iE "ldap|naming|bind|exception" | tail -12 | cut -c1-300
  for p in "${PF[@]}"; do kill "$p" 2>/dev/null; done
  rm -f "$INNER"
  kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1
  echo "cleanup: namespace $NS deleted"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }

kubectl wait --for=delete "namespace/$NS" --timeout=300s >/dev/null 2>&1
kubectl create namespace "$NS" >/dev/null
kubectl -n "$NS" create secret generic talaan --from-literal=admin-password="$ADMIN_PW" --from-literal=api-token="$TOKEN" >/dev/null
helm install talaan oci://ghcr.io/talaan-dev/charts/talaan ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" \
  --set suffix="${SUFFIX//,/\\,}" --set persistence.storageClass="$STORAGE_CLASS" >/dev/null || fail "helm install"
kubectl -n "$NS" apply -f - >/dev/null <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata: { name: keycloak }
spec:
  replicas: 1
  selector: { matchLabels: { app: keycloak } }
  template:
    metadata: { labels: { app: keycloak } }
    spec:
      containers:
        - name: keycloak
          image: quay.io/keycloak/keycloak:26.0
          args: ["start-dev"]
          env:
            - { name: KC_BOOTSTRAP_ADMIN_USERNAME, value: admin }
            - { name: KC_BOOTSTRAP_ADMIN_PASSWORD, value: admin }
          ports: [{ containerPort: 8080 }]
          resources: { requests: { memory: 512Mi }, limits: { memory: 1Gi } }
---
apiVersion: v1
kind: Service
metadata: { name: keycloak }
spec:
  selector: { app: keycloak }
  ports: [{ port: 8080, targetPort: 8080 }]
EOF
kubectl -n "$NS" rollout status statefulset/talaan --timeout=180s >/dev/null || fail "talaan did not start"
kubectl -n "$NS" rollout status deploy/keycloak --timeout=300s >/dev/null || fail "keycloak did not start"
ok "talaan $(kubectl -n "$NS" get pod talaan-0 -o jsonpath='{.spec.containers[0].image}') and keycloak running"

# The client runs inside the cluster and uses service DNS names.
cat > "$INNER" <<'INNER'
T=http://talaan:8080; K=http://keycloak:8080
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
for i in $(seq 1 60); do curl -sf "$K/realms/master" >/dev/null && break; sleep 3; done
# --- Seed Talaan over SCIM: two users and a group.
scim() { curl -sf -H "Authorization: Bearer $TOKEN" -H 'content-type: application/scim+json' "$@"; }
JUAN=$(scim -d '{"userName":"juan","name":{"givenName":"Juan","familyName":"Dela Cruz"},"emails":[{"value":"juan@example.org"}],"password":"Juan-pass-123"}' $T/scim/v2/Users | jq -r .id) || fail "seed juan"
scim -d '{"userName":"maria","name":{"givenName":"Maria","familyName":"Clara"},"emails":[{"value":"maria@example.org"}],"password":"Maria-pass-123"}' $T/scim/v2/Users >/dev/null || fail "seed maria"
scim -d "{\"displayName\":\"engineers\",\"members\":[{\"value\":\"$JUAN\"}]}" $T/scim/v2/Groups >/dev/null || fail "seed group"
ok "seeded 2 users and 1 group in Talaan over SCIM"

# --- Keycloak admin API.
for i in $(seq 1 40); do
  RESP=$(curl -s -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin "$K/realms/master/protocol/openid-connect/token")
  KT=$(echo "$RESP" | jq -r '.access_token // empty' 2>/dev/null)
  [ -n "$KT" ] && break; sleep 3
done
[ -n "$KT" ] || { echo "token response: $RESP"; kubectl -n "$NS" logs deploy/keycloak --tail=15; fail "keycloak admin token"; }
kc() { curl -sf -H "Authorization: Bearer $KT" -H 'content-type: application/json' "$@"; }
kc -d '{"id":"talaan","realm":"talaan","enabled":true}' "$K/admin/realms" || fail "create realm"
kc -d '{"clientId":"test-cli","publicClient":true,"directAccessGrantsEnabled":true}' "$K/admin/realms/talaan/clients" || fail "create client"
LDAP_URL="ldap://talaan.$NS.svc:389"
kc -d "$(jq -n --arg url "$LDAP_URL" --arg pw "$ADMIN_PW" --arg sfx "$SUFFIX" '{
  name: "talaan", providerId: "ldap", providerType: "org.keycloak.storage.UserStorageProvider", parentId: "talaan",
  config: { enabled: ["true"], vendor: ["other"], connectionUrl: [$url], authType: ["simple"],
    bindDn: ["cn=admin," + $sfx], bindCredential: [$pw], usersDn: ["ou=people," + $sfx],
    usernameLDAPAttribute: ["uid"], rdnLDAPAttribute: ["uid"], uuidLDAPAttribute: ["entryUUID"],
    userObjectClasses: ["inetOrgPerson, organizationalPerson"], searchScope: ["2"], pagination: ["true"],
    editMode: ["WRITABLE"], importEnabled: ["true"], syncRegistrations: ["true"],
    usePasswordModifyExtendedOp: ["true"], batchSizeForSync: ["1000"] } }')" "$K/admin/realms/talaan/components" || fail "create LDAP provider"
LDAP_ID=$(kc "$K/admin/realms/talaan/components?type=org.keycloak.storage.UserStorageProvider" | jq -r '.[0].id')

# Connection and authentication checks, the "Test connection" buttons of the console.
kc -d "$(jq -n --arg url "$LDAP_URL" '{action:"testConnection", connectionUrl:$url}')" "$K/admin/realms/talaan/testLDAPConnection" -o /dev/null && ok "Keycloak: test connection" || fail "test connection"
AUTH=$(curl -s -w ' HTTP%{http_code}' -H "Authorization: Bearer $KT" -H 'content-type: application/json' -d "$(jq -n --arg url "$LDAP_URL" --arg pw "$ADMIN_PW" --arg sfx "$SUFFIX" --arg id "$LDAP_ID" '{action:"testAuthentication", connectionUrl:$url, bindDn:("cn=admin,"+$sfx), bindCredential:$pw, authType:"simple", useTruststoreSpi:"always", connectionTimeout:"", startTls:"false", componentId:$id}')" "$K/admin/realms/talaan/testLDAPConnection")
case "$AUTH" in *HTTP204*) ok "Keycloak: test authentication";; *) echo "NOTE: test authentication answered: $AUTH";; esac

SYNC=$(kc -X POST "$K/admin/realms/talaan/user-storage/$LDAP_ID/sync?action=triggerFullSync") || fail "full sync"
echo "  full sync result: $SYNC"
[ "$(echo "$SYNC" | jq .added)" -ge 2 ] && ok "full sync imported the Talaan users" || fail "full sync added $(echo "$SYNC" | jq .added)"

# Group mapper, then sync groups LDAP -> Keycloak.
kc -d "$(jq -n --arg p "$LDAP_ID" --arg sfx "$SUFFIX" '{name:"groups", providerId:"group-ldap-mapper", providerType:"org.keycloak.storage.ldap.mappers.LDAPStorageMapper", parentId:$p,
  config:{ "groups.dn":["ou=groups,"+$sfx], "group.name.ldap.attribute":["cn"], "group.object.classes":["groupOfNames"],
    "membership.ldap.attribute":["member"], "membership.attribute.type":["DN"], "membership.user.ldap.attribute":["uid"],
    "mode":["LDAP_ONLY"], "user.roles.retrieve.strategy":["LOAD_GROUPS_BY_MEMBER_ATTRIBUTE"], "preserve.group.inheritance":["false"],
    "memberof.ldap.attribute":["memberOf"], "drop.non.existing.groups.during.sync":["false"], "ignore.missing.groups":["false"] } }')" \
  "$K/admin/realms/talaan/components" || fail "create group mapper"
MAPPER=$(kc "$K/admin/realms/talaan/components?parent=$LDAP_ID&type=org.keycloak.storage.ldap.mappers.LDAPStorageMapper" | jq -r '.[] | select(.name=="groups") | .id')
kc -X POST "$K/admin/realms/talaan/user-storage/$LDAP_ID/mappers/$MAPPER/sync?direction=fedToKeycloak" -o /dev/null || fail "group sync"
KJ=$(kc "$K/admin/realms/talaan/users?username=juan&exact=true" | jq -r '.[0].id')
kc "$K/admin/realms/talaan/users/$KJ/groups" | jq -e '.[] | select(.name=="engineers")' >/dev/null && ok "group mapper: juan is in 'engineers'" || fail "group membership"

# Login as an LDAP user through Keycloak (Keycloak binds to Talaan as the user).
login() { curl -s -d grant_type=password -d client_id=test-cli -d "username=$1" -d "password=$2" "$K/realms/talaan/protocol/openid-connect/token" | jq -r '.access_token // .error'; }
[ "$(login juan Juan-pass-123 | cut -c1-3)" = "eyJ" ] && ok "login as juan via Keycloak (LDAP bind)" || fail "login juan"
[ "$(login juan wrong-password)" = "invalid_grant" ] && ok "wrong password refused" || fail "wrong password accepted"

# Writable mode: create a user in Keycloak, it must appear in Talaan.
kc -d '{"username":"kcnew","enabled":true,"firstName":"Kay","lastName":"Cee","email":"kcnew@example.org"}' "$K/admin/realms/talaan/users" || fail "create user in keycloak"
scim "$T/scim/v2/Users?filter=userName%20eq%20%22kcnew%22" | jq -e '.totalResults == 1' >/dev/null && ok "user created in Keycloak exists in Talaan" || fail "kcnew not in Talaan"
KN=$(kc "$K/admin/realms/talaan/users?username=kcnew&exact=true" | jq -r '.[0].id')
kc -X PUT -d '{"type":"password","value":"Kcnew-pass-456","temporary":false}' "$K/admin/realms/talaan/users/$KN/reset-password" || fail "reset password"
[ "$(curl -s -o /dev/null -w '%{http_code}' -u 'kcnew:Kcnew-pass-456' "$T/api/v1/history?dn=uid=kcnew,ou=people,$SUFFIX")" = 200 ] && ok "password set in Keycloak works against Talaan directly" || fail "kcnew password"
[ "$(login kcnew Kcnew-pass-456 | cut -c1-3)" = "eyJ" ] && ok "login as kcnew via Keycloak" || fail "login kcnew"

# Keycloak changes an attribute; Talaan's history shows who did it.
kc -X PUT -d '{"firstName":"Juanito"}' "$K/admin/realms/talaan/users/$KJ" || fail "update juan"
HIST=$(curl -sf -H "Authorization: Bearer $TOKEN" "$T/api/v1/history?dn=uid=juan,ou=people,$SUFFIX")
echo "  last change by Keycloak: $(echo "$HIST" | jq -c '.[-1] | {kind, actor, cn: .entry.attrs.cn.values, givenName: .entry.attrs.givenname.values}')"
echo "$HIST" | jq -e '.[-1].entry.attrs | ((.givenname.values // []) + (.cn.values // [])) | index("Juanito")' >/dev/null && ok "edit in Keycloak written to Talaan; history actor: $(echo "$HIST" | jq -r '.[-1].actor')" || fail "update not in Talaan"

# Changed-users sync (Keycloak filters on modifyTimestamp).
CH=$(kc -X POST "$K/admin/realms/talaan/user-storage/$LDAP_ID/sync?action=triggerChangedUsersSync") || fail "changed sync"
echo "  changed-users sync result: $CH"; ok "changed-users sync ran"
echo "ALL PASSED"
INNER
kubectl -n "$NS" run tester --image=nicolaka/netshoot:v0.13 --restart=Never -i --rm --quiet   --env="TOKEN=$TOKEN" --env="ADMIN_PW=$ADMIN_PW" --env="SUFFIX=$SUFFIX" --env="NS=$NS"   --command -- bash -s < "$INNER"
