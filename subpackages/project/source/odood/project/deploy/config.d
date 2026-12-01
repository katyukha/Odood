module odood.project.deploy.config;

private import std.conv: to;
private import std.range: empty;
private import std.exception: enforce;
private import std.format: format;
private import std.typecons: Nullable;

private import thepath: Path;
private import theprocess: Process, resolveProgram, systemUserExists;

private import odood.project:
    Project,
    OdooInstallType,
    ODOOD_SYSTEM_CONFIG_PATH;
private import odood.project.config:
    ProjectServerSupervisor,
    ProjectConfigDirectories,
    ProjectConfigOdoo;
private import odood.project.deploy.exception: OdoodDeployException;
private import odood.lib.python.venv: VenvOptions, PyInstallType;
private import odood.utils.odoo.serie: OdooSerie;
private import odood.utils: generateRandomString;
private import odood.git: GitURL;

immutable auto DEFAULT_PASSWORD_LEN = 32;

/** Known system CA bundle paths, ordered by preference.
  * The first path that exists on the system will be used.
  **/
private immutable string[] KNOWN_CA_BUNDLE_PATHS = [
    "/etc/ssl/certs/ca-certificates.crt",       // Debian, Ubuntu, Alpine
    "/etc/pki/tls/certs/ca-bundle.crt",          // RHEL, CentOS, Fedora
    "/etc/ssl/ca-bundle.pem",                     // openSUSE
    "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",  // RHEL/CentOS (alt)
];

/** Detect system CA bundle path.
  * Returns the first known path that exists, or null if none found.
  **/
Nullable!Path detectSystemCABundle() {
    foreach (p; KNOWN_CA_BUNDLE_PATHS) {
        auto path = Path(p);
        if (path.exists)
            return Nullable!Path(path);
    }
    return Nullable!Path.init;
}

unittest {
    // detectSystemCABundle should return a valid path or null, never throw.
    auto result = detectSystemCABundle();
    // On CI (Ubuntu), the Debian path should exist.
    // On other systems, we just verify it doesn't crash.
}


/** Odoo database cofiguration to be deployed
  **/
struct DeployConfigDatabase {
    string host="localhost";
    string port="5432";
    string user="odoo";
    string password;
    bool local_postgres=false;
}


/** Odoo configuration to be deployed
  **/
struct DeployConfigOdoo {
    OdooSerie serie;
    bool proxy_mode=false;
    string http_host=null;
    string http_port="8069";
    string websocket_port="8072";
    uint workers=0;

    string server_user="odoo";

    /// Optional fixed UID/GID for the system user created for Odoo.
    /// Left unset for standard installs (the UID is then allocated
    /// dynamically by useradd). Used by container builds that need a
    /// deterministic UID/GID to match the runtime securityContext.
    Nullable!uint server_user_uid;
    Nullable!uint server_user_gid;

    bool use_system_ca_bundle = false;
    Nullable!Path system_ca_bundle_path;
    ProjectServerSupervisor server_supervisor=ProjectServerSupervisor.Systemd;
    Path server_init_script_path = Path(
        "/", "etc", "init.d", "odoo");
    Path server_systemd_service_path = Path(
        "/", "etc", "systemd", "system", "odoo.service");

    /// Pidfile of the init script, which writes it as root.
    Path pidfile = Path("/", "var", "run", "odoo.pid");

    bool log_to_stderr = false;
}


/** Configuration for nginx deployment
  **/
struct DeployConfigNginx {
    bool enable = false;
    string server_name = null;


    bool ssl_on = false;
    bool tls12_compat = false;
    Path ssl_cert = Path("/", "etc", "nginx", "ssl", "server.crt");
    Path ssl_key = Path("/", "etc", "nginx", "ssl", "server.key");

    Path config_path = Path("/", "etc", "nginx", "conf.d", "odoo.conf");
}


/** Deploy configuration
  **/
struct DeployConfig {
    Path deploy_path = Path("/", "opt", "odoo");
    VenvOptions venv_options;
    OdooInstallType install_type=OdooInstallType.Archive;

    DeployConfigDatabase database;
    DeployConfigOdoo odoo;

    bool logrotate_enable = false;
    Path logrotate_config_path = Path("/", "etc", "logrotate.d", "odoo");

    DeployConfigNginx nginx;

    bool fail2ban_enable = false;
    Path fail2ban_filter_path = Path("/", "etc", "fail2ban", "filter.d", "odoo-auth.conf");
    Path fail2ban_jail_path = Path("/", "etc", "fail2ban", "jail.d", "odoo-auth.conf");

    bool letsencrypt_enable = false;
    string letsencrypt_email = null;
    Path letsencrypt_webroot = Path("/", "var", "acme_challenge_webroot");
    uint letsencrypt_rsa_key_size = 4096;

    Nullable!GitURL assembly_repo;

    /** Validate deploy config
      * Throw exception if config is not valid.
      **/
    void ensureValid() const {
        enforce!OdoodDeployException(
            this.odoo.serie.isValid,
            "Odoo version is not valid");
        enforce!OdoodDeployException(
            !this.deploy_path.exists,
            "Deploy path %s already exists. ".format(this.deploy_path) ~
            "It seems that there was attempt to install Odoo. " ~
            "This command can install Odoo only on clean machine.");
        enforce!OdoodDeployException(
            !ODOOD_SYSTEM_CONFIG_PATH.exists,
            "Odood system-wide config already exists at %s. ".format(ODOOD_SYSTEM_CONFIG_PATH) ~
            "It seems that there was attempt to install Odoo. " ~
            "This command can install Odoo only on clean machine.");

        if (this.venv_options.install_type == PyInstallType.PyEnv) {
            // Ensure that pyenv is available, when user requests installation via pyenv
            enforce!OdoodDeployException(!resolveProgram("pyenv").isNull, "pyenv not available!");
        }

        if (this.logrotate_enable) {
            enforce!OdoodDeployException(
                !this.odoo.log_to_stderr,
                "logrotate cannot be enabled together with --log-to-stderr: " ~
                "no log file is created when logging to stderr.");
            enforce!OdoodDeployException(
                !Path("/", "etc", "logrotate.d", "odoo").exists,
                "It seems that Odoo config for logrotate already exists!");
        }

        final switch(this.odoo.server_supervisor) {
            case ProjectServerSupervisor.Odood:
                // Do nothing, no additional check needed.
                break;
            case ProjectServerSupervisor.InitScript:
                enforce!OdoodDeployException(
                    !this.odoo.server_init_script_path.exists,
                    "It seems that init.d script for Odoo already exists!");
                break;
            case ProjectServerSupervisor.Systemd:
                enforce!OdoodDeployException(
                    !this.odoo.server_systemd_service_path.exists,
                    "It seems that systemd service for Odoo already exists!");
                break;
        }

        enforce!OdoodDeployException(
            !this.database.password.empty,
            "Password for database must not be empty!");

        if (this.database.local_postgres)
            // If local postgres requested, we expect that `postgres` user exists in system.
            enforce!OdoodDeployException(
                systemUserExists("postgres"),
                "Local postgres requested, but 'postgresql' package seems not installed!");

        if (this.nginx.enable)
            // If local nginx requested, ensure it is installed
            Process("nginx")
                .withArgs("-v")
                .execute
                .ensureOk!OdoodDeployException(
                    "Local Nginx requested, but it seems that nginx is not installed!", true);

        if (this.fail2ban_enable)
            Process("fail2ban-client")
                .withArgs("--version")
                .execute
                .ensureOk!OdoodDeployException(
                    "Enable fail2ban requested, but it seems that fail2ban is not available", true);
        if (this.nginx.ssl_on && !this.letsencrypt_enable) {
            // Check SSL keys only if let's encrypt not enabled.
            // In case of let's encrypt, we expect that SSL will be generated after installation.
            enforce!OdoodDeployException(
                this.nginx.ssl_key.exists(),
                "SSL enabled, but provided SSL key (%s) does not exists!".format(this.nginx.ssl_key));
            enforce!OdoodDeployException(
                this.nginx.ssl_cert.exists(),
                "SSL enabled, but provided SSL certificate (%s) does not exists!".format(this.nginx.ssl_cert));
        }

        if (this.odoo.use_system_ca_bundle)
            enforce!OdoodDeployException(
                !this.odoo.system_ca_bundle_path.isNull
                    && this.odoo.system_ca_bundle_path.get.exists,
                "Use system CA bundle requested, but no CA bundle found. " ~
                "Install the `ca-certificates` package and try again.");

        if (this.letsencrypt_enable) {
            enforce!OdoodDeployException(
                !this.letsencrypt_email.empty,
                "Let's Encrypt enabled, but lets encrypt email is not specified.");
            enforce!OdoodDeployException(
                this.nginx.enable,
                "Let's Encrypt enabled, but local nginx is not enabled.");
            enforce!OdoodDeployException(
                this.nginx.ssl_on,
                "Let's Encrypt enabled, but local nginx ssl is not enabled.");
            enforce!OdoodDeployException(
                !this.nginx.server_name.empty,
                "Let's Encrypt enabled, server-name not specified.");
            Process("certbot")
                .withArgs("--version")
                .execute
                .ensureOk!OdoodDeployException(
                    "Let's Encrypt enabled, but certbot is not installed.");
        }
    }

    /** Prepare odoo configuration file for this deployment
      * based on this deployment configuration
      **/
    auto prepareOdooConfig(in Project project) const
    in (
        project.odoo.serie == this.odoo.serie
    ) {
        // Note: when log_to_stderr is set, project.odoo.logfile is null, so the
        // builder omits the logfile key — nothing to remove.
        auto odoo_config = project.odooConfigBuilder
            .setDBConfig(database.host, database.port, database.user, database.password)
            .setHttp(odoo.http_host, odoo.http_port)
            .result;

        odoo_config["options"].setKey(
            "admin_passwd", generateRandomString(DEFAULT_PASSWORD_LEN));

        // TODO: Configure automatically, set memory limits based on available RAM and CPU
        odoo_config["options"].setKey("workers", odoo.workers.to!string);

        if (odoo.proxy_mode || nginx.enable)
            odoo_config["options"].setKey("proxy_mode", "True");

        return odoo_config;
    }

    /** Home directory of the server user, and the only place besides the
      * data and log directories that Odoo can write to. The project root
      * itself belongs to root.
      **/
    Path server_user_home() const => this.deploy_path.join("home");

    /** Prepare Odood project for deployment
      **/
    auto prepareOdoodProject() const {
        auto project_directories = ProjectConfigDirectories(this.deploy_path);
        auto project_odoo = ProjectConfigOdoo(
            this.deploy_path, project_directories, this.odoo.serie);
        project_odoo.server_user = this.odoo.server_user;
        project_odoo.server_supervisor = this.odoo.server_supervisor;
        project_odoo.server_systemd_service_path = this.odoo.server_systemd_service_path;
        project_odoo.server_init_script_path = this.odoo.server_init_script_path;
        /* Only the init script writes the pidfile as root. Otherwise Odoo
         * writes it as the server user, who can write to its home only. */
        project_odoo.pidfile =
            this.odoo.server_supervisor == ProjectServerSupervisor.InitScript
                ? this.odoo.pidfile
                : this.server_user_home.join("odoo.pid");
        if (this.odoo.log_to_stderr)
            project_odoo.logfile.nullify;

        /* On deployment, there is only one config file.
         * There is no need for separate config file for tests,
         * because if it is test machine, then it will be used only for tests.
         * separate test configfile is useful mostly for local development
         */
        project_odoo.testconfigfile = project_odoo.configfile;

        return new Project(
            this.deploy_path,
            project_directories,
            project_odoo);
    }
}


// The pidfile goes where its writer can write: /var/run for the init script
// (root), the server user's home otherwise.
unittest {
    import unit_threaded.assertions;

    DeployConfig config;
    config.deploy_path = Path("/opt/odoo");
    config.odoo.serie = OdooSerie("18.0");

    config.odoo.server_supervisor = ProjectServerSupervisor.Odood;
    config.prepareOdoodProject().odoo.pidfile.shouldEqual(Path("/opt/odoo/home/odoo.pid"));

    config.odoo.server_supervisor = ProjectServerSupervisor.InitScript;
    config.prepareOdoodProject().odoo.pidfile.shouldEqual(Path("/var/run/odoo.pid"));
}
