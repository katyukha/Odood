# AGENTS.md

Guidance for AI coding agents, and a quick orientation for human contributors, working with the code in this repository.

## Project Overview

Odood is a D-language CLI tool for managing local development and production Odoo installations. It is the successor to [odoo-helper-scripts](https://katyukha.gitlab.io/odoo-helper-scripts/) and uses [DUB](https://dub.pm/) as its build system.

## Build Commands

```bash
# Build release binary (output: build/odood)
# LDC gives the faster binary; DMD (2.113 or newer) builds it too
dub build -b release --compiler=ldc2

# Build debug binary
dub build

# Run unit tests (fast, no Odoo required — subpackages built as sourceLibrary)
dub test -c unittest

# Run unit tests with coverage (this is what CI runs; dub auto-selects the "unittest" configuration)
dub test -b unittest-cov

# Run integration tests (requires PostgreSQL and system dependencies)
dub test -c unittest-integration-ut

# Build bash autocomplete script
dub build -c bash-autocomplete

# Generate command reference docs
dub build -c generate-command-ref
```

**System dependencies required to build:** `libpq-dev python3-dev` (the full list of runtime system packages Odood needs to install/run Odoo is in `nfpm.yaml`)

**Git identity:** tests commit to temporary repositories, so git needs a user
identity (`user.name` / `user.email`). Any existing one works; CI sets a
placeholder because its runners have none. Do not change a developer's global
identity.

CI additionally sets `maintenance.autoDetach false` / `gc.autoDetach false`. Git
detaches automatic maintenance by default, so it outlives the git command and can
still be writing to `.git/objects` while a test removes the temporary repository —
a flaky `maintenance.lock` `FileException`, seen so far only on macOS runners.
Setting this locally is optional; note that it applies to *all* your repositories,
making ordinary git commands occasionally block on `gc`.

## Running a Single Test

The `unittest` configuration uses the default D test runner (it depends only on `unit-threaded:assertions` for `should`-style assertions), so it cannot filter individual tests — it always runs all unittest blocks.

To run a subset of integration tests, use the integration configuration, whose unit-threaded runner selects tests by name:
```bash
dub test -c unittest-integration-ut -- "tests.basic.<test name>"
```

Integration tests are in `tests/basic.d` and require a running PostgreSQL instance. Configure via environment variables (defaults shown):
```
POSTGRES_HOST=localhost  POSTGRES_PORT=5432
POSTGRES_USER=odoo       POSTGRES_PASSWORD=odoo
TEST_ODOO_TEMP=<system temp>          # where test instances are installed (needs GBs of space)
ODOOD_PREFER_PY_INSTALL=build|pyenv   # override Python install type
```

The tests need a PostgreSQL role that can create databases and roles (CI uses
a superuser `odoo`). If the local PostgreSQL is not set up for that, ask the
user to configure it: do not create roles or change the server's configuration
yourself. Without it, run `dub test -c unittest` and leave the integration
tests to CI.

`.github/workflows/test-os-integrations.yml` is the reference for a full
from-scratch test environment (apt packages, PostgreSQL `odoo` superuser) —
read it when integration tests fail with missing system deps.

## Architecture

The project is split into 7 subpackages with a clear dependency hierarchy:

```
exception  ← tipy ← utils ← git
                          ↘      ↘
                           lib ← project ← cli ← (source/odood/app.d)
```

The core boundary: `odood.lib.*` imports signal "no live Odoo installation
required"; `odood.project.*` imports signal "operates on an odood-managed
instance". `lib` must never import from `project`.

[`ARCHITECTURE.md`](./ARCHITECTURE.md) describes each subpackage and module:
read the part for the area you work in before changing it. The rules that hold
everywhere:

- `git` stays free of Odoo-specific logic; every git invocation there goes
  through `gitProcess()`, never `Process("git")` directly.
- Code that needs a live `Project` goes to `subpackages/project/`, everything
  else to `lib` (or to `utils` / `git` when it needs no Odoo logic at all).
- A new CLI command is reachable only once it is added to a group in
  `subpackages/cli/source/odood/cli/app.d`.
- Paths are `thepath.Path`, subprocesses `theprocess.Process`.

**Keep `ARCHITECTURE.md` in step with the code**: a change that adds, moves,
renames or removes a module, or changes what one is responsible for, updates
its entry there in the same change.

## Versioning, Changelog and Docs

- **Version** lives in `subpackages/lib/data/ODOOD_VERSION` (string-imported as `odood.lib._version`). The literal value `dev` marks an unreleased build and sets `odood.lib.is_dev_version`, which gates dev-only behaviour — release tooling rewrites this file, do not hand-bump it for normal work.
- **Changelog**: user-visible changes go under `## Unreleased` in `CHANGELOG.md`, grouped by `### Added` / `### Fixed` / etc.
- **Docs**: mdbook site under `docs/odood/` (`src/SUMMARY.md` is the table of contents). Two pages are placeholders regenerated by `.github/workflows/update-docs.yml` and must not be edited by hand: `src/changelog.md` (copied from `CHANGELOG.md`) and `src/odood-docs-command-ref.md` (produced by `dub build -c generate-command-ref`). Mermaid diagrams need the `mdbook-mermaid` preprocessor.
- **Keep them in step**: a change in user-visible behaviour (a command, an option, a file odood reads or writes, a deployment default) updates the changelog and the docs page that describes it in the same change.
- **Commit messages**: prefix refactors with `[REF]` and bug fixes with `[FIX]`; other commits use a plain imperative summary. Wrap symbol names in backticks.

## CI

Tests run on Ubuntu 22.04/24.04/26.04 with compilers: `dmd-2.113.0` (the oldest DMD supported: peque 0.4.0 requires it), `dmd-latest`, `ldc-1.41.0`, `ldc-latest`. ARM variants also tested. macOS tested separately via `tests-macos.yml`. Coverage uploaded to Codecov.
