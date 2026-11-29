module odood.cli.core.command;

private import std.exception: enforce;
private import std.format: format;
private import std.logger: warningf;
private import std.typecons: Nullable, nullable;

private import darkcommand: Command;
private import thepath: Path;

private import odood.project: Project;
private import odood.cli.core.exception: OdoodCLIException;
private import odood.cli.core.program: OdoodProgram;


/* The project root of a deployment has to be owned by root, like the code
 * and configuration in it; a deployment made by odood 0.7.1 or older has it
 * owned by the server user. */
private void warnRootOwnedByServerUser(in Project project) {
    import core.sys.posix.unistd: geteuid;
    import std.file: DirEntry;
    import theprocess: getSystemUser;

    static bool warned = false;
    if (warned || project.odoo.server_user.length == 0 || geteuid != 0)
        return;

    auto server_user = getSystemUser(project.odoo.server_user);
    if (server_user.isNull || server_user.get.uid == 0)
        return;
    if (DirEntry(project.project_root.toString).statBuf.st_uid != server_user.get.uid)
        return;

    warned = true;
    warningf(
        "The project root %s is owned by the Odoo user '%s'; it should " ~
        "be owned by root. See 'Securing an existing deployment' in the " ~
        "production deployment docs.",
        project.project_root, project.odoo.server_user);
}


/** Base class for all Odood CLI commands.
  *
  * Commands load the project via `this.loadProject`, not the static
  * `Project.loadProject`, so the global `--config` option is honored.
  **/
class OdoodCommand: Command {

    this(Args...)(auto ref Args args) {
        super(args);
    }

    /// Path passed via the global `--config` option; null when not provided
    /// or when the command runs outside an `OdoodProgram`.
    protected Nullable!string explicitConfigPath() {
        auto prog = ancestorOrNull!OdoodProgram;
        if (prog is null)
            return Nullable!string.init;
        return prog.config_path;
    }

    /** Load the project from the global `--config` path, otherwise discover
      * it from the current directory. An explicit path that does not resolve
      * is an error, never a fallback to discovery.
      **/
    Project loadProject() {
        auto config_path = explicitConfigPath;
        if (config_path.isNull) {
            auto project = Project.loadProject;
            warnRootOwnedByServerUser(project);
            return project;
        }
        auto res = Project.maybeLoadProject(Path(config_path.get));
        enforce!OdoodCLIException(
            !res.isNull,
            "Cannot load Odood project from '%s' (--config): expected a path to odood.yml or to a directory containing it.".format(
                config_path.get));
        warnRootOwnedByServerUser(res.get);
        return res.get;
    }

    /** Same as `loadProject`, but returns a null result when no project is
      * discovered. An explicitly configured path must still resolve.
      **/
    Nullable!Project maybeLoadProject() {
        auto config_path = explicitConfigPath;
        if (config_path.isNull) {
            auto res = Project.maybeLoadProject;
            if (!res.isNull)
                warnRootOwnedByServerUser(res.get);
            return res;
        }
        return loadProject().nullable;
    }
}

version(unittest) {
    private class TestConfigProgram: OdoodProgram {
        this() {
            super("test-odood", "0.0.1");
            add(new TestConfigCommand());
        }
    }

    private class TestConfigCommand: OdoodCommand {
        this() {
            super("dummy", "Test command");
        }
    }
}

// --config accepts odood.yml or its directory; a path that does not resolve
// is an error, never a fallback to discovery.
unittest {
    import std.exception: assertThrown;
    import unit_threaded.assertions;
    import thepath.utils: createTempPath;
    import odood.utils.odoo.serie: OdooSerie;

    auto temp_dir = createTempPath();
    scope(exit) temp_dir.remove();

    temp_dir.join("proj").mkdir(true);
    auto saved = new Project(temp_dir.join("proj"), OdooSerie("17.0"));
    saved.save();

    auto app = new TestConfigProgram();

    auto cmd = cast(TestConfigCommand) app.parseOnly(
        ["test-odood", "--config", saved.project_root.toString, "dummy"]);
    cmd.explicitConfigPath.isNull.shouldBeFalse;
    cmd.loadProject.project_root.shouldEqual(saved.project_root);
    cmd.maybeLoadProject.get.project_root.shouldEqual(saved.project_root);

    // Direct path to the config file works too.
    cmd = cast(TestConfigCommand) app.parseOnly(
        ["test-odood", "--config",
         saved.project_root.join("odood.yml").toString, "dummy"]);
    cmd.loadProject.project_root.shouldEqual(saved.project_root);

    // Explicit path without a project: hard error, no silent discovery.
    cmd = cast(TestConfigCommand) app.parseOnly(
        ["test-odood", "--config", temp_dir.join("nowhere").toString,
         "dummy"]);
    assertThrown!OdoodCLIException(cmd.loadProject);
    assertThrown!OdoodCLIException(cmd.maybeLoadProject);

    // Without --config the command falls back to standard discovery.
    cmd = cast(TestConfigCommand) app.parseOnly(["test-odood", "dummy"]);
    cmd.explicitConfigPath.isNull.shouldBeTrue;
}
