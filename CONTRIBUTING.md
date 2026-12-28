# Contributing to mongodb-erlang

Thank you for your interest in contributing to `haoxianhan/mongodb-erlang`.

## Requirements

- **Erlang/OTP**: 27, 28, or 29 (`{minimum_otp_vsn, "27.0"}` in `rebar.config`)
- **Build tool**: system-installed `rebar3` (and `make`)
- **Integration tests**: Docker with Docker Compose v2 (`docker compose`)

## Local Development Workflows

All common tasks are exposed as `Makefile` targets:

### Unit Tests (No MongoDB Required)

```bash
make test-unit
```

Runs `rebar3 eunit` and `rebar3 ct --spec=test/unit.spec`.

### Static Analysis, Dialyzer, and Lint

```bash
make check
```

Runs `rebar3 compile`, `rebar3 xref`, `rebar3 dialyzer`, and `rebar3 lint` (`elvis.config`).

### Integration Tests

Start the local MongoDB standalone (`27017`) and authenticated (`27021`) containers:

```bash
make compose-up
make test-integration
```

To also start and initialize the 3-node `rs0` replica set (`27018`–`27020`):

```bash
make compose-up-rs
make test-integration
```

When finished, tear down all containers and volumes:

```bash
make compose-down
```

You can override the MongoDB image via `MONGO_IMAGE`, for example:

```bash
MONGO_IMAGE=mongo:7.0 make compose-up
```

### API Documentation

Generate local HTML documentation into `_build/ex_doc/` with `rebar3_ex_doc`:

```bash
make docs
```

Remove generated documentation artifacts with:

```bash
make clean-docs
```

## Pull Request and Code Standards

- **Conventional Commits**: Use Conventional Commit prefixes for commit messages and PR titles (for example `feat:`, `fix:`, `docs:`, `test:`, `refactor:`, `ci:`, `chore:`).
- **Focused diffs**: Keep pull requests scoped to one logical change. Avoid unrelated reformatting or drive-by edits outside your change area.
- **Formatting & lint**: Follow `.editorconfig` and `elvis.config`. All changes must pass `make check` with zero warnings (`warnings_as_errors` is enabled).
- **Testing expectations**:
  - Add or update unit tests (`eunit` / `test/unit.spec`) for pure logic, protocol encoding/decoding, and state transitions.
  - Add or update integration tests (`test/integration.spec`) for changes affecting MongoDB wire behavior, authentication, cursors, or topology handling.
  - Run `make check` and `make test-unit` before opening a PR, and run `make test-integration` when touching runtime or database behavior.
- **Dependency updates (`rebar.lock`)**: Whenever you change dependencies in `rebar.config`, update and commit `rebar.lock` so builds remain reproducible across CI and local environments.

## Tag-Driven Release Checklist

Releases are automated by `.github/workflows/release.yml` when a `vX.Y.Z` tag is pushed:

1. Update `{vsn, "X.Y.Z"}` in `src/mongodb.app.src` to match the release version (without the leading `v`).
2. Move release notes in `CHANGELOG.md` from `## [Unreleased]` into a new `## [X.Y.Z] - YYYY-MM-DD` section (mandatory for stable releases; optional for prereleases such as `X.Y.Z-rc.1`).
3. Verify locally:
   ```bash
   make check
   make test-unit
   make docs && make clean-docs
   ```
4. Merge the release preparation commit to the target release branch.
5. Create and push an annotated tag matching `vX.Y.Z`:
   ```bash
   git tag -a vX.Y.Z -m "Release vX.Y.Z"
   git push origin vX.Y.Z
   ```
6. The `Release` workflow verifies `src/mongodb.app.src` and `CHANGELOG.md`, runs compilation, `xref`, `lint`, unit tests, and `ex_doc`, publishes the GitHub Release, and deploys GitHub Pages for stable releases.
