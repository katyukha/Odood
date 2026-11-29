module odood.lib.assembly.assembly;

/** This module contains utilities to manage assemblies.
  **/

private import std.exception: enforce;
private import std.format: format;
private import std.logger: infof, errorf, warningf, tracef;
private import std.typecons: Nullable, nullable, tuple;
private import std.array: empty, join, array, split, assocArray;
private import std.algorithm: map, filter, canFind, uniq, startsWith, maxElement;
private import std.range: chain;
private import std.regex: replaceFirst, regex;
private import std.string: strip, splitLines;

private import dyaml;
private import thepath: Path;
private import darktemple: renderFile;
private import versioned: Version, VersionPart;

private import odood.lib.assembly.exception:
    OdoodAssemblyException,
    OdoodAssemblyInvalidSpecException,
    OdoodAssemblyNothingToCommitException;
private import odood.lib.assembly.spec;
private import odood.lib.assembly.definition: enforceDockerfileLayout;
private import odood.lib.assembly.unknown_keys: warnUnknownKeys;
private import odood.lib.assembly.source_provider: AssemblySourceProviderInterface;
private import odood.lib.assembly.source_env: resolveSourceGitEnv;
private import odood.git: GitURL, gitClone, GitRepository, GitRemote, GIT_REF_WORKTREE, isGitRepo;
private import odood.utils.odoo.serie: OdooSerie;
private import odood.utils.odoo.std_version: OdooStdVersion;
private import odood.utils.addons.addon;
private import odood.utils.addons.addon_list:
    addonListRows, renderMarkdownTable, renderCsv;
private import odood.lib.addons.repository: AddonRepository, PrepareReleaseResult;
private import odood.lib.addons.changes: AddonRepositoryChanges;
private import odood.lib.deb: debMissingPackages, debInstallPackages;

public import odood.lib.assembly.spec: AssemblySpec, AssemblySpecSource, AssemblySpecAddon;
public import odood.lib.assembly.definition: AssemblyDefinition;
public import odood.lib.assembly.system_packages: AssemblySystemPackages;
public import odood.lib.assembly.packaging: AssemblyPackaging, AssemblyDockerfileSettings;

/// Result of upgrading a single assembly source ref
struct SourceUpgradeResult {
    string source_name;
    string old_ref;
    string new_ref;
    bool changed;
}

// Path to version file in assembly repo
package(odood) immutable ASSEMBLY_VERSION_PATH = Path("VERSION");

// Path to requirements lock file in assembly repo
package(odood) immutable ASSEMBLY_REQUIREMENTS_LOCK = Path("requirements.lock.txt");

// Paths to generated addon-list files in the assembly repo
package(odood) immutable ASSEMBLY_ADDONS_MD_PATH = Path("ADDONS.md");
package(odood) immutable ASSEMBLY_ADDONS_CSV_PATH = Path("ADDONS.csv");


class Assembly {
    private AssemblyDefinition _definition;  // what the assembly is: all sections of odood-assembly.yml
    private Path _path;  // assembly root directory
    private OdooSerie _serie;      // target Odoo serie
    private AssemblySourceProviderInterface _source_provider;  // materializes sources/addons
    private AddonRepository _repo = null;
    private const string[string] _git_env;  // applied to git operations on the assembly repo

    /** An assembly repository at `path`: the definition of the assembly,
      * plus what is needed to work on a copy of it.
      *
      * Params:
      *     git_env = additional environment variables for every git operation
      *         on the assembly's own repository (credentials, commit identity),
      *         as GitRepository takes them. Sources use their own credentials.
      **/
    this(in Path path, AssemblyDefinition definition, in OdooSerie serie,
            AssemblySourceProviderInterface source_provider,
            in string[string] git_env=null) {
        _serie = serie;
        _source_provider = source_provider;
        _definition = definition;
        _path = path;
        _git_env = git_env.dup;
    }

    /// ditto, from a loaded `odood-assembly.yml`.
    this(in Path path, in Node yaml_data, in OdooSerie serie,
            AssemblySourceProviderInterface source_provider,
            in string[string] git_env=null) {
        this(path, readDefinition(yaml_data), serie, source_provider, git_env);
    }

    /// Spec for this assembly: what it contains (`spec`)
    @property spec() const => _definition.spec;

    /// System packages any host running the assembly needs (`system-packages`)
    @property system_packages() const => _definition.system_packages;

    /// What odood produces from the assembly (`packaging`)
    @property packaging() const => _definition.packaging;

    /// Path where configuration is located
    @property path() const => _path;

    /// Odoo serie for this assembly
    @property serie() const => _serie;

    /// Compute spec path
    @property spec_path() const => _path.join("odood-assembly.yml");

    /// Dist path (where assembly addons located)
    @property dist_dir() const {
        final switch(_definition.spec.layout) {
            case AssemblyLayout.STANDARD:
                return _path.join("dist");
            case AssemblyLayout.FLAT:
                return _path;
        }
    }

    /// Changelog path
    @property changelog_path() const => _path.join("CHANGELOG.md");

    /// Changelog path
    @property changelog_latest_path() const => _path.join("CHANGELOG.latest.md");

    /// Path to repo version file
    @property version_path() const => _path.join(ASSEMBLY_VERSION_PATH);

    /// Git repository instance for this assembly
    @property repo() {
        if (!_repo) {
            enforce!OdoodAssemblyException(
                isGitRepo(_path),
                "This assembly does not have initialized git repo!");
            _repo = new AddonRepository(_path, _git_env);
        }
        return _repo;
    }

    /** Initialize git repository for this assembly
      **/
    private void initializeRepo() {
        _repo = new AddonRepository(GitRepository.initialize(_path, _git_env));
    }

    /* Read a loaded odood-assembly.yml to work with, warning about the keys
     * this odood does not know. */
    private static AssemblyDefinition readDefinition(in Node root) {
        auto definition = AssemblyDefinition(root);
        warnUnknownKeys(AssemblyDefinition.unknownKeys(root));
        auto deprecated_keys = AssemblyDefinition.deprecatedKeys(root);
        if (deprecated_keys.length > 0)
            warningf(
                "Assembly: Keys in a deprecated place in the assembly definition " ~
                "(odood-assembly.yml), read until odood 0.8.0: %s. Move them to " ~
                "the top level, or run a command that edits the file " ~
                "(e.g. 'odood assembly add-system-package'), which moves them.",
                deprecated_keys.join(", "));
        return definition;
    }

    /** Try to load asembly spec from specified location
      **/
    static Assembly maybeLoad(in Path path, in OdooSerie serie,
            AssemblySourceProviderInterface source_provider,
            in string[string] git_env=null) {
        if (path.exists && path.isFile) {
            dyaml.Node assembly_spec = dyaml.Loader.fromFile(path.toString()).load();
            return new Assembly(path.parent, assembly_spec, serie, source_provider, git_env);
        } else if (path.exists && path.isDir && path.join("odood-assembly.yml").exists) {
            auto load_path = path.join("odood-assembly.yml");
            Node assembly_spec = dyaml.Loader.fromFile(load_path.toString()).load();
            return new Assembly(path, assembly_spec, serie, source_provider, git_env);
        }
        return null;
    }

    /** Load the assembly at `path`: its definition and repository
      **/
    static Assembly load(in Path path, in OdooSerie serie,
            AssemblySourceProviderInterface source_provider,
            in string[string] git_env=null) {
        auto assembly = maybeLoad(path, serie, source_provider, git_env);
        enforce!OdoodAssemblyException(
            assembly !is null,
            "Cannot find and load the assembly definition (odood-assembly.yml) at %s!".format(path));
        return assembly;
    }

    /** Generate YAML configuration for this  assembly
      **/
    auto toYAML() const {
        return _definition.toYAML;
    }

    /** Save the assembly definition (`odood-assembly.yml`).
      *
      * Throws: `OdoodAssemblyException` when the file it would overwrite has
      * keys this odood does not know (a typo, or keys from a newer odood):
      * saving writes only known keys, so it would drop them.
      **/
    void save() const {
        if (spec_path.exists) {
            auto existing = dyaml.Loader.fromFile(spec_path.toString).load();
            // Refuses a file this odood cannot read, a newer format included.
            cast(void) AssemblyDefinition(existing);
            auto unknown = AssemblyDefinition.unknownKeys(existing);
            enforce!OdoodAssemblyException(
                unknown.length == 0,
                ("Cannot save the assembly definition (odood-assembly.yml) at %s: " ~
                 "it has keys this odood does not know, which saving would " ~
                 "drop: %s. Fix or remove them, or upgrade odood if a newer " ~
                 "one wrote them.").format(_path, unknown.join(", ")));
        }

        auto dumper = dyaml.dumper.dumper();
        dumper.defaultCollectionStyle = dyaml.style.CollectionStyle.block;

        auto out_file = spec_path.openFile("w");
        scope (exit) out_file.close();

        infof("Saving the assembly definition at %s ...", _path);
        dumper.dump(out_file.lockingTextWriter, toYAML);
        infof("Assembly definition saved at %s", _path);
    }

    /** Initialize new assembly
      **/
    static Assembly initialize(in Path path, in OdooSerie serie,
            AssemblySourceProviderInterface source_provider,
            in string[string] git_env=null) {
        infof("Initializing Odood Assembly at %s ...", path);
        Assembly assembly = new Assembly(path, AssemblyDefinition.init, serie, source_provider, git_env);
        assembly.save();

        infof("Initializing git repository for Odood Assembly at %s ...", path);
        assembly.path.join(".gitignore").writeFile(
            renderFile!("templates/assembly/gitignore.tmpl", assembly));
        assembly.initializeRepo();
        assembly.repo.createBranch(assembly.serie.toString);
        assembly.repo.add(assembly.path.join(".gitignore"));
        assembly.repo.add(assembly.spec_path);
        assembly.repo.commit("Assembly initialized");
        infof("Odood Assembly at %s initialized  successfully", path);
        return assembly;
    }

    /// ditto
    static Assembly initialize(in Path path, in OdooSerie serie,
            AssemblySourceProviderInterface source_provider, in GitURL git_url,
            in string[string] git_env=null) {
        auto repo = gitClone(
                repo: git_url,
                dest: path,
                branch: serie.toString,  // Assembly repo must conform branch naming standards
                env: git_env,
        );
        enforce!OdoodAssemblyException(
            repo.path.join("odood-assembly.yml").exists,
            "Cannot find the assembly definition (odood-assembly.yml) in this repo (%s)".format(
                git_url.toString));
        return load(repo.path, serie, source_provider, git_env);
    }

    /** Scan sources for available addons.
      * This method will return mapping with source[hashString][addon.name] -> addon
      **/
    package(odood) auto scanSources() {
        OdooAddon[string][string] res;
        foreach(source; spec.sources) {
            auto source_path = _source_provider.resolveSource(source, serie);
            res[source.hashString] = findAddons(source_path, recursive: true).map!((a) => tuple(a.name, a)).assocArray;
        }
        return res;
    }

    /** Sync addons for assembly
      *
      * This method will copy addons from assembly
      **/
    package(odood) void syncAddons() {
        // Cleanup old addons
        // TODO: try to make it parallel
        infof("Assembly: Clenaning addons before syncing...");
        foreach(p; dist_dir.walk) {
            /* Here we have to remove any directory inside dist folder.
             * Except those ones started with '.'.
             * This is needed to ensure the dist directory is clear before sync.
             */
            if (p.isOdooAddon || (p.isDir && !p.baseName.startsWith("."))) {
                repo.remove(
                    path: p,
                    recursive: true,
                    force: true,
                    ignore_unmatch: true,
                );
                // path still exists (for example it was not in git index,
                // remove it to ensure clean state.
                if (p.exists)
                    p.remove();
            }
        }
        infof("Assembly: addons cleanded successfully.");

        // Copy new addons
        infof("Assembly: Syncing addons...");
        const auto sourceScanRes = scanSources();
        string[] missing_addon_names = [];
        foreach(addon; _definition.spec.addons) {
            infof("Assembly: Syncing addon %s ...", addon);
            if (addon.from_odoo_apps) {
                auto addon_path = _source_provider.resolveExternalAddon(addon, serie);
                addon_path.copyTo(dist_dir.join(addon.name));
                repo.add(dist_dir.join(addon.name));
                infof("Assembly: Addon %s synced from Odoo Apps.", addon);
            } else if (addon.source_name) {
                auto source = spec.getSource(addon.source_name);
                enforce!OdoodAssemblyException(
                    !source.isNull,
                    "Cannot find source %s for addon %s!".format(addon.source_name, addon));

                if (addon.name !in sourceScanRes[source.get.hashString]) {
                    errorf("Assembly: Cannot find addon %s!", addon);
                    missing_addon_names ~= addon.name;
                } else {
                    auto s_addon = sourceScanRes[source.get.hashString][addon.name];
                    s_addon.path.copyTo(dist_dir.join(addon.name));
                    repo.add(dist_dir.join(addon.name));
                    infof("Assembly: Addon %s synced.", addon);
                }
            } else {
                bool addon_found = false;
                foreach(source; spec.sources) {
                    if (source.no_search)
                        // Skip source, that should not be used to search for addons.
                        continue;

                    if (addon.name !in sourceScanRes[source.hashString])
                        continue;

                    auto s_addon = sourceScanRes[source.hashString][addon.name];
                    s_addon.path.copyTo(dist_dir.join(addon.name));
                    repo.add(dist_dir.join(addon.name));
                    addon_found = true;
                    break;
                }
                if (addon_found) {
                    infof("Assembly: Addon %s synced.", addon);
                } else {
                    errorf("Assembly: Cannot find addon %s!", addon);
                    missing_addon_names ~= addon.name;
                }
            }
        }
        enforce!OdoodAssemblyException(
            missing_addon_names.empty,
            "Cannot find addons:\n%s".format(missing_addon_names.join("\n")));
        infof("Assembly: All addons synced.");
    }

    /** Validate that every assembly addon's dependencies are satisfiable
      * (by the provided system addons, other assembly addons, or the spec's
      * known-addons list).
      *
      * Project-free: the caller supplies the names of addons the target Odoo
      * instance provides. A `ProjectAssembly` passes the project's system
      * addons; a standalone packager may source that list from a bundled
      * per-serie manifest or an Odoo checkout.
      *
      * Params:
      *    system_addons = names of addons provided by the target Odoo instance
      *        (core plus any always-available addons).
      **/
    void validateAddonsDependencies(in string[] system_addons) const {
        auto assembly_addons = findAddons(dist_dir);
        auto available_addons = chain(
                system_addons,
                assembly_addons.map!((a) => a.name),
                spec.known_addons)
            .uniq.array;

        string[] missing_dependencies;
        foreach(addon; assembly_addons)
            foreach(dep; addon.manifest.dependencies)
                if (!available_addons.canFind(dep))
                    missing_dependencies ~= "%s (required by %s)".format(
                        dep, addon.name);

        enforce!OdoodAssemblyException(
            missing_dependencies.empty,
            "Cannot find following dependencies:\n%s".format(
                missing_dependencies.join("\n")));
    }

    /** Install the Debian packages from `system-packages.deb` that this host
      * lacks. Needs root; does nothing when none are missing.
      **/
    void installSystemPackages() const {
        auto missing = debMissingPackages(system_packages.deb);
        enforce!OdoodAssemblyException(
            !missing.isNull,
            "Cannot install the assembly's Debian packages: this host has no dpkg.");
        if (missing.get.empty) {
            infof("Assembly: All system packages are installed.");
            return;
        }
        infof("Assembly: Installing system packages: %s", missing.get.join(", "));
        debInstallPackages(missing.get);
    }

    /** Version of the most recent release.
      *
      * Release tags win; the `VERSION` file counts only while there is none.
      *
      * Params:
      *     include_remote = also consider tags that exist only on the remote
      *         (a `git ls-remote`).
      *
      * Returns: null when the assembly has never been released.
      **/
    Nullable!OdooStdVersion currentVersion(in bool include_remote = true) {
        auto latest = repo.getLatestRelease(serie, include_remote);
        if (!latest.isNull)
            return latest;

        if (version_path.exists) {
            auto parsed = OdooStdVersion(version_path.readFileText.strip);
            if (parsed.isStandard)
                return parsed.withSerie(serie).nullable;
        }
        return Nullable!OdooStdVersion.init;
    }

    /** Release tag of this serie pointing at HEAD.
      *
      * Detects a release that was tagged but not pushed: measured from that
      * tag, the next run would see no changes.
      *
      * Returns: null when HEAD has no release tag of this serie.
      **/
    Nullable!OdooStdVersion releasedAtHead() {
        foreach(tag; repo.listLocalTags(points_at: "HEAD")) {
            auto ver = OdooStdVersion(tag);
            if (ver.isStandard && ver.serie == serie)
                return ver.nullable;
        }
        return Nullable!OdooStdVersion.init;
    }

    /** Revision to compare against when the assembly has no release tag yet:
      * the commit that last wrote `VERSION`, or the root commit.
      *
      * Not the stable branch: the content is already there at release time,
      * so nothing would ever be released.
      **/
    private string defaultBaseRev() {
        /* A shallow boundary looks like a root commit that introduced every
         * file, so both lookups below would silently return it. */
        enforce!OdoodAssemblyException(
            !repo.isShallow,
            "Cannot determine the previous release point in a shallow " ~
            "clone. Fetch the full history (for example 'fetch-depth: 0' " ~
            "on GitHub Actions, or 'GIT_DEPTH: 0' on GitLab CI).");

        if (version_path.exists) {
            immutable last_release = repo.lastCommitFor(ASSEMBLY_VERSION_PATH);
            if (!last_release.empty)
                return last_release;
        }

        immutable root = repo.rootCommit;
        enforce!OdoodAssemblyException(
            !root.empty,
            "Cannot release an assembly with no commits.");
        return root;
    }

    /** Version the next release bumps from, as recorded at `base_rev`.
      *
      * Params:
      *     base_rev = revision to read the `VERSION` file at.
      *     latest = latest release tag, resolved by the caller so that the
      *         remote is queried once.
      **/
    private OdooStdVersion resolveBaseVersion(
            in string base_rev, in Nullable!OdooStdVersion latest) {
        Nullable!OdooStdVersion from_file;
        if (repo.isFileExists(ASSEMBLY_VERSION_PATH, rev: base_rev)) {
            auto parsed = OdooStdVersion(
                repo.getContent(ASSEMBLY_VERSION_PATH, rev: base_rev).strip);
            if (parsed.isStandard)
                from_file = parsed.withSerie(serie).nullable;
        }

        if (latest.isNull)
            return from_file.isNull ? OdooStdVersion(serie, 0) : from_file.get;

        /* A release writes both, so a mismatch at the tagged commit is a hand
         * edit or an outside release: the tag wins. `^{commit}` peels
         * annotated tags. */
        if (!from_file.isNull && from_file.get != latest.get
                && repo.tryRevParse(base_rev ~ "^{commit}")
                    == repo.tryRevParse(latest.get.toString ~ "^{commit}"))
            warningf(
                "Assembly: VERSION at %s says %s, but the release tag there " ~
                "is %s. Using the tag.", base_rev, from_file.get, latest.get);
        return latest.get;
    }

    /** Get info about changes between `base_rev` and the working tree.
      *
      * Params:
      *    base_rev = base revision. Changes will be generated for changes between base_rev and current commit.
      **/
    auto getChanges(in string base_rev) {
        return getChanges(base_rev, repo.getLatestRelease(serie));
    }

    /// ditto, with the latest release tag already resolved.
    private auto getChanges(
            in string base_rev, in Nullable!OdooStdVersion latest) {
        auto changes = repo.collectChanges(
            base_rev,
            GIT_REF_WORKTREE,
            initial_version: resolveBaseVersion(base_rev, latest));
        // Assemblies have no reserved hotfix segment, so the bump floors to
        // PATCH (releases floor to MINOR to keep PATCH free for hotfixes).
        changes.postProcess(VersionPart.PATCH);
        return changes;
    }

    /** Compute the next assembly release, without writing anything.
      *
      * Compares against and bumps from the latest release tag. With no tag,
      * the base is the commit that last wrote `VERSION` (bumped from its
      * value), or the root commit.
      *
      * Params:
      *     base_rev = base revision, overriding the tag lookup.
      *
      * Returns: null when nothing changed since the base.
      **/
    Nullable!PrepareReleaseResult prepareRelease(in string base_rev = null) {
        auto latest = repo.getLatestRelease(serie);
        immutable start_ref = base_rev.empty
            ? (latest.isNull ? defaultBaseRev() : ensureTagAvailable(latest.get))
            : base_rev;

        auto changes = getChanges(start_ref, latest);
        if (!changes.has_changes)
            return Nullable!PrepareReleaseResult.init;

        return PrepareReleaseResult(
            changes.repo_version, changes, start_ref).nullable;
    }

    /** Check the release invariants before any artifact is generated.
      *
      * Throws: OdoodAssemblyException when the release tag already exists
      * (stale version), or the tree has uncommitted changes, so that the tag
      * points at exactly the content the version was computed from.
      * Disable `check_working_tree` only for a preview.
      **/
    void validateRelease(
            in OdooStdVersion new_version,
            in bool check_working_tree = true) {
        enforce!OdoodAssemblyException(
            !repo.listLocalTags().canFind(new_version.toString),
            ("Release tag %s already exists. The version was computed from " ~
             "stale information — fetch the latest changes and recompute.")
                .format(new_version));

        if (check_working_tree)
            enforce!OdoodAssemblyException(
                repo.getChangedFiles(staged: false).length == 0
                && repo.getChangedFiles(staged: true).length == 0,
                "The assembly has uncommitted changes. Commit them (for " ~
                "example with 'odood assembly sync --commit') or stash them " ~
                "before releasing: the release tag must point at exactly " ~
                "the content the version was computed from.");
    }

    /** Make `tag` usable as a local revision, fetching it if needed: the
      * latest release may come from the remote listing, and be missing in a
      * shallow or `--no-tags` clone.
      *
      * Returns: the tag name.
      **/
    private string ensureTagAvailable(in OdooStdVersion tag) {
        immutable name = tag.toString;
        if (!repo.tryRevParse(name).empty)
            return name;

        if (repo.hasRemoteUrl("origin")) {
            infof("Assembly: Fetching release tag %s ...", name);
            try {
                repo.fetchTag(name);
            } catch (Exception e) {
                tracef("Assembly: Cannot fetch tag %s: %s", name, e.msg);
            }
        }

        enforce!OdoodAssemblyException(
            !repo.tryRevParse(name).empty,
            ("Release tag %s is not available in this clone, so the changes " ~
             "since it cannot be determined. Fetch the full history and tags " ~
             "(for example 'fetch-depth: 0' on GitHub Actions, or " ~
             "'GIT_DEPTH: 0' on GitLab CI).").format(name));
        return name;
    }

    deprecated("Assign versions with prepareRelease, then call " ~
        "generateChangelog(result) and generateVersionFile(version); " ~
        "this overload couples the three and always writes VERSION.")
    void generateChangelog(in string base_rev) {
        auto changes = getChanges(base_rev);
        repo.generateChangelog(
            PrepareReleaseResult(changes.repo_version, changes, base_rev));
        generateVersionFile(changes.repo_version, create: true);
    }

    /** Generate and stage CHANGELOG.md and CHANGELOG.latest.md for a release.
      *
      * Refuses a base older than the latest release: the changelog is
      * restored from the base, so sections written since would be lost.
      **/
    void generateChangelog(in PrepareReleaseResult result) {
        /* Local tags suffice: prepareRelease fetches the winning tag before
         * diffing. `^{commit}` peels annotated tags to their commits. */
        auto latest = repo.getLatestRelease(serie, include_remote: false);
        enforce!OdoodAssemblyException(
            latest.isNull
            || !repo.isAncestor(result.start_ref, latest.get.toString)
            || repo.tryRevParse(result.start_ref ~ "^{commit}")
                == repo.tryRevParse(latest.get.toString ~ "^{commit}"),
            ("Cannot generate a changelog from base '%s': it is older than " ~
             "the latest release (%s), so the entries written since would " ~
             "be discarded. Use a later base.").format(
                result.start_ref,
                latest.isNull ? "none" : latest.get.toString));

        infof("Assembly: Generating changelog for release %s ...",
            result.new_version);
        repo.generateChangelog(result);
        // The heading must name the same version as the tag and VERSION.
        assert(changelog_latest_path.readFileText.canFind(
                "## Release %s (".format(result.new_version)),
            "changelog heading does not name the released version");
        infof("Assembly: Changelog generated.");
    }

    /** Write and stage the changelog of pending changes under an
      * `## Unreleased` heading, assigning no version.
      *
      * A release regenerates the changelog from the same base, replacing
      * that section.
      *
      * Returns: false when there are no changes to describe.
      **/
    bool generateChangelogPreview() {
        /* The preview stages its output, so an unstaged change is a hand
         * edit it would overwrite. */
        enforce!OdoodAssemblyException(
            repo.getChangedFiles(
                path_filters: ["CHANGELOG.md", "CHANGELOG.latest.md"],
                staged: false).length == 0,
            "The changelog has uncommitted hand edits, which the preview " ~
            "would overwrite. Commit or discard them first.");

        auto result = prepareRelease();
        if (result.isNull) {
            infof("Assembly: no changes since the last release, " ~
                  "no changelog preview to generate.");
            return false;
        }
        if (!packaging.changelog)
            warningf(
                "Assembly: Only a release that writes the changelog replaces " ~
                "the '## Unreleased' section of the preview. Set " ~
                "'packaging.changelog: true' in odood-assembly.yml, or the " ~
                "section stays in CHANGELOG.md after the release.");
        repo.generateChangelog(result.get, heading: "Unreleased");
        return true;
    }

    /** Write the assembly version into the `VERSION` file and stage it.
      * The file is opt-in: written only when it exists, or with `create`.
      **/
    void generateVersionFile(
            in OdooStdVersion assembly_version, in bool create=false) {
        if (!create && !version_path.exists)
            return;
        infof("Assembly: Writing VERSION (%s) ...", assembly_version);
        version_path.writeFile(assembly_version.toString ~ "\n");
        repo.add(version_path);
    }

    /** Generate ADDONS.md / ADDONS.csv listing the addons currently in dist.
      *
      * Params:
      *    md  = generate ADDONS.md
      *    csv = generate ADDONS.csv
      **/
    void generateAddonsList(in bool md=true, in bool csv=true) {
        auto rows = addonListRows(findAddons(dist_dir));
        if (md) {
            infof("Assembly: Generating ADDONS.md ...");
            auto md_path = path.join(ASSEMBLY_ADDONS_MD_PATH);
            md_path.writeFile("### Addons list\n\n" ~ renderMarkdownTable(rows));
            repo.add(md_path);
        }
        if (csv) {
            infof("Assembly: Generating ADDONS.csv ...");
            auto csv_path = path.join(ASSEMBLY_ADDONS_CSV_PATH);
            csv_path.writeFile(renderCsv(rows));
            repo.add(csv_path);
        }
    }

    /** Generate or update the Dockerfile, and a default `.dockerignore`,
      * from the assembly definition.
      *
      * Params:
      *     assembly_version = version for the image label; empty for none.
      *
      * Throws: `OdoodAssemblyException` for a flat assembly: its addons are in
      * the repository root, which the Dockerfile does not copy.
      **/
    void generateDockerfile(in string assembly_version) {
        enforce!OdoodAssemblyException(
            spec.layout != AssemblyLayout.FLAT,
            "Cannot generate a Dockerfile for a flat assembly: its addons are " ~
            "in the repository root, which the Dockerfile does not copy. " ~
            "Use 'layout: standard'.");
        infof("Assembly: Preparing Dockerfile...");
        auto assembly = this;
        // TODO: move to template, after darktemple will be ready for this
        auto handle_requirements_txt = path.join("requirements.txt").exists;
        auto handle_requirements_lock_txt = path.join(ASSEMBLY_REQUIREMENTS_LOCK).exists;
        // A local origin says nothing to a reader of the image: no label.
        string assembly_source_url;
        if (repo.hasRemoteUrl("origin")) {
            auto origin = repo.getRemoteUrl();
            if (!origin.isLocal)
                assembly_source_url = origin.toString;
        }
        if (path.join("Dockerfile").exists) {
            /* The rendered template is inserted verbatim via the callback
             * overload: the replacement-format overload would read '$&',
             * '$1' and '${...}' in it as substitution tokens, which is
             * ordinary Dockerfile syntax (and throws when unbalanced).
             */
            auto dockerfile_tmpl = renderFile!("templates/assembly/Dockerfile.tmpl", assembly, handle_requirements_txt, handle_requirements_lock_txt, assembly_version, assembly_source_url);
            string dockerfile_content = path.join("Dockerfile")
                .readFileText
                .replaceFirst!(_ => dockerfile_tmpl)(
                    regex(".*# ---- ODOOD END DYNAMIC DOCKER CONFIG ----\n", "s"));
            path.join("Dockerfile").writeFile(dockerfile_content);
        } else {
            path.join("Dockerfile").writeFile(
                renderFile!("templates/assembly/Dockerfile.tmpl", assembly, handle_requirements_txt, handle_requirements_lock_txt, assembly_version, assembly_source_url));
        }
        repo.add(path.join("Dockerfile"));
        infof("Assembly: Dockerfile generated/updated!");

        if (!path.join(".dockerignore").exists) {
            path.join(".dockerignore").writeFile(renderFile!("templates/assembly/dockerignore.tmpl"));
            repo.add(path.join(".dockerignore"));
            infof("Assembly: Default .dockerignore generated!");
        } else if (path.join(".dockerignore").readFileText
                    .splitLines
                    .map!(l => l.strip)
                    .canFind("/odood-assembly.yml", "odood-assembly.yml")) {
            /* The Dockerfile copies the spec, so excluding it fails the build
             * with a confusing "not found". */
            warningf(
                "Assembly: .dockerignore excludes odood-assembly.yml, which " ~
                "the Dockerfile copies into the image. Remove that line, or " ~
                "the docker build will fail.");
        }
    }

    /// ditto, labelled with the latest release, if any.
    void generateDockerfile() {
        auto current = currentVersion;
        generateDockerfile(current.isNull ? "" : current.get.toString);
    }

    /** Write and stage the files `packaging` asks a release for:
      * - `CHANGELOG.md` and `CHANGELOG.latest.md`;
      * - `VERSION`, updated when it exists and created with `version-file`;
      * - the Dockerfile (with `.dockerignore`), labelled with the new version;
      * - `ADDONS.md` and `ADDONS.csv`.
      *
      * Call it after `prepareRelease` and `validateRelease`. Committing,
      * tagging and pushing are left to the caller.
      *
      * Throws: `OdoodAssemblyException`, before anything is written, as
      * `generateChangelog(result)` does. Writing can still fail (an I/O
      * error): the files above written so far are then left written and
      * staged, and a caller that commits after a failure restores its index
      * first.
      **/
    void generateReleaseFiles(in PrepareReleaseResult result) {
        // First: the changelog's base check must run before anything is written.
        if (packaging.changelog)
            generateChangelog(result);
        generateVersionFile(result.new_version, create: packaging.version_file);
        if (packaging.dockerfile.generate)
            generateDockerfile(result.new_version.toString);
        if (packaging.addons_list_md || packaging.addons_list_csv)
            generateAddonsList(md: packaging.addons_list_md, csv: packaging.addons_list_csv);
    }

    /** Fetch sources, assemble addons into `dist_dir`, and write and stage
      * the files `packaging` asks for: `ADDONS.md`, `ADDONS.csv`, and the
      * Dockerfile labelled with the latest release. Committing is left to the
      * caller.
      *
      * Project-free. Validating the addons' dependencies against the target
      * Odoo instance is a separate step, run after this one
      * (`validateAddonsDependencies`).
      **/
    void sync() {
        spec.validate;
        if (repo.hasRemoteUrl("origin"))
            // Fetch origin/serie branch if origin repo is configured
            repo.fetchOrigin(serie.toString());
        dist_dir.mkdir(true);  // ensure dist dir exists
        _source_provider.ensureSources(_definition.spec.sources, serie);
        syncAddons();
        if (packaging.dockerfile.generate)
            generateDockerfile();
        if (packaging.addons_list_md || packaging.addons_list_csv)
            generateAddonsList(md: packaging.addons_list_md, csv: packaging.addons_list_csv);
    }

    /** Pull the assembly repo, and reload the assembly definition it brings.
      *
      * Throws: `OdoodAssemblyInvalidSpecException` when this odood cannot read
      * the definition the pull brought. The repository is then already at the
      * pulled commit, and the assembly keeps the definition it had.
      **/
    void pull() {
        infof("Assembly Pull: Pulling changes for assembly.");
        infof("Assembly Pull: Completed: %s.", repo.pull.ensureOk);
        try
            _definition = readDefinition(dyaml.Loader.fromFile(spec_path.toString).load());
        catch (OdoodAssemblyInvalidSpecException e)
            throw new OdoodAssemblyInvalidSpecException(
                ("The assembly at %s is pulled, but this odood cannot read the " ~
                 "assembly definition the pull brought, so nothing was done " ~
                 "after the pull: %s").format(_path, e.msg),
                e);
    }

    void push(in string branch_name=null) {
        if (branch_name) infof("Assembly Push: Pushing assembly changes to %s.", branch_name);
        else infof("Assembly Push: Pushing assembly changes.");

        repo.push(branch_name: branch_name);
        infof("Assembly Push: Completed.");
    }

    /// Add source to assembly
    void addSource(in GitURL git_url, in string name=null, in string git_ref=null,
            in string git_commit=null, in string access_group=null,
            in bool no_search=false) {
        _definition.spec.addSource(
            git_url: git_url, name: name, git_ref: git_ref, git_commit: git_commit,
            access_group: access_group, no_search: no_search);
    }

    /// Add addon to assembly
    void addAddon(in string name, in string source_name=null, in bool from_odoo_apps=false) {
        _definition.spec.addAddon(name: name, source_name: source_name,  from_odoo_apps: from_odoo_apps);
    }

    /// Remove an addon from assembly by name. No-op if absent.
    void removeAddon(in string name) {
        _definition.spec.removeAddon(name);
    }

    /// Add a Debian package to `system-packages.deb`. No-op if it is
    /// listed; refuses a name that is not a valid Debian package name.
    void addSystemPackageDeb(in string name) {
        _definition.system_packages.addDeb(name);
    }

    /// Remove a Debian package from `system-packages.deb`. No-op if it is
    /// not listed.
    void removeSystemPackageDeb(in string name) {
        _definition.system_packages.removeDeb(name);
    }

    /** Set the `packaging` section: the files `odood assembly sync` and
      * `release` generate, and the options of the Dockerfile.
      *
      * Throws: `OdoodAssemblyInvalidSpecException` when it generates a
      * Dockerfile for a flat assembly.
      **/
    void setPackaging(in AssemblyPackaging packaging) {
        enforceDockerfileLayout(spec.layout, packaging.dockerfile.generate);
        _definition.packaging = packaging;
    }

    /// Remove a source from assembly. Refuses if any addon references it.
    void removeSource(in string name) {
        _definition.spec.removeSource(name);
    }

    /// ditto
    void removeSource(in AssemblySpecSource source) {
        _definition.spec.removeSource(source);
    }

    /// ditto
    void removeSource(in GitURL git_url, in string name=null,
            in string git_ref=null, in string git_commit=null) {
        _definition.spec.removeSource(git_url, name, git_ref, git_commit);
    }

    /// Replace the source named `name` in place (re-pin), keeping its access
    /// group and no-search flag; refuses a rename while addons reference it.
    void replaceSource(in string name, in GitURL git_url, in string new_name=null,
            in string git_ref=null, in string git_commit=null) {
        _definition.spec.replaceSource(name, git_url, new_name, git_ref, git_commit);
    }

    /// Replace `source` with `updated` in place; refuses a rename while addons
    /// reference it.
    void replaceSource(in AssemblySpecSource source, in AssemblySpecSource updated) {
        _definition.spec.replaceSource(source, updated);
    }

    /** For each source, query the remote for tags matching the project's Odoo serie,
      * pick the highest OdooStdVersion tag, and update the source's git_ref in place.
      *
      * The caller must call save() after this to persist spec changes.
      * Returns one SourceUpgradeResult per source.
      **/
    SourceUpgradeResult[] upgradeSourceRefs() {
        immutable serie = _serie;
        SourceUpgradeResult[] results;

        foreach(ref source; _definition.spec.sources) {
            immutable src_name = source.name.empty ? source.git_url.toString : source.name;
            immutable old_ref = source.git_ref;

            if (!OdooStdVersion(old_ref).isStandard) {
                tracef("Assembly: Skipping %s — ref '%s' is not a version tag.", src_name, old_ref);
                continue;
            }

            infof("Assembly: Checking %s for new version tags ...", src_name);
            // By GitURL, not its string form: that drops the ssh user, and
            // only the URL form gets the CI rewrites that `sync` clones with.
            auto versions = GitRemote(source.git_url, resolveSourceGitEnv(source))
                .listTags
                .map!(t => OdooStdVersion(t))
                .filter!(v => v.isStandard && v.serie == serie)
                .array;

            if (versions.empty) {
                infof("Assembly: No version tags found for %s.", src_name);
                results ~= SourceUpgradeResult(
                    source_name: src_name,
                    old_ref: old_ref,
                    new_ref: old_ref,
                    changed: false);
                continue;
            }

            immutable newest = versions.maxElement;
            immutable new_ref = newest.toString;

            if (new_ref == old_ref) {
                infof("Assembly: %s is already at latest (%s).", src_name, new_ref);
                results ~= SourceUpgradeResult(
                    source_name: src_name,
                    old_ref: old_ref,
                    new_ref: new_ref,
                    changed: false);
            } else {
                infof("Assembly: Upgrading %s: %s → %s.", src_name, old_ref.empty ? "(none)" : old_ref, new_ref);
                source.git_ref = new_ref;
                source.git_commit = null;
                results ~= SourceUpgradeResult(
                    source_name: src_name,
                    old_ref: old_ref,
                    new_ref: new_ref,
                    changed: true);
            }
        }
        return results;
    }

}


// Assembly.sync() materializes entirely through the injected provider: a fake
// provider serves a local fixture tree, so the flow runs with no network.
unittest {
    import unit_threaded.assertions;
    import thepath: createTempPath;
    import odood.git: GitURL;
    import odood.lib.assembly.source_provider: AssemblySourceProviderInterface;

    auto root = createTempPath;
    scope(exit) root.remove();

    // Fixture "source" tree containing one addon.
    auto src = root.join("fake-source");
    src.join("my_addon").mkdir(true);
    src.join("my_addon", "__init__.py").writeFile("");
    src.join("my_addon", "__manifest__.py").writeFile(
        `{"name": "my_addon", "version": "17.0.1.0.0", "depends": ["base"]}`);

    // Fake provider: serves the fixture tree for any source, never fetches.
    static class FakeProvider : AssemblySourceProviderInterface {
        Path src_path;
        bool ensured = false;
        this(Path p) { src_path = p; }
        override void ensureSources(in AssemblySpecSource[] sources, in OdooSerie serie) {
            ensured = true;
        }
        override Path resolveSource(in AssemblySpecSource source, in OdooSerie serie) {
            return src_path;
        }
        override Path resolveExternalAddon(in AssemblySpecAddon specAddon, in OdooSerie serie) {
            assert(false, "no external addons expected in this test");
        }
    }
    auto provider = new FakeProvider(src);

    auto assembly_path = root.join("assembly");
    assembly_path.mkdir(true);  // initialize() writes the spec before git-init'ing
    auto assembly = Assembly.initialize(assembly_path, OdooSerie("17.0"), provider);
    assembly.addSource(GitURL("https://example.test/repo"));
    assembly.addAddon("my_addon");

    assembly.dist_dir.join("my_addon").exists.shouldBeFalse;
    assembly.sync();

    provider.ensured.shouldBeTrue;                                   // ensureSources was called
    assembly.dist_dir.join("my_addon").exists.shouldBeTrue;         // addon copied into dist
    assembly.dist_dir.join("my_addon", "__manifest__.py").exists.shouldBeTrue;

    // generateAddonsList writes ADDONS.md / ADDONS.csv from the dist addons.
    import std.algorithm: canFind;
    assembly.generateAddonsList();
    assembly.path.join("ADDONS.md").exists.shouldBeTrue;
    assembly.path.join("ADDONS.csv").exists.shouldBeTrue;
    assembly.path.join("ADDONS.md").readFileText.canFind("| my_addon |").shouldBeTrue;
    assembly.path.join("ADDONS.csv").readFileText.canFind(`"my_addon"`).shouldBeTrue;
}


// Release-test fixtures: a provider serving a local directory (no network)
// and an assembly built over stub addons from it.
version(unittest) {
    private class TestSourceProvider : AssemblySourceProviderInterface {
        Path src_path;
        this(Path p) { src_path = p; }
        override void ensureSources(in AssemblySpecSource[] sources, in OdooSerie serie) {}
        override Path resolveSource(in AssemblySpecSource source, in OdooSerie serie) {
            return src_path;
        }
        override Path resolveExternalAddon(in AssemblySpecAddon specAddon, in OdooSerie serie) {
            assert(false, "no external addons expected");
        }
    }

    /* The source holds all listed addons; the caller adds them to the spec
     * and commits. */
    private Assembly makeTestAssembly(Path root, in string[] source_addons) {
        auto src = root.join("fake-source");
        foreach(name; source_addons) {
            src.join(name).mkdir(true);
            src.join(name, "__init__.py").writeFile("");
            src.join(name, "__manifest__.py").writeFile(
                `{"name": "` ~ name ~ `", "version": "17.0.1.0.0", "depends": ["base"]}`);
        }
        auto assembly_path = root.join("assembly");
        assembly_path.mkdir(true);
        auto assembly = Assembly.initialize(
            assembly_path, OdooSerie("17.0"), new TestSourceProvider(src));
        assembly.addSource(GitURL("https://example.test/repo"));
        return assembly;
    }

    /// Bare `origin` holding the current history as branch `17.0`.
    private void addTestOrigin(Assembly assembly, Path root) {
        import theprocess: Process;
        auto remote_path = root.join("remote.git");
        Process("git").withArgs("init", "--bare", remote_path.toString)
            .execute.ensureOk(true);
        assembly.repo.remoteAdd("origin", remote_path.toString);
        assembly.repo.gitCmd
            .withArgs("push", "-u", "origin", "HEAD:17.0").execute.ensureOk(true);
    }
}


// Version resolution: release tags win, the VERSION file counts only while
// there is no tag, and is written only when it exists.
unittest {
    import unit_threaded.assertions;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, ["my_addon"]);
    assembly.addAddon("my_addon");
    assembly.save();

    assembly.repo.add(assembly.spec_path);
    assembly.repo.commit("Initial commit");
    immutable base_rev = assembly.repo.getCurrCommit;

    assembly.sync();

    // Never released: no tag, no VERSION file.
    assembly.currentVersion.isNull.shouldBeTrue;

    // Bootstraps at <serie>.0.0.0; an added addon is a MINOR bump.
    auto release = assembly.prepareRelease(base_rev);
    release.isNull.shouldBeFalse;
    release.get.new_version.toString.should == "17.0.0.1.0";
    release.get.start_ref.should == base_rev;

    // The VERSION file is opt-in.
    assembly.generateVersionFile(release.get.new_version);
    assembly.version_path.exists.shouldBeFalse;

    assembly.generateVersionFile(release.get.new_version, create: true);
    assembly.version_path.readFileText.should == "17.0.0.1.0\n";

    // With no tag yet, the file is what the version is read from.
    assembly.currentVersion.get.toString.should == "17.0.0.1.0";

    // Commit the content for the tag to point at.
    assembly.repo.add(assembly.dist_dir);
    assembly.repo.commit("Release 17.0.0.1.0");

    // Once a tag exists it wins, whatever the file says.
    assembly.repo.setTag("17.0.3.0.0");
    assembly.currentVersion.get.toString.should == "17.0.3.0.0";

    // An existing file is updated without asking.
    assembly.generateVersionFile(OdooStdVersion("17.0.3.0.0"));
    assembly.version_path.readFileText.should == "17.0.3.0.0\n";

    // Nothing changed since the tagged commit.
    assembly.prepareRelease.isNull.shouldBeTrue;

    // Release invariants: an already-existing tag is refused ...
    assembly.validateRelease(
        OdooStdVersion("17.0.3.0.0"), check_working_tree: false)
        .shouldThrow!OdoodAssemblyException;
    // ... and so is a dirty tree (VERSION sits staged at this point).
    assembly.validateRelease(OdooStdVersion("17.0.4.0.0"))
        .shouldThrow!OdoodAssemblyException;
    assembly.validateRelease(
        OdooStdVersion("17.0.4.0.0"), check_working_tree: false);
    assembly.repo.commit("Update VERSION");
    assembly.validateRelease(OdooStdVersion("17.0.4.0.0"));

    // A changelog from a base older than the latest release is refused.
    auto stale = assembly.prepareRelease(base_rev);
    stale.isNull.shouldBeFalse;
    assembly.generateChangelog(stale.get)
        .shouldThrow!OdoodAssemblyException;
}


// An assembly with a VERSION file but no tag releases from the version in the
// file, counting changes since the file was written, even ones on the branch.
unittest {
    import unit_threaded.assertions;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, ["addon_one", "addon_two"]);
    assembly.addAddon("addon_one");
    assembly.save();
    assembly.repo.add(assembly.spec_path);
    assembly.repo.commit("Initial commit");

    /* An origin with the same commits, as after the sync is merged: comparing
     * against the branch would find nothing to release. */
    addTestOrigin(assembly, root);

    // A release recorded in VERSION only, without a tag.
    assembly.sync();
    assembly.generateVersionFile(OdooStdVersion("17.0.2.3.0"), create: true);
    assembly.repo.add(assembly.dist_dir);
    assembly.repo.commit("Release 17.0.2.3.0");

    assembly.currentVersion.get.toString.should == "17.0.2.3.0";

    // A later sync, already committed to the branch the release runs on.
    assembly.addAddon("addon_two");
    assembly.save();
    assembly.sync();
    assembly.repo.add(assembly.spec_path);
    assembly.repo.add(assembly.dist_dir);
    assembly.repo.commit("[SYNC] Assembly synced");
    assembly.repo.gitCmd
        .withArgs("push", "origin", "HEAD:17.0").execute.ensureOk(true);
    assembly.repo.fetchOrigin("17.0");

    // The pending changes can be previewed under an `## Unreleased` heading.
    assembly.generateChangelogPreview.shouldBeTrue;
    assembly.changelog_path.readFileText.canFind("## Unreleased").shouldBeTrue;
    assembly.changelog_path.readFileText.canFind("addon_two").shouldBeTrue;

    // An unstaged hand edit is refused, not overwritten ...
    assembly.changelog_path.writeFile(
        assembly.changelog_path.readFileText ~ "hand edit\n");
    assembly.generateChangelogPreview.shouldThrow!OdoodAssemblyException;
    assembly.repo.gitCmd.withArgs("checkout", "--", "CHANGELOG.md")
        .execute.ensureOk(true);
    // ... while a re-run over the preview's own (staged) output is fine.
    assembly.generateChangelogPreview.shouldBeTrue;

    // Measured from the commit that wrote VERSION, not the branch tip: the
    // added addon is a MINOR bump from the version in the file.
    auto release = assembly.prepareRelease;
    release.isNull.shouldBeFalse;
    release.get.new_version.toString.should == "17.0.2.4.0";

    // The release replaces the `## Unreleased` section.
    assembly.generateChangelog(release.get);
    assembly.changelog_path.readFileText.canFind("## Unreleased").shouldBeFalse;
    assembly.changelog_path.readFileText
        .canFind("## Release 17.0.2.4.0").shouldBeTrue;

    assembly.generateVersionFile(release.get.new_version);
    assembly.version_path.readFileText.should == "17.0.2.4.0\n";
    assembly.repo.commit("Release 17.0.2.4.0");
    assembly.repo.setTag("17.0.2.4.0");

    // With a tag in place, the tag — not the file — decides the version.
    assembly.currentVersion.get.toString.should == "17.0.2.4.0";
    assembly.prepareRelease.isNull.shouldBeTrue;
    assembly.generateChangelogPreview.shouldBeFalse;
}


// A never-released assembly releases from the root commit, even with its
// content already on the branch; a tagged but unpushed release is detected.
unittest {
    import unit_threaded.assertions;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, ["my_addon"]);
    assembly.addAddon("my_addon");
    assembly.save();
    assembly.repo.add(assembly.spec_path);
    assembly.repo.commit("Initial commit");

    addTestOrigin(assembly, root);

    // The stable branch holds the content, with neither a tag nor VERSION.
    assembly.sync();
    assembly.repo.add(assembly.dist_dir);
    assembly.repo.commit("[SYNC] Assembly synced");
    assembly.repo.gitCmd
        .withArgs("push", "origin", "HEAD:17.0").execute.ensureOk(true);
    assembly.repo.fetchOrigin("17.0");

    assembly.currentVersion.isNull.shouldBeTrue;
    assembly.version_path.exists.shouldBeFalse;

    auto release = assembly.prepareRelease;
    release.isNull.shouldBeFalse;
    release.get.new_version.toString.should == "17.0.0.1.0";

    // A tagged but unpushed release is recognised at HEAD.
    assembly.releasedAtHead.isNull.shouldBeTrue;
    assembly.repo.setTag(release.get.new_version.toString);
    assembly.releasedAtHead.get.toString.should == "17.0.0.1.0";
    assembly.prepareRelease.isNull.shouldBeTrue;

    // A tag left behind on an older commit is not mistaken for one at HEAD.
    assembly.path.join("notes.txt").writeFile("later work");
    assembly.repo.add(Path("notes.txt"));
    assembly.repo.commit("Add notes");
    assembly.releasedAtHead.isNull.shouldBeTrue;
}


// The git env reaches the git operations on the assembly's own repository,
// whichever way the assembly was obtained.
unittest {
    import std.string: strip;
    import thepath.utils: createTempPath;
    import unit_threaded.assertions;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto provider = new TestSourceProvider(root.join("fake-source"));
    auto assembly_path = root.join("assembly");
    assembly_path.mkdir(true);

    string[string] identity(in string name) {
        return [
            "GIT_AUTHOR_NAME": name,
            "GIT_AUTHOR_EMAIL": name ~ "@example.test",
            "GIT_COMMITTER_NAME": name,
            "GIT_COMMITTER_EMAIL": name ~ "@example.test",
        ];
    }
    string commitNotes(Assembly assembly) {
        // Content differs per checkout, so the clone has a change to commit too
        assembly.path.join("notes.txt").writeFile(assembly.path.toString);
        assembly.repo.add(Path("notes.txt"));
        assembly.repo.commit("Add notes");
        return assembly.repo.gitCmd
            .withArgs("log", "-1", "--format=%an")
            .execute.ensureOk(true).output.strip;
    }

    auto created = Assembly.initialize(
        assembly_path, OdooSerie("17.0"), provider, identity("creator"));
    created.repo.gitCmd
        .withArgs("log", "-1", "--format=%an")
        .execute.ensureOk(true).output.strip.should == "creator";

    auto loaded = Assembly.load(
        assembly_path, OdooSerie("17.0"), provider, identity("loader"));
    commitNotes(loaded).should == "loader";

    auto cloned = Assembly.initialize(
        root.join("clone"), OdooSerie("17.0"), provider,
        GitURL(assembly_path), identity("cloner"));
    commitNotes(cloned).should == "cloner";
}


// upgradeSourceRefs queries an ssh source as the user in its URL.
unittest {
    import std.process: environment;
    import unit_threaded.assertions;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto source = GitRepository.initialize(root.join("source"));
    source.path.join("file.txt").writeFile("content");
    source.add(source.path.join("file.txt"));
    source.commit("Initial commit");
    foreach(tag; ["17.0.1.0.0", "17.0.1.2.0", "18.0.2.0.0"])
        source.setTag(tag);

    // An ssh that records whom it logs in as, and serves the source.
    auto ssh_log = root.join("ssh.log");
    auto ssh = root.join("fake-ssh");
    ssh.writeFile("#!/bin/sh\nprintf '%%s\\n' \"$1\" > '%s'\nexec git upload-pack '%s'\n".format(
        ssh_log, source.path));
    string[string] preset = [
        "GIT_SSH_COMMAND": "sh '%s'".format(ssh),
        // Passes just the host and the command, without probing for options.
        "GIT_SSH_VARIANT": "simple",
    ];
    auto saved = environment.toAA;
    foreach(key, value; preset)
        environment[key] = value;
    scope(exit) foreach(key; preset.keys) {
        if (auto old = key in saved)
            environment[key] = *old;
        else
            environment.remove(key);
    }

    // The source of makeTestAssembly has no version ref, so it is skipped.
    auto assembly = makeTestAssembly(root, []);
    assembly.addSource(GitURL("git@example.test:org/repo.git"), git_ref: "17.0.1.0.0");

    auto results = assembly.upgradeSourceRefs;
    results.length.should == 1;
    results[0].new_ref.should == "17.0.1.2.0";
    ssh_log.readFileText.should == "git@example.test\n";
}

// The Dockerfile installs the assembly's Debian packages before its first COPY,
// so docker reuses that layer while only the addons change; with no
// packages there is no such layer.
unittest {
    import std.string: indexOf;
    import unit_threaded.assertions;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, []);
    assembly.generateDockerfile("");
    assembly.path.join("Dockerfile").readFileText.canFind("apt-get").shouldBeFalse;

    assembly.spec_path.writeFile(
        "spec:\n" ~
        "  addons-list: []\n" ~
        "system-packages:\n" ~
        "  deb: [ghostscript, poppler-utils]\n");
    assembly = Assembly.load(assembly.path, assembly.serie, new TestSourceProvider(root));
    assembly.generateDockerfile("");

    auto dockerfile = assembly.path.join("Dockerfile").readFileText;
    dockerfile.canFind(
        "--no-install-recommends \\\n" ~
        "        ghostscript \\\n" ~
        "        poppler-utils \\\n" ~
        "    && rm -rf /var/lib/apt/lists/*\n").shouldBeTrue;
    auto install = dockerfile.indexOf("apt-get install");
    (install >= 0 && install < dockerfile.indexOf("\nCOPY ")).shouldBeTrue;
}

// The image is labelled with its version and source repository only when the
// assembly has them (an empty "" is true in a template condition); a local
// origin says nothing to a reader of the image, so it gives no source label.
unittest {
    import unit_threaded.assertions;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, []);
    assembly.generateDockerfile("");
    assembly.path.join("Dockerfile").readFileText
        .canFind("org.opencontainers.image").shouldBeFalse;

    assembly.repo.remoteAdd("origin", root.join("remote.git").toString);
    assembly.generateDockerfile("1.2.0");
    auto dockerfile = assembly.path.join("Dockerfile").readFileText;
    dockerfile.canFind("LABEL org.opencontainers.image.version=\"1.2.0\"\n").shouldBeTrue;
    dockerfile.canFind("org.opencontainers.image.source").shouldBeFalse;

    assembly.repo.gitCmd
        .withArgs("remote", "set-url", "origin", "https://example.test/org/assembly.git")
        .execute.ensureOk(true);
    assembly.generateDockerfile("1.2.0");
    assembly.path.join("Dockerfile").readFileText.canFind(
        "LABEL org.opencontainers.image.source=" ~
        "\"https://example.test/org/assembly").shouldBeTrue;
}

// save refuses to overwrite a file with keys this odood does not know, or in
// a newer format, and leaves it as it is; once they are gone, it saves.
unittest {
    import unit_threaded.assertions;
    import odood.lib.assembly.exception: OdoodAssemblyInvalidSpecException;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, []);
    immutable text = "spec:\n  addons-list: []\npackaging:\n  helm-chart: true\n";
    assembly.spec_path.writeFile(text);
    assembly = Assembly.load(assembly.path, assembly.serie, new TestSourceProvider(root));
    assembly.addSystemPackageDeb("ghostscript");
    assembly.save().shouldThrow!OdoodAssemblyException;
    assembly.spec_path.readFileText.shouldEqual(text);

    immutable newer = "meta:\n  format-version: 2\nspec:\n  addons-list: []\n";
    assembly.spec_path.writeFile(newer);
    assembly.save().shouldThrow!OdoodAssemblyInvalidSpecException;
    assembly.spec_path.readFileText.shouldEqual(newer);

    assembly.spec_path.writeFile("spec:\n  addons-list: []\n");
    assembly.save();
    Assembly.load(assembly.path, assembly.serie, new TestSourceProvider(root))
        .system_packages.deb.should == ["ghostscript"];
}

// sync writes and stages the files packaging asks for and no others, and
// labels the Dockerfile with the latest release.
unittest {
    import unit_threaded.assertions;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, ["my_addon"]);
    assembly.addAddon("my_addon");
    assembly.save();
    assembly.sync();
    foreach(name; ["ADDONS.md", "ADDONS.csv", "Dockerfile"])
        assembly.path.join(name).exists.shouldBeFalse;
    assembly.repo.add(assembly.spec_path);
    assembly.repo.add(assembly.dist_dir);
    assembly.repo.commit("Add my_addon");
    assembly.repo.setTag("17.0.1.2.0");

    bool staged(in string name) => assembly.repo.getChangedFiles(
        path_filters: [name], staged: true).length > 0;

    AssemblyPackaging packaging;
    packaging.addons_list_md = true;
    packaging.dockerfile.generate = true;
    assembly.setPackaging(packaging);
    assembly.sync();
    staged("ADDONS.md").shouldBeTrue;
    staged("Dockerfile").shouldBeTrue;
    assembly.path.join("ADDONS.csv").exists.shouldBeFalse;
    auto dockerfile = assembly.path.join("Dockerfile").readFileText;
    dockerfile.canFind(`LABEL org.opencontainers.image.version="17.0.1.2.0"`).shouldBeTrue;
}

// generateReleaseFiles writes and stages the files packaging asks a release
// for and no others, and labels the Dockerfile with the new version; VERSION
// is created only with version-file, and an existing one is always updated.
unittest {
    import unit_threaded.assertions;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    // The latest release differs from the new version, so the label shows
    // which one the Dockerfile got.
    auto assembly = makeTestAssembly(root, ["my_addon"]);
    assembly.save();
    assembly.repo.add(assembly.spec_path);
    assembly.repo.commit("Initial commit");
    assembly.repo.setTag("17.0.0.0.5");
    assembly.addAddon("my_addon");
    assembly.save();
    assembly.sync();
    assembly.repo.add(assembly.spec_path);
    assembly.repo.add(assembly.dist_dir);
    assembly.repo.commit("Add my_addon");
    auto result = assembly.prepareRelease().get;
    result.new_version.toString.should == "17.0.0.1.0";

    bool staged(in string name) => assembly.repo.getChangedFiles(
        path_filters: [name], staged: true).length > 0;

    immutable all_files = [
        "CHANGELOG.md", "CHANGELOG.latest.md", "VERSION", "Dockerfile",
        "ADDONS.md", "ADDONS.csv"];
    assembly.generateReleaseFiles(result);
    foreach(name; all_files)
        assembly.path.join(name).exists.shouldBeFalse;

    AssemblyPackaging packaging;
    packaging.changelog = true;
    packaging.version_file = true;
    packaging.dockerfile.generate = true;
    assembly.setPackaging(packaging);
    assembly.generateReleaseFiles(result);
    foreach(name; ["CHANGELOG.md", "CHANGELOG.latest.md", "VERSION", "Dockerfile"])
        staged(name).shouldBeTrue;
    assembly.path.join("ADDONS.md").exists.shouldBeFalse;
    assembly.version_path.readFileText.should == "17.0.0.1.0\n";
    assembly.path.join("Dockerfile").readFileText
        .canFind(`LABEL org.opencontainers.image.version="17.0.0.1.0"`).shouldBeTrue;

    // An existing VERSION is updated without version-file.
    assembly.setPackaging(AssemblyPackaging.init);
    assembly.version_path.writeFile("17.0.0.0.5\n");
    assembly.generateReleaseFiles(result);
    assembly.version_path.readFileText.should == "17.0.0.1.0\n";
}

// generateReleaseFiles refuses a changelog from a base older than the latest
// release before it writes anything: no file is left behind.
unittest {
    import unit_threaded.assertions;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, ["my_addon"]);
    assembly.save();
    assembly.repo.add(assembly.spec_path);
    assembly.repo.commit("Initial commit");
    immutable initial = assembly.repo.getCurrCommit;
    assembly.path.join("README.md").writeFile("Assembly\n");
    assembly.repo.add(assembly.path.join("README.md"));
    assembly.repo.commit("Add README");
    assembly.repo.setTag("17.0.0.0.5");
    assembly.addAddon("my_addon");
    assembly.save();
    assembly.sync();
    assembly.repo.add(assembly.spec_path);
    assembly.repo.add(assembly.dist_dir);
    assembly.repo.commit("Add my_addon");

    AssemblyPackaging packaging;
    packaging.changelog = true;
    packaging.version_file = true;
    packaging.dockerfile.generate = true;
    assembly.setPackaging(packaging);

    auto stale = assembly.prepareRelease(base_rev: initial).get;
    assembly.generateReleaseFiles(stale).shouldThrow!OdoodAssemblyException;
    foreach(name; ["CHANGELOG.md", "CHANGELOG.latest.md", "VERSION", "Dockerfile"])
        assembly.path.join(name).exists.shouldBeFalse;
}

// A Dockerfile is refused for a flat assembly, which it could not build an
// image of, and nothing is written.
unittest {
    import unit_threaded.assertions;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, []);
    assembly.spec_path.writeFile("spec:\n  addons-list: []\n  layout: flat\n");
    assembly = Assembly.load(assembly.path, assembly.serie, new TestSourceProvider(root));

    assembly.generateDockerfile("17.0.1.0.0").shouldThrow!OdoodAssemblyException;
    assembly.path.join("Dockerfile").exists.shouldBeFalse;
    assembly.path.join(".dockerignore").exists.shouldBeFalse;
}

// A file with spec.system-packages, the deprecated place, loads with its
// packages, and saving it moves them to the top level.
unittest {
    import unit_threaded.assertions;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, []);
    assembly.spec_path.writeFile(
        "spec:\n  addons-list: []\n  system-packages:\n    deb: [poppler-utils]\n");
    assembly = Assembly.load(assembly.path, assembly.serie, new TestSourceProvider(root));
    assembly.system_packages.deb.should == ["poppler-utils"];
    assembly.save();

    auto text = assembly.spec_path.readFileText;
    text.canFind("\nsystem-packages:").shouldBeTrue;
    text.canFind("  system-packages:").shouldBeFalse;
}

// setPackaging replaces the section; a generated Dockerfile is refused for a
// flat assembly.
unittest {
    import unit_threaded.assertions;
    import odood.lib.assembly.exception: OdoodAssemblyInvalidSpecException;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, []);
    AssemblyPackaging packaging;
    packaging.changelog = true;
    packaging.dockerfile.generate = true;
    assembly.setPackaging(packaging);
    assembly.packaging.changelog.shouldBeTrue;
    assembly.packaging.dockerfile.generate.shouldBeTrue;
    assembly.setPackaging(AssemblyPackaging.init);
    assembly.packaging.changelog.shouldBeFalse;

    assembly.spec_path.writeFile("spec:\n  addons-list: []\n  layout: flat\n");
    auto flat = Assembly.load(assembly.path, assembly.serie, new TestSourceProvider(root));
    flat.setPackaging(packaging).shouldThrow!OdoodAssemblyInvalidSpecException;
    packaging.dockerfile.generate = false;
    flat.setPackaging(packaging);
    flat.packaging.changelog.shouldBeTrue;
}

// The Dockerfile links with Odoo's requirements only when the assembly asks
// for it (packaging.dockerfile.with-odoo-requirements).
unittest {
    import unit_threaded.assertions;
    import thepath: createTempPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, []);
    assembly.generateDockerfile("");
    auto dockerfile = assembly.path.join("Dockerfile").readFileText;
    dockerfile.canFind("    odood assembly link && \\\n").shouldBeTrue;
    dockerfile.canFind("--with-odoo-requirements").shouldBeFalse;

    assembly.spec_path.writeFile(
        "spec:\n" ~
        "  addons-list: []\n" ~
        "packaging:\n" ~
        "  dockerfile:\n" ~
        "    with-odoo-requirements: true\n");
    assembly = Assembly.load(assembly.path, assembly.serie, new TestSourceProvider(root));
    assembly.generateDockerfile("");
    assembly.path.join("Dockerfile").readFileText
        .canFind("    odood assembly link --with-odoo-requirements && \\\n").shouldBeTrue;
}

// pull reloads the assembly definition, so the steps after it (link,
// installing system packages) work from what the pull brought.
unittest {
    import unit_threaded.assertions;
    import thepath: createTempPath;
    import theprocess: Process;

    auto root = createTempPath;
    scope(exit) root.remove();

    auto assembly = makeTestAssembly(root, []);
    assembly.save();
    assembly.repo.add(assembly.spec_path);
    assembly.repo.commit("Add source");
    addTestOrigin(assembly, root);

    // Another clone adds a package and pushes it.
    auto other_path = root.join("other");
    Process("git")
        .withArgs("clone", "--branch", "17.0",
            root.join("remote.git").toString, other_path.toString)
        .execute.ensureOk(true);
    auto other = Assembly.load(other_path, assembly.serie, new TestSourceProvider(root));
    other.addSystemPackageDeb("ghostscript");
    other.save();
    other.repo.add(other.spec_path);
    other.repo.commit("Add ghostscript");
    other.repo.gitCmd.withArgs("push", "origin", "HEAD:17.0").execute.ensureOk(true);

    assembly.pull();
    assembly.system_packages.deb.should == ["ghostscript"];

    // A definition this odood cannot read: the error says the pull is done,
    // and the assembly keeps the definition it had.
    other.spec_path.writeFile("meta:\n  format-version: 99\nspec:\n  addons-list: []\n");
    other.repo.add(other.spec_path);
    other.repo.commit("Newer format");
    other.repo.gitCmd.withArgs("push", "origin", "HEAD:17.0").execute.ensureOk(true);

    auto error = assembly.pull().shouldThrow!OdoodAssemblyInvalidSpecException;
    error.msg.canFind("is pulled").shouldBeTrue;
    error.msg.canFind("format version 99").shouldBeTrue;
    assembly.system_packages.deb.should == ["ghostscript"];
}
