# Ubuntu Server & Multi-Site Setup Scripts

This repository contains two idempotent Bash scripts for provisioning a fresh Ubuntu server once and then repeatedly adding sites, SSL certificates, databases, and repositories:

| Script | Purpose | When to run |
| --- | --- | --- |
| [one-time-setup.sh](file:///home/tamila/projects/all-in-one-setup/one-time-setup.sh) | Installs system dependencies, Docker, MariaDB container, Apache2 + SSL modules + Certbot, AWS CLI, `nodeapp` user, Node.js 24 + PM2, and CI SSH key. | **Once** per fresh Ubuntu machine (safe to re-run). |
| [reusable-setup.sh](file:///home/tamila/projects/all-in-one-setup/reusable-setup.sh) | Non-interactive, array-driven script to configure Apache vhosts + SSL (wildcard or Certbot HTTP), per-site logical MariaDB databases, and Git repo clones under `/home/nodeapp/app`. | **Every time** you add or update sites/apps. |
| [previous-setup.sh](file:///home/tamila/projects/all-in-one-setup/previous-setup.sh) | Original combined two-site setup script (kept for reference). | Legacy reference. |

---

## Part 1: `one-time-setup.sh` (Initial Machine Setup)

### Prerequisites
- Fresh Ubuntu server with `root` / `sudo` access.
- Outbound internet access (to install `apt` packages, Docker, Certbot, AWS CLI, `nvm`, Node.js, and PM2).

### What `one-time-setup.sh` Does
1. **Base packages**: Installs `git`, `curl`, `wget`, `ca-certificates`, `unzip`, `gnupg`, `lsb-release`, `apt-transport-https`, `software-properties-common`, and `sudo`.
2. **Docker**: Installs `docker-ce`, `docker-ce-cli`, `containerd.io`, and `docker-compose-plugin` (or enables/starts Docker if already installed).
3. **Apache2 + SSL modules + Certbot**:
   - Installs `apache2` and enables `ssl`, `socache_shmcb`, `headers`, `rewrite`, `proxy`, `proxy_http`, and `proxy_wstunnel`.
   - Adds a systemd drop-in (`/etc/systemd/system/apache2.service.d/runtime-dir.conf`) so `/run/apache2` is created reliably on boot.
   - Creates `/var/www/html/.well-known/acme-challenge` owned by `www-data` for Certbot HTTP-01 validation.
   - Installs `certbot`.
4. **AWS CLI v2**: Installs `aws` for `x86_64` or `aarch64`/`arm64`.
5. **MariaDB (Docker Compose)**:
   - Writes `/opt/mariadb-compose/docker-compose.yml` (if it does not already exist) running `mariadb:11.4` bound to `127.0.0.1:3306` with persistent volume `mariadb_data`.
   - Starts the `mariadb` container and waits for its healthcheck.
6. **Restricted `nodeapp` user**:
   - Creates system user `nodeapp` with home `/home/nodeapp`, shell `/bin/bash`, and app directory `/home/nodeapp/app`.
   - Ensures `nodeapp` has **zero `sudo` rights** (removes any stale sudoers file and removes `nodeapp` from `sudo`/`adm` groups).
7. **Node.js 24 LTS + PM2 (as `nodeapp`)**:
   - Installs `nvm` (`v0.40.1`), Node.js `24`, and global `pm2` under `/home/nodeapp/.nvm`.
   - Wires `nvm` loading into both `/home/nodeapp/.bashrc` and `/home/nodeapp/.profile`.
8. **CI SSH Key Pair (as `nodeapp`)**:
   - Generates `/home/nodeapp/.ssh/id_ed25519_github_ci` (if missing), authorizes the public key in `/home/nodeapp/.ssh/authorized_keys`, and prints the private key at the end of the run.

### Configuration (`one-time-setup.sh`)
Before running, review the variables at the top of [one-time-setup.sh](file:///home/tamila/projects/all-in-one-setup/one-time-setup.sh):

| Variable | Default / Purpose |
| --- | --- |
| `MARIADB_ROOT_PASSWORD` | Root password used when creating `/opt/mariadb-compose/docker-compose.yml`. Must be non-empty. |
| `MARIADB_DATABASE` | Optional initial database created on first container boot. |
| `MARIADB_USER` | Optional initial database user created on first container boot. |
| `MARIADB_PASSWORD` | Password for `MARIADB_USER`. |
| `MARIADB_CONTAINER_NAME` | Container name (default: `mariadb`). |
| `MARIADB_VOLUME_NAME` | Docker volume name (default: `mariadb_data`). |
| `COMPOSE_DIR` | Compose directory (default: `/opt/mariadb-compose`). |
| `APP_USER` | Non-root deployment user (default: `nodeapp`). |

### Running `one-time-setup.sh`
```bash
chmod +x one-time-setup.sh

# Option A: Edit variables at the top of one-time-setup.sh, then run:
sudo ./one-time-setup.sh

# Option B: Pass MariaDB settings via environment variables:
sudo MARIADB_ROOT_PASSWORD='<strong-root-password>' ./one-time-setup.sh
```

After it finishes:
- Copy the printed **SSH PRIVATE KEY** if you use GitHub Actions / CI to SSH into the server as `nodeapp`.
- Note that `one-time-setup.sh` is **idempotent**: re-running it skips existing Docker/Certbot/AWS CLI/compose files/SSH keys and keeps `nodeapp` restricted.

---

## Part 2: Using `reusable-setup.sh` for Different Sites

Once `one-time-setup.sh` has completed, use [reusable-setup.sh](file:///home/tamila/projects/all-in-one-setup/reusable-setup.sh) whenever you want to onboard one or more sites.

### Prerequisites Before Running for a Site
- `one-time-setup.sh` has already been run on the server.
- DNS `A` (or `AAAA`) records for each domain in `SITE_DOMAINS` point to this server's public IP (required for Certbot HTTP-01 validation).
- If any domain is a subdomain of `WILDCARD_DOMAIN`, ensure the predefined certificate files at `WILDCARD_CERT_FILE` and `WILDCARD_KEY_FILE` already exist on the server.

### Configuration Reference (`reusable-setup.sh`)
All inputs are declared at the top of [reusable-setup.sh](file:///home/tamila/projects/all-in-one-setup/reusable-setup.sh) — **there are no interactive prompts**.

#### 1. Shared Settings
| Variable | Purpose |
| --- | --- |
| `MARIADB_ROOT_PASSWORD` | Root password for the existing `mariadb` container (required only if any site sets `SITE_CREATE_DB="yes"`). |
| `WILDCARD_DOMAIN` | Base wildcard domain (e.g. `"evanta.in"` or `"*.evanta.in"`). Any single-level subdomain like `app.evanta.in` automatically uses the wildcard cert instead of Certbot HTTP validation. |
| `WILDCARD_CERT_FILE` | Hardcoded path to the wildcard `fullchain.pem`. |
| `WILDCARD_KEY_FILE` | Hardcoded path to the wildcard `privkey.pem`. |

#### 2. Repository Clones (`CLONE_*` arrays)
`CLONE_FOLDERS`, `CLONE_URLS`, and optional `CLONE_BRANCHES` are parallel arrays (index `0` = first folder, index `1` = second folder, etc.):

| Array | Required? | Purpose |
| --- | --- | --- |
| `CLONE_FOLDERS` | Optional (can be `()`) | Folder names to clone into `/home/nodeapp/app/<folder>`. |
| `CLONE_URLS` | Matches `CLONE_FOLDERS` | Git clone URLs (including PAT if private, e.g. `https://user:token@github.com/org/repo.git`). |
| `CLONE_BRANCHES` | Optional | Branch to clone per folder. If empty (`()`) or `""`, the script matches `CLONE_FOLDERS[i]` against `SITE_FOLDERS` and uses `SITE_BRANCHES`. |

#### 3. Per-Site Settings (`SITE_*` arrays)
Every `SITE_*` array is parallel by index (index `0` = Site 1, index `1` = Site 2, etc.):

| Array | Purpose | Notes |
| --- | --- | --- |
| `SITE_DOMAINS` | Domain name (e.g. `"api.evanta.in"`). | `http://`, `https://`, and trailing paths are stripped automatically. |
| `SITE_PORTS` | Local upstream port (`127.0.0.1:<port>`). | Must be between `1` and `65535`. |
| `SITE_FOLDERS` | Folder name under `/home/nodeapp/app`. | Links the site to a folder (used for branch lookup & summary). |
| `SITE_BRANCHES` | Git branch for this site. | Used for `CLONE_BRANCHES` fallback and summary. |
| `SITE_EMAILS` | Email for Certbot HTTP-01 SSL issuance. | Ignored (can be `""`) for wildcard subdomains or domains that already have a cert. Can be `()` if all sites use wildcard/existing certs. |
| `SITE_CREATE_DB` | `"yes"` or `"no"` per site. | Controls whether a logical DB and user are created in MariaDB for this site. |
| `SITE_DB_NAMES` | Logical database name. | Required when `SITE_CREATE_DB[i]="yes"`, else `""`. |
| `SITE_DB_USERS` | Separate DB username for this site. | Required when `SITE_CREATE_DB[i]="yes"`, else `""`. |
| `SITE_DB_PASSWORDS` | Password for `SITE_DB_USERS[i]`. | Required when `SITE_CREATE_DB[i]="yes"`, else `""`. |

> **Tip — `CLONE_FOLDERS` vs `SITE_FOLDERS`:**
> `CLONE_FOLDERS` controls **which folders get `git clone`d**. `SITE_FOLDERS` controls **which folder each Apache site maps to**. They usually have the same names, but keeping them separate lets you add a domain for an already-cloned folder (leaving `CLONE_FOLDERS=()`) or clone a folder without configuring a domain.

---

### Examples for Different Site Scenarios

#### Scenario A: Deploy 2 New Sites (1 Wildcard Subdomain + DB, 1 External Domain without DB)
Edit the top of [reusable-setup.sh](file:///home/tamila/projects/all-in-one-setup/reusable-setup.sh):

```bash
MARIADB_ROOT_PASSWORD="<your-mariadb-root-password>"

WILDCARD_DOMAIN="evanta.in"
WILDCARD_CERT_FILE="/etc/letsencrypt/live/evanta.in-wildcard/fullchain.pem"
WILDCARD_KEY_FILE="/etc/letsencrypt/live/evanta.in-wildcard/privkey.pem"

CLONE_FOLDERS=(
  "evanta-api"
  "client-portal"
)
CLONE_URLS=(
  "https://myuser:ghp_xxx@github.com/myorg/evanta-api.git"
  "https://myuser:ghp_xxx@github.com/myorg/client-portal.git"
)
CLONE_BRANCHES=() # Auto-resolved from SITE_FOLDERS / SITE_BRANCHES

SITE_DOMAINS=(
  "api.evanta.in"         # Matches *.evanta.in -> uses wildcard cert
  "portal.otherdomain.com" # Non-wildcard -> uses Certbot HTTP-01 with email
)
SITE_PORTS=("3000" "3001")
SITE_FOLDERS=("evanta-api" "client-portal")
SITE_BRANCHES=("main" "production")
SITE_EMAILS=("" "devops@otherdomain.com")
SITE_CREATE_DB=("yes" "no")
SITE_DB_NAMES=("evanta_api_db" "")
SITE_DB_USERS=("evanta_api_user" "")
SITE_DB_PASSWORDS=("StrongDbPass1!" "")
```

Run:
```bash
sudo ./reusable-setup.sh
```

#### Scenario B: Add a New Domain for an Existing Folder (No Git Clone, No DB)
If `/home/nodeapp/app/evanta-api` is already cloned and you only want to expose another domain on port `3002`:

```bash
CLONE_FOLDERS=()
CLONE_URLS=()
CLONE_BRANCHES=()

SITE_DOMAINS=("v2.evanta.in")
SITE_PORTS=("3002")
SITE_FOLDERS=("evanta-api")
SITE_BRANCHES=("main")
SITE_EMAILS=()          # Empty is valid when all sites use wildcard/existing certs
SITE_CREATE_DB=("no")
SITE_DB_NAMES=()
SITE_DB_USERS=()
SITE_DB_PASSWORDS=()
```

#### Scenario C: Clone a Repository Without Setting Up an Apache Site
For a background worker or queue consumer with no HTTP domain:

```bash
CLONE_FOLDERS=("queue-worker")
CLONE_URLS=("https://myuser:ghp_xxx@github.com/myorg/worker.git")
CLONE_BRANCHES=("main") # Required here since there is no matching SITE_FOLDERS entry

SITE_DOMAINS=()
SITE_PORTS=()
SITE_FOLDERS=()
SITE_BRANCHES=()
SITE_EMAILS=()
SITE_CREATE_DB=()
SITE_DB_NAMES=()
SITE_DB_USERS=()
SITE_DB_PASSWORDS=()
```

---

## Idempotency & Re-Running Safely

Both scripts are safe to run multiple times:
- **Apache vhosts**: Rewrites `/etc/apache2/sites-available/<domain>.conf` and runs `a2ensite` and `apache2ctl configtest`.
- **SSL certificates**:
  - Wildcard subdomains validate that `WILDCARD_CERT_FILE` and `WILDCARD_KEY_FILE` exist and reference them directly.
  - Non-wildcard domains skip `certbot` if `/etc/letsencrypt/live/<domain>/{fullchain,privkey}.pem` already exists.
- **MariaDB databases**: Uses `CREATE DATABASE IF NOT EXISTS`, `CREATE USER IF NOT EXISTS`, `ALTER USER`, `GRANT ALL PRIVILEGES`, and `FLUSH PRIVILEGES`.
- **Git clones**: Skips any folder that already has `.git/`, and refuses to overwrite a non-empty non-git directory.

> **Note on Apache reload vs restart in `reusable-setup.sh`**:
> Enabling a site (`a2ensite`) and running `systemctl reload apache2` has **zero downtime**. Note that lines 414–424 of `reusable-setup.sh` currently have the final `apache2ctl configtest` / `systemctl restart apache2` block commented out — uncomment that block (or change `systemctl restart apache2` to `systemctl reload apache2` for zero-downtime reloads) when you want the script to automatically apply new vhost configs.

---

## Verification & Useful Commands

After running the scripts, you can verify each component on the server:

```bash
# Check Apache syntax and enabled sites
sudo apache2ctl configtest
sudo apache2ctl -S

# Check Certbot certificates
sudo certbot certificates

# Check MariaDB container health and logical databases
sudo docker ps --filter name=mariadb
sudo docker exec -it mariadb mariadb -u root -p -e "SHOW DATABASES;"

# Check cloned apps and Node/PM2 as nodeapp
ls -la /home/nodeapp/app
sudo -u nodeapp -i bash -lc 'node -v && pm2 -v && pm2 list'
```
