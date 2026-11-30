# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added
- `cluster/raft-test.sh`: a 3-member Raft cluster from the chart: follower writes, a hard kill of the leader during
  writes (no acknowledged write lost), a wiped founder refusing on every restart (regression test for talaan#10),
  its replacement under a new id with the write pause measured and its data equal to the others'; `PARTITION=1`
  first cuts the wiped founder off from its peers (regression test for talaan#12; Talaan >= 0.4.3).
- `cluster/migrate-openldap-test.sh`: OpenLDAP with `{SSHA}`, `{CRYPT}$6$` and `{MD5}` users -> talaan-migrate ->
  Talaan: dry-run report, write, idempotent re-run, logins, `{MD5}` refused, Argon2id upgrade, group members.
- Every `cluster/` test takes `CHART` (a chart reference or a packaged `.tgz`, e.g. an unreleased chart).

### Fixed
- `cluster/authentik-test.sh`: the source debug check is informational (it ended the setup half with a failed
  test); `KEEP=1` keeps the namespace for inspection.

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
