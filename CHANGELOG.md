# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added
- `real-gateways` and `oid-cleanup` take a released image (`image`, `new_image` dispatch inputs, e.g.
  `ghcr.io/talaan-dev/talaan:0.6.1@sha256:…`) instead of building, to verify exactly what was released.
- `hosts/raft-variants-compare.sh` and the `raft-variants` workflow: talaan main built with several talaan-raft
  revisions (dispatch inputs; defaults: the 0.6.1 study), compared on one runner, interleaved over rounds
  (throughput, member agreement, timeout lines). A pull request runs one round.
- `hosts/raft-slow-follower-test.sh`: a follower delayed with netem (default 150 ms) and then black-holed must not
  move the leader or the term, every write must land on every member, and the leader's retries against it are
  reported per second. Used for the 0.6.1 append-timeout study: no change in 0.6.1, a 400 ms append timeout is
  planned for 0.7.0.
- `hosts/raft-throughput-test.sh` and the `raft-throughput` workflow: Raft write throughput on the runner's local
  disk (three members in containers, LDAP writes sequential through a follower and the leader, and in parallel),
  whether the members agree, and their timeout log lines. On GitHub's runners it varies between runs: 82-214
  writes/s so far, and under load the leader may log Raft append timeouts (the members still agree).
- `hosts/real-gateways-test.sh` and the `real-gateways` workflow: Talaan's forward auth behind real Traefik
  (`forwardAuth`), nginx (`auth_request`) and Envoy (`ext_authz`, HTTP), built from talaan main: no credentials,
  a good login (the app sees `X-Talaan-User`), a wrong password, a user outside the group (policy by DN), and must
  change at next login (403 with `X-Talaan-Reason`, or a 303 with `[gateway] change_password_url` or nginx's
  documented mapping). Envoy checks login only, as documented, and passes `X-Talaan-Group-Dns` to the app.
  The gateway images (Traefik v3.3.6, nginx 1.27.5, Envoy v1.33.2, traefik/whoami v1.10.3) are pinned by digest.
- `hosts/oid-cleanup-test.sh` and the `oid-cleanup` workflow: the 0.6.0 upgrade notes' cleanup of values written
  under the protected attributes' numeric OIDs (security review LOW-5, rated MEDIUM). Plant, find and delete with
  ldap-utils on v0.5.3, then the same data under main built with talaan-core's fix: `2.5.4.35` is hidden, the
  admin's delete works, and writing by OID is refused.
- `hosts/nginx-auth-request-test.sh` and the `nginx-auth-request` workflow: the documented nginx example for
  talaan-gateway's must-change answer (only a 403 with `X-Talaan-Reason: password-change-required` becomes a 303;
  a 403 for a missing group stays a 403), against real nginx and a stub auth endpoint.
- `hosts/must-change-clients.sh` and the `must-change-clients` workflow (run by hand, or on a PR touching them):
  what SSSD and nss-pam-ldapd (nslcd) do with a user whose password must change at the next login (Talaan 0.6.0).
  The report goes to the job summary and an artifact. Measured: SSSD logins still succeed; nslcd logins fail
  until the password is changed; both work after the change.
- `cluster/raft-test.sh`: a 3-member Raft cluster from the chart: follower writes, a hard kill of the leader during
  writes (no acknowledged write lost), a wiped founder refusing on every restart (regression test for talaan#10),
  its replacement under a new id with the write pause measured and its data equal to the others'; `PARTITION=1`
  first cuts the wiped founder off from its peers (regression test for talaan#12; Talaan >= 0.4.3).
- `cluster/migrate-openldap-test.sh`: OpenLDAP with `{SSHA}`, `{CRYPT}$6$` and `{MD5}` users -> talaan-migrate ->
  Talaan: dry-run report, write, idempotent re-run, logins, `{MD5}` refused, Argon2id upgrade, group members.
- Every `cluster/` test takes `CHART` (a chart reference or a packaged `.tgz`, e.g. an unreleased chart).
- `cluster/upgrade-05-test.sh`: a 0.4 Raft cluster upgraded to 0.5 and moved to Raft on its own TLS port
  (`cluster move`), then: TLS verified against the CA, plain `http://` refused, `/raft` gone from the HTTP port,
  every user kept, and an LDAP write through each pod (forwarded by followers) landing exactly once.
- `cluster/seed-test.sh`: a cluster started from a single server's data with `cluster.seedFrom`; a restart of
  member 1 ignores `TALAAN_SEED_FROM` and does not seed again.
- `hosts/compact-seed-test.sh` (podman): `MODE=restore` seeds a cluster from a point-in-time restore;
  `MODE=compact` checks that seeding refuses a compacted store.
- `cluster/raft-test.sh`: `FORWARD_WRITES=true|false` (chart >= 0.6.0). On: a follower's SCIM write returns
  `201`, reads back on that follower at once, and it and a follower LDAP write land exactly once on every member.
  Off: `503` (SCIM) and a referral naming the leader (LDAP), and neither write is applied anywhere.
- `cluster/selftest-has.sh`: shows that the `has` helper catches a log line under `pipefail` where
  `| grep -q` misses it (no Kubernetes needed).

- `hosts/high34-test.sh` (podman): the HIGH-34 release gate (GHSA-g898-9h32-wpw2). A filter on a value the
  caller can't read must match nothing over LDAP (plain, paged, `asOf`), compare and modify, `/api/v1/search`,
  `/ui/search` and MCP; also LDAP attribute options and the `ACCOUNT_STATE` case. 153/153 on 0.5.2 edge, fails on 0.5.0.
- `hosts/docs-commands-test.sh` (podman): runs the documented CLI commands (the docs' e2e manifest) against a
  release image.
- `hosts/cli-no-ca-test.sh` (podman): the CLI without a CA store (talaan#29). 12/12 on 0.5.3 edge; 0.5.2 panics.
- `cluster/late-joiner-test.sh`: a member added after the cluster took a snapshot (`cluster.snapshotEvery=100`,
  300 entries). Grows 3 -> 5, asserts rollout status and the new members' data, then scales back to 3.
  `EXPECT_NO_RESTART=1` fails if existing members restart on the member-list change (chart 0.6.3).
- `cluster/sssd-test.sh`: `BULK` (5200 posixAccounts) and `LIMITS` (size and paged limits on, then exempt);
  phase-2 diagnostics (a single lookup, a paged search as the bind account, the sssd log).

### Changed
- `cluster/raft-test.sh`: `RAFT_PORT` (default 7946): the cluster runs Raft on its own port (`insecureRaft`, a
  throwaway test), as chart 0.6.1 requires; member 7 is added on that port. `RAFT_PORT=` keeps the 0.4 layout for
  charts up to 0.6.0. The `PARTITION=1` egress policy still cuts the founder off: the chart's default
  NetworkPolicy (0.6.1) restricts ingress only. Its client gets a test NetworkPolicy to reach the Raft port, and
  `/raft/status` is read there.
- Cargo.toml version 0.3.0, matching the last tag (Carmen).

### Fixed
- Two flaky tests (talaan-e2e#11). The cluster test picks its ports with the probe listeners held open (no
  duplicates) and starts again on fresh ports, with a fresh cluster secret, if one was taken before the server bound
  it.
  `webhook_receivers_are_independent` drops its fixed 300 ms drain and asserts against the dead receiver's first
  retry backoff (2 s) instead of a fixed 1 s; its 10 s timeout only guards against a hang. The new `flaky-check`
  workflow runs both 30 times when either file changes.
- `cluster/authentik-test.sh`: the source debug check is informational (it ended the setup half with a failed
  test); `KEEP=1` keeps the namespace for inspection.
- Every `producer | grep -q` check in a `pipefail` script now uses `has` (`grep "$@" >/dev/null`). `grep -q`
  exits on its first match; when the producer (`kubectl logs`, `talaan cluster status`, ...) was still writing,
  it got SIGPIPE and the pipeline failed, so a matching line read as missing. The scripts run inside test pods
  (`sh -s`, no `pipefail`) are unaffected.
- `cluster/seed-test.sh`: waits for the restarted pod itself (`rollout status` could return before it was
  replaced), then polls for the log line.
- `cluster/upgrade-05-test.sh`: writes on 0.4 retry against the current leader (a fresh 0.4 cluster can still
  re-elect, and 0.4 followers do not forward).

### Validity of earlier results
- `cluster/raft-test.sh` with `PARTITION=1`: the check "the partitioned wiped founder did not form a cluster"
  could not be trusted to fail before this fix. Its pipeline read a match as no match in two ways: SIGPIPE
  after `grep -q`'s early exit, and the exit status of `kubectl logs --previous` (an error when the container
  never restarted). Its passes on Talaan 0.4.3 and 0.4.4 are **not evidence**. The first validated run of
  that check is on Talaan 0.5.0 (chart 0.6.0). The positive check in the same block ("waits for a majority")
  could only fail falsely, so its passes stand.

## [0.3.0] - 2026-11-30

### Added
- `tests/v03.rs`: streaming replicas, cluster-wide lockout, SASL EXTERNAL, binary values, referrals and schema.
- `tests/cluster.rs`: three real servers form a Raft cluster, refer writes to the leader, replicate, and lock
  an account on every member.

### Changed
- Person fixtures carry `cn` (0.3.0 enforces the schema); rust-version 1.90.

## [0.2.0] - 2026-11-29

### Changes
- End-to-end tests for every v0.2 feature, including Keycloak's LDAP federation queries and Entra/Okta-style SCIM PATCH.
