# Production deployment

## Overview

Production installation focuses more on security and stability.
Thus, it does the following additional tasks:
- Creates separate user to run Odoo
- Creates a systemd service to run Odoo at startup (or an init script, which is deprecated)
- Optionally configures:
  - logrotate
  - nginx
  - fail2ban
  - certbot

Also, production installation expects that it is running on a clean system, and no other Odoo is installed on the same system.

## Indirect dependencies

**Note** that *Odood* will not automatically install indirect dependencies, so you have to manually install the following system packages (if needed):
- [postgresql](https://www.postgresql.org/) - the PostgreSQL server must be installed manually before running `odood deploy` with the `--local-postgres` option.
  Note, that Odoo 20.0 needs PostgreSQL 16 or newer, which *Ubuntu 22.04* (14) and *Debian 12* (15) do not ship.
- [wkhtmltopdf](https://github.com/wkhtmltopdf/packaging/releases) - required to generate PDF reports. See the [Odoo docs](https://github.com/odoo/odoo/wiki/Wkhtmltopdf) for more info.
- [nginx](https://nginx.org/) - if you want to expose the installed Odoo to the external world via `nginx`. In this case, Odood will automatically generate a template config for `nginx`.
- [certbot](https://certbot.eff.org/) - if you want to automatically generate [Let's Encrypt](https://letsencrypt.org/) certificates.
- [fail2ban](https://github.com/fail2ban/fail2ban) [Optional] - if you want to automatically block incorrect logins by IP. In this case Odood will automatically generate configs for `fail2ban`.

On *Ubuntu 24.04* or *26.04* the required dependencies can be installed via:

```bash
sudo apt install postgresql nginx certbot

wget -O /tmp/wkhtmltopdf-0.12.6.1-3.deb https://github.com/wkhtmltopdf/packaging/releases/download/0.12.6.1-3/wkhtmltox_0.12.6.1-3.jammy_amd64.deb
sudo apt install /tmp/wkhtmltopdf-0.12.6.1-3.deb
```

**Note**: choose the right release for your operating system when installing [wkhtmltopdf](https://github.com/wkhtmltopdf/packaging/releases).

## Deployment

Assuming all needed indirect system dependencies (in this example only the PostgreSQL server) are already installed,
use the following command to install Odoo 18 for production with local postgres:

```bash
sudo odood deploy -v 18 --local-postgres --supervisor=systemd
```

After this command completes, Odoo is installed and configured to use the local postgresql.
This Odoo instance will be managed by a `systemd` service.

**Note:** on a production installation each call to `odood` has to be run with `sudo` or as superuser.
Odood will automatically handle switching access rights when needed.

Also, it is recommended to use the [assembly](./assembly.md) functionality to manage third-party addons on production instances.
With an assembly the server can be deployed as follows:

```bash
sudo odood deploy -v 18 \
    --local-postgres \
    --supervisor=systemd \
    --assembly-repo=https://github.com/my/assembly
```

This way, the server will be automatically configured to use the assembly `https://github.com/my/assembly`.
The Debian packages the assembly lists in its spec are installed as well (see
[System packages](./assembly.md#system-packages)).

## Key `odood deploy` flags

| Flag | Description |
|---|---|
| `-v <series>` / `--odoo-version` | Odoo series to deploy (default: `17.0`) |
| `--supervisor=<name>` | Process supervisor: `systemd`, `odood`, or `init-script` ([deprecated](#init-scripts-deprecated)) (default: `systemd`) |
| `--local-postgres` | Configure the local PostgreSQL server (requires PostgreSQL installed) |
| `--db-host` / `--db-port` / `--db-user` / `--db-password` | Connection to an external PostgreSQL (instead of `--local-postgres`) |
| `-w <n>` / `--workers` | Number of Odoo workers; `0` = threaded mode (default: `0`) |
| `--proxy-mode` | Enable `proxy_mode` in the Odoo config (behind a reverse proxy) |
| `--local-nginx` | Autoconfigure local nginx (requires nginx installed) |
| `--local-nginx-server-name=<name>` | Server name for the generated nginx config |
| `--local-nginx-ssl` | Enable SSL in the nginx config |
| `--local-nginx-ssl-cert` / `--local-nginx-ssl-key` | Paths to the SSL certificate/key (e.g. self-signed) |
| `--tls12-compat` | Also allow TLS 1.2 for older clients (default: TLS 1.3 only) |
| `--letsencrypt` | Enable [Let's Encrypt](https://letsencrypt.org/) configuration (requires certbot) |
| `--letsencrypt-email=<email>` | Email for the Let's Encrypt account |
| `--enable-logrotate` | Configure logrotate for Odoo logs |
| `--enable-fail2ban` | Configure fail2ban to block repeated failed logins (requires fail2ban installed) |
| `--assembly-repo=<url>` | Configure the instance to use an [assembly](./assembly.md) from this git repository |
| `--log-to-stderr` | No log file; log to stdout/stderr (for container builds) |
| `--use-system-ca-bundle` | Make Odoo use the system CA certificate store instead of the bundled certifi bundle (sets `REQUESTS_CA_BUNDLE` in the [environment file](#environment-variables)) |
| `--server-user-uid` / `--server-user-gid` | Create the Odoo system user/group with a fixed UID/GID (for container builds with a matching `securityContext`) |
| `--py-version` / `--node-version` | Build a specific Python / install a specific Node.js version |

Run `odood deploy --help` for the full list of options.

## Init scripts (deprecated)

`--supervisor=init-script` is deprecated. odood 0.8.0 removes it completely: it no longer
generates init scripts, and no longer starts or stops Odoo through one. Move existing
init-script deployments before upgrading to 0.8.0. Debian fully supports only systemd,
and systemd 255 deprecated its support for SysV init scripts.

Deploy new servers with `--supervisor=systemd`, the default. On a host without systemd
(Devuan, MX Linux in sysvinit mode, a container) use `--supervisor=odood`: odood then
starts and stops Odoo itself, but nothing starts it at boot. Add it to the host's boot,
for example with a root cron entry `@reboot odood server start`.

### Moving an existing init-script deployment

Move it to systemd when the host runs systemd, otherwise to the odood supervisor. The
commands below use the default paths (`/opt/odoo`, user `odoo`); adjust them if the
server was deployed elsewhere.

1. If the init script sets `REQUESTS_CA_BUNDLE` (deployed with `--use-system-ca-bundle`
   before odood 0.7.2), carry it over to the [environment file](#environment-variables),
   which systemd and odood both read. Use the path the script sets:

   ```bash
   grep REQUESTS_CA_BUNDLE /etc/init.d/odoo
   echo "REQUESTS_CA_BUNDLE='/etc/ssl/certs/ca-certificates.crt'" | sudo tee -a /opt/odoo/conf/odoo.env
   sudo chown root:odoo /opt/odoo/conf/odoo.env
   sudo chmod 640 /opt/odoo/conf/odoo.env
   ```

2. Stop Odoo and remove the init script:

   ```bash
   sudo /etc/init.d/odoo stop
   sudo update-rc.d -f odoo remove
   sudo rm /etc/init.d/odoo
   ```

   A script generated by odood 0.4.3–0.7.1 cannot stop Odoo: it only prints its usage.
   Stop Odoo with `sudo pkill -u odoo` instead.

3. **With systemd:** create `/etc/systemd/system/odoo.service`, the unit `odood deploy`
   writes:

   ```ini
   [Unit]
   Description=Odoo Open Source ERP and CRM
   After=network.target

   [Service]
   Type=simple
   User=odoo
   Group=odoo
   ExecStart=/opt/odoo/venv/bin/odoo --config /opt/odoo/conf/odoo.conf
   KillMode=mixed
   EnvironmentFile=-/opt/odoo/conf/odoo.env
   Restart=always
   RestartSec=5s
   RestartSteps=5
   RestartMaxDelaySec=160s

   [Install]
   WantedBy=multi-user.target
   ```

   For Odoo 10 the script is `odoo-bin`, for 8.0 and 9.0 `odoo.py`. Then enable it, and
   in `/etc/odood.yml`, in the `odoo` section, set `server-supervisor: systemd` and
   `server-systemd-service-path: /etc/systemd/system/odoo.service`:

   ```bash
   sudo systemctl daemon-reload
   sudo systemctl enable --now odoo
   ```

   **Without systemd:** first give the Odoo user its own home, as in
   [Securing an existing deployment](#securing-an-existing-deployment). Then in
   `/etc/odood.yml`, in the `odoo` section, set `server-supervisor: odood` and
   `pidfile: /opt/odoo/home/odoo.pid`, start Odoo with `sudo odood server start`, and
   add that command to the host's boot as above. The pidfile has to move: with the
   odood supervisor, Odoo writes it as the Odoo user, who cannot write to `/var/run`.

## File ownership

`odood deploy` keeps the installation (`/opt/odoo` by default) owned by `root`, so
that Odoo cannot change its own code or configuration. The Odoo user owns only:

- `data/`: Odoo's data directory (filestore, sessions);
- `logs/`: the server log;
- `home/`: its home directory, which also holds the pidfile when odood itself starts
  and stops Odoo (`--supervisor=odood`).

The installation directory itself must belong to `root` too.

### Securing an existing deployment

Deployments made by odood 0.7.1 or older have `/opt/odoo` owned by the Odoo user, as
its home directory. `odood` warns about it when run as `root`. To fix it (default
paths and user; adjust them if the server was deployed elsewhere):

```bash
sudo systemctl stop odoo        # or: sudo odood server stop

# A home of its own for the Odoo user.
sudo install -d -o odoo -g odoo -m 750 /opt/odoo/home
sudo usermod --home /opt/odoo/home odoo

sudo chown root:root /opt/odoo
sudo chmod 755 /opt/odoo

sudo systemctl start odoo       # or: sudo odood server start
```

With the odood supervisor (`server-supervisor: odood` in `/etc/odood.yml`), also set
`pidfile: /opt/odoo/home/odoo.pid` in the `odoo` section before starting Odoo.

## Environment variables

Environment variables for Odoo, such as `REQUESTS_CA_BUNDLE`,
go in `conf/odoo.env` (`/opt/odoo/conf/odoo.env` by default).
Both the Odoo service and `odood` read this file: the systemd service through `EnvironmentFile=`,
and `odood` whenever it runs Odoo itself, for example to update addons,
create or restore databases, or run tests.
The deprecated init script does not read it.
So `sudo odood addons update` runs Odoo with the same variables as the service,
even though `sudo` does not pass on your shell's environment.

`odood deploy` creates the file, owned by `root` and readable by the Odoo user, like `odoo.conf`.
Restart Odoo after changing it.

```bash
# /opt/odoo/conf/odoo.env
REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
```

The file accepts only the forms that systemd, a shell and `odood` read the same way,
and `odood` refuses any other line, naming the line number:

- blank lines and lines starting with `#`;
- `NAME=value` with no spaces around `=`;
- an unquoted value made of letters, digits and `_ . / : , @ % + = -`;
- anything else in single quotes, on one line, with no `'` inside: `NAME='some value'`.
  Double quotes, `$` expansion, backslash escapes and `export` are not supported.

A variable already set in `odood`'s own environment wins over the file,
for example a container's environment or a one-off `sudo env NAME=value odood ...`.

## Backup and restore

### Backing up databases

Odood stores backups in the `backups/` directory of the installation.

```bash
# Backup a single database
sudo odood db backup mydb

# Backup all databases on this instance
sudo odood db backup -a
```

It is good practice to back up before any upgrade or configuration change.

### Restoring from backup

```bash
sudo odood db restore mydb /opt/odoo/backups/db-backup-mydb-2025-01-15-143002.a1b2.zip
```

To replace an existing database, add `-r` (`--recreate`):

```bash
sudo odood db restore -r mydb /opt/odoo/backups/db-backup-mydb-2025-01-15-143002.a1b2.zip
```

## Upgrading

### Upgrading with assembly (recommended)

If the server is configured to use [Assembly](./assembly.md), a single command handles the full upgrade:

```bash
sudo odood assembly upgrade --backup
```

This will:
1. Back up all databases (`--backup`)
2. Pull the latest assembly changes — fast-forward only, so it fails on local changes or a diverged branch
3. Install the missing Debian packages the pulled assembly definition lists (`--install-system-packages`)
4. Relink addons
5. Stop the server if it is running, then refresh the addon list and update the assembly's addons in every database
6. Start the server again if it was running (or with `--start`)

If an update fails, the command stops and leaves the server stopped; `--skip-errors` continues with the remaining databases instead.

Without `--install-system-packages`, Debian packages that the new assembly
version adds to its `system-packages` are not installed; the relink warns about them.

### Upgrading without assembly

If you manage third-party repositories directly:

```bash
# 1. Back up all databases
sudo odood db backup -a

# 2. Update Odoo itself to the latest revision of the current series
sudo odood venv update-odoo

# 3. Pull latest changes from all third-party repositories;
#    stop here if it reports failures (non-zero exit code)
sudo odood repo pull-all

# 4. Refresh the addon list and update addons in all databases
sudo odood addons update-list -a
sudo odood addons update --dir custom_addons
```

`repo pull-all` only fast-forwards and relinks the addons of the repositories it updated — see
[Upgrading Odoo](./upgrading.md#without-assembly) for what it skips and reports, and for other
upgrade scenarios.

## Complete sample: Public server

The following list of commands will install Odoo with configured nginx, postgresql, certbot and fail2ban on a publicly available server.

This sample assumes that you have control over your domain and have already pointed it at the server where Odoo is to be installed.

**Note**: update the wkhtmltopdf command below to match your architecture.

Run the following commands to get a complete production-ready Odoo installation on **Ubuntu 24.04 or 26.04**:

```bash
sudo apt-get update -yq    # update list of packages
sudo apt-get upgrade -yq   # upgrade packages

# Install required system dependencies
sudo apt-get install -yq wget nginx postgresql certbot fail2ban

# Download and install latest version of Odood
wget -O /tmp/odood.deb \
    "https://github.com/katyukha/Odood/releases/latest/download/odood_$(dpkg --print-architecture).deb"
sudo apt install -yq /tmp/odood.deb

# Download and install correct version of Wkhtmltopdf
wget -O /tmp/wkhtmltopdf-0.12.6.1-3.deb https://github.com/wkhtmltopdf/packaging/releases/download/0.12.6.1-3/wkhtmltox_0.12.6.1-3.jammy_amd64.deb
sudo apt install -yq /tmp/wkhtmltopdf-0.12.6.1-3.deb

# Deploy Odoo 18.0 on the server
sudo odood deploy \
    -v 18 \
    --local-postgres \
    --supervisor=systemd \
    --enable-logrotate \
    --enable-fail2ban \
    --local-nginx-server-name=my.test.server \
    --letsencrypt-email=me@my.test.server
```

## Complete sample: Private network server with self-signed SSL certificates

The following list of commands will install Odoo with configured nginx and postgresql on a server in a private network, with self-signed SSL certificates under the following paths:
- /etc/nginx/ssl/my.test.server.int.crt
- /etc/nginx/ssl/my.test.server.int.key

This sample assumes that you have already generated the self-signed certificates.

Run the following commands to get a complete production-ready Odoo installation on **Ubuntu 24.04 or 26.04**:

```bash
sudo apt-get update -yq    # update list of packages
sudo apt-get upgrade -yq   # upgrade packages

# Install required system dependencies
sudo apt-get install -yq wget nginx postgresql certbot fail2ban

# Download and install latest version of Odood
wget -O /tmp/odood.deb \
    "https://github.com/katyukha/Odood/releases/latest/download/odood_$(dpkg --print-architecture).deb"
sudo apt install -yq /tmp/odood.deb

# Download and install correct version of Wkhtmltopdf
wget -O /tmp/wkhtmltopdf-0.12.6.1-3.deb https://github.com/wkhtmltopdf/packaging/releases/download/0.12.6.1-3/wkhtmltox_0.12.6.1-3.jammy_amd64.deb
sudo apt install -yq /tmp/wkhtmltopdf-0.12.6.1-3.deb

# Deploy Odoo 18.0 on the server
sudo odood deploy \
    -v 18 \
    --local-postgres \
    --supervisor=systemd \
    --enable-logrotate \
    --local-nginx-server-name=my.test.server.int \
    --local-nginx-ssl \
    --local-nginx-ssl-cert=/etc/nginx/ssl/my.test.server.int.crt \
    --local-nginx-ssl-key=/etc/nginx/ssl/my.test.server.int.key
```
