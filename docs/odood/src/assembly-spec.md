# Assembly Definition Reference

The **assembly definition** is everything odood needs to know about an assembly. It is
stored in `odood-assembly.yml` in the root of the assembly repository, a
[YAML](https://yaml.org/) file with these top-level keys. Its `spec` section describes what
the assembly contains; the other sections describe what hosts running it need and what odood
produces from it.

| Key | Required | Description |
|-----|----------|-------------|
| `spec` | yes | What the assembly contains. See [`spec` fields](#spec-fields). |
| `system-packages` | no | What any host running the assembly needs: servers and Docker images. See [System packages](#system-packages). |
| `packaging` | no | What odood produces from the assembly. See [Packaging](#packaging). |
| `meta` | no | How to read the file: its format version. See [Meta](#meta). |

```yaml
meta:
  format-version: 1
spec:
  addons-list: [...]
  sources-list: [...]
  known-addons: [...]
  layout: standard
system-packages:
  deb: [...]
packaging:
  changelog: true
  dockerfile:
    generate: true
```

---

## `spec` fields

| Field | Required | Default | Description |
|-------|----------|---------|-------------|
| `addons-list` | yes | — | List of addon entries to include in the assembly. |
| `sources-list` | no | `[]` | List of git source entries to fetch addons from. Alias: `git-sources`. |
| `known-addons` | no | `[]` | Addon names assumed to be present on the target server; excluded from dependency validation. |
| `layout` | no | `standard` | Controls where synced addons are placed. See [Layout](#layout). |

---

## Addon entry

Each entry in `addons-list` is either a plain string (addon name only) or a mapping:

```yaml
addons-list:
  - my_addon                  # string shorthand — name only
  - name: other_addon         # mapping form
    source: my_repo           # optional: bind to a named source
  - name: free_addon
    odoo_apps: true           # optional: download from Odoo Apps (free addons only)
```

| Field | Required | Default | Description |
|-------|----------|---------|-------------|
| `name` | yes | — | Technical name of the Odoo addon. |
| `source` | no | `null` | Name of the source entry to fetch this addon from. When set, Odood will only search the named source and will fetch the addon even if that source has `no-search: true`. |
| `odoo_apps` | no | `false` | When `true`, download this addon from [Odoo Apps](https://apps.odoo.com/apps) instead of a git source. Only **free** addons can be downloaded automatically; paid addons require a purchase. |

---

## Source entry

Each entry in `sources-list` defines a git repository to clone addons from.
Exactly one of `url`, `github`, `oca`, or `crnd` must be provided.

```yaml
sources-list:
  - url: https://github.com/my/repo
    name: my_repo
    ref: 18.0
    commit: a3f9c12bd047
    access-group: my_repos
    no-search: false
```

### URL shortcuts

| Field | Expands to |
|-------|-----------|
| `url: <full-url>` | used as-is |
| `github: owner/repo` | `https://github.com/owner/repo` |
| `oca: repo` | `https://github.com/OCA/repo` |
| `crnd: group/repo` | `ssh://git@gitlab.crnd.pro/group/repo` |

**Local SSH preference:** `github:` and `oca:` expand to HTTPS, which works for CI token auth.
Developers who prefer SSH can configure git's `url.insteadOf` globally — see
[SSH for local development](./assembly.md#ssh-for-local-development).

### Source fields

| Field | Required | Default | Description |
|-------|----------|---------|-------------|
| `url` / `github` / `oca` / `crnd` | yes | — | Git repository URL (see shortcuts above). |
| `name` | no | `null` | Identifier for this source. Used to bind addons via `source:` and as the credential lookup key for private repos. |
| `ref` | no | project's Odoo serie branch (e.g. `18.0`) | Branch or tag to clone/fetch. Alias: `branch` (deprecated). |
| `commit` | no | `null` | Commit hash to check out after fetching `ref`. Minimum 12 hex characters. Requires `ref` to be set. |
| `access-group` | no | `null` | Credential group name for private repos, used when no credentials are set for `name`. See [Private git sources](./assembly.md#private-git-sources). |
| `no-search` | no | `false` | When `true`, Odood will not auto-search this source for addons. The source is still used when an addon explicitly binds to it via `source:`. |

---

## System packages

A top-level key, beside `spec`:

```yaml
spec:
  addons-list: [...]
system-packages:
  deb:
    - ghostscript
    - poppler-utils
```

| Field | Required | Default | Description |
|-------|----------|---------|-------------|
| `deb` | no | `[]` | Debian package names, as `apt-get install` takes them. Real packages only: a virtual one (e.g. `awk`) is always reported missing. Versions cannot be pinned. |

`deb` is the only supported key; another one is warned about (see
[Validation](#validation)). Each name must follow Debian's rule for
package names: lowercase letters, digits, `+`, `-` and `.`, at least two
characters, starting with a letter or digit. See
[System packages](./assembly.md#system-packages) for how they are installed.

Assemblies written by odood 0.7.2-dev.1 have the section inside `spec`
(`spec.system-packages`). Odood reads it there, with a warning, until 0.8.0,
and moves it to the top level when it saves the file. If both places are set,
they must list the same packages.

---

## Packaging

A top-level key, beside `spec`. It says which files odood generates in the
assembly repository, so every tool that writes the repository (CI, a release
made by hand, a tool using odood as a library) writes the same ones; and it holds the options of
the generated `Dockerfile`.

```yaml
spec:
  addons-list: [...]
packaging:
  changelog: true
  version-file: true
  addons-list-md: true
  addons-list-csv: true
  dockerfile:
    generate: true
    with-odoo-requirements: true
```

| Field | Default | Written by | Description |
|-------|---------|------------|-------------|
| `changelog` | `false` | `release` | `CHANGELOG.md` and `CHANGELOG.latest.md`, with the section of the new release. |
| `version-file` | `false` | `release` | Creates `VERSION` when the assembly has none. An existing `VERSION` is updated either way. |
| `addons-list-md` | `false` | `sync`, `release` | `ADDONS.md`, the list of the assembly's addons. |
| `addons-list-csv` | `false` | `sync`, `release` | `ADDONS.csv`, the same list as CSV. |
| `dockerfile.generate` | `false` | `sync`, `release` | The `Dockerfile` (and a default `.dockerignore`). Needs `layout: standard`. |
| `dockerfile.with-odoo-requirements` | `false` | — | The generated `Dockerfile` runs `odood assembly link --with-odoo-requirements`. |

`sync` keeps its files in step with the synced addons and the assembly
definition. `release` writes its files from the new version, and commits them
before tagging, so the tag holds them. Each option is a boolean; with none on,
the section is left out of the file.

Turning an option off stops odood writing the file; it does not remove it.
Remove a file you no longer want from the repository yourself.

The flags that choose these files for one run (`--addons-list-md`,
`--addons-list-csv` and `--dockerfile` of `odood assembly sync` and `release`,
`--changelog` and `--version-file` of `release`) are deprecated and will be
removed in odood 0.8.0. `sync --changelog-preview` stays: the preview is a choice for one
sync, not a file the repository keeps. It needs `changelog: true`, since only
a release that writes the changelog replaces its `## Unreleased` section;
without it, the preview warns.

### Dockerfile

With `generate: true`, `sync` keeps the `Dockerfile` in step with the assembly
definition (system packages, `with-odoo-requirements`), and `release` labels
the image with the new version. Odood rewrites only the part above the
`# ---- ODOOD END DYNAMIC DOCKER CONFIG ----` line; lines you add below it are
kept. A flat assembly is refused: its addons are in the repository root, which
the `Dockerfile` does not copy.

With `with-odoo-requirements: true`, the image build installs the addons'
Python requirements together with Odoo's own `requirements.txt`, so pip keeps
the versions Odoo pins. An addon requirement that needs another version of one
of them fails the build with pip's `ResolutionImpossible`; pin a compatible
version in the assembly's `requirements.txt`. See
[Python requirements](./assembly.md#python-requirements).

---

## Meta

A top-level key that says how to read the rest of the file. Odood reads it
before any other section.

```yaml
meta:
  format-version: 1
spec:
  addons-list: [...]
```

| Field | Required | Default | Description |
|-------|----------|---------|-------------|
| `format-version` | no | `1` | The format of `odood-assembly.yml`, a positive integer. |

The format changes only when a key moves, is renamed or changes meaning; an
added key does not change it. A file in a format newer than the odood reading
it is refused, with a message to upgrade odood, before anything else in it is
read.

Odood writes `meta.format-version` whenever it saves the file, so a file
edited by a newer odood says which format it needs, and an older odood asks
to be upgraded instead of misreading it. A file without it, written by hand
or by an older odood, is format 1.

---

## Layout

| Value | Behaviour |
|-------|-----------|
| `standard` | Synced addons are placed in the `dist/` subdirectory of the assembly repo. |
| `flat` | Synced addons are placed directly in the root of the assembly repo. |

---

## Validation

`odood assembly sync` refuses a spec where:

- an addon is listed twice, or two sources share a `name`;
- a source has `commit` without `ref`;
- an addon sets both `source` and `odoo_apps`;
- an addon's `source` names no source in `sources-list`.

An addon without `source` is taken from the first source in `sources-list` that
contains it, skipping sources with `no-search: true`.

Every command that loads the assembly definition follows one rule: **an unknown
key is warned about, a known key with a bad value is refused.**

An unknown key does not stop the file from loading, so a file written by a
newer odood still loads on an older one. That holds at every level: the top
level, `meta`, `spec`, its addon and source entries, `system-packages` and
`packaging`. Odood warns about it, naming it in full: `pakaging`,
`spec.addons-list[my_addon].freeze`, `spec.sources-list[oca_web].access_group`
(a source without a name is named by its URL), `packaging.dockerfile.base-image`.
A misspelled key leaves its setting off: `with-odoo-requirement: true`, for
example, does not enable the option.

Odood writes only the keys it knows, so a command that changes the file (for
example `odood assembly add-addon` or `add-system-package`) refuses to run
while the file has an unknown key, rather than drop it. Fix a misspelled key,
or upgrade odood if a newer one wrote the key.

Refused, because the value of a known key is wrong:

- a `system-packages` that is not a mapping, a `deb` that is not a list, or
  a `deb` name that is not a valid Debian package name;
- a `packaging` or `packaging.dockerfile` that is not a mapping, or an option
  of them that is not `true` or `false`;
- `packaging.dockerfile.generate` with `layout: flat`;
- a `meta.format-version` that is not a positive integer, or is newer than
  the odood reading it;
- `spec.system-packages` and a top-level `system-packages` that list
  different packages.

---

## Complete example

```yaml
meta:
  format-version: 1                       # written by odood on every save
spec:
  addons-list:
    - generic_mixin                       # shorthand
    - name: generic_tag
    - name: generic_m2o
      source: generic_addons              # explicit source binding
    - name: free_addon
      odoo_apps: true                     # from Odoo Apps (free addons only)
  sources-list:
    - github: crnd-inc/generic-addons
      name: generic_addons
      ref: '18.0'
      commit: a3f9c12bd047               # pinned commit
    - oca: web
      ref: '18.0'
    - github: my/private-repo
      name: private_repo
      ref: '18.0'
      access-group: my_creds
      no-search: true                     # only used for explicitly bound addons
  known-addons:
    - sale
    - account
  layout: standard
system-packages:
  deb:
    - poppler-utils                       # binaries the addons call
packaging:
  changelog: true                         # release writes CHANGELOG.md
  dockerfile:
    generate: true                        # sync and release write the Dockerfile
    with-odoo-requirements: true          # image keeps Odoo's pinned versions
```
