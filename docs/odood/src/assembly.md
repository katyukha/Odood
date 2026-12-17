# Assembly

Assembly is a repository that contains all third-party odoo addons needed for certain server,
that is populated with addons from various sources in semi-automatic way.

The main purpose of assembly is to simplify deployment process to production servers.

Assembly contains `odood-assembly.yml`, the **assembly definition**. Its `spec` section
describes the list of addons and the list of git sources to populate this assembly with; other
sections describe what hosts running the assembly need and what odood produces from it.
All third-party addons will be placed into `dist` directory inside assembly during `sync` operation.

After `spec` is created/updated there is need to run `sync` operation as next step.
The `sync` operation updates assembly with latest versions of addons according to the `spec` definition,
and regenerates the files the [`packaging`](./assembly-spec.md#packaging) section asks for, such as
the `Dockerfile`.

So, after sync is completed, and changes pushed to assembly git repo,
the servers that use this assembly could be updated in single step, by calling command
`odood assembly upgrade` that will do all the job.


## Assembly Spec

The assembly definition is stored in `odood-assembly.yml` in the root directory of the
assembly. Its `spec` section, the part described here, lists what the assembly contains; see
the [Assembly Definition Reference](./assembly-spec.md) for every section and field.

The assembly definition is a [YAML](https://yaml.org/) file that looks like:

```yaml
spec:
  addons-list:
  - name: generic_m2o
  - name: generic_mixin
  - name: generic_tag
  sources-list:
  - url: https://github.com/crnd-inc/generic-addons
    ref: '18.0'
```

Following shortcuts available for sources, to make spec more readable:

```yaml
spec:
  addons-list:
  - name: generic_mixin

  - generic_tag   # Addons could be specified by name only.
  sources-list:
  - github: crnd-inc/generic-addons  # converted to https://github.com/crnd-inc/generic-addons
  - oca: web  # converted to https://github.com/OCA/web
  - crnd: mygroup/my-repo  # converted to ssh://git@gitlab.crnd.pro/mygroup/my-repo
```

### SSH for local development

The `url:`, `github:`, and `oca:` shortcuts produce HTTPS URLs, which is the right default for
CI environments that use token-based authentication (see [Private git sources](#private-git-sources)).
If you prefer SSH on your developer machine — to use your SSH keys and avoid credential prompts —
configure git's built-in URL rewriting once in your global git config:

```bash
git config --global url."git@github.com:".insteadOf "https://github.com/"
git config --global url."git@gitlab.com:".insteadOf "https://gitlab.com/"
```

This transparently rewrites HTTPS URLs to SSH at the `git` level whenever Odood runs
`git clone` or `git fetch`. The assembly definition stays unchanged, so CI keeps working
with HTTPS while you get SSH locally.

### Source naming and addon binding

Sources can be given a `name`, which serves two purposes:
- it allows addons to be explicitly bound to a specific source via the `source` field
- it is used as the credential lookup key when the source is private (see [Private git sources](#private-git-sources))

```yaml
spec:
  addons-list:
  - name: my_addon
    source: my_repo      # fetch only from the source named "my_repo"
  - name: other_addon    # no binding — Odood searches all sources
  sources-list:
  - url: https://github.com/my/repo
    name: my_repo
    ref: 18.0
  - url: https://github.com/other/repo
    ref: 18.0
```

When `source` is set on an addon, Odood will only look for that addon in the named source.
This is useful when multiple sources contain a module with the same name.

### no-search flag

By default, Odood searches every source for each addon that has no explicit `source` binding.
Setting `no-search: true` on a source opts it out of that automatic search — the source is only
used when an addon explicitly references it by name.

```yaml
spec:
  addons-list:
  - name: my_addon
    source: private_repo   # will be fetched; explicit binding bypasses no-search
  - name: shared_addon     # will NOT be found in private_repo (no-search is set)
  sources-list:
  - url: https://github.com/public/repo
    ref: 18.0
  - url: https://github.com/my/private-repo
    name: private_repo
    ref: 18.0
    no-search: true
```

This is useful for large repositories where you want precise control over which addons are pulled,
or for private repositories that should only contribute explicitly listed addons.

### Commit pinning

Odood assemblies support commit pinning that could be used for supply-chain hardening.
A source can be pinned to a specific commit using the `commit` field in source definition.
`ref` is still required — it is used for an efficient single-branch clone, and `commit` is checked
out after the fetch.

```yaml
spec:
  addons-list:
    - name: my_addon
  sources-list:
    - url: https://github.com/my/repo
      ref: 18.0
      commit: a3f9c12bd047  # minimum 12 hex chars
```

Full 40-character SHAs are accepted as well as abbreviated hashes of at least 12 characters.
`commit` without `ref` is not allowed and will be rejected during spec validation.

### Odoo Apps addons

Additionally, it is allowed to download addons from [Odoo Apps](https://apps.odoo.com/apps).
For example, following spec, will download all addons from Odoo Apps. No git sources provided.

```yaml
spec:
  addons-list:
    - name: generic_m2o
      odoo_apps: true
    - name: generic_mixin
      odoo_apps: true
    - name: generic_tag
      odoo_apps: true
```

### Known addons

The `known-addons` list tells Odood about addons that are expected to be present on the target
server but are not managed by this assembly (e.g. modules that ship with Odoo itself, or modules
installed through a separate mechanism). These addons are excluded from dependency validation
during sync, so Odood will not report them as missing dependencies.

```yaml
spec:
  addons-list:
    - name: my_addon
  sources-list:
    - url: https://github.com/my/repo
      ref: 18.0
  known-addons:
    - sale
    - account
    - stock
```

### Assembly layout

The `layout` field controls where synced addons are placed inside the assembly repository.
Two values are supported:

- `standard` *(default)* — addons are placed in the `dist/` subdirectory.
- `flat` — addons are placed directly in the root of the assembly repository.

```yaml
spec:
  addons-list:
    - name: my_addon
  sources-list:
    - url: https://github.com/my/repo
      ref: 18.0
  layout: flat
```

The `flat` layout is useful when the assembly repository itself is used directly as an Odoo
addons path without a `dist/` indirection.

### System packages

Some addons call programs or libraries that Odoo does not need itself, for
example an addon whose manifest lists `external_dependencies: {'bin': ['pdftotext']}`.
List the Debian packages that provide them in `system-packages.deb`, a
top-level key of `odood-assembly.yml` beside `spec`:

```yaml
spec:
  addons-list:
    - name: my_pdf_addon
  sources-list:
    - url: https://github.com/my/repo
      ref: 18.0
system-packages:
  deb:
    - poppler-utils
```

Odood does not work out the package names from the addons' manifests. The
mapping from a binary to a package is up to you, and can differ between
distribution releases.

List real packages, not virtual ones such as `awk` or `mail-transport-agent`.
Odood checks what is installed by package name, so a virtual name is always
reported missing, and every install runs `apt-get` for it again. Name the
package that provides it instead, for example `gawk` or `mawk`.

The list can also be edited from the command line. Both commands take
`--commit` and `--push` like `add-source`:

```bash
odood assembly add-system-package poppler-utils ghostscript
odood assembly remove-system-package ghostscript
```

Removing a package from the list does not uninstall it from servers that
already have it. The `Dockerfile` follows the list on the next
`odood assembly sync`, with
[`packaging.dockerfile.generate: true`](./assembly-spec.md#packaging).

How the packages get installed depends on where the assembly runs:

- **Docker image**: the generated `Dockerfile` installs them before it copies
  the assembly definition and the addons, so Docker rebuilds that layer only when the list
  changes.
- **`odood deploy --assembly-repo`**: runs as root and installs the missing
  packages before linking the assembly.
- **`odood assembly install-system-packages`**: installs the missing packages
  on an existing server. It must be run as root, for example
  `sudo odood assembly install-system-packages`. It changes nothing in the
  project, so it is also safe on a developer's machine.
- **`odood assembly upgrade --install-system-packages`**: installs the packages
  the pulled assembly definition lists before relinking. It must be run as root.
- **`odood assembly link`** never installs anything. On a Debian-based host it
  warns about missing packages and prints the command to install them. On other
  hosts it does not check them.

### Python requirements

`odood assembly link` installs the Python requirements of the assembly's
addons in one `pip install`, together with the assembly's own
`requirements.txt`, the file in the root of the assembly repository. The same
happens when `odood assembly upgrade`, `odood assembly pull --link` or the
generated `Dockerfile` relink the assembly.

To pin a version, list it in the assembly's `requirements.txt`:

```text
# requirements.txt in the assembly root
phonenumbers==8.13.40
```

`--with-odoo-requirements` adds Odoo's own `requirements.txt` to that install,
so pip keeps the versions Odoo pins: a requirement that needs another version
of one of them makes the link fail instead of replacing it. It also puts back
any package installed at another version than Odoo pins, for example one
upgraded by hand on the server. `assembly link`, `assembly upgrade` and
`assembly pull --link` accept it; it cannot be combined with
`--individual-requirements`, whose per-addon installs would be free to move
Odoo's versions again. The generated `Dockerfile` uses it when
`odood-assembly.yml` sets
[`packaging.dockerfile.with-odoo-requirements: true`](./assembly-spec.md#packaging).

**Deprecated:** `requirements.lock.txt`, generated by
`odood assembly sync --generate-lock`. When the file exists, `link` installs
only from it and warns. It will be removed in odood 0.8.0: it freezes the whole
virtualenv it is generated in, including the path of Odoo on that machine, so
it fails on a server where Odoo is installed elsewhere. Delete it, and pin the
versions you need in `requirements.txt` instead.

## Assembly workflow

Typical assembly workflow could be split into two parts:
- Assembly maintenance
- Server operations

The first one includes such operations like:
- Initialization of new assembly
- Management of the assembly definition: its `spec` describes what addons and from what sources have to be included in assembly.
- Assembly synchronization - just pull latest versions of addons defined in spec, and update the assembly repo.

The second one, includes operations to be performed on server side.
These operations includes:
- Configure server to use assembly
- Upgrade server

### Assembly maintenance

To create assembly, we have to have some Odood instance (may be local development instance), that will be used to maintain assembly.
So, let's assume that we have some Odood instance for Odoo 18, and we need to configure it to use assembly. We can initialize assembly as follows:

```bash
odood assembly init
```

This way, odood will create empty assembly for that project.
The generated assembly definition (`odood-assembly.yml`) could look like:

```yaml
spec:
  addons-list: []
  sources-list: []
```

If we want to add new module `my_addon` from `github.com/my/repo` to assembly, then we have to do add following changes in spec (`odood-assembly.yml`):
- Add name of addon in `addons-list` section of `spec`
- Add information about source to fetch this addons from in `sources-list` section of `spec`

So, in result, our spec could look like:

```yaml
spec:
  addons-list:
    - name: my_addon
  sources-list:
    - url: https://github.com/my/repo
      ref: 18.0
```

Instead of editing `odood-assembly.yml` by hand, you can let Odood update the
spec for you:

```bash
# Add the source (one of --url / --github / --oca / --crnd), naming it so addons
# can bind to it:
odood assembly add-source --github my/repo --name my_repo --ref 18.0

# Add the addon, optionally binding it to that source:
odood assembly add-addon my_addon --source my_repo
```

This produces the same spec as the manual edit above. The commands are
idempotent: an addon or source that is already present is skipped with a warning
rather than failing (handy in scripts and CI). Binding an addon to an unknown
`--source` name is still an error. Both commands accept `--commit` /
`--commit-message` / `--push` / `--push-to` to commit and push the change to the assembly definition in
one step.

To change a source that is already in the spec, use `update-source`. It takes
the same options as `add-source`, changes only the values you give, and adds
the source when it is missing:

```bash
# Select the source by name:
odood assembly update-source --name my_repo --ref 18.0.1.2.3

# Or, for a source without a name, by its repository:
odood assembly update-source --oca web --access-group oca
```

Every option you give is written to the source, the URL included. Without
`--name`, the URL options also select the source, and any spelling of the same
repository matches, so this moves an ssh source to https (which credentials
from `ODOOD_ASSEMBLY_<group>_CRED` require):

```bash
odood assembly update-source --url https://github.com/my/private-repo --access-group my_repos
```

Changing the `ref`, or the URL to another repository, drops a pinned `commit`.
When several sources point to one repository, give them names in
`odood-assembly.yml` and select one with `--name`.

For **free** addons distributed through [Odoo Apps](https://apps.odoo.com/apps),
use `--odoo-apps` instead of binding to a source (only free addons can be
downloaded automatically — paid addons require a purchase):

```bash
odood assembly add-addon free_addon --odoo-apps
```

> **Note:** Odood manages `odood-assembly.yml` as a generated file — `add-addon`,
> `add-source`, `update-source` and `upgrade-sources` rewrite it in canonical form. URL
> shortcuts (`github:` / `oca:` / `crnd:`) are expanded to full `url:` values and
> YAML comments are not preserved.

As next step, we have to *sync* the assembly, to make Odood pull latest versions of selected modules from specified sources.
We can do it using following command:

```bash
odood assembly sync
```

After this command, specified addons will be located (updated) in the `dist` folder inside the assembly, ready to commit.
Also, we have to manually add `odood-assembly.yml` to the git index before committing, to make sure the assembly definition is committed too.

Next, we push the assembly to some git repo, and then we can use it on servers.

### Upgrading pinned sources

By default the examples above use a branch name as the source `ref` (e.g. `ref: 18.0`).
`odood assembly sync` will always clone or pull from the tip of that branch.

An alternative is to pin each source to a specific **version tag**:

```yaml
spec:
  addons-list:
    - name: my_addon
  sources-list:
    - url: https://github.com/my/repo
      ref: 18.0.1.2.3   # pinned to a release tag
```

Pinning to a tag makes the assembly fully reproducible — every sync produces the same result — and enables supply-chain hardening with commit pinning. The trade-off is that you must explicitly advance the pin when a new release is available.

`odood assembly upgrade-sources` automates that step. It queries each source's remote for the newest version tag matching the project's Odoo series, updates the spec, and (optionally) commits and pushes:

```bash
# Update and stage the spec, without committing:
odood assembly upgrade-sources

# Update spec, commit and push:
odood assembly upgrade-sources --commit --push
```

Sources whose `ref` is a branch name (e.g. `18.0`) are silently skipped — they are already always-latest and need no upgrade step.

After running `upgrade-sources`, follow up with `odood assembly sync` to pull the new addon versions into the `dist/` directory.

### Server operations

#### Initialize server with assembly
At first, on the server we have to configure it in the way to use already existing assembly (from git repo).
To do this, we have to call command `odood assembly init` specifying git repository to initialize assembly from.
For example:

```bash
odood assembly init --repo <url of git repo with assembly>
```

If the assembly lists [system packages](#system-packages), install them next:

```bash
sudo odood assembly install-system-packages
```

As next step, it is good to link assembly, to ensure all addons from assembly is available on the server.
To do this, we can use following command

```bash
odood assembly link --ual
```

So, after this steps the server is configured to use assembly.

#### Update of server assembly

When server is configured to use assembly, then server management becomes pretty simple - all server updates could be done via single command:

```bash
odood assembly upgrade [--backup]
```

It backs up the databases (with `--backup`), pulls the assembly, relinks addons
and updates the assembly's addons in every database, stopping a running server
for the update and starting it again afterwards. The pull only fast-forwards: it
fails on uncommitted changes in the assembly checkout or on a branch that has
diverged from its upstream. See
[Production deployment — Upgrading](./production-deployment.md#upgrading) for the
exact steps, `--start` and `--skip-errors`.

To also install the [system packages](#system-packages) that the new assembly
version adds, pass `--install-system-packages` (the upgrade must then run as
root). Without it, the relink only warns about them.

To keep the versions Odoo pins while the relink installs the addons' Python
requirements, pass `--with-odoo-requirements`. It also puts back packages
upgraded by hand to Odoo's versions (see
[Python requirements](#python-requirements)).

#### Docker Compose deployments

When running Odoo in Docker Compose, the assembly is baked into the Docker image at build time
rather than cloned on the server. Updates therefore follow a different workflow: build a new image,
stop the running container, run addon updates, restart with the new image.

See [Docker Compose — Upgrading assembly-based deployments](./deployment-docker-compose.md#upgrading-assembly-based-deployments)
for the full workflow including backup, recovery steps, and the recommended Compose service layout.

## Assembly management

There is group of commands designed to deal with assemblies: `odood assembly`.
Run `odood assembly --help` to get more info about available commands.

This group contains following commands:
- `odood assembly init` - allows to initialize assembly (new assembly or clone existing assembly from git)
- `odood assembly use` - allows to configure server to use assembly from specified path. Useful in CI flows.
- `odood assembly status` - show current status of assembly
- `odood assembly sync` - this command synchronizes assembly to actual state. This operation includes following steps done automatically:
  - Clone or update (pull) all git sources listed in spec
  - Remove all addons in `dist` folder of assembly
  - Copy latest versions of addons to `dist` folder
  - Add copied addons to git index of assembly repo
  - Optionally commit changes to assembly git repo
- `odood assembly release` - assign the next assembly version, generate the release
  artifacts, commit them and create the release tag. See [Changelogs and versions](#changelogs-and-versions).
- `odood assembly link` - completely relink this assembly (remove all links to assembly from `custom_addons`, and create new links). This is needed to ensure that only actual assembly addons linked.
- `odood assembly install-system-packages` - install the missing Debian packages listed in `system-packages.deb` (run as root). See [System packages](#system-packages).
- `odood assembly add-addon` / `add-source` / `update-source` - edit the addons and sources of the spec. See [Assembly maintenance](#assembly-maintenance).
- `odood assembly add-system-package` / `odood assembly remove-system-package` - add or remove Debian packages in `system-packages.deb`.
- `odood assembly pull` - fast-forward the assembly repo to its upstream (fails on uncommitted changes or a diverged branch); `--link` relinks addons afterwards.
- `odood assembly upgrade` - simple way to upgrade server that is configured to use assembly.
- `odood assembly upgrade-sources` - scan each source whose `ref` is a version tag and update the spec to the newest matching tag found on the remote. See [Upgrading pinned sources](#upgrading-pinned-sources).
- `odood addons update --assembly` - this option could be used for `odood addons install/update/uninstall` commands to install/update/uninstall addons contained in assembly.

Also, command `odood addons find-installed --format assembly-spec` could be used to generate spec for assembly based on third-party addons installed in specified database(s).
This is useful to migrate already existing Odood project to use assembly instead of multiple repositories.

## Private git sources

Assemblies can clone private git repositories via access tokens.
For each source in spec, it is possible to specify `name` or `access-group`,
that could be used to check environment variables for access credentials to clone specified sources.

For example, if following source defined:

```yaml
spec:
  addons-list:
    - name: my_addon
  sources-list:
    - github: my/private-repo
      ref: 18.0
      commit: a3f9c12bd047   # optional: pin to a specific commit
      access-group: my_repos
```

The same source can be added from the command line:

```bash
odood assembly add-source --github my/private-repo --ref 18.0 --access-group my_repos
```

Odood will check environment variable `ODOOD_ASSEMBLY_my_repos_CRED` for access credentials for this repo.
The format for this variable is: `user:token`; neither part may contain `:`.
Credentials apply to https sources only (not `crnd:`, which expands to ssh).

When a source has both, `ODOOD_ASSEMBLY_<name>_CRED` is checked first, and
`ODOOD_ASSEMBLY_<access-group>_CRED` only when that variable is not set. When
neither is set, Odood looks the source up in `ODOOD_GIT_CREDENTIALS`, which
gives credentials by URL prefix, so one line can cover all the repositories of
an owner, without an `access-group` in the spec (see
[Private dependencies](./development-workflow.md#private-dependencies)).

Note, that in case of [GitHub Actions](https://docs.github.com/en/actions), you have to provide access token for private repo in [GitHub Actions Secrets](https://docs.github.com/en/actions/how-tos/write-workflows/choose-what-workflows-do/use-secrets).
Thus, additionally in CI workflow definition, you have to assign secret to correct environment variable (see [docs](https://docs.github.com/en/actions/how-tos/write-workflows/choose-what-workflows-do/use-secrets#using-secrets-in-a-workflow)).

## Changelogs and versions

An assembly is versioned by git tags, and `odood assembly release` is what
assigns a version. `sync` only updates content — it never bumps a version,
because at sync time there is nothing to tag yet: on a PR-based flow the tag
cannot exist until the branch is merged, and two PRs branched from the same
point would otherwise both claim the same number.

A release assigns the version once and writes it into every artifact it
regenerates from that single value, so the tag, the changelog and the Docker
image label cannot disagree. Which artifacts the assembly keeps is set in
[`packaging`](./assembly-spec.md#packaging) in `odood-assembly.yml`:

```yaml
packaging:
  changelog: true
  dockerfile:
    generate: true
```

```bash
odood assembly release --push
```

This creates a tag named after the new version, and generates in the root
directory of the repo:
- `CHANGELOG.md` - full changelog, with the new release section prepended
  (`packaging.changelog`).
- `CHANGELOG.latest.md` - changelog of the latest release only
  (`packaging.changelog`).
- `VERSION` - the assembly version, **if the file already exists** (see below).
- `Dockerfile`, `ADDONS.md`, `ADDONS.csv`, when `packaging` asks for them.

**Note**, that recommended flow for update process is to create separate branch for each update, and apply each update with merge request.

### Version

The version of an assembly is its latest release tag, in the format
`<odoo major>.<odoo minor>.<major>.<minor>.<patch>` — for example `18.0.1.2.3`.
`odood assembly status` reports it.

Following rules are applied to generate new repo version:
- Odoo serie (`<odoo major>.<odoo minor>`) will be set to project's Odoo version
- If some addons were deleted, then **major** version part will be increased
- If new addon added to assembly, **minor** version part will be increased (an addition is not breaking)
- If some of assembly addons changed **major** part, then **major** version part of assembly will be increased.
- If some of assembly addons changed **minor** part, then **minor** version part will be increased
- All other cases will increase **patch** part of assembly version.

### The `VERSION` file

Tags are the source of truth, but an assembly is often consumed outside its git
repo — as an archive, or as a Docker image — where tags are not available.
For those cases Odood can also keep the version in a `VERSION` file at the root
of the assembly.

The file is optional: **its presence is the opt-in**. If the assembly has a
`VERSION` file, every release updates it. If it does not, none is created
unless `packaging.version-file` is `true`. Once a release tag exists, the tag
decides the version, whatever the file says.

Assemblies created before tag-based releases keep working with no migration
step: when there is no tag yet, the first release reads `VERSION` to know what
version to bump from, and tags from there.

### CHANGELOG.md

The changelog file contains information about each update of assembly, that includes:
- Update version
- Update date
- Addons added (name and version of each addon)
- Addons removed (name of each addon)
- Addons updated (name, old_version, new_version for each addon, or `(translations)` when only its translations changed)
- Notable changes (if updated addon has list of notable changes for specific versions)

#### Sample changelog

Below is example of changelog generated by Odood during *assembly release* operation:

```md
# Changelog

## Release 18.0.2.0.0 (2025-Dec-23 19:18:33)

### Added addons

- `my_new_addon` (18.0.0.1.0)

### Removed addons

- `my_old_addon`

### Updated addons

- `some_addon` (18.0.1.2.1 -> 18.0.1.3.0)

### Notable changes

#### Addon `some_addon`

##### Version 1.3.0
- Some new useful feature added. Now users should be happy.

## Release 18.0.1.0.1 (2025-Dec-20 12:11:38)

### Updated addons

- `some_addon` (18.0.1.2.0 -> 18.0.1.2.1)
```

#### Notable changes

The idea for this section is to provide list of changes that could be interesting for end users.
For example, it could contain information about some feature implemented or some breaking changes.

This feature expects that addon developers provide information about notable changes of addon in following way:
- addon must contain directory `changelog` that will store changelogs for this addon
- for each version of addon that has *notable changes*, file `changelog/changelog.X.Y.Z.md` have to be added (here `X` - major version of module, `Y` - minor version of module, `Z` - patch version of module; Odoo serie is not taken into account). This file should contain description of notable changes in MarkDown format.
- **note**, there is limitation for only `h6` headers in `changelog/changelog.X.Y.Z.md` files, because all headers larger than `h6` will be used in final assembly changelog.

For example (in context of example above (*Sample changelog*)), we have to add `changelog/changelog.1.3.0.md` file inside root directory of module `some_addon` with following content:

```md
- Some new useful feature added. Now users should be happy.
```

### CHANGELOG.latest.md

This file in same format as `CHANGELOG.md`, but contains only info from last update.

### Previewing changes before release

Two ways to see the pending changelog before any version is assigned:

- `odood assembly release --dry-run` prints the rendered changelog section to
  stdout, without writing, committing or tagging anything.
- `odood assembly sync --changelog-preview` writes the pending changes into
  `CHANGELOG.md` under an `## Unreleased` heading, so an update branch can
  carry the changelog in its diff (for example, for review in a merge
  request). Re-running the sync replaces the section with the current state;
  unstaged hand edits to the changelog are refused, not overwritten (staged
  changes are taken as the preview's own output).

No cleanup is needed for the `## Unreleased` section: a release with
`packaging.changelog` regenerates the changelog from the last release,
replacing it with the released section. Without `packaging.changelog` the
section stays in `CHANGELOG.md` after the release, so the preview warns.


## Upgrading from odood 0.7.1

An `odood-assembly.yml` written for odood 0.7.1 loads unchanged, and the options of
`odood assembly sync` and `release` that 0.7.2 deprecates still work, with a warning.
Nothing has to change at once; the steps below move an assembly to what odood 0.8.0
requires.

1. **Upgrade odood wherever it works on the assembly**: CI images, servers, other
   tools. odood 0.7.1 ignores the sections added in 0.7.2, and drops them when it
   saves the file (`add-addon`, `add-source`, `upgrade-sources`).

2. **Fix the keys odood warns about.** odood 0.7.2 names the keys it does not know
   in the file, usually typos such as `access_group` for `access-group`. Commands
   that save the file refuse to run while it has them.

3. **Choose the generated files in the file, not on the command line.** Add a
   [`packaging`](./assembly-spec.md#packaging) section, then drop the options from
   the CI commands:

   | Option | Key in `packaging` |
   |---|---|
   | `release --changelog` | `changelog: true` |
   | `release --version-file` | `version-file: true` |
   | `--addons-list-md` | `addons-list-md: true` |
   | `--addons-list-csv` | `addons-list-csv: true` |
   | `--dockerfile` | `dockerfile.generate: true` |

   ```yaml
   packaging:
     changelog: true
     addons-list-md: true
     dockerfile:
       generate: true
   ```

   The keys apply to `sync` and to `release` alike: an assembly that passed
   `--dockerfile` to `release` only now gets its Dockerfile and addon lists
   regenerated by `sync` too. A Dockerfile is refused for `layout: flat`.

4. **Replace the requirements lock.** Delete `requirements.lock.txt` and drop
   `--generate-lock`: while the file exists, `link` installs from it alone. Pin the
   versions you need in the assembly's `requirements.txt`, and link with
   `--with-odoo-requirements` (`assembly link`, `upgrade`, `pull --link`), or set
   `packaging.dockerfile.with-odoo-requirements: true` for the Docker image. See
   [Python requirements](#python-requirements).

5. **List the Debian packages the addons need** in
   [`system-packages`](#system-packages), instead of installing them by hand on each
   server and in the Dockerfile. On an existing server, install them once with
   `sudo odood assembly install-system-packages`, or as part of an upgrade with
   `sudo odood assembly upgrade --install-system-packages`.

## Sample CI configuration to build/update assemblies automatically

Usually assemblies require CI to update modules automatically or semi-automatically.

### Build assembly on GitHub CI

Sample GitHub Actions workflow configuration, that will build assembly automatically:

```yaml
name: Sync assembly
on:
  push:
    branches:
      - '18.0-*'
  workflow_dispatch:

jobs:
  sync-assembly:
    name: Sync assembly
    if: "!contains(github.event.head_commit.message, '[SYNC] Assembly synced')"
    runs-on: ubuntu-latest
    strategy:
      fail-fast: true
    permissions:
      contents: write
      pull-requests: write
    container:
      image: ghcr.io/katyukha/odood/odoo/18.0:latest
    steps:
      - uses: actions/checkout@v4
        with:
          # --changelog-preview measures changes since the last release tag.
          fetch-depth: 0

      - name: Add current directory as safe directory for git
        run: git config --global --add safe.directory "$(pwd)"

      - name: Sync assembly
        run: |
          odood --config-from-env -v -d assembly -p . sync \
            --changelog-preview \
            --commit \
            --commit-user='Github Action' \
            --commit-email='github-action@odood.dev' \
            --push
```

With `packaging.dockerfile.generate: true` in `odood-assembly.yml`, every sync generates (or
regenerates) a `Dockerfile` in the assembly repository root:

```yaml
packaging:
  dockerfile:
    generate: true
```

This Dockerfile copies the assembly definition and the synced `dist/` directory into the image and
runs `odood assembly use` and `odood assembly link` — it is what enables building a Docker image
from the assembly.

The `--changelog-preview` flag writes the pending changelog under an
`## Unreleased` heading, so the update branch carries it in the pull-request
diff — see [Previewing changes before release](#previewing-changes-before-release).

Note that this workflow only syncs content — it does not assign a version.
Releasing is a separate step, see [Release the assembly on GitHub CI](#release-the-assembly-on-github-ci).

This workflow runs on all branches matching `18.0-*`. Usual flow:
1. Create a new branch `18.0-update`
2. Wait for the job to complete
3. Create a pull request
4. Review and merge the pull request
5. Delete the `18.0-update` branch (or configure automatic stale-branch deletion)

#### Semi-automatic update cycle (recommended)

The workflow above commits directly to the current branch.
For a more controlled flow that requires human review before merging, use a separate
workflow that creates a PR automatically:

```yaml
name: Init assembly sync
on: workflow_dispatch

jobs:
  init-assembly-sync:
    name: Init assembly sync
    runs-on: ubuntu-latest
    permissions:
      contents: write
      pull-requests: write
    container:
      image: ghcr.io/katyukha/odood/odoo/18.0:latest
    env:
      # Credentials for private repos (if needed):
      # ODOOD_ASSEMBLY_myrepo_CRED: "x-access-token:${{ secrets.MY_REPO_PAT }}"
    steps:
      - uses: actions/checkout@v4
        with:
          # --changelog-preview measures changes since the last release tag.
          fetch-depth: 0

      - name: Add current directory as safe directory for git
        run: git config --global --add safe.directory "$(pwd)"

      - name: Stop while an update is pending
        run: |
          if git ls-remote --exit-code --heads origin 18.0-assembly-update > /dev/null; then
            echo "::error::Branch 18.0-assembly-update exists: merge or close its pull request and delete the branch, then run again."
            exit 1
          fi

      - name: Use current repo as assembly
        run: odood -v -d --config-from-env assembly use .

      - name: Sync assembly
        run: |
          odood -v -d --config-from-env assembly sync \
            --changelog-preview \
            --commit \
            --commit-user='Github Action' \
            --commit-email='github-action@odood.dev' \
            --push-to=18.0-assembly-update \
            --fail-nothing-to-commit

  create-pull-request:
    name: Create assembly sync PR
    runs-on: ubuntu-latest
    needs: init-assembly-sync
    permissions:
      contents: read
      pull-requests: write
    env:
      GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
    steps:
      - run: |
          gh label create auto-update \
            --repo "$GITHUB_REPOSITORY" \
            --description "Automatic update" \
            --force
          gh pr create \
            --repo "$GITHUB_REPOSITORY" \
            --draft \
            --title="Automatic assembly update" \
            --body="Automatic assembly update" \
            -l auto-update \
            -B 18.0 -H 18.0-assembly-update
```

The first step stops the workflow while `18.0-assembly-update` exists: each sync starts
again from `18.0`, so its commit cannot be pushed on top of the branch of an earlier run.
Merge or close that pull request first, and delete the branch. With *Automatically delete
head branches* enabled in the repository settings, merging deletes it.

Key flags used in the sync step:
- `--push-to=18.0-assembly-update` — pushes to a dedicated update branch instead of the current one.
- `--fail-nothing-to-commit` — exits non-zero if no addons changed, preventing a no-op PR.
- `--changelog-preview` — writes the changelog preview in the same commit as the synced addons
  and, with `packaging.dockerfile.generate`, the Dockerfile. The push is made with `GITHUB_TOKEN`, which does not trigger other workflows, so
  the `Sync assembly` workflow above does not run on the update branch.
- `assembly use .` — attaches the checked-out assembly to the image's Odood project (saved in its
  `odood.yml`), so the following `assembly` commands need no `-p .`.

Triggering this workflow creates a draft PR from `18.0-assembly-update` into `18.0`.

#### Private repo notes

In case when private repo have to be added to assembly, following additional steps have to be applied:
1. Specify credentials for private repo (usually system user + access token) in [GitHub Actions Secrets](https://docs.github.com/en/actions/how-tos/write-workflows/choose-what-workflows-do/use-secrets)
2. On *Sync assembly* step, assign variable `ODOOD_ASSEMBLY_accessgroup_CRED` value in format `user:password` that is fetched from action's secrets, where `accessgroup` is value specified in `access-group` or `name` property of corresponding git source

All the rest will be handled by Odood.

For example, in case when private git source is hosted on github, the *Sync assembly* step may look like:

```yaml
      - name: Sync assembly
        env:
            ODOOD_ASSEMBLY_myrepo_CRED: "x-access-token:${{ secrets.GH_MY_REPO_PAT }}"
        run: |
          odood --config-from-env -v -d assembly -p . sync \
            --commit \
            --commit-user='Github Action' \
            --commit-email='github-action@odood.dev' \
            --push
```

It is expected, that assembly contains git-source named `myrepo` or that has `access-group` equal to `myrepo`.
Also, it is expected that access-token for this git repo added to [GitHub Actions Secrets](https://docs.github.com/en/actions/how-tos/write-workflows/choose-what-workflows-do/use-secrets) under name `GH_MY_REPO_PAT`

### Release the assembly on GitHub CI

Once a sync has been merged into the stable branch, a second workflow assigns
the version and creates the tag:

```yaml
name: Release assembly
on:
  push:
    branches:
      - '18.0'
  workflow_dispatch:

jobs:
  release-assembly:
    name: Release assembly
    runs-on: ubuntu-latest
    permissions:
      contents: write
    container:
      image: ghcr.io/katyukha/odood/odoo/18.0:latest
    steps:
      - uses: actions/checkout@v4
        with:
          # Version resolution needs the history back to the last release tag.
          fetch-depth: 0

      - name: Add current directory as safe directory for git
        run: git config --global --add safe.directory "$(pwd)"

      - name: Use current repo as assembly
        run: odood -v -d --config-from-env assembly use .

      - name: Release assembly
        run: |
          odood -v -d --config-from-env assembly release \
            --commit-user='Github Action' \
            --commit-email='github-action@odood.dev' \
            --push
```

`fetch-depth: 0` matters: until the first release tag exists, the previous
release point is found by walking the history, so a shallow clone is refused.
Later releases compare against the latest tag, which is fetched if the clone
lacks it. On GitLab CI the
equivalent is `GIT_DEPTH: 0`. What is needed is the commit graph, not old file
contents — on large assemblies add `filter: blob:none` to the checkout to keep
the full history while historical file contents are downloaded only on demand
(on GitLab CI: `GIT_FETCH_EXTRA_FLAGS: --filter=blob:none`). The release
commit and the tag are pushed to the stable branch, so the job needs write
access to it.

The working tree has to be clean when the release runs — commit the sync first
(in the same job, run the sync with `--commit`) so the tag points at exactly the
content the version was computed from.

`--commit-user` and `--commit-email` give the git identity of the release commit
and of the tag. The Odood image has no git identity of its own, so a CI job
needs them.

If nothing changed since the last release, the command reports that and exits
successfully; add `--fail-nothing-to-release` to make that an error instead.
If a release was tagged but its push failed, run the release again: it pushes
the release tagged at HEAD.

#### Releasing a Docker image

Once `odood assembly release --push` has pushed a release tag, a second workflow
builds a multi-architecture Docker image from that tag and publishes it to GHCR:

```yaml
name: Build release image
on:
  push:
    tags:
      - '18.0.*'
  workflow_dispatch:

jobs:
  build-and-push-docker-image:
    env:
      REGISTRY: ghcr.io
      IMAGE_NAME: ${{ github.repository }}
    permissions:
      contents: read
      packages: write
      attestations: write
      id-token: write
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Log in to the Container registry
        uses: docker/login-action@v3
        with:
          registry: ${{ env.REGISTRY }}
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - name: Extract metadata (tags, labels) for Docker
        id: meta
        uses: docker/metadata-action@v5
        with:
          images: ${{ env.REGISTRY }}/${{ env.IMAGE_NAME }}
          tags: |
            type=ref,event=tag
            type=match,pattern=(\d+\.\d+\.\d+\.\d+)\.\d+,group=1

      - name: Set up QEMU
        uses: docker/setup-qemu-action@v3

      - name: Set up Docker Buildx
        uses: docker/setup-buildx-action@v3

      - name: Build and push Docker image
        id: push
        uses: docker/build-push-action@v6
        with:
          push: true
          platforms: linux/amd64,linux/arm64
          tags: ${{ steps.meta.outputs.tags }}
          labels: ${{ steps.meta.outputs.labels }}

      - name: Generate artifact attestation
        uses: actions/attest-build-provenance@v1
        with:
          subject-name: ${{ env.REGISTRY }}/${{ env.IMAGE_NAME }}
          subject-digest: ${{ steps.push.outputs.digest }}
          push-to-registry: true
```

The image is built from the tagged commit, which already contains everything the
release generated: the synced `dist/`, the changelog, and the Dockerfile whose
`org.opencontainers.image.version` label matches the tag.

The `metadata-action` step derives two image tags from the release tag
(e.g. `18.0.1.2.3`):
- **Full version** (`18.0.1.2.3`) — pinned; use this in `docker-compose.yml` for reproducibility and rollback.
- **Minor version** (`18.0.1.2`) — floating; always points to the latest patch of that minor version.

Multi-arch builds (`linux/amd64,linux/arm64`) require QEMU and Docker Buildx.
Remove the `platforms` line if you only need `amd64`.

**Note on triggering:** a tag pushed with the default `GITHUB_TOKEN` does not
trigger other workflows — GitHub suppresses events from that token to prevent
workflow loops. So after the "Release assembly" workflow pushes the tag, either
run this workflow manually (`workflow_dispatch`, choosing the release tag as the
ref), or make the release workflow check out with a personal access token, so
that its pushes do emit events:

```yaml
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
          token: ${{ secrets.RELEASE_PAT }}
```

#### Full release cycle

```
1. Trigger "Init assembly sync" (workflow_dispatch)
      → syncs addons, regenerates the Dockerfile and the changelog preview,
        commits, pushes to 18.0-assembly-update, opens draft PR
2. Review and merge the PR to 18.0
3. "Release assembly" fires on the push to 18.0
      → computes the next version from the changes since the last release tag,
        generates changelog / VERSION / Dockerfile, commits, tags and pushes
4. "Build release image" fires on the tag push (or is triggered manually — see
   the note on triggering above)
      → builds and pushes the multi-arch Docker image tagged with the version
5. Deploy using the upgrade workflow:
      → see Upgrading assembly-based deployments in Docker Compose docs
```

### Build assembly on GitLab CI

Sample GitLab CI configuration, that will build assembly automatically:

```yaml
build_assembly_on_commit:
    image: ghcr.io/katyukha/odood/odoo/18.0:latest
    before_script:
        # Add current directory as safe, thus allowing git operations in this dir.
        - git config --global --add safe.directory "$(pwd)"

    script:
        # Create temporary branch to allow push work from Odood
        - git checkout -b 18.0-tmp-assembly
        # Do assembly sync
        - odood --config-from-env assembly -p . sync --commit --commit-user="GitLab Bot" --commit-email="gitlab-bot@odood.dev" --push --push-to "$CI_COMMIT_BRANCH"

    except:
        variables:
            # Do not run package on commits created by packager itself
            - $CI_COMMIT_MESSAGE =~ /\[SYNC\] Assembly synced/
        refs:
            # Do not run job for stable branches
            - "18.0"
    only:
        refs:
            - branches
```

Note, that it is required to allow gitlab-ci-token to push changes back to project.
This have to be configured in repository settings (CI/CD Settings -> Job token permissions)

Usually, it is required to create new branch to run build job.
