#!/usr/bin/env bash
set -euo pipefail

# ================== CONFIGURATION ==================

# --- MariaDB (initial container setup) ---
MARIADB_ROOT_PASSWORD="${MARIADB_ROOT_PASSWORD:-""}"
MARIADB_DATABASE="${MARIADB_DATABASE:-}"
MARIADB_USER="${MARIADB_USER:-}"
MARIADB_PASSWORD="${MARIADB_PASSWORD:-}"
MARIADB_CONTAINER_NAME="${MARIADB_CONTAINER_NAME:-mariadb}"
MARIADB_VOLUME_NAME="${MARIADB_VOLUME_NAME:-mariadb_data}"
COMPOSE_DIR="${COMPOSE_DIR:-/opt/mariadb-compose}"

# --- Node app user ---
APP_USER="${APP_USER:-nodeapp}"
APP_HOME="/home/${APP_USER}"
APP_DIR="${APP_HOME}/app"
NVM_VERSION="v0.40.1"
NODE_VERSION="24"
SSH_KEY_PATH="${APP_HOME}/.ssh/id_ed25519_github_ci"

if [ "$EUID" -ne 0 ]; then
  echo "[!] Please run this script as root (e.g. sudo $0)." >&2
  exit 1
fi

# =============================================================================
# PHASE 1 — ROOT (system-level: apt, docker, apache, mariadb, user creation)
# =============================================================================

# ================== 0. BASE PACKAGES ==================
echo "[*] Installing required packages (git, curl, wget, etc.)..."
apt-get update -qq
apt-get install -y -qq \
  git curl wget ca-certificates unzip gnupg lsb-release \
  apt-transport-https software-properties-common sudo

# ================== 1. DOCKER ==================
if ! command -v docker &>/dev/null; then
  echo "[*] Installing Docker..."
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg | \
    gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  echo \
    "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
    https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" | \
    tee /etc/apt/sources.list.d/docker.list >/dev/null
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin
else
  echo "[*] Docker already installed. Ensuring service is running..."
  systemctl enable --now docker
fi

# ================== 2. APACHE2 WITH SSL MODULES + CERTBOT ==================
echo "[*] Installing Apache2 and enabling SSL modules..."
apt-get install -y -qq apache2
a2enmod ssl socache_shmcb headers rewrite proxy proxy_http proxy_wstunnel
systemctl restart apache2
echo "[*] Apache2 configured with SSL modules."

# Defensive: ensure systemd creates /run/apache2 on every boot.
mkdir -p /etc/systemd/system/apache2.service.d
if [ ! -f /etc/systemd/system/apache2.service.d/runtime-dir.conf ]; then
  cat > /etc/systemd/system/apache2.service.d/runtime-dir.conf <<'EOF'
[Service]
RuntimeDirectory=apache2
RuntimeDirectoryMode=0755
EOF
  systemctl daemon-reload
  echo "[*] Installed apache2 RuntimeDirectory drop-in."
fi
install -d -o www-data -g www-data /run/apache2 /run/lock/apache2

# Ensure ACME challenge directory exists for future site setups
mkdir -p /var/www/html/.well-known/acme-challenge
chown -R www-data:www-data /var/www/html/.well-known

# Install certbot if missing
if ! command -v certbot >/dev/null 2>&1; then
  echo "[*] Installing certbot..."
  apt-get install -y -qq certbot
fi

# ================== 2b. INSTALL AWS CLI ==================
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64)        AWS_ARCH="x86_64" ;;
  aarch64|arm64) AWS_ARCH="aarch64" ;;
  *) echo "Unsupported architecture: $ARCH" >&2; exit 1 ;;
esac

if command -v aws &>/dev/null; then
  echo "[*] AWS CLI already installed: $(aws --version)"
else
  echo "[*] Installing AWS CLI v2 (${AWS_ARCH})..."
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT

  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${AWS_ARCH}.zip" \
    -o "${TMP_DIR}/awscliv2.zip"
  unzip -q "${TMP_DIR}/awscliv2.zip" -d "$TMP_DIR"

  "${TMP_DIR}/aws/install" --update

  echo "[*] Installed: $(aws --version)"
fi

# ================== 3. MARIADB VIA DOCKER COMPOSE ==================
echo "[*] Setting up MariaDB with Docker Compose..."
mkdir -p "$COMPOSE_DIR"

COMPOSE_FILE="${COMPOSE_DIR}/docker-compose.yml"
if [ ! -f "$COMPOSE_FILE" ]; then
  if [ -z "$MARIADB_ROOT_PASSWORD" ]; then
    echo "[!] MARIADB_ROOT_PASSWORD must be set before creating ${COMPOSE_FILE}." >&2
    exit 1
  fi
  cat > "$COMPOSE_FILE" <<EOF
services:
  mariadb:
    image: mariadb:11.4
    container_name: ${MARIADB_CONTAINER_NAME}
    restart: unless-stopped
    environment:
      MARIADB_ROOT_PASSWORD: ${MARIADB_ROOT_PASSWORD}
      MARIADB_DATABASE: ${MARIADB_DATABASE}
      MARIADB_USER: ${MARIADB_USER}
      MARIADB_PASSWORD: ${MARIADB_PASSWORD}
      MARIADB_ROOT_HOST: localhost
    ports:
      - "127.0.0.1:3306:3306"
    volumes:
      - ${MARIADB_VOLUME_NAME}:/var/lib/mysql
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 10s
      timeout: 5s
      retries: 5
      start_period: 30s

volumes:
  ${MARIADB_VOLUME_NAME}:
    name: ${MARIADB_VOLUME_NAME}
EOF
  echo "[*] Created ${COMPOSE_FILE}"
else
  echo "[*] ${COMPOSE_FILE} already exists. Skipping creation."
fi

cd "$COMPOSE_DIR"
docker compose up -d

echo "[*] Waiting for MariaDB to become ready..."
for _ in {1..30}; do
  if docker inspect --format='{{.State.Health.Status}}' "$MARIADB_CONTAINER_NAME" 2>/dev/null | grep -q "healthy"; then
    echo "[*] MariaDB is ready."
    break
  fi
  sleep 2
done

# ================== 4. DEDICATED NON-ROOT USER (NO SUDO) ==================
echo "[*] Creating dedicated non-root user: ${APP_USER}"

if ! id "$APP_USER" &>/dev/null; then
  adduser --system --group --home "$APP_HOME" --shell /bin/bash "$APP_USER"
  echo "[*] User ${APP_USER} created."
else
  echo "[*] User ${APP_USER} already exists."
  usermod -s /bin/bash "$APP_USER"
fi

# Ensure nodeapp has ZERO sudo rights, regardless of prior runs.
SUDOERS_FILE="/etc/sudoers.d/${APP_USER}-restricted"
[ -f "$SUDOERS_FILE" ] && rm -f "$SUDOERS_FILE" && \
  echo "[*] Removed stale sudoers entry: ${SUDOERS_FILE}"

for grp in sudo adm; do
  if id -nG "$APP_USER" 2>/dev/null | grep -qw "$grp"; then
    deluser "$APP_USER" "$grp" || true
    echo "[*] Removed ${APP_USER} from group ${grp}."
  fi
done

# App directory owned by nodeapp (so git/npm/pm2 need no elevation)
mkdir -p "$APP_DIR"
chown -R "${APP_USER}:${APP_USER}" "$APP_HOME"
chmod 750 "$APP_HOME"
echo "[*] App directory ready: ${APP_DIR} (owned by ${APP_USER})"

# =============================================================================
# PHASE 2 — AS nodeapp (user-level: nvm, node 24, pm2, ssh key)
# =============================================================================

# ================== 5. NODE.JS 24 LTS + PM2 (as nodeapp) ==================
echo "[*] Installing Node.js ${NODE_VERSION} LTS as ${APP_USER} via nvm..."

# Install nvm + Node + pm2 entirely as nodeapp, under /home/nodeapp/.nvm.
sudo -u "$APP_USER" -H env NVM_VERSION="$NVM_VERSION" NODE_VERSION="$NODE_VERSION" bash -s <<'EOSU'
set -euo pipefail
export NVM_DIR="$HOME/.nvm"

# 1. Install nvm (idempotent — installer skips if $NVM_DIR/nvm.sh exists)
if [ ! -s "$NVM_DIR/nvm.sh" ]; then
  curl -o- "https://raw.githubusercontent.com/nvm-sh/nvm/${NVM_VERSION}/install.sh" | bash
fi

# 2. Load nvm in this shell
. "$NVM_DIR/nvm.sh"

# 3. Install Node 24 LTS + pm2
nvm install "$NODE_VERSION"
nvm alias default "$NODE_VERSION"
nvm use default
npm install -g pm2

# 4. Ensure the nvm loader is sourced from BOTH .bashrc (non-login shells)
#    AND .profile (login shells like `su - nodeapp`).
NVM_BLOCK='
# >>> nvm >>>
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
[ -s "$NVM_DIR/bash_completion" ] && . "$NVM_DIR/bash_completion"
# <<< nvm <<<
'
for rc in "$HOME/.bashrc" "$HOME/.profile"; do
  touch "$rc"
  if ! grep -q 'nvm.sh' "$rc"; then
    printf '%s\n' "$NVM_BLOCK" >> "$rc"
  fi
done
EOSU

# Sanity check + record versions (as nodeapp, via a login shell)
NODE_VER="$(sudo -u "$APP_USER" -i bash -lc 'node -v' 2>/dev/null || true)"
PM2_VER="$(sudo -u "$APP_USER" -i bash -lc 'pm2 -v' 2>/dev/null || true)"

if [ -z "$NODE_VER" ] || [ -z "$PM2_VER" ]; then
  echo "[!] Node/PM2 not resolvable in a login shell for ${APP_USER}."
  echo "    Debug: sudo -u ${APP_USER} -i bash -lc 'echo \$PATH; command -v node; command -v pm2'"
  exit 1
fi
echo "[*] Node.js version: ${NODE_VER}"
echo "[*] PM2 version: ${PM2_VER}"

# ================== 6. SSH KEY PAIR FOR CI (as nodeapp) ==================
echo "[*] Generating SSH key pair for ${APP_USER} (for GitHub CI)..."

sudo -u "$APP_USER" -H mkdir -p "${APP_HOME}/.ssh"
sudo -u "$APP_USER" -H chmod 700 "${APP_HOME}/.ssh"

if [ ! -f "$SSH_KEY_PATH" ]; then
  sudo -u "$APP_USER" -H ssh-keygen -t ed25519 \
    -C "github-ci-${APP_USER}" -f "$SSH_KEY_PATH" -N ""
  echo "[*] SSH key pair generated."
else
  echo "[*] SSH key pair already exists at ${SSH_KEY_PATH}."
fi

chmod 600 "$SSH_KEY_PATH"
chmod 644 "${SSH_KEY_PATH}.pub"

# Authorize the public key so GitHub CI can authenticate as nodeapp.
AUTH_KEYS="${APP_HOME}/.ssh/authorized_keys"
PUBKEY_CONTENT="$(cat "${SSH_KEY_PATH}.pub")"

touch "$AUTH_KEYS"
chown "${APP_USER}:${APP_USER}" "$AUTH_KEYS"
chmod 600 "$AUTH_KEYS"

if ! grep -qF "$PUBKEY_CONTENT" "$AUTH_KEYS"; then
  echo "$PUBKEY_CONTENT" >> "$AUTH_KEYS"
  echo "[*] Public key added to authorized_keys."
fi

# ================== 7. DISPLAY PRIVATE KEY ==================
echo ""
echo "==================== SSH PRIVATE KEY (for GitHub CI) ===================="
cat "$SSH_KEY_PATH"
echo "========================================================================"
echo ""
echo "[*] One-time setup complete."
echo "    - Docker & MariaDB (Docker Compose): 127.0.0.1:3306 (container: ${MARIADB_CONTAINER_NAME})"
echo "    - Apache2 with SSL modules + Certbot installed"
echo "    - Node.js ${NODE_VER} + PM2 ${PM2_VER} (installed as ${APP_USER})"
echo "    - User '${APP_USER}': NO sudo, owns ${APP_HOME} and ${APP_DIR}"
echo "    - Public key installed in ${AUTH_KEYS}"
echo "    - Next: run reusable-setup.sh to configure sites, SSL certs, DBs, and repo clones."
