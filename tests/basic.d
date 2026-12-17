module tests.basic;

import std.logger;
import std.file;
import std.process;
import std.array;
import std.format;
import std.algorithm;

import thepath;
import theprocess;
import unit_threaded.assertions;

import odood.project;
import odood.utils.odoo.serie;
import odood.git: GitURL;

import odood.cli.utils: printLogRecord;

import peque;
import odood.exception: OdoodException;


/// Prepare virtualenv options for test
auto getVenvOptions(in OdooSerie serie) {
    import odood.lib.python.venv: PyInstallType;
    import odood.lib.python.odoo: guessVenvOptions, suggestPythonVersion;

    auto venv_options = serie.guessVenvOptions;

    immutable prefer_py_install = environment.get("ODOOD_PREFER_PY_INSTALL", "");
    if (prefer_py_install == "build")
        venv_options.install_type = PyInstallType.Build;
    else if (prefer_py_install == "pyenv")
        venv_options.install_type = PyInstallType.PyEnv;
    else
        return venv_options;

    // guessVenvOptions fills the version only when it chooses to build,
    // while both build and pyenv need an explicit one.
    if (!venv_options.py_version.length)
        venv_options.py_version = serie.suggestPythonVersion;

    return venv_options;
}

/// Connect to the postgres server the tests run against
auto connectPostgres() {
    string[string] connection_params = [
        "host": environment.get("POSTGRES_HOST", "localhost"),
        "port": environment.get("POSTGRES_PORT", "5432"),
        "user": environment.get("POSTGRES_USER", "odoo"),
        "password": environment.get("POSTGRES_PASSWORD", "odoo"),
        "dbname": "postgres",
    ];
    infof("Connecting to postgres via: %s", connection_params);
    return Connection(connection_params);
}

/// Create new database user in postgres db
void createDbUser(in string user, in string password) {
    auto connection = connectPostgres;

    auto res_user_exists = connection.exec(
        "SELECT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='%s')".format(user));
    if (res_user_exists[0][0].get!string != "t") {
        infof("Creating db user '%s' with password '%s' for tests", user, password);
        connection.exec(
            "CREATE USER \"%s\" WITH CREATEDB PASSWORD '%s';".format(
                user, password));
    }
}

/// Generate db name for the test for specified project
string genDbName(in Project project, in string name, in string ukey="n") {
    string ci_run_id = environment.get("GITHUB_RUN_ID", "1");
    return "odood%s-r%s-u%s-%s".format(project.odoo.serie.major, ci_run_id, ukey, name);
}

/** Run the odood CLI in-process against `project` via the global `--config`
  * option: tests run in parallel threads, thus the working directory is left
  * alone, and relative paths in `args` resolve against it.
  *
  * Returns: the command's exit code.
  **/
int runOdoodCLI(in Project project, string[] args...) {
    import odood.cli.app: App;
    return (new App()).run(
        ["odood", "--config", project.project_root.toString] ~ args.dup);
}


/// Test server management functions
void testServerManagement(in Project project, in string ukey="n") {
    infof("Testing server management for %s", project);
    import core.thread.osthread;
    import core.time;

    project.server.isRunning.should == false;

    project.server.start(15.seconds);

    // We have to wait while odoo starts
    Thread.sleep(3.seconds);

    project.server.isRunning.should == true;

    project.server.stop();

    // We have to wait while odoo stops
    Thread.sleep(2.seconds);

    project.server.isRunning.should == false;
    infof("Testing server management for %s. Complete: Ok.", project);
}


/// Test database management functions
void testDatabaseManagement(in Project project, in string ukey="n") {
    infof("Testing database management for %s", project);
    project.databases.list.empty.shouldBeTrue();

    project.databases.exists(project.genDbName("test-1", ukey)).shouldBeFalse();
    project.databases.create(project.genDbName("test-1", ukey), true);
    project.databases.exists(project.genDbName("test-1", ukey)).shouldBeTrue();

    project.databases.exists(project.genDbName("test-2", ukey)).shouldBeFalse();
    project.databases.rename(project.genDbName("test-1", ukey), project.genDbName("test-2", ukey));
    project.databases.exists(project.genDbName("test-1", ukey)).shouldBeFalse();
    project.databases.exists(project.genDbName("test-2", ukey)).shouldBeTrue();

    project.databases.copy(project.genDbName("test-2", ukey), project.genDbName("test-1", ukey));
    project.databases.exists(project.genDbName("test-1", ukey)).shouldBeTrue();
    project.databases.exists(project.genDbName("test-2", ukey)).shouldBeTrue();

    // Capture row count for restore integrity check (#5)
    auto lang_count = project.databases.get(
        project.genDbName("test-2", ukey)
    ).runSQLQuery("SELECT COUNT(*) FROM res_lang")[0][0].get!string;

    auto backup_path = project.databases.backup(project.genDbName("test-2", ukey));

    // Test #1: Verify ZIP backup integrity — non-empty file, contains required entries
    (backup_path.getSize > 0).shouldBeTrue;
    {
        import darkarchive: DarkArchiveReader, DarkArchiveFormat;
        import odood.utils.odoo.db: parseDatabaseBackupManifest;

        parseDatabaseBackupManifest(backup_path);  // throws if manifest.json missing or unparseable

        auto reader = DarkArchiveReader!(DarkArchiveFormat.zip)(backup_path);
        auto e = reader.entries();
        bool hasDumpSql = false;
        foreach (i; 0 .. e.length)
            if (e[i].meta.pathname == "dump.sql") { hasDumpSql = true; break; }
        hasDumpSql.shouldBeTrue;
    }

    project.databases.drop(project.genDbName("test-2", ukey));
    project.databases.exists(project.genDbName("test-1", ukey)).shouldBeTrue();
    project.databases.exists(project.genDbName("test-2", ukey)).shouldBeFalse();

    project.databases.restore(project.genDbName("test-2", ukey), backup_path);
    project.databases.exists(project.genDbName("test-1", ukey)).shouldBeTrue();
    project.databases.exists(project.genDbName("test-2", ukey)).shouldBeTrue();

    // Test #5: Restore integrity — row count must match pre-backup value
    project.databases.get(
        project.genDbName("test-2", ukey)
    ).runSQLQuery("SELECT COUNT(*) FROM res_lang")[0][0].get!string.shouldEqual(lang_count);

    // Drop restored database and try to restore database by backup name
    project.databases.drop(project.genDbName("test-2", ukey));
    project.databases.restore(project.genDbName("test-2", ukey), backup_path.baseName);
    project.databases.exists(project.genDbName("test-1", ukey)).shouldBeTrue();
    project.databases.exists(project.genDbName("test-2", ukey)).shouldBeTrue();

    // Test #2: SQL format backup/restore cycle
    {
        import odood.utils.odoo.db: BackupFormat;
        auto sql_backup = project.databases.backup(
            project.genDbName("test-2", ukey), BackupFormat.sql);
        scope(exit) if (sql_backup.exists) sql_backup.remove();

        sql_backup.exists.shouldBeTrue;
        (sql_backup.getSize > 0).shouldBeTrue;

        project.databases.drop(project.genDbName("test-2", ukey));
        project.databases.restore(project.genDbName("test-2", ukey), sql_backup);
        project.databases.isInitialized(project.genDbName("test-2", ukey)).shouldBeTrue;
        project.databases.get(
            project.genDbName("test-2", ukey)
        ).runSQLQuery("SELECT COUNT(*) FROM res_lang")[0][0].get!string.shouldEqual(lang_count);
    }

    // Test restore into pre-existing empty (uninitialized) DB — should succeed
    project.databases.drop(project.genDbName("test-2", ukey));
    {
        // Create a raw empty DB (no Odoo schema) by hand
        import odood.project.odoo.db_utils: openPgConnection;
        auto conn = project.openPgConnection("postgres");
        conn.exec(
            "CREATE DATABASE \"%s\"".format(project.genDbName("test-2", ukey)));
    }
    project.databases.exists(project.genDbName("test-2", ukey)).shouldBeTrue();
    project.databases.isInitialized(project.genDbName("test-2", ukey)).shouldBeFalse();
    project.databases.restore(project.genDbName("test-2", ukey), backup_path);
    project.databases.isInitialized(project.genDbName("test-2", ukey)).shouldBeTrue();

    // Test restore into an initialized (non-empty) DB — should fail
    project.databases.restore(project.genDbName("test-2", ukey), backup_path).shouldThrow!OdoodException;

    // Test #4: getConfigDataDir reads from odoo.conf, not a hardcoded path
    {
        project.server.getConfigDataDir.shouldEqual(project.project_root.join("data"));

        auto alt_data_dir = project.project_root.join("data-alt");
        auto conf = project.server.getConfig;
        conf["options"].setKey("data_dir", alt_data_dir.toString);
        conf.save(project.odoo.configfile.toString);
        project.server.getConfigDataDir.shouldEqual(alt_data_dir);

        // Restore original
        conf["options"].setKey("data_dir", project.project_root.join("data").toString);
        conf.save(project.odoo.configfile.toString);
        project.server.getConfigDataDir.shouldEqual(project.project_root.join("data"));
    }

    // Drop databases
    project.databases.drop(project.genDbName("test-1", ukey));
    project.databases.drop(project.genDbName("test-2", ukey));
    project.databases.list.empty.shouldBeTrue();

    infof("Testing database management for %s. Complete: Ok.", project);
}


/// Test addons manager
void testAddonsManagementBasic(in Project project, in string ukey="n") {
    infof("Testing addons management for %s", project);
    auto dbname = project.genDbName("test-a-1", ukey);
    project.databases.create(dbname, true);
    scope(exit) {
        // Remove test database
        project.databases.drop(dbname);

        // Remove clonned repositories to beable reuse this project for other tests
        foreach(p; project.directories.repositories.walk)
            p.remove();

        // Remove symlinks from custom_addons directory
        foreach(p; project.directories.addons.walk)
            p.remove;
    }

    // Install/update/uninstall standard 'crm' addon
    project.addons.isInstalled(dbname, "crm").shouldBeFalse();
    project.addons.install(dbname, "crm");
    project.addons.isInstalled(dbname, "crm").shouldBeTrue();
    project.addons.update(dbname, "crm");
    project.addons.uninstall(dbname, "crm");
    project.addons.isInstalled(dbname, "crm").shouldBeFalse();

    // Add repo 'generic-addons'
    project.addons.addRepo(
        "https://github.com/crnd-inc/generic-addons.git",
        false,  // single branch
        true,   // recursive
    );
    project.directories.repositories.join(
        "crnd-inc", "generic-addons", ".git").exists.shouldBeTrue;
    project.directories.addons.join("generic_mixin").exists.shouldBeTrue;
    project.directories.addons.join("generic_mixin").isSymlink.shouldBeTrue;
    project.directories.addons.join("generic_mixin").readLink.shouldEqual(
        project.directories.repositories.join(
            "crnd-inc", "generic-addons", "generic_mixin"));

    // Try to install generic_mixin module
    project.addons.isInstalled(dbname, "generic_mixin").shouldBeFalse;
    project.addons.install(dbname, "generic_mixin");
    project.addons.isInstalled(dbname, "generic_mixin").shouldBeTrue;

    // Try to run tests for module generic_mixin and test_generic_mixin
    auto test_result = project.testRunner()
        .addModule("generic_mixin")
        .addModule("test_generic_mixin")
        .useTemporaryDatabase()
        .registerLogHandler((in rec) { printLogRecord(rec); })
        .run();
    test_result.success.shouldBeTrue();

    // Uninstall an addon that is no longer available on disk and was left
    // 'to upgrade' by an unfinished update: uninstall is a database-side
    // operation, so the CLI takes the name alone, and Odoo uninstalls a
    // module 'to upgrade' as well as an installed one.
    project.addons.isInstalled(dbname, "generic_mixin").shouldBeTrue;
    project.directories.addons.join("generic_mixin").remove();
    project.addons.getByName("generic_mixin").isNull.shouldBeTrue;
    project.databases.get(dbname).runSQLQuery(
        "UPDATE ir_module_module SET state = 'to upgrade' WHERE name = 'generic_mixin'");
    project.databases.get(dbname).getAddonState("generic_mixin").get
        .shouldEqual("to upgrade");
    runOdoodCLI(project, "addons", "uninstall", "--db", dbname, "generic_mixin")
        .shouldEqual(0);
    project.databases.get(dbname).getAddonState("generic_mixin").get
        .shouldEqual("uninstalled");

    // Try to fetch web_responsive from odoo apps
    project.addons.downloadFromOdooApps("web_responsive");
    project.directories.addons.join("web_responsive").exists.shouldBeTrue;
    project.directories.addons.join("web_responsive").isSymlink.shouldBeTrue;
    project.directories.addons.join("web_responsive").readLink.shouldEqual(
        project.directories.downloads.join("web_responsive"));

    // Test parsing addons-list.txt file
    auto parsed_addons = project.addons.parseAddonsList(
        Path("test-data", "addons-list.txt"));
    parsed_addons.length.should == 4;
    parsed_addons.canFind(project.addons.getByString("crm")).shouldBeTrue;
    parsed_addons.canFind(project.addons.getByString("sale")).shouldBeTrue;
    parsed_addons.canFind(project.addons.getByString("account")).shouldBeTrue;
    parsed_addons.canFind(project.addons.getByString("website")).shouldBeTrue;

    infof("Testing addons management for %s. Complete: Ok.", project);
}


/// Test running scripts
void testRunningScripts(in Project project, in string ukey="n") {
    infof("Testing running scripts for %s", project);
    auto dbname = project.genDbName("test-1", ukey);
    project.databases.create(dbname, true);
    scope(exit) project.databases.drop(dbname);

    // Run SQL Script
    project.databases.get(dbname).runSQLScript(
        Path("test-data", "test-sql-script.sql"));

    // Check if data in database was updated
    with (project.databases.get(dbname)) {
        runSQLQuery(
            "SELECT name FROM res_partner WHERE id = 1"
        )[0][0].get!string.shouldEqual("Test SQL 72");
        runSQLQuery(
            "SELECT name FROM res_partner WHERE id = 2"
        )[0][0].get!string.shouldEqual("Test SQL 75");
    }

    // Run Python Script
    project.lodoo.runPyScript(
        dbname, Path("test-data", "test-py-script.py"));

    // Check if data in database was updated
    with (project.databases.get(dbname)) {
        runSQLQuery(
            "SELECT name FROM res_partner WHERE id = 1"
        )[0][0].get!string.shouldEqual("Test PY 41");
        runSQLQuery(
            "SELECT name FROM res_partner WHERE id = 2"
        )[0][0].get!string.shouldEqual("Test PY 42");
    }

    // Run the sample 'generate_partners.py' script (documented in
    // docs/odood/src/custom-scripts.md). It creates N random res.partner
    // records, where N is read from the ODOOD_SCRIPT_PARTNER_COUNT environment
    // variable. This also checks that env-var parameters reach the script.
    auto countPartners() {
        return project.databases.get(dbname).runSQLQuery(
            "SELECT count(*) FROM res_partner")[0][0].get!long;
    }

    auto saved_count = environment.get("ODOOD_SCRIPT_PARTNER_COUNT", null);
    scope(exit) {
        if (saved_count is null)
            environment.remove("ODOOD_SCRIPT_PARTNER_COUNT");
        else
            environment["ODOOD_SCRIPT_PARTNER_COUNT"] = saved_count;
    }

    immutable partners_before = countPartners();
    environment["ODOOD_SCRIPT_PARTNER_COUNT"] = "7";
    project.lodoo.runPyScript(
        dbname, Path("test-data", "generate_partners.py"));
    (countPartners() - partners_before).shouldEqual(7);

    infof("Testing running scripts for %s. Complete: Ok.", project);
}

/// Test that the venv renders barcodes to PNG, the way Odoo reports do.
void testBarcodeRendering(in Project project) {
    infof("Testing barcode rendering for %s", project);
    // reportlab 4 needs a separate bitmap backend package for this.
    project.venv.python("-c",
        "from reportlab.graphics.barcode import createBarcodeDrawing\n" ~
        "for barcode_type in ('Code128', 'QR'):\n" ~
        "    png = createBarcodeDrawing(barcode_type, value='odood', format='png', width=100, height=100).asString('png')\n" ~
        "    assert png.startswith(b'\\x89PNG'), barcode_type\n");
    infof("Testing barcode rendering for %s. Complete: Ok.", project);
}

/// Test regeneration of translations
void testTranslationsRegenerate(in Project project) {
    infof("Testing translations regeneration for %s", project);

    // Regeneration writes into the addon, thus work on a copy of it
    auto repo_path = project.project_root.join("test-tr-repo");
    Path("test-data", "test_tr_addon").copyTo(repo_path.join("test_tr_addon"));
    project.addons.link(repo_path);
    scope(exit) {
        project.directories.addons.join("test_tr_addon").remove();
        repo_path.remove();
    }
    auto i18n_dir = repo_path.join("test_tr_addon", "i18n");
    auto uk_po = i18n_dir.join("uk.po");

    runOdoodCLI(
        project, "translations", "regenerate",
        "--pot", "--lang", "uk_UA", "test_tr_addon").shouldEqual(0);
    i18n_dir.join("test_tr_addon.pot").readFileText
        .canFind(`msgid "Odood test label"`).shouldBeTrue;
    uk_po.readFileText.canFind(`msgid "Odood test label"`).shouldBeTrue;

    // Translate a term and update from the regenerated .pot: the addon did
    // not change, thus the terms stay exactly as Odoo exported them. The
    // header holds generation dates, thus it is not compared.
    uk_po.writeFile(uk_po.readFileText.replace(
        "msgid \"Odood test label\"\nmsgstr \"\"",
        "msgid \"Odood test label\"\nmsgstr \"Тестова мітка\""));
    immutable translated = uk_po.readFileText;
    translated.canFind(`msgstr "Тестова мітка"`).shouldBeTrue;

    runOdoodCLI(
        project, "translations", "regenerate",
        "--pot-update", "--missing-only", "--lang", "uk_UA",
        "test_tr_addon").shouldEqual(0);
    uk_po.readFileText.findSplitAfter("\n\n")[1].shouldEqual(
        translated.findSplitAfter("\n\n")[1]);

    infof("Testing translations regeneration for %s. Complete: Ok.", project);
}

/** Test Assembly functionality
  *
  * Currently this is minimal test, to ensure basic mechanics just works (not fail)
  * In future tests have to be improved, maybe moved to separate file with detailed tests
  **/
void testAssembly(Project project, in string ukey="n") {
    infof("Testing assembly for %s", project);

    scope(exit) {
        if (project.project_root.join("assembly").exists)
            project.project_root.join("assembly").remove();
    }

    (project.assembly is null).shouldBeTrue;
    project.initializeAssembly;
    (project.assembly !is null).shouldBeTrue;

    auto assembly  = project.assembly;
    auto base_commit = assembly.raw.repo.getCurrCommit;

    // Add generic_mixin to assembly
    assembly.raw.addSource(GitURL("https://github.com/crnd-inc/generic-addons"));
    assembly.raw.addAddon("generic_mixin");
    assembly.raw.save();

    // Sync assembly and check that only generic_mixin addon added to assembly
    // (no changelog generated on sync)
    assembly.raw.dist_dir.join("generic_mixin").exists.shouldBeFalse;
    assembly.raw.dist_dir.join("generic_tag").exists.shouldBeFalse;
    assembly.raw.changelog_path.exists.shouldBeFalse;
    assembly.raw.changelog_latest_path.exists.shouldBeFalse;
    assembly.raw.version_path.exists.shouldBeFalse;
    assembly.sync();
    assembly.raw.dist_dir.join("generic_mixin").exists.shouldBeTrue;
    assembly.raw.dist_dir.join("generic_tag").exists.shouldBeFalse;
    assembly.raw.changelog_path.exists.shouldBeFalse;
    assembly.raw.changelog_latest_path.exists.shouldBeFalse;
    assembly.raw.version_path.exists.shouldBeFalse;

    // Prepare the release and ensure the changelog was written
    auto release1 = assembly.raw.prepareRelease(base_commit);
    release1.isNull.shouldBeFalse;
    // Adding an addon is a MINOR (additive) bump, so 18.0.0.0.0 -> 18.0.0.1.0.
    release1.get.new_version.toString.shouldEqual(
        "%s.0.1.0".format(project.odoo.serie));
    assembly.raw.generateChangelog(release1.get);
    assembly.raw.changelog_path.exists.shouldBeTrue;
    assembly.raw.changelog_latest_path.exists.shouldBeTrue;

    // VERSION is opt-in: written only when it exists or `create` is set.
    assembly.raw.generateVersionFile(release1.get.new_version);
    assembly.raw.version_path.exists.shouldBeFalse;
    assembly.raw.generateVersionFile(release1.get.new_version, create: true);
    assembly.raw.version_path.exists.shouldBeTrue;
    assembly.raw.version_path.readFileText.shouldEqual("%s.0.1.0\n".format(project.odoo.serie));

    // Link assembly and change that symlinks were created in custom_addons dir
    project.directories.addons.join("generic_mixin").exists.shouldBeFalse;
    project.directories.addons.join("generic_tag").exists.shouldBeFalse;
    assembly.link();
    project.directories.addons.join("generic_mixin").exists.shouldBeTrue;
    project.directories.addons.join("generic_mixin").isSymlink.shouldBeTrue;
    project.directories.addons.join("generic_mixin").readLink == assembly.raw.dist_dir.join("generic_mixin");
    project.directories.addons.join("generic_tag").exists.shouldBeFalse;

    // Commit changes
    assembly.raw.repo.add(assembly.raw.spec_path);
    assembly.raw.repo.commit("Added generic_tag");

    // Set new base for changelog generation
    base_commit = assembly.raw.repo.getCurrCommit;

    // Add generic_tag addon
    assembly.raw.addAddon("generic_tag");
    assembly.raw.save();

    // Sync and check that addon added to assembly
    assembly.raw.dist_dir.join("generic_mixin").exists.shouldBeTrue;
    assembly.raw.dist_dir.join("generic_tag").exists.shouldBeFalse;
    assembly.sync();
    assembly.raw.dist_dir.join("generic_mixin").exists.shouldBeTrue;
    assembly.raw.dist_dir.join("generic_tag").exists.shouldBeTrue;

    // Prepare the next release and check that the assembly version updated.
    auto release2 = assembly.raw.prepareRelease(base_commit);
    release2.isNull.shouldBeFalse;
    assembly.raw.generateChangelog(release2.get);
    // An existing VERSION file is updated.
    assembly.raw.generateVersionFile(release2.get.new_version);
    // Another added addon -> another MINOR bump: 18.0.0.1.0 -> 18.0.0.2.0.
    assembly.raw.version_path.readFileText.shouldEqual("%s.0.2.0\n".format(project.odoo.serie));

    // Link assembly and check that correct symlinks created
    project.directories.addons.join("generic_mixin").exists.shouldBeTrue;
    project.directories.addons.join("generic_tag").exists.shouldBeFalse;
    assembly.link();
    project.directories.addons.join("generic_mixin").exists.shouldBeTrue;
    project.directories.addons.join("generic_mixin").isSymlink.shouldBeTrue;
    project.directories.addons.join("generic_mixin").readLink == assembly.raw.dist_dir.join("generic_mixin");
    project.directories.addons.join("generic_tag").exists.shouldBeTrue;
    project.directories.addons.join("generic_tag").isSymlink.shouldBeTrue;
    project.directories.addons.join("generic_tag").readLink == assembly.raw.dist_dir.join("generic_tag");

    // Test the release CLI command on top of the state built above
    testAssemblyReleaseCLI(project);

    infof("Testing assembly for %s. Complete: Ok.", project);
}

/// Test `odood assembly release` CLI command, on the state left by `testAssembly`
void testAssemblyReleaseCLI(Project project) {
    import odood.lib.assembly: AssemblyPackaging;
    infof("Testing assembly release CLI for %s", project);

    auto assembly = project.assembly.raw;
    auto repo = assembly.repo;
    immutable serie = project.odoo.serie.toString;

    // Clean tree: VERSION records <serie>.0.2.0, no release tag yet.
    repo.gitCmd.withArgs("add", "-A").execute.ensureOk(true);
    repo.commit("Commit assembly state before release tests");

    // Nothing changed since VERSION was written: exit 0, or 1 on request.
    runOdoodCLI(project, "assembly", "release").shouldEqual(0);
    repo.listLocalTags().length.shouldEqual(0);
    runOdoodCLI(project, "assembly", "release", "--fail-nothing-to-release")
        .shouldEqual(1);

    // Removing an addon from the spec is the release-worthy change; from now
    // on the assembly keeps a changelog, which releases write.
    assembly.removeAddon("generic_tag");
    AssemblyPackaging packaging = assembly.packaging;
    packaging.changelog = true;
    assembly.setPackaging(packaging);
    assembly.save();
    repo.add(assembly.spec_path);
    repo.commit("Remove generic_tag from assembly spec");

    // A hand-edited changelog staged at sync time is not sync's to commit.
    assembly.changelog_path.writeFile("# hand edit\n");
    repo.add(assembly.changelog_path);
    runOdoodCLI(project, "assembly", "sync", "--commit").shouldEqual(1);
    repo.gitCmd.withArgs("checkout", "HEAD", "--", "CHANGELOG.md")
        .execute.ensureOk(true);

    // An unstaged hand edit to the changelog refuses the preview.
    assembly.changelog_path.writeFile(
        assembly.changelog_path.readFileText ~ "hand edit\n");
    runOdoodCLI(project, "assembly", "sync", "--commit", "--changelog-preview")
        .shouldEqual(1);
    repo.gitCmd.withArgs("checkout", "HEAD", "--", "CHANGELOG.md")
        .execute.ensureOk(true);

    // Sync the spec change, with the changelog preview, and commit.
    runOdoodCLI(project, "assembly", "sync", "--commit", "--changelog-preview")
        .shouldEqual(0);
    assembly.dist_dir.join("generic_mixin").exists.shouldBeTrue;
    assembly.dist_dir.join("generic_tag").exists.shouldBeFalse;
    // The committed preview carries an `## Unreleased` section, no version.
    assembly.changelog_path.readFileText.canFind("## Unreleased").shouldBeTrue;
    repo.getChangedFiles(staged: false).length.shouldEqual(0);
    repo.getChangedFiles(staged: true).length.shouldEqual(0);

    // Release refuses a dirty working tree.
    assembly.spec_path.writeFile(
        assembly.spec_path.readFileText ~ "# dirty\n");
    runOdoodCLI(project, "assembly", "release").shouldEqual(1);
    repo.listLocalTags().length.shouldEqual(0);
    repo.gitCmd.withArgs("checkout", "HEAD", "--", "odood-assembly.yml")
        .execute.ensureOk(true);

    // Dry run predicts without writing, committing or tagging.
    runOdoodCLI(project, "assembly", "release", "--dry-run").shouldEqual(0);
    repo.listLocalTags().length.shouldEqual(0);
    repo.getChangedFiles(staged: false).length.shouldEqual(0);
    repo.getChangedFiles(staged: true).length.shouldEqual(0);

    // A removed addon is a MAJOR bump: <serie>.0.2.0 -> <serie>.1.0.0.
    immutable expected = "%s.1.0.0".format(serie);
    runOdoodCLI(project, "assembly", "release").shouldEqual(0);
    repo.listLocalTags().canFind(expected).shouldBeTrue;
    assembly.version_path.readFileText.shouldEqual(expected ~ "\n");
    assembly.changelog_latest_path.readFileText
        .canFind("generic_tag").shouldBeTrue;
    // The `## Unreleased` preview section is replaced by the released one.
    assembly.changelog_path.readFileText
        .canFind("## Unreleased").shouldBeFalse;
    assembly.releasedAtHead.get.toString.shouldEqual(expected);
    // The release commit holds everything the release generated.
    repo.getChangedFiles(staged: false).length.shouldEqual(0);
    repo.getChangedFiles(staged: true).length.shouldEqual(0);

    // A re-run on the released HEAD recognises the release: no new tag, and
    // nothing to release.
    runOdoodCLI(project, "assembly", "release").shouldEqual(0);
    runOdoodCLI(project, "assembly", "release", "--fail-nothing-to-release")
        .shouldEqual(1);
    repo.listLocalTags().length.shouldEqual(1);

    // A commit that changes no addon leaves nothing to release again.
    assembly.path.join("NOTES.md").writeFile("notes\n");
    repo.add(assembly.path.join("NOTES.md"));
    repo.commit("Add notes");
    runOdoodCLI(project, "assembly", "release", "--fail-nothing-to-release")
        .shouldEqual(1);
    repo.listLocalTags().length.shouldEqual(1);

    infof("Testing assembly release CLI for %s. Complete: Ok.", project);
}


/** Run basic tests for project
  *
  * Params:
  *    project = project to run tests for
  *    ukey = optional unique key to be used to split naming during parallel run
  **/
void runBasicTests(Project project, in string ukey="n") {
    /* Plan:
     * - test server management
     * - test database management
     * - test repo downloading
     * - test addons testing
     */

    // Test server management
    testServerManagement(project, ukey);

    // Test LOdoo Database operations
    testDatabaseManagement(project, ukey);

    // Test basic addons management
    testAddonsManagementBasic(project, ukey);

    // Test running scripts
    testRunningScripts(project, ukey);

    // Test assemblies
    testAssembly(project, ukey);

    // TODO: Complete the test
}

@("Basic Test Odoo 20")
unittest {
    // Creating a database fails on older servers: Odoo 20 uses the
    // `any_value()` aggregate, added in PostgreSQL 16.
    immutable pg_version = connectPostgres.serverVersion;
    if (pg_version.major < 16) {
        warningf("Skipping Odoo 20 tests: they need PostgreSQL 16+, server is %s.", pg_version);
        return;
    }

    auto temp_path = createTempPath(
        environment.get("TEST_ODOO_TEMP", std.file.tempDir),
        "tmp-odood-20",
    );
    scope(exit) temp_path.remove();

    // Create database use for odoo 20 instance
    createDbUser("odood20test", "odoo");

    auto project = new Project(temp_path, OdooSerie(20));
    auto odoo_conf = project.odooConfigBuilder
        .setDBConfig(
            environment.get("POSTGRES_HOST", "localhost"),
            environment.get("POSTGRES_PORT", "5432"),
            "odood20test",
            "odoo")
        .setHttp("localhost", "20069")
        .result();
    project.initialize(odoo_conf, project.odoo.serie.getVenvOptions);
    project.save();

    // Test created project
    project.project_root.shouldEqual(temp_path);
    project.odoo.serie.shouldEqual(OdooSerie(20));
    project.config_path.shouldEqual(temp_path.join("odood.yml"));

    testBarcodeRendering(project);

    // Run basic tests
    //project.runBasicTests("o20");

    // TODO: test addons management once the addons it uses are ported to 20

    // Test server management
    testServerManagement(project, "o20");

    // Test LOdoo Database operations
    testDatabaseManagement(project, "o20");

    // Test basic addons management
    //testAddonsManagementBasic(project, "o20");

    // Test running scripts
    testRunningScripts(project, "o20");

    testTranslationsRegenerate(project);
}

@("Basic Test Odoo 19")
unittest {
    auto temp_path = createTempPath(
        environment.get("TEST_ODOO_TEMP", std.file.tempDir),
        "tmp-odood-19",
    );
    scope(exit) temp_path.remove();

    // Create database use for odoo 19 instance
    createDbUser("odood19test", "odoo");

    auto project = new Project(temp_path, OdooSerie(19));
    auto odoo_conf = project.odooConfigBuilder
        .setDBConfig(
            environment.get("POSTGRES_HOST", "localhost"),
            environment.get("POSTGRES_PORT", "5432"),
            "odood19test",
            "odoo")
        .setHttp("localhost", "19069")
        .result();
    project.initialize(odoo_conf, project.odoo.serie.getVenvOptions);
    project.save();

    // Test created project
    project.project_root.shouldEqual(temp_path);
    project.odoo.serie.shouldEqual(OdooSerie(19));
    project.config_path.shouldEqual(temp_path.join("odood.yml"));

    testBarcodeRendering(project);

    // Run basic tests
    project.runBasicTests("o19");

    testTranslationsRegenerate(project);
}

@("Basic Test Odoo 18")
unittest {
    auto temp_path = createTempPath(
        environment.get("TEST_ODOO_TEMP", std.file.tempDir),
        "tmp-odood-18",
    );
    scope(exit) temp_path.remove();

    // Create database use for odoo 18 instance
    createDbUser("odood18test", "odoo");

    auto project = new Project(temp_path, OdooSerie(18));
    auto odoo_conf = project.odooConfigBuilder
        .setDBConfig(
            environment.get("POSTGRES_HOST", "localhost"),
            environment.get("POSTGRES_PORT", "5432"),
            "odood18test",
            "odoo")
        .setHttp("localhost", "18069")
        .result();
    project.initialize(odoo_conf, project.odoo.serie.getVenvOptions);
    project.save();

    // Test created project
    project.project_root.shouldEqual(temp_path);
    project.odoo.serie.shouldEqual(OdooSerie(18));
    project.config_path.shouldEqual(temp_path.join("odood.yml"));

    testBarcodeRendering(project);

    // Run basic tests
    project.runBasicTests("o18");

    // Covers the export via server options, used up to Odoo 18
    testTranslationsRegenerate(project);
}

@("Basic Test Odoo 17")
unittest {
    auto temp_path = createTempPath(
        environment.get("TEST_ODOO_TEMP", std.file.tempDir),
        "tmp-odood-17",
    );
    scope(exit) temp_path.remove();

    // Create database use for odoo 17 instance
    createDbUser("odood17test", "odoo");

    auto project = new Project(temp_path, OdooSerie(17));
    auto odoo_conf = project.odooConfigBuilder
        .setDBConfig(
            environment.get("POSTGRES_HOST", "localhost"),
            environment.get("POSTGRES_PORT", "5432"),
            "odood17test",
            "odoo")
        .setHttp("localhost", "17069")
        .result();
    project.initialize(odoo_conf, project.odoo.serie.getVenvOptions);
    project.save();

    // Test created project
    project.project_root.shouldEqual(temp_path);
    project.odoo.serie.shouldEqual(OdooSerie(17));
    project.config_path.shouldEqual(temp_path.join("odood.yml"));

    // Run basic tests
    project.runBasicTests("o17");
}


@("Basic Test Odoo 16")
unittest {
    auto temp_path = createTempPath(
        environment.get("TEST_ODOO_TEMP", std.file.tempDir),
        "tmp-odood-16",
    );
    scope(exit) temp_path.remove();

    // Create database use for odoo 16 instance
    createDbUser("odood16test", "odoo");

    auto project = new Project(temp_path, OdooSerie(16));
    auto odoo_conf = project.odooConfigBuilder
        .setDBConfig(
            environment.get("POSTGRES_HOST", "localhost"),
            environment.get("POSTGRES_PORT", "5432"),
            "odood16test",
            "odoo")
        .setHttp("localhost", "16069")
        .result();
    project.initialize(odoo_conf, project.odoo.serie.getVenvOptions);
    project.save();

    // Test created project
    project.project_root.shouldEqual(temp_path);
    project.odoo.serie.shouldEqual(OdooSerie(16));
    project.config_path.shouldEqual(temp_path.join("odood.yml"));

    // Run basic tests
    project.runBasicTests("o16");
}


version(x86_64)
@("Basic Test Odoo 15")
unittest {
    auto temp_path = createTempPath(
        environment.get("TEST_ODOO_TEMP", std.file.tempDir),
        "tmp-odood-15",
    );
    scope(exit) temp_path.remove();

    // Create database use for odoo 15 instance
    createDbUser("odood15test", "odoo");

    auto project = new Project(temp_path, OdooSerie(15));
    auto odoo_conf = project.odooConfigBuilder
        .setDBConfig(
            environment.get("POSTGRES_HOST", "localhost"),
            environment.get("POSTGRES_PORT", "5432"),
            "odood15test",
            "odoo")
        .setHttp("localhost", "15069")
        .result();
    project.initialize(odoo_conf, project.odoo.serie.getVenvOptions);
    project.save();

    // Test created project
    project.project_root.shouldEqual(temp_path);
    project.odoo.serie.shouldEqual(OdooSerie(15));
    project.config_path.shouldEqual(temp_path.join("odood.yml"));

    // Run basic tests
    project.runBasicTests("o15");
}


version(x86_64)
@("Basic Test Odoo 14")
unittest {
    auto temp_path = createTempPath(
        environment.get("TEST_ODOO_TEMP", std.file.tempDir),
        "tmp-odood-14",
    );
    scope(exit) temp_path.remove();

    // Create database use for odoo 14 instance
    createDbUser("odood14test", "odoo");

    auto project = new Project(temp_path, OdooSerie(14));
    auto odoo_conf = project.odooConfigBuilder
        .setDBConfig(
            environment.get("POSTGRES_HOST", "localhost"),
            environment.get("POSTGRES_PORT", "5432"),
            "odood14test",
            "odoo")
        .setHttp("localhost", "14069")
        .result();
    project.initialize(odoo_conf, project.odoo.serie.getVenvOptions);
    project.save();

    // Test created project
    project.project_root.shouldEqual(temp_path);
    project.odoo.serie.shouldEqual(OdooSerie(14));
    project.config_path.shouldEqual(temp_path.join("odood.yml"));

    // Run basic tests
    project.runBasicTests("o14");
}


version(x86_64)
@("Basic Test Odoo 13")
unittest {
    auto temp_path = createTempPath(
        environment.get("TEST_ODOO_TEMP", std.file.tempDir),
        "tmp-odood-13",
    );
    scope(exit) temp_path.remove();

    // Create database use for odoo 14 instance
    createDbUser("odood13test", "odoo");

    auto project = new Project(temp_path, OdooSerie(13));
    auto odoo_conf = project.odooConfigBuilder
        .setDBConfig(
            environment.get("POSTGRES_HOST", "localhost"),
            environment.get("POSTGRES_PORT", "5432"),
            "odood13test",
            "odoo")
        .setHttp("localhost", "13069")
        .result();
    project.initialize(odoo_conf, project.odoo.serie.getVenvOptions);
    project.save();

    // Test created project
    project.project_root.shouldEqual(temp_path);
    project.odoo.serie.shouldEqual(OdooSerie(13));
    project.config_path.shouldEqual(temp_path.join("odood.yml"));

    // Run basic tests
    project.runBasicTests("o13");
}


version(x86_64)
@("Basic Test Odoo 12")
unittest {
    auto temp_path = createTempPath(
        environment.get("TEST_ODOO_TEMP", std.file.tempDir),
        "tmp-odood-12",
    );
    scope(exit) temp_path.remove();

    // Create database use for odoo 14 instance
    createDbUser("odood12test", "odoo");

    auto project = new Project(temp_path, OdooSerie(12));
    auto odoo_conf = project.odooConfigBuilder
        .setDBConfig(
            environment.get("POSTGRES_HOST", "localhost"),
            environment.get("POSTGRES_PORT", "5432"),
            "odood12test",
            "odoo")
        .setHttp("localhost", "12069")
        .result();
    project.initialize(odoo_conf, project.odoo.serie.getVenvOptions);
    project.save();

    // Test created project
    project.project_root.shouldEqual(temp_path);
    project.odoo.serie.shouldEqual(OdooSerie(12));
    project.config_path.shouldEqual(temp_path.join("odood.yml"));

    // Run basic tests
    project.runBasicTests("o12");
}


@("Test resintall Odoo 16 to 17")
unittest {
    auto temp_path = createTempPath(
        environment.get("TEST_ODOO_TEMP", std.file.tempDir),
        "tmp-odood-16-17",
    );
    scope(exit) temp_path.remove();

    // Create database use for odoo 16 instance
    createDbUser("odood16to17test", "odoo");

    auto project = new Project(temp_path, OdooSerie(16));
    auto odoo_conf = project.odooConfigBuilder
        .setDBConfig(
            environment.get("POSTGRES_HOST", "localhost"),
            environment.get("POSTGRES_PORT", "5432"),
            "odood16to17test",
            "odoo")
        .setHttp("localhost", "16169")
        .result();
    project.initialize(odoo_conf, project.odoo.serie.getVenvOptions);
    project.save();

    // Test created project
    project.project_root.shouldEqual(temp_path);
    project.odoo.serie.shouldEqual(OdooSerie(16));
    project.config_path.shouldEqual(temp_path.join("odood.yml"));


    // Test server management
    testServerManagement(project);

    // Test that server initialization works fine
    project.server.getServerRunner("--stop-after-init", "--no-http").execute;

    // Reinstall Odoo to version 17
    project.reinstallOdoo(
        OdooSerie(17), project.odoo_install_type, OdooSerie(17).getVenvOptions);

    // Test project after Odoo reinstalled to version 17
    project.project_root.shouldEqual(temp_path);
    project.odoo.serie.shouldEqual(OdooSerie(17));
    project.config_path.shouldEqual(temp_path.join("odood.yml"));

    // Test that server initialization works fine
    project.server.getServerRunner("--stop-after-init", "--no-http").execute;

    // Run basic tests
    project.runBasicTests("reo16t17");
}


// Unittests for virtualenvs.
// Just test if it could build python with different configurations.
@("Test virtualenv initialization (build)")
unittest {
    import std.process;
    import thepath.utils: createTempPath;
    import unit_threaded.assertions;
    import odood.lib.python.venv;
    import versioned: Version;

    if (environment.get("ODOOD_PREFER_PY_INSTALL", "build") != "build") {
        info("Skipping python build tests: ODOOD_PREFER_PY_INSTALL is not 'build'");
        return;
    }

    auto save_env = environment.toAA;
    scope(exit) {
        // Restore env on exit
        if ("ODOOD_CACHE_DIR" in save_env)
            environment["ODOOD_CACHE_DIR"] = save_env["ODOOD_CACHE_DIR"];
        else
            environment.remove("ODOOD_CACHE_DIR");
    }

    auto root = createTempPath;
    scope(exit) root.remove();

    // No cachedir. Just test that venv installed and works
    auto venv1 = VirtualEnv(root.join("venv1"), PySerie.py3);
    venv1.initializeVirtualEnv(VenvOptions(
        install_type: PyInstallType.Build,
        py_version: "3.10.16",
    ));
    venv1.py_version.shouldEqual(Version(3, 10, 16));

    // Enable cachedir
    environment["ODOOD_CACHE_DIR"] = root.join("cache").toString;
    root.join("cache").exists.shouldBeFalse;

    // Create venv 2
    auto venv2 = VirtualEnv(root.join("venv2"), PySerie.py3);
    venv2.initializeVirtualEnv(VenvOptions(
        install_type: PyInstallType.Build,
        py_version: "3.10.16",
    ));
    venv2.py_version.shouldEqual(Version(3, 10, 16));

    // Check that python 3.10.16 is placed in cache
    root.join("cache").join("python", "python-3.10.16.tgz").exists.shouldBeTrue;

    // Create third venv with same python version
    auto venv3 = VirtualEnv(root.join("venv3"), PySerie.py3);
    venv3.initializeVirtualEnv(VenvOptions(
        install_type: PyInstallType.Build,
        py_version: "3.10.16",
    ));
    venv3.py_version.shouldEqual(Version(3, 10, 16));
}


@("Test virtualenv initialization (pyenv)")
unittest {
    import std.process;
    import thepath.utils: createTempPath;
    import unit_threaded.assertions;
    import odood.lib.python.venv;
    import odood.lib.python.odoo: suggestPythonVersion;
    import versioned: Version;

    if (environment.get("ODOOD_PREFER_PY_INSTALL", "") != "pyenv") {
        info("Skipping pyenv tests: ODOOD_PREFER_PY_INSTALL is not 'pyenv'");
        return;
    }

    auto root = createTempPath;
    scope(exit) root.remove();

    // The Odoo 17 tests install this version too, so pyenv builds no extra python.
    immutable py_version = OdooSerie(17).suggestPythonVersion;

    auto venv = VirtualEnv(root.join("venv"), PySerie.py3);
    venv.initializeVirtualEnv(VenvOptions(
        install_type: PyInstallType.PyEnv,
        py_version: py_version,
    ));
    venv.py_version.shouldEqual(Version(py_version));
}


@("Test script resolution precedence")
unittest {
    import thepath.utils: createTempPath;
    import unit_threaded.assertions;
    import std.typecons: Nullable, nullable;
    import odood.project.odoo.script: resolveScriptPath;

    auto root = createTempPath;
    scope(exit) root.remove();

    // Path resolution does not need an installed Odoo, so a lightweight project
    // (test constructor) is enough.
    auto project = new Project(root.join("project"), OdooSerie(17));

    auto repo = root.join("repo");
    auto repo_scripts = repo.join(".odood-scripts");
    auto project_scripts = project.project_root.join("scripts");
    repo_scripts.mkdir(true);
    project_scripts.mkdir(true);

    // <repo>/.odood-scripts/ takes precedence over <project>/scripts/ when both
    // provide the script and a repo is in context.
    repo_scripts.join("shared.py").writeFile("repo");
    project_scripts.join("shared.py").writeFile("project");
    resolveScriptPath(project, "shared.py", repo.nullable)
        .readFileText.shouldEqual("repo");

    // <project>/scripts/ is used when the script is not in the repo dir.
    project_scripts.join("only_project.sql").writeFile("project");
    resolveScriptPath(project, "only_project.sql", repo.nullable)
        .readFileText.shouldEqual("project");

    // Without a repo in context, <repo>/.odood-scripts/ is not searched, so the
    // shared name resolves to <project>/scripts/ instead.
    resolveScriptPath(project, "shared.py", Nullable!Path.init)
        .readFileText.shouldEqual("project");

    // Absolute paths are used as is, regardless of the convention directories.
    auto abs_script = root.join("abs_script.py");
    abs_script.writeFile("abs");
    resolveScriptPath(project, abs_script.toString, repo.nullable)
        .readFileText.shouldEqual("abs");

    // A name that is nowhere on the search path fails.
    resolveScriptPath(project, "does_not_exist.py", repo.nullable)
        .shouldThrow!OdoodException;

    // A non-existent absolute path fails too.
    resolveScriptPath(project, root.join("missing.py").toString, repo.nullable)
        .shouldThrow!OdoodException;
}
