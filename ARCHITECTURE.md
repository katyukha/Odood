# Architecture

How the code of Odood is organised: the subpackages, what each module is
responsible for, and the patterns used throughout. `AGENTS.md` has the rules
for working on it.

The project is split into 7 subpackages with a clear dependency hierarchy:

```
exception  ← tipy ← utils ← git
                          ↘      ↘
                           lib ← project ← cli ← (source/odood/app.d)
```

The core boundary: `odood.lib.*` imports signal "no live Odoo installation
required"; `odood.project.*` imports signal "operates on an odood-managed
instance". `lib` must never import from `project`.

## Subpackages

- **exception** (`subpackages/exception/`) — Base `OdoodException` class only.
- **tipy** (`subpackages/tipy/`) — Dynamic Python binding via `bindbc-loader`.
- **utils** (`subpackages/utils/`) — Standalone utilities that do not depend on `lib` or require an Odoo project:
  - `addons/addon.d` — `OdooAddon` struct and `findAddons` scanner
  - `addons/addon_manifest.d` — Parse `__manifest__.py` files
  - `addons/addon_changelog.d` — Changelog entry parsing
  - `addons/addon_list.d` — Render addon collections as table/json/md/csv
  - `addons/odoo_requirements.d` — Parse `odoo_requirements.txt`
  - `odoo/serie.d` — `OdooSerie` (`@safe struct`, e.g. `"17.0"`; parsing, comparison, version-gating)
  - `odoo/std_version.d` — `OdooStdVersion` (5-digit addon version `XX.Y.Z.W.V`)
  - `odoo/db.d` — Low-level Odoo database field helpers
- **git** (`subpackages/git/`) — Git CLI wrapper (see below). **Must stay free of any Odoo-specific logic** — it may be extracted as a standalone library. Odoo-aware git behaviour (e.g. `AddonRepository`) belongs in `lib`.
- **lib** (`subpackages/lib/`) — Project-free foundation: tools that work without an odood-managed Odoo instance.
- **project** (`subpackages/project/`) — The `Project` class and all management logic that operates on an installed instance.
- **cli** (`subpackages/cli/`) — CLI layer on top of `project` and `lib` using the `darkcommand` framework.

## git Structure (`subpackages/git/source/odood/git/`)

Wraps the git CLI — there is no libgit2 binding. Keep it Odoo-agnostic.

- `package.d` — Free functions (`gitClone`, `parseGitURL`, `isGitRepo`, `gitListRemoteTags`, `gitListRemoteBranches`), the `GIT_REF_WORKTREE` sentinel (means "working tree, not a commit" in rev-taking APIs), and `gitProcess()`.
- `repository.d` — `GitRepository`: the bulk of the API (branches, refs/tags, fetch/pull/push/merge, commit/add/remove, remote-ref deletion, changed-file diffs, `getContent`/`isFileExists`/`searchFileUp` at an arbitrary rev).
- `refs.d` — `GitRef` / `GitTag`: parsed ref names, used by `listRefs`/`branchHeads`.
- `remote.d` — `GitRemote`: remote-scoped operations, reached via `repo.remote("origin")`.
- `status.d` — `GitStatus`: porcelain status parsing (`hasStagedChanges`, `hasUnstagedChanges`).
- `pull.d` — `GitPullStatus` / `GitPullResult`: the outcome of `GitRepository.pull` (updated, up to date, or why it did not pull).
- `url.d` — `GitURL`: parses https/ssh/scp-style URLs and local paths; carries credentials.
- `credential.d` — `gitCredentialEnv`: git env that answers the credential prompt for one https host via a helper (password in env, never in URL/argv).

**Convention:** all git invocations go through `package(odood) gitProcess()`, which pins `LC_ALL=C` so git's output stays parseable regardless of locale. Never call `Process("git")` directly here. Pass an env map as `gitProcess(env)` (it masks the `gitCredentialEnv` password), and mask a URL passed as an argument with `.withMasked(credentialValues(url))`.

## lib Structure (`subpackages/lib/source/odood/lib/`)

Project-free modules only — nothing here may import `odood.project`:

- `addons/repository.d` — `AddonRepository` (extends `GitRepository`): represents a git repo containing addons, and its releases (`prepareRelease`, `validateRelease`, `releasedAtHead`; `Assembly` uses the last one too). Also holds `AddonVersionCheckResult` and `PrepareReleaseResult`.
- `addons/changes.d` — `AddonRepositoryChanges`: tracks which addons changed between git refs.
- `assembly/assembly.d` — Base `Assembly`: project-free packaging core for sets of addons (crnd-package format): an assembly repository, i.e. an `AssemblyDefinition` plus what is needed to work on a copy of it (path, git repo, `serie`, a source provider). Constructor takes `path` + definition + `serie` + a source provider; no instance needed. Owns `validateAddonsDependencies(system_addons)`, `sync()` also writes and stages the files `packaging` asks for (dependency validation stays a separate step, after it), and `generateReleaseFiles(result)` writes and stages a release's, after `prepareRelease` and `validateRelease` (its own changelog check runs before the first write; a later I/O failure can leave files staged, which the caller restores). Shared by the CLI and odood-nest; the caller commits and tags. Code that needs only the file's content goes to the definition; code that needs the repository, sources or the network goes here; code that needs an Odoo instance goes to `ProjectAssembly`.
- `assembly/definition.d` — `AssemblyDefinition`: the *assembly definition*, what an assembly is, one plain value for all top-level sections of `odood-assembly.yml` (`spec`, `system-packages`, `packaging`; `meta.format-version` is checked first, never stored, and written on every save); no path, git, network or serie. `Assembly` holds one; loading, saving and `pull` go through it, so no section can be dropped. One rule for the whole file: an unknown key at any level (addon and source entries included) is not refused; a known key with a bad value is. Parsers only validate the keys they know and never log; the pure `AssemblyDefinition.unknownKeys` (built from each section's `unknownKeys`, `assembly/unknown_keys.d`) lists the rest, fully qualified. `Assembly` logs them when it loads the file, and `Assembly.save` re-reads the file it overwrites and refuses while it has any, since saving writes only known keys. Nothing stores unknown keys on the configuration objects, and there is no module-level state.
- `assembly/spec.d` — `AssemblySpec`: the `spec` section of the assembly definition (what the assembly contains: sources, addons, known addons, layout). Terminology: say *assembly definition* for the whole `odood-assembly.yml`, and *spec* only for its `spec` section.
- `assembly/system_packages.d` — `AssemblySystemPackages`: the top-level `system-packages` section (Debian packages any host running the assembly needs; servers and the Dockerfile install them).
- `assembly/packaging.d` — `AssemblyPackaging` / `AssemblyDockerfileSettings`: the top-level `packaging` section (which files sync and release generate, and the generated Dockerfile's options); a plain value set through `Assembly.setPackaging`. File options are plain booleans, off by default: sync and release write the files that are on and never remove one. Removing the file of an option turned off is left to the user or the calling app.
- `assembly/source_provider.d` — `AssemblySourceProviderInterface`: strategy `Assembly` uses to materialize source repos and standalone addons (enables alternative backends, e.g. odood-nest stores).
- `assembly/source_provider_cached.d` — `AssemblySourceProviderCached`: default provider; clones/fetches git sources and downloads Odoo Apps addons into a cache dir.
- `assembly/exception.d` — Assembly-specific exception types.
- `assembly/source_env.d` — Resolves git credentials for assembly sources from `ODOOD_ASSEMBLY_<name>_CRED` env vars, falling back to `ODOOD_GIT_CREDENTIALS`.
- `git_credentials.d` — `resolveGitCredentialEnv`: credentials by URL prefix from `ODOOD_GIT_CREDENTIALS`; used by `RepositoryManager.add`/`withCredentials` (`repo pull-all`) and assembly sources.
- `odoo/config.d` — Read/write Odoo's `odoo.conf` (INI format via `dini`): `OdooConfigBuilder`, `readOdooConfig`, `getSystemAddonsPaths`.
- `odoo/log.d` — Odoo log parsing utilities.
- `python/venv.d` — `VirtualEnv` + `VenvOptions` + `PySerie`: manage the Python virtualenv.
- `python/odoo.d` — Guess Python version and venv options for a given Odoo series.
- `devtools/precommit.d` — `PreCommitManager(repo, venv, serie)`: manages pre-commit hooks in addon repos.
- `devtools/utils.d` — Manifest editing helpers (`fixVersionConflict`, `updateManifestSerie`, `updateManifestVersion`).
- `postgres.d` — Low-level PostgreSQL helpers via `peque` (separate from `OdooDatabaseManager`).
- `deb.d` — Debian packages on the host: `debMissingPackages` (null without dpkg), `debInstallPackages` (apt-get, needs root), `isValidDebPackageName`; used for an assembly's `system-packages.deb`.
- `env_file.d` — `parseEnvFile`: `NAME=value` files limited to the forms systemd (`EnvironmentFile=`), a sourcing shell and odood read alike. Used for a project's `conf/odoo.env` (`Project.odooEnv`), which odood applies to every Odoo process it starts and the deployed service loads too.
- `signal.d` — Signal handling helpers (candidate for future extraction into a standalone `thesignal` library).

## project Structure (`subpackages/project/source/odood/project/`)

- `project.d` — The central `Project` class. Entry point for all operations. Loaded from `odood.yml` via `maybeLoadProject()`. Provides access to all sub-managers: `project.addons()`, `project.repositories()`, `project.server()`, `project.databases()`, `project.venv()`, `project.assembly()`.
- `config.d` — `ProjectConfigOdoo`, `ProjectConfigDirectories` structs; serialized to/from YAML.
- `discover.d` — Discovers existing Odoo installations (including legacy `odoo-helper-scripts` projects) by walking up the directory tree.
- `info.d` — `ProjectInfo` struct: collects static environment info (versions, paths, config) with text and JSON output.
- `addons/manager.d` — `AddonManager`: scan, install, update, uninstall addons; resolve dependencies; locate/classify addons.
- `addons/repository_manager.d` — `RepositoryManager`: enumerate and add git repositories under `repositories/`.
- `assembly/project_assembly.d` — `ProjectAssembly`: thin wrapper binding base `Assembly` to a `Project` (link, requirements lock); base reached via `.raw`.
- `odoo/db_manager.d` — `OdooDatabaseManager`: create, backup, drop, copy, rename databases.
- `odoo/db.d`, `odoo/db_utils.d` — Lower-level database helpers.
- `odoo/lodoo.d` — `LOdoo`: Python-level Odoo introspection via the `tipy` binding.
- `odoo/test.d` — `OdooTestRunner`: runs Odoo module tests with enhanced error reporting.
- `odoo/script.d` — Locates Python/SQL scripts by name (`<repo>/.odood-scripts/`, `<project>/scripts/`) and lists them, optionally across all repositories.
- `server/` — `OdooServer`: start/stop/restart/status using system service or direct process. `log_pipe.d` streams server log output.
- `install/` — Installation procedures for Odoo (archive or git) and Python.
- `deploy/` — Production deployment logic (Linux only). The project root is owned by root; the server user owns only `data/`, `logs/` and its home, `home/`.
- `devtools/migrate.d` — Wraps `odoo-module-migrator` (OCA) for addon code migration between Odoo series.

## CLI Structure (`subpackages/cli/source/odood/cli/`)

- `core/command.d` — `OdoodCommand` is a re-export alias for `darkcommand.Command`.
- `core/program.d` — `OdoodProgram` is a re-export alias for `darkcommand.Program`.
- `core/logger.d` — `OdoodLogger`: colored `std.logger` sink used by the whole app.
- `app.d` — `App` class: registers commands into topic groups ("Main" / "Dev Tools" / "System") and configures logging (verbosity/quiet). **A new command is only reachable once added to a group here.**
- `commands/` — One file per command group (init, server, addons, database, test, repository, venv, assembly, deploy, translations, etc.).
- `utils.d` — Shared CLI helpers: output (`printJSON`, `printLogRecord`, `displayPath`; paths are printed relative to the project root by default), and `finishReleaseAtHead`, which the `release` commands (`repo`, `repo hotfix`, `assembly`) share for a release tag already at HEAD.

All commands extend `OdoodCommand` and implement `override int execute()`.

## Key Patterns

- **YAML config**: Project state persisted in `odood.yml` (loaded by `dyaml`). System-wide config at `/etc/odood.yml`.
- **INI config**: Odoo's own `odoo.conf` accessed via `dini`.
- **`thepath.Path`**: Used throughout instead of `std.path` strings for file paths.
- **`theprocess.Process`**: Used for all subprocess execution.
- **`peque`**: Used for PostgreSQL transactions in database management code.
- **`darktemple`**: Templating library for generating config files; templates are embedded via `stringImportPaths "data/"`. Assembly/repository/venv/pre-commit templates live in `subpackages/lib/data/`; deploy templates in `subpackages/project/data/`.
- **`versioned`**: `Version` and `VersionPart` types used for addon version handling in repository commands.
- **`Nullable!T`**: Heavily used for optional values.
- **`OdooSerie`** (in `utils/odoo/serie.d`): `@safe struct` representing an Odoo version (e.g. `"17.0"`); supports parsing, comparison, and version-gating logic.
- **`OdooInstallType`**: `Archive` vs `Git` — affects update/reinstall paths.
- **`version(OdoodInDocker)`**: Compile-time flag for Docker image builds. Enables the `--config-from-env` CLI flag, which reads `ODOOD_OPT_*` environment variables and applies them to `odoo.conf` at startup (e.g. `ODOOD_OPT_DB_HOST`, `ODOOD_OPT_WORKERS`).
- **`version(linux)`**: Deploy command (`CommandDeploy`) is only compiled on Linux.

## Refactoring Direction

Keep the `lib`/`project` boundary intact when adding code: anything needing a live `Project` goes to `subpackages/project/`, everything else to `lib` (or `utils`/`git` if it needs no Odoo logic at all).

Ongoing: make base `Assembly` fully standalone (buildable from just a spec + workspace, no instance). Source materialization is now injected via `AssemblySourceProviderInterface`, and `validateAddonsDependencies` lives on base `Assembly`. Remaining on `ProjectAssembly`: `link` (stays there by design — linking into a project is a Project operation) and `generateRequirementsLock` (deprecated together with the requirements lock).
