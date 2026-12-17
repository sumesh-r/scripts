#!/usr/bin/env bash
set -euo pipefail

# ================== CONFIGURATION ==================
# Edit the values below before running. No interactive prompts will be shown.
# Every step is idempotent and safe to re-run.

# --- MariaDB (existing container) ---
MARIADB_CONTAINER_NAME="${MARIADB_CONTAINER_NAME:-mariadb}"
MARIADB_ROOT_PASSWORD="${MARIADB_ROOT_PASSWORD:-}"

# --- Node app user (existing) ---
APP_USER="${APP_USER:-nodeapp}"
APP_HOME="/home/${APP_USER}"
APP_DIR="${APP_HOME}/app"

# --- Wildcard SSL Certificate (predefined) ---
# Any site domain that is a subdomain of WILDCARD_DOMAIN (e.g. app.example.com
# when WILDCARD_DOMAIN="example.com") will use these predefined certificate files
# instead of requesting a new Let's Encrypt certificate via HTTP validation.
WILDCARD_DOMAIN="${WILDCARD_DOMAIN:-"evanta.in"}"
WILDCARD_BASE="${WILDCARD_DOMAIN#\*.}"
WILDCARD_CERT_FILE="/etc/letsencrypt/live/evanta.in-wildcard/fullchain.pem"
WILDCARD_KEY_FILE="/etc/letsencrypt/live/evanta.in-wildcard/privkey.pem"

# --- Repository Folders to Clone (parallel lists, index i = one folder) ---
# Folder names will be created under ${APP_DIR}/<folder>.
# CLONE_BRANCHES is optional: if left empty (or an entry is ""), the branch is
# resolved by matching the folder name in SITE_FOLDERS / SITE_BRANCHES below.
CLONE_FOLDERS=(
  # "app-prod"
  # "app-staging"
)
CLONE_URLS=(
  # "https://user:token@github.com/org/repo.git"
  # "https://user:token@github.com/org/repo.git"
)
CLONE_BRANCHES=(
  # "main"
  # "develop"
)

# --- Sites Configuration (parallel lists, index i = one site) ---
# For each site:
#   SITE_DOMAINS     : Domain name (e.g. "api.example.com")
#   SITE_PORTS       : Upstream Node port on 127.0.0.1 (e.g. "3000")
#   SITE_FOLDERS     : Folder name under ${APP_DIR} (e.g. "app-prod")
#   SITE_BRANCHES    : Git branch for that site (e.g. "main")
#   SITE_EMAILS      : Let's Encrypt email for HTTP validation (ignored / can be "" for wildcard subdomains)
#   SITE_CREATE_DB   : "yes" or "no" — whether to create a logical MariaDB database & user for this site
#   SITE_DB_NAMES    : Logical DB name (required when SITE_CREATE_DB="yes", else "")
#   SITE_DB_USERS    : Separate DB username (required when SITE_CREATE_DB="yes", else "")
#   SITE_DB_PASSWORDS: Separate DB password (required when SITE_CREATE_DB="yes", else "")
SITE_DOMAINS=(
  # "api.example.com"
  # "staging.otherdomain.com"
)
SITE_PORTS=(
  # "3000"
  # "3001"
)
SITE_FOLDERS=(
  # "app-prod"
  # "app-staging"
)
SITE_BRANCHES=(
  # "main"
  # "develop"
)
SITE_EMAILS=(
  # ""
  # "admin@otherdomain.com"
)
SITE_CREATE_DB=(
  # "yes"
  # "no"
)
SITE_DB_NAMES=(
  # "app_prod_db"
  # ""
)
SITE_DB_USERS=(
  # "app_prod_user"
  # ""
)
SITE_DB_PASSWORDS=(
  # "change_me_db_pass"
  # ""
)

# ================== HELPER FUNCTIONS ==================
array_len() {
  local -n ref="$1"
  printf '%d' "${#ref[@]}"
}

normalize_bool() {
  case "$1" in
    y|Y|yes|YES|true|TRUE|1) printf 'yes' ;;
    n|N|no|NO|false|FALSE|0) printf 'no' ;;
    *) return 1 ;;
  esac
}

is_wildcard_subdomain() {
  local domain="$1"
  if [ -z "$WILDCARD_BASE" ]; then
    return 1
  fi
  # Match single-level subdomain of WILDCARD_DOMAIN (e.g. app.example.com for *.example.com)
  if [[ "$domain" == *."$WILDCARD_BASE" ]] && [[ "${domain%."$WILDCARD_BASE"}" != *.* ]]; then
    return 0
  fi
  return 1
}

# ================== 1. PREFLIGHT & VALIDATION ==================
if [ "$EUID" -ne 0 ]; then
  echo "[!] Please run this script as root (e.g. sudo $0)." >&2
  exit 1
fi

if ! id "$APP_USER" &>/dev/null; then
  echo "[!] Existing user '${APP_USER}' not found. Run the initial server setup first." >&2
  exit 1
fi

if [ ! -d "$APP_DIR" ]; then
  echo "[*] App directory '${APP_DIR}' not found. Creating it owned by ${APP_USER}..."
  mkdir -p "$APP_DIR"
  chown "${APP_USER}:${APP_USER}" "$APP_DIR"
fi

NUM_CLONES="${#CLONE_FOLDERS[@]}"
NUM_SITES="${#SITE_DOMAINS[@]}"

if [ "$NUM_CLONES" -eq 0 ] && [ "$NUM_SITES" -eq 0 ]; then
  echo "[!] Both CLONE_FOLDERS and SITE_DOMAINS are empty. Configure inputs at the top of $0." >&2
  exit 1
fi

# Validate clone arrays
if [ "${#CLONE_URLS[@]}" -ne "$NUM_CLONES" ]; then
  echo "[!] CLONE_URLS length (${#CLONE_URLS[@]}) must match CLONE_FOLDERS length (${NUM_CLONES})." >&2
  exit 1
fi
if [ "${#CLONE_BRANCHES[@]}" -ne 0 ] && [ "${#CLONE_BRANCHES[@]}" -ne "$NUM_CLONES" ]; then
  echo "[!] CLONE_BRANCHES must be empty or match CLONE_FOLDERS length (${NUM_CLONES})." >&2
  exit 1
fi

# Validate site arrays
if [ "$NUM_SITES" -gt 0 ]; then
  for arr_name in SITE_PORTS SITE_FOLDERS SITE_BRANCHES SITE_CREATE_DB; do
    len="$(array_len "$arr_name")"
    if [ "$len" -ne "$NUM_SITES" ]; then
      echo "[!] ${arr_name} length (${len}) must match SITE_DOMAINS length (${NUM_SITES})." >&2
      exit 1
    fi
  done

  if [ "${#SITE_EMAILS[@]}" -ne 0 ] && [ "${#SITE_EMAILS[@]}" -ne "$NUM_SITES" ]; then
    echo "[!] SITE_EMAILS must be empty (if all sites use wildcard/existing certs) or match SITE_DOMAINS length (${NUM_SITES})." >&2
    exit 1
  fi
fi

# Normalize & validate per-site fields
ANY_DB_ENABLED="no"
declare -a SITE_SSL_MODES=()
declare -a SITE_DB_FLAGS=()

if [ "$NUM_SITES" -gt 0 ]; then
  for i in "${!SITE_DOMAINS[@]}"; do
    domain="${SITE_DOMAINS[$i]}"
    domain="${domain#http://}"
    domain="${domain#https://}"
    domain="${domain%%/*}"
    if [ -z "$domain" ]; then
      echo "[!] SITE_DOMAINS[$i] is empty." >&2
      exit 1
    fi
    SITE_DOMAINS[i]="$domain"

    port="${SITE_PORTS[$i]}"
    if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
      echo "[!] Invalid port '${port}' at SITE_PORTS[$i] for '${domain}'." >&2
      exit 1
    fi

    if [ -z "${SITE_FOLDERS[$i]}" ] || [ -z "${SITE_BRANCHES[$i]}" ]; then
      echo "[!] SITE_FOLDERS[$i] and SITE_BRANCHES[$i] must be non-empty for '${domain}'." >&2
      exit 1
    fi

    # DB flag per site
    if ! db_flag="$(normalize_bool "${SITE_CREATE_DB[$i]}")"; then
      echo "[!] Invalid SITE_CREATE_DB[$i]='${SITE_CREATE_DB[$i]}' for '${domain}'. Use 'yes' or 'no'." >&2
      exit 1
    fi
    SITE_DB_FLAGS+=("$db_flag")
    if [ "$db_flag" = "yes" ]; then
      ANY_DB_ENABLED="yes"
    fi

    # SSL mode per site
    if is_wildcard_subdomain "$domain"; then
      if [ -z "$WILDCARD_CERT_FILE" ] || [ -z "$WILDCARD_KEY_FILE" ] || [ ! -f "$WILDCARD_CERT_FILE" ] || [ ! -f "$WILDCARD_KEY_FILE" ]; then
        echo "[!] '${domain}' matches wildcard '*.${WILDCARD_BASE}', but predefined cert/key not found:" >&2
        echo "    WILDCARD_CERT_FILE=${WILDCARD_CERT_FILE}" >&2
        echo "    WILDCARD_KEY_FILE=${WILDCARD_KEY_FILE}" >&2
        exit 1
      fi
      SITE_SSL_MODES+=("wildcard")
    else
      SITE_SSL_MODES+=("letsencrypt")
      email=""
      if [ "${#SITE_EMAILS[@]}" -eq "$NUM_SITES" ]; then
        email="${SITE_EMAILS[$i]}"
      fi
      if [ ! -f "/etc/letsencrypt/live/${domain}/fullchain.pem" ] || [ ! -f "/etc/letsencrypt/live/${domain}/privkey.pem" ]; then
        if [ -z "$email" ]; then
          echo "[!] SITE_EMAILS[$i] is required to request a Let's Encrypt cert for non-wildcard domain '${domain}'." >&2
          exit 1
        fi
      fi
    fi
  done
fi

# Validate DB arrays if at least one site requested DB creation
if [ "$ANY_DB_ENABLED" = "yes" ]; then
  if [ -z "$MARIADB_ROOT_PASSWORD" ]; then
    echo "[!] MARIADB_ROOT_PASSWORD must be set when any site has SITE_CREATE_DB='yes'." >&2
    exit 1
  fi
  for arr_name in SITE_DB_NAMES SITE_DB_USERS SITE_DB_PASSWORDS; do
    len="$(array_len "$arr_name")"
    if [ "$len" -ne "$NUM_SITES" ]; then
      echo "[!] ${arr_name} length (${len}) must match SITE_DOMAINS length (${NUM_SITES}) when DB creation is enabled." >&2
      exit 1
    fi
  done
  for i in "${!SITE_DB_FLAGS[@]}"; do
    if [ "${SITE_DB_FLAGS[$i]}" = "yes" ]; then
      if [ -z "${SITE_DB_NAMES[$i]}" ] || [ -z "${SITE_DB_USERS[$i]}" ] || [ -z "${SITE_DB_PASSWORDS[$i]}" ]; then
        echo "[!] SITE_DB_NAMES[$i], SITE_DB_USERS[$i], and SITE_DB_PASSWORDS[$i] must all be non-empty for '${SITE_DOMAINS[$i]}'." >&2
        exit 1
      fi
    fi
  done
fi

# Resolve branch & validate each clone folder
declare -a RESOLVED_CLONE_BRANCHES=()
if [ "$NUM_CLONES" -gt 0 ]; then
  for i in "${!CLONE_FOLDERS[@]}"; do
    cfolder="${CLONE_FOLDERS[$i]}"
    cfolder="${cfolder#/}"
    cfolder="${cfolder%/}"
    if [ -z "$cfolder" ] || [[ "$cfolder" == *".."* ]]; then
      echo "[!] Invalid folder name '${CLONE_FOLDERS[$i]}' at CLONE_FOLDERS[$i]." >&2
      exit 1
    fi
    CLONE_FOLDERS[i]="$cfolder"

    if [ -z "${CLONE_URLS[$i]}" ]; then
      echo "[!] CLONE_URLS[$i] is empty for folder '${cfolder}'." >&2
      exit 1
    fi

    cbranch=""
    if [ "${#CLONE_BRANCHES[@]}" -eq "$NUM_CLONES" ]; then
      cbranch="${CLONE_BRANCHES[$i]}"
    fi
    if [ -z "$cbranch" ] && [ "$NUM_SITES" -gt 0 ]; then
      for j in "${!SITE_FOLDERS[@]}"; do
        if [ "${SITE_FOLDERS[$j]}" = "$cfolder" ]; then
          cbranch="${SITE_BRANCHES[$j]}"
          break
        fi
      done
    fi
    if [ -z "$cbranch" ]; then
      echo "[!] Could not determine git branch for CLONE_FOLDERS[$i]='${cfolder}'. Set CLONE_BRANCHES[$i] or reference it in SITE_FOLDERS/SITE_BRANCHES." >&2
      exit 1
    fi
    RESOLVED_CLONE_BRANCHES+=("$cbranch")
  done
fi

# ================== 2. APACHE SITES + LETSENCRYPT / WILDCARD ==================
if [ "$NUM_SITES" -gt 0 ]; then
  echo "[*] Configuring Apache vhosts and SSL certificates..."

  # Ensure ACME challenge directory exists (idempotent)
  mkdir -p /var/www/html/.well-known/acme-challenge
  chown -R www-data:www-data /var/www/html/.well-known

  # ----- helper: write one vhost pair, obtain cert if missing, enable, verify ----
  setup_apache_site() {
    local domain="$1"
    local upstream_port="$2"
    local ssl_mode="$3"
    local email="$4"
    local conf="/etc/apache2/sites-available/${domain}.conf"
    local cert_file
    local key_file

    if [ "$ssl_mode" = "wildcard" ]; then
      cert_file="$WILDCARD_CERT_FILE"
      key_file="$WILDCARD_KEY_FILE"
      echo "[*] Using predefined wildcard certificate for ${domain}."
    else
      cert_file="/etc/letsencrypt/live/${domain}/fullchain.pem"
      key_file="/etc/letsencrypt/live/${domain}/privkey.pem"

      # --- Phase 1: if no cert, provision an HTTP-only vhost first, then run certbot ---
      if [ ! -f "$cert_file" ] || [ ! -f "$key_file" ]; then
        if ! command -v certbot >/dev/null 2>&1; then
          echo "[!] certbot is not installed. Cannot request certificate for ${domain}." >&2
          return 1
        fi
        echo "[*] No certificate yet for ${domain} — installing HTTP-only vhost for ACME..."
        cat > "$conf" <<EOF
<VirtualHost *:80>
    ServerName ${domain}
    Alias /.well-known/acme-challenge/ /var/www/html/.well-known/acme-challenge/
    <Directory "/var/www/html/.well-known/acme-challenge/">
        Require all granted
    </Directory>
    RewriteEngine On
    RewriteCond %{REQUEST_URI} !^/\.well-known/acme-challenge/
    RewriteRule ^ https://%{SERVER_NAME}%{REQUEST_URI} [R=301,L]
    ErrorLog  \${APACHE_LOG_DIR}/${domain}-error.log
    CustomLog \${APACHE_LOG_DIR}/${domain}-access.log combined
</VirtualHost>
EOF
        a2ensite "${domain}.conf" >/dev/null
        apache2ctl configtest
        systemctl reload apache2

        echo "[*] Requesting Let's Encrypt certificate for ${domain}..."
        if ! certbot certonly --webroot -w /var/www/html \
               -d "${domain}" \
               -m "${email}" \
               --agree-tos --no-eff-email --non-interactive; then
          echo "[!] certbot failed for ${domain}" >&2
          return 1
        fi
      else
        echo "[*] Certificate already present for ${domain}."
      fi
    fi

    # --- Cert permissions: www-data must be able to read fullchain.pem + privkey.pem ---
    chgrp -R ssl-cert /etc/letsencrypt/live /etc/letsencrypt/archive 2>/dev/null || true
    chmod -R g+r /etc/letsencrypt/archive /etc/letsencrypt/live 2>/dev/null || true
    chmod 750   /etc/letsencrypt/live    /etc/letsencrypt/archive 2>/dev/null || true

    # --- Phase 2: write the full config (HTTP + HTTPS) ---
    echo "[*] Writing full vhost for ${domain} -> 127.0.0.1:${upstream_port}"
    cat > "$conf" <<EOF
# HTTP: ACME challenges + redirect to HTTPS
<VirtualHost *:80>
    ServerName ${domain}
    Alias /.well-known/acme-challenge/ /var/www/html/.well-known/acme-challenge/
    <Directory "/var/www/html/.well-known/acme-challenge/">
        Require all granted
    </Directory>
    RewriteEngine On
    RewriteCond %{REQUEST_URI} !^/\.well-known/acme-challenge/
    RewriteRule ^ https://%{SERVER_NAME}%{REQUEST_URI} [R=301,L]
    ErrorLog  \${APACHE_LOG_DIR}/${domain}-error.log
    CustomLog \${APACHE_LOG_DIR}/${domain}-access.log combined
</VirtualHost>

# HTTPS: TLS termination + reverse proxy to Node app
<VirtualHost *:443>
    ServerName ${domain}

    SSLEngine on
    SSLCertificateFile    ${cert_file}
    SSLCertificateKeyFile ${key_file}
    SSLProtocol -all +TLSv1.2 +TLSv1.3

    ProxyPreserveHost On
    ProxyPass        / http://127.0.0.1:${upstream_port}/
    ProxyPassReverse / http://127.0.0.1:${upstream_port}/

    RequestHeader set X-Forwarded-Proto "https"
    RequestHeader set X-Forwarded-Port  "443"

    ErrorLog  \${APACHE_LOG_DIR}/${domain}-ssl-error.log
    CustomLog \${APACHE_LOG_DIR}/${domain}-ssl-access.log combined
</VirtualHost>
EOF
    a2ensite "${domain}.conf" >/dev/null
  }

  for i in "${!SITE_DOMAINS[@]}"; do
    site_email=""
    if [ "${#SITE_EMAILS[@]}" -eq "$NUM_SITES" ]; then
      site_email="${SITE_EMAILS[$i]}"
    fi
    setup_apache_site \
      "${SITE_DOMAINS[$i]}" \
      "${SITE_PORTS[$i]}" \
      "${SITE_SSL_MODES[$i]}" \
      "$site_email"
  done

  # Validate + restart, then confirm apache is actually up
#   echo "[*] Validating Apache config and restarting..."
#   apache2ctl configtest
#   systemctl restart apache2
#   if ! systemctl is-active --quiet apache2; then
#     echo "[!] Apache failed to start. Diagnostics:" >&2
#     journalctl -xeu apache2.service -n 60 --no-pager >&2 || true
#     exit 1
#   fi
#   echo "[*] Apache is running. Listening ports:"
#   ss -tlnp 2>/dev/null | grep -E ':80|:443' || true
fi

# ================== 3. MARIADB — PER-SITE LOGICAL DB & USER ==================
if [ "$ANY_DB_ENABLED" = "yes" ]; then
  echo "[*] Verifying existing MariaDB container '${MARIADB_CONTAINER_NAME}'..."
  if ! docker exec "$MARIADB_CONTAINER_NAME" \
        mariadb-admin ping -h 127.0.0.1 -u root -p"$MARIADB_ROOT_PASSWORD" &>/dev/null; then
    echo "[!] MariaDB is not responding — cannot create DB/user." >&2
    exit 1
  fi

  for i in "${!SITE_DOMAINS[@]}"; do
    if [ "${SITE_DB_FLAGS[$i]}" != "yes" ]; then
      echo "[*] Skipping database creation for ${SITE_DOMAINS[$i]} (SITE_CREATE_DB='no')."
      continue
    fi

    db_name="${SITE_DB_NAMES[$i]}"
    db_user="${SITE_DB_USERS[$i]}"
    db_pass="${SITE_DB_PASSWORDS[$i]}"

    echo "[*] Ensuring MariaDB database '${db_name}' and user '${db_user}' for ${SITE_DOMAINS[$i]}..."
    # All statements are idempotent:
    #  - CREATE DATABASE / CREATE USER ... IF NOT EXISTS
    #  - ALTER USER forces the password (CREATE USER IF NOT EXISTS may not set it)
    #  - GRANT and FLUSH PRIVILEGES are safe to re-run
    docker exec -i "$MARIADB_CONTAINER_NAME" \
      mariadb -u root -p"$MARIADB_ROOT_PASSWORD" <<EOSQL
CREATE DATABASE IF NOT EXISTS \`${db_name}\`
  CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;

CREATE USER IF NOT EXISTS '${db_user}'@'%' IDENTIFIED BY '${db_pass}';
ALTER USER '${db_user}'@'%' IDENTIFIED BY '${db_pass}';

GRANT ALL PRIVILEGES ON \`${db_name}\`.* TO '${db_user}'@'%';
FLUSH PRIVILEGES;
EOSQL
    echo "[*] Database '${db_name}' and user '${db_user}' ready."
  done
fi

# ================== 4. GIT CLONE (as existing nodeapp) ==================
if [ "$NUM_CLONES" -gt 0 ]; then
  echo "[*] Setting up repository folders in ${APP_DIR} as ${APP_USER}..."

  clone_branch() {
    local target_dir="$1"
    local branch="$2"
    local clone_url="$3"

    if [ -d "${target_dir}/.git" ]; then
      echo "[*] ${target_dir} already a git clone — skipping."
      return 0
    fi

    if [ -e "$target_dir" ] && [ -n "$(ls -A "$target_dir" 2>/dev/null)" ]; then
      echo "[!] ${target_dir} exists but is not a git repo. Refusing to clone." >&2
      return 1
    fi

    echo "[*] Cloning branch '${branch}' into ${target_dir}..."
    sudo -u "$APP_USER" -H git clone --branch "$branch" \
      "$clone_url" "$target_dir"
  }

  for i in "${!CLONE_FOLDERS[@]}"; do
    target_dir="${APP_DIR}/${CLONE_FOLDERS[$i]}"
    clone_branch "$target_dir" "${RESOLVED_CLONE_BRANCHES[$i]}" "${CLONE_URLS[$i]}"
    chown -R "${APP_USER}:${APP_USER}" "$target_dir"
  done
fi

# ================== 5. COMPLETION SUMMARY ==================
echo ""
echo "[*] Setup complete."
if [ "$NUM_SITES" -gt 0 ]; then
  echo "    - Sites configured:"
  for i in "${!SITE_DOMAINS[@]}"; do
    db_info="DB: skipped"
    if [ "${SITE_DB_FLAGS[$i]}" = "yes" ]; then
      db_info="DB: ${SITE_DB_NAMES[$i]} (user: ${SITE_DB_USERS[$i]})"
    fi
    echo "        https://${SITE_DOMAINS[$i]} -> 127.0.0.1:${SITE_PORTS[$i]} (${APP_DIR}/${SITE_FOLDERS[$i]}, branch: ${SITE_BRANCHES[$i]}, ssl: ${SITE_SSL_MODES[$i]}, ${db_info})"
  done
fi
if [ "$NUM_CLONES" -gt 0 ]; then
  echo "    - Repository folders (owned by ${APP_USER}):"
  for i in "${!CLONE_FOLDERS[@]}"; do
    echo "        ${APP_DIR}/${CLONE_FOLDERS[$i]} (branch: ${RESOLVED_CLONE_BRANCHES[$i]})"
  done
fi
