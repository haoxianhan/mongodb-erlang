# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Breaking Changes

- Require OP_MSG and SCRAM. Removed legacy opcodes, `use_legacy_protocol` and MONGODB-CR.
- Raised minimum supported Erlang/OTP version to **27.0** (`{minimum_otp_vsn, "27.0"}`). Users on Erlang/OTP 24–26 remain supported on the `3.6.x` line.
- Removed the `pbkdf2` dependency and OTP < 24 compatibility shims; SCRAM-SHA-1 now uses OTP's built-in `crypto:pbkdf2_hmac/5` directly.
- Removed the bundled `./rebar3` binary and `enot_config.json`; building now requires a system-installed `rebar3`.

### Added

- Support SCRAM-SHA-256 with SASLprep, automatic SCRAM negotiation and explicit `auth_mechanism` options.
- Containerized CI matrix covering Erlang/OTP 27, 28, and 29 against MongoDB 7.0 and 8.0, plus MongoDB 8.2+ pre-auth `buildInfo` and `OP_MSG` `authSource` regression checks.
- Static analysis and lint gates: `rebar3 xref`, `rebar3_lint` (`elvis.config`), `.editorconfig`, and `actionlint` (`.github/workflows/lint.yml`, `make check`).
- Unified `docker-compose.yml` providing standalone, authenticated, and 3-node `rs0` replica set (`--profile rs`) MongoDB containers with `make compose-up`, `make compose-up-rs`, and `make compose-down`.
- Split Common Test specifications (`test/unit.spec` and `test/integration.spec`) with dedicated `make test-unit` and `make test-integration` targets and separate CI jobs.
- Configurable MongoDB connection environment variables (`MONGO_HOST`, `MONGO_PORT`, `MONGO_AUTH_HOST`, `MONGO_AUTH_PORT`, `MONGO_AUTH_USER`, `MONGO_AUTH_PASSWORD`) for test suites.
- Modern API documentation powered by `rebar3_ex_doc` (`.github/workflows/docs.yml`), plus an architecture guide (`doc/architecture.md`).
- Version-controlled `rebar.lock` for reproducible dependency resolution.
- Standard OTP/Hex application metadata (`licenses`, `maintainers`, `links`) in `src/mongodb.app.src`.
- Tag-driven SemVer release workflow (`.github/workflows/release.yml`) with version verification, changelog validation, GitHub Release creation, and GitHub Pages publishing for stable releases.
- Open-source community governance documentation (`CONTRIBUTING.md`, `SECURITY.md`, `CODE_OF_CONDUCT.md`), GitHub Issue and Pull Request templates, and Dependabot configuration (`.github/dependabot.yml`).

### Changed

- Migrated legacy `error_logger` calls to OTP `logger` with structured `component` and `subsystem` metadata.
- Enabled `warnings_as_errors` and resolved Erlang/OTP 29 compiler warnings.
- Moved seed recovery into the topology process. Removed servers retire their monitors and temporary pools.
- Coalesced heartbeat requests, added bounded retry backoff, and standardized RTT measurements on milliseconds.
- Consolidated coverage reporting into `.github/workflows/test.yml` with GitHub job summary output.
- Rewrote `README.md` for `v4` and archived the original 2011 design note to `doc/archive/design-2011.md`.
- Updated `Makefile` targets to invoke system `rebar3` directly.

### Fixed

- Unlink and disconnect workers on authentication failure while preserving the original exception.
- Reject stale primary reports using wire-version-specific election ordering and refresh replica set state when a primary disappears.
- Skip expired queued requests and release pending reply handlers on timeout or caller death.
- Preserve cursor namespaces across batches, stop exhausted cursors after `rest`, and route pooled cursor commands through the original server pool after checkout release. Cleanup tolerates server errors.

### Removed

- Removed bundled `./rebar3`, `enot_config.json`, `docker-compose-auth.yml`, `scripts/install_mongo_debian.sh`, `scripts/start_mongo_*.sh`, `doc/gen_docs`, `doc/clear_docs`, `.github/workflows/test_coverage.yml`, and `.github/workflows/version-bump.yml`.

## [3.6.11] - 2026-12-23

Baseline release on the `3.6.x` maintenance line (pre-`v4` modernization).
Erlang/OTP 24–26 users remain supported on the `3.6.x` branch.

- Includes `OP_MSG` wire protocol support, MongoDB 5.0–8.2+ compatibility fixes, TCP keepalive support, graceful `tcp_closed`/`ssl_closed` shutdown handling, and pinned CI/Compose container images.
