#!/usr/bin/env bash
# Must change at next login (talaan-core 0.4.11 `pwdReset`, enforced) as Linux login clients see it:
# SSSD (lookups with a bind DN, and anonymous lookups) and nss-pam-ldapd (nslcd). For each: getent,
# id and a PAM login (pamtester authenticate + acct_mgmt) while the user's pwdReset is TRUE, then the
# same right after the user changed their password (no restart, no cache flush). It records what
# happens (exit codes, the PAM error, the client's log lines); it doesn't decide what is right.
#   IMAGE: a Talaan image with enforcement available (default: talaan:local, built by the workflow)
#   EXTRA_TOML: appended to talaan.toml (default: nothing; 0.6.0 enforces by default)
#   OUT: directory for the report (report.md) and the logs (default: ./must-change-out)
#   DOCKER: docker or podman (default: docker)
#   EXPECT_PPOLICY: true: a build with the Password Policy bind control; SSSD must force the change (asserted)
# Everything (network, containers) is removed at the end, pass or fail.
set -uo pipefail
IMAGE=${IMAGE:-talaan:local}
# Unset: nothing appended (Talaan 0.6.0 enforces by default: [password] enforce_must_change = true).
EXTRA_TOML=${EXTRA_TOML-}
OUT=${OUT:-./must-change-out}
DOCKER=${DOCKER:-docker}
TAG=mc$$
NET=$TAG-net
SUFFIX=dc=example,dc=org
ADMIN="cn=admin,$SUFFIX"
ADMIN_PW="mc-admin-$(head -c 9 /dev/urandom | od -An -tx1 | tr -d ' \n')"
RITA="uid=rita,ou=people,$SUFFIX"
PW_RESET=Rita-reset-pw-1
PW_OWN=Rita-own-new-pw-2
WORK=$(mktemp -d)
mkdir -p "$OUT"
cleanup() {
  for c in talaan tools sssd sssd-anon nslcd; do $DOCKER rm -f "$TAG-$c" >/dev/null 2>&1; done
  $DOCKER network rm "$NET" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; $DOCKER logs "$TAG-talaan" 2>&1 | tail -5; exit 1; }
d() { $DOCKER exec -i "$@"; }

$DOCKER network create "$NET" >/dev/null || fail "network"
cat > "$WORK/talaan.toml" <<EOF
suffix = "$SUFFIX"
# data_dir: TALAAN_DATA_DIR below, a tmpfs.
[ldap]
listen = "0.0.0.0:3389"
[http]
listen = "0.0.0.0:8080"
$EXTRA_TOML
EOF
chmod 644 "$WORK/talaan.toml"
# The data directory: a tmpfs the image's non-root user can write (Kubernetes gives it a volume).
$DOCKER run -d --name "$TAG-talaan" --network "$NET" --network-alias talaan -e TALAAN_ADMIN_PASSWORD="$ADMIN_PW" \
  --tmpfs /var/lib/talaan:rw,mode=1777 -e TALAAN_DATA_DIR=/var/lib/talaan \
  -v "$WORK/talaan.toml:/etc/talaan/talaan.toml:ro" "$IMAGE" --config /etc/talaan/talaan.toml >/dev/null \
  || fail "start $IMAGE"

# One Debian image for every client: tools, SSSD and nslcd installed once, then a container each.
$DOCKER build -q -t "$TAG-client" - >/dev/null <<'DOCKERFILE' || fail "client image"
FROM docker.io/library/debian:bookworm-slim
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      ldap-utils sssd-ldap libnss-sss libpam-sss nslcd libnss-ldapd libpam-ldapd pamtester procps >/dev/null \
    && rm -rf /var/lib/apt/lists/*
DOCKERFILE
for c in tools sssd sssd-anon nslcd; do
  $DOCKER run -d --name "$TAG-$c" --network "$NET" "$TAG-client" sleep 3600 >/dev/null || fail "start $c"
done
for _ in $(seq 1 60); do
  d "$TAG-tools" ldapwhoami -x -H ldap://talaan:3389 -D "$ADMIN" -w "$ADMIN_PW" >/dev/null 2>&1 && break
  sleep 1
done
d "$TAG-tools" ldapwhoami -x -H ldap://talaan:3389 -D "$ADMIN" -w "$ADMIN_PW" >/dev/null 2>&1 || fail "talaan not answering"

# rita, a POSIX user in a POSIX group, then an admin reset that asks for a change at next login.
d "$TAG-tools" ldapadd -x -H ldap://talaan:3389 -D "$ADMIN" -w "$ADMIN_PW" >/dev/null <<EOF || fail "seed"
dn: $RITA
objectClass: inetOrgPerson
objectClass: posixAccount
uid: rita
cn: Rita Reyes
sn: Reyes
uidNumber: 10010
gidNumber: 10010
homeDirectory: /home/rita
loginShell: /bin/bash
userPassword: Rita-initial-pw-0

dn: cn=staff,ou=groups,$SUFFIX
objectClass: groupOfNames
objectClass: posixGroup
cn: staff
gidNumber: 10010
member: $RITA
EOF
RESET=$(d "$TAG-tools" ldapmodify -x -H ldap://talaan:3389 -D "$ADMIN" -w "$ADMIN_PW" 2>&1 <<EOF; echo "exit $?"
dn: $RITA
changetype: modify
replace: userPassword
userPassword: $PW_RESET
-
replace: pwdReset
pwdReset: TRUE
EOF
)
# The server side, as a baseline: rita binds, but a search as rita is refused (53) while marked.
SERVER_BIND=$(d "$TAG-tools" ldapwhoami -x -H ldap://talaan:3389 -D "$RITA" -w "$PW_RESET" 2>&1; echo "exit $?")
SERVER_PPOLICY=$(d "$TAG-tools" ldapwhoami -x -e ppolicy -H ldap://talaan:3389 -D "$RITA" -w "$PW_RESET" 2>&1; echo "exit $?")
SERVER_SEARCH=$(d "$TAG-tools" ldapsearch -x -LLL -H ldap://talaan:3389 -D "$RITA" -w "$PW_RESET" -b "ou=people,$SUFFIX" '(uid=rita)' dn 2>&1; echo "exit $?")

# ---- SSSD: lookups as the admin (ldap_default_bind_dn), and anonymous lookups ----
sssd_conf() { # bind-dn-or-empty
  cat <<EOF
[sssd]
services = nss, pam
domains = talaan

[domain/talaan]
debug_level = 9
id_provider = ldap
auth_provider = ldap
ldap_uri = ldap://talaan:3389
ldap_search_base = $SUFFIX
ldap_user_search_base = ou=people,$SUFFIX
ldap_group_search_base = ou=groups,$SUFFIX
ldap_schema = rfc2307bis
ldap_group_object_class = groupOfNames
ldap_group_member = member
ldap_id_use_start_tls = false
# A throwaway test without TLS: SSSD refuses password auth over plain LDAP otherwise.
ldap_auth_disable_tls_never_use_in_production = true
cache_credentials = false
entry_cache_timeout = 1
$( [ -n "$1" ] && printf 'ldap_default_bind_dn = %s\nldap_default_authtok = %s\n' "$1" "$ADMIN_PW" )
EOF
}
setup_sssd() { # container bind-dn
  sssd_conf "$2" | d "$1" sh -c 'cat > /etc/sssd/sssd.conf && chmod 600 /etc/sssd/sssd.conf'
  d "$1" sh -c "sed -i 's/^passwd:.*/passwd: files sss/; s/^group:.*/group: files sss/' /etc/nsswitch.conf
    printf 'auth required pam_sss.so\naccount required pam_sss.so\npassword required pam_sss.so\n' > /etc/pam.d/talaan-test
    sssd -D --logger=files" || fail "sssd setup in $1"
}
setup_sssd "$TAG-sssd" "$ADMIN"
setup_sssd "$TAG-sssd-anon" ""

# ---- nslcd (nss-pam-ldapd): lookups as the admin ----
d "$TAG-nslcd" sh -c "printf 'uid nslcd\ngid nslcd\nuri ldap://talaan:3389\nbase $SUFFIX\nbinddn $ADMIN\nbindpw $ADMIN_PW\nnss_initgroups_ignoreusers ALLLOCAL\n' > /etc/nslcd.conf
  chmod 600 /etc/nslcd.conf
  sed -i 's/^passwd:.*/passwd: files ldap/; s/^group:.*/group: files ldap/' /etc/nsswitch.conf
  printf 'auth required pam_ldap.so\naccount required pam_ldap.so\npassword required pam_ldap.so\n' > /etc/pam.d/talaan-test
  (nslcd -d > /var/log/nslcd.log 2>&1 &)" || fail "nslcd setup"
sleep 3

# One row per client and phase: getent, id, PAM authenticate and account.
probe() { # container password
  local c=$1 pw=$2 g i a m
  g=$(d "$c" sh -c 'for t in 1 2 3 4 5; do getent passwd rita && exit 0; sleep 1; done; exit 2' 2>&1); g="exit $? ${g:+| $g}"
  i=$(d "$c" id rita 2>&1); i="exit $? | $i"
  # $? of a command substitution is its pipeline's last command: here pamtester (via exec).
  a=$(printf '%s\n' "$pw" | d "$c" pamtester -v talaan-test rita authenticate 2>&1); a="exit $? | $(tr '\n' ' ' <<<"$a")"
  m=$(d "$c" pamtester -v talaan-test rita acct_mgmt 2>&1); m="exit $? | $(tr '\n' ' ' <<<"$m")"
  printf '| %s | `%s` | `%s` | `%s` | `%s` |\n' "${c#"$TAG"-}" "$g" "$i" "$a" "$m"
  printf '%s|%s|%s|%s\n' "${c#"$TAG"-}" "$pw" "$a" "$m" >> "$WORK/probes"
}
oneshot() { # container password: one PAM handle, authenticate then acct_mgmt (as login and sshd)
  local c=$1 pw=$2 o
  o=$(printf '%s\n' "$pw" | d "$c" pamtester -v talaan-test rita authenticate acct_mgmt 2>&1); o="exit $? | $(tr '\n' ' ' <<<"$o")"
  printf '| %s | `%s` |\n' "${c#"$TAG"-}" "$o"
  printf '%s|%s|%s\n' "${c#"$TAG"-}" "$pw" "$o" >> "$WORK/oneshot"
}
client_log() { # container
  case $1 in
    *nslcd) d "$1" sh -c 'grep -iE "rita|err|53|unwilling|change your password" /var/log/nslcd.log | tail -12' ;;
    *) d "$1" sh -c 'grep -hiE "rita|unwilling|53|change your password|pam_|password|polic|control" /var/log/sssd/sssd_talaan.log /var/log/sssd/sssd_pam.log 2>/dev/null | tail -40' ;;
  esac
}

{
  echo "# Must change at next login: Linux login clients"
  echo
  echo "Image: \`$IMAGE\` ($($DOCKER inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null | cut -c1-19)). Enforcement: \`$(echo "$EXTRA_TOML" | tr '\n' ' ')\`"
  echo
  echo "Clients (Debian bookworm): $(d "$TAG-tools" sh -c "dpkg-query -W -f='\${Package} \${Version}, ' sssd-ldap sssd-common nslcd libpam-ldapd pamtester" 2>/dev/null)"
  echo
  echo "The admin reset (userPassword + \`pwdReset: TRUE\` in one ldapmodify): \`$(echo "$RESET" | tr '\n' ' ')\`"
  echo
  echo "Server baseline while \`pwdReset: TRUE\`: rita's bind: \`$(echo "$SERVER_BIND" | tr '\n' ' ')\`; a search as rita: \`$(echo "$SERVER_SEARCH" | tr '\n' ' ')\`"
  echo
  echo "Server, bind with the ppolicy request control while \`pwdReset: TRUE\`: \`$(echo "$SERVER_PPOLICY" | tr '\n' ' ')\`"
  echo
  echo "## 1. While \`pwdReset: TRUE\` (rita logs in with the password the admin set)"
  echo
  echo "| client | getent passwd rita | id rita | PAM authenticate | PAM acct_mgmt |"
  echo "|---|---|---|---|---|"
  for c in sssd sssd-anon nslcd; do probe "$TAG-$c" "$PW_RESET"; done
  echo
  echo "## 1b. One PAM handle (authenticate, then acct_mgmt, as login and sshd do) while \`pwdReset: TRUE\`"
  echo
  echo "| client | PAM authenticate + acct_mgmt |"
  echo "|---|---|"
  for c in sssd sssd-anon nslcd; do oneshot "$TAG-$c" "$PW_RESET"; done
  echo
  echo
  for c in sssd sssd-anon nslcd; do
    echo "<details><summary>$c log</summary>"; echo; echo '```'; client_log "$TAG-$c"; echo '```'; echo "</details>"; echo
  done
} > "$OUT/report.md"

# rita changes her own password (Password Modify with the current one): this clears pwdReset.
CHANGE=$(d "$TAG-tools" ldappasswd -x -H ldap://talaan:3389 -D "$RITA" -w "$PW_RESET" -a "$PW_RESET" -s "$PW_OWN" 2>&1; echo "exit $?")
{
  echo "## 2. Right after rita changed her password (no restart, no cache flush)"
  echo
  echo "The change (\`ldappasswd -a <reset> -s <new>\` as rita): \`$(echo "$CHANGE" | tr '\n' ' ')\`"
  echo
  echo "| client | getent passwd rita | id rita | PAM authenticate | PAM acct_mgmt |"
  echo "|---|---|---|---|---|"
  for c in sssd sssd-anon nslcd; do probe "$TAG-$c" "$PW_OWN"; done
  echo
  echo "One PAM handle (authenticate, then acct_mgmt):"
  echo
  echo "| client | PAM authenticate + acct_mgmt |"
  echo "|---|---|"
  for c in sssd sssd-anon nslcd; do oneshot "$TAG-$c" "$PW_OWN"; done
  echo
  echo "## Configs"
  echo
  echo '```ini'; echo "# SSSD (sssd; sssd-anon has no ldap_default_bind_dn/authtok)"; sssd_conf "$ADMIN" | sed "s/$ADMIN_PW/<admin password>/"; echo '```'
  echo '```'; echo "# /etc/nslcd.conf"; d "$TAG-nslcd" sed "s/$ADMIN_PW/<admin password>/" /etc/nslcd.conf; echo '```'
} >> "$OUT/report.md"
for c in sssd sssd-anon nslcd; do
  d "$TAG-$c" sh -c 'cat /var/log/sssd/*.log /var/log/nslcd.log 2>/dev/null' | sed "s/$ADMIN_PW/<admin password>/g" > "$OUT/$c.log"
done

# Password Policy control (talaan-ldap #11): with EXPECT_PPOLICY=true, SSSD must force the change
# while pwdReset is TRUE (one PAM handle reports it, and the log shows the reset), and log in after the change.
# Only the sssd bind-DN client is asserted (see below); nslcd and sssd-anon rows stay a report.
if [ "${EXPECT_PPOLICY:-}" = true ]; then
  verdict=0
  check() { # label, ok (0/1)
    if [ "$2" = 0 ]; then echo "- PASS: $1"; else echo "- FAIL: $1"; verdict=1; fi
  }
  {
    echo
    echo "## 3. Password Policy control: assertions (EXPECT_PPOLICY=true)"
    echo
  } >> "$OUT/report.md"
  # sssd-anon is not asserted: anonymous lookups do not see rita here, so it never binds as her.
  line=$(grep "^sssd|$PW_RESET|" "$WORK/oneshot" 2>/dev/null)
  case "$line" in "sssd|$PW_RESET|exit 0 |"*) hit=1 ;; *"no longer valid; new one required"*) hit=0 ;; *) hit=1 ;; esac
  check "sssd, pwdReset TRUE, one PAM handle: authenticate or acct_mgmt reports PAM_NEW_AUTHTOK_REQD (\"Authentication token is no longer valid; new one required\")" "$hit" >> "$OUT/report.md"
  d "$TAG-sssd" sh -c 'grep -q "Password was reset. User must set a new password." /var/log/sssd/sssd_talaan.log' >/dev/null 2>&1
  check "sssd, pwdReset TRUE: SSSD log \"Password was reset. User must set a new password.\"" "$?" >> "$OUT/report.md"
  line=$(grep "^sssd|$PW_OWN|" "$WORK/oneshot" 2>/dev/null)
  case "$line" in "sssd|$PW_OWN|exit 0 |"*) ok=0 ;; *) ok=1 ;; esac
  check "sssd, after the change, one PAM handle: authenticate and acct_mgmt exit 0" "$ok" >> "$OUT/report.md"
  echo >> "$OUT/report.md"
  echo "Verdict: $([ $verdict = 0 ] && echo PASS || echo FAIL)" >> "$OUT/report.md"
  cat "$OUT/report.md" | tail -20
  exit $verdict
fi
cat "$OUT/report.md"
