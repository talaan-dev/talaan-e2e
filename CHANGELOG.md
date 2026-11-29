# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/).

## [0.3.0] - unreleased

### Added
- `tests/v03.rs`: streaming replicas, cluster-wide lockout, SASL EXTERNAL, binary values, referrals and schema.
- `tests/cluster.rs`: three real servers form a Raft cluster, refer writes to the leader, replicate, and lock
  an account on every member.

### Changed
- Person fixtures carry `cn` (0.3.0 enforces the schema); rust-version 1.90.

## [0.2.0] - 2026-11-29

### Changes
- End-to-end tests for every v0.2 feature, including Keycloak's LDAP federation queries and Entra/Okta-style SCIM PATCH.
