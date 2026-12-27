#!/usr/bin/env bash
# =============================================================================
#  plMail – In-Container-Setup (läuft im LXC, nicht auf dem Proxmox-Host)
#  PLEMAIL-INNER-VERSION 1
#
#  Deployt das offizielle Docker-Compose-Setup von karatektus/pl_mail im
#  unprivilegierten Debian-13-LXC:
#    - installiert Docker CE + Compose-Plugin (offizielles Debian-Repo)
#    - lädt die Upstream compose.yaml für das aktuelle Release-Tag (GitHub/CDN)
#    - schreibt /opt/plmail/{compose.yaml,compose.override.yaml,.env},/etc/plmail.conf
#    - schreibt die systemd-Unit plmail.service (Compose-Wrapper für Autostart)
#    - zieht die Images, startet den Stack im LAN-HTTP-Modus und prüft /healthz
#
#  LAN-HTTP-Modus: SERVER_NAME=:80, nur Container-Port 80 → APP_PORT (Default
#  8803). CA-Zertifikate, HTTPS und Push-Registrierung (Google/Microsoft)
#  übernimmt bewusst ein Reverse-Proxy davor – im LAN läuft der Sync per
#  Polling (15 min), Live-Updates per Mercure funktionieren auch über HTTP.
#
#  Secrets (APP_SECRET, APP_ENCRYPTION_KEY, POSTGRES_PASSWORD, MERCURE_JWT_SECRET,
#  VAPID, JMAP-JWT-Keypair) erzeugt plMail beim ersten Start selbst im
#  Docker-Volume app_secrets – der Installer legt keine Secrets an und
#  überschreibt keine.
# =============================================================================
set -Eeuo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND=noninteractive
export LANG="${LANG:-C.UTF-8}"
export LC_ALL="${LC_ALL:-C.UTF-8}"

APP_DIR="${APP_DIR:-/opt/plmail}"
APP_PORT="${APP_PORT:-8803}"
UPSTREAM_REPO="${UPSTREAM_REPO:-karatektus/pl_mail}"
UPSTREAM_REF="${UPSTREAM_REF:-}"
PINNED_REF="${PINNED_REF:-v0.6.0}"
CONF_FILE="${CONF_FILE:-/etc/plmail.conf}"
SERVICE_NAME="${SERVICE_NAME:-plmail}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
KEYRING_DIR="${KEYRING_DIR:-/etc/apt/keyrings}"
SOURCES_DIR="${SOURCES_DIR:-/etc/apt/sources.list.d}"
TZ_NAME="${TZ_NAME:-Europe/Berlin}"
UPDATE="${UPDATE:-0}"
HEALTH_PATH="${HEALTH_PATH:-/healthz}"
HEALTH_TRIES="${HEALTH_TRIES:-90}"
HEALTH_SLEEP="${HEALTH_SLEEP:-2}"

info() { echo "[INFO] $*"; }
ok()   { echo "[ OK ] $*"; }
warn() { echo "[WARN] $*" >&2; }
die()  { echo "[FAIL] $*" >&2; exit 1; }

on_error() {
  local code="$1" line="$2" cmd="$3"
  trap - ERR
  {
    echo
    echo "==================== FEHLER (In-Container-Setup) ===================="
    echo "Exit-Code : $code"
    echo "Zeile     : $line"
    echo "Befehl    : $cmd"
    echo "Update    : $UPDATE"
    echo "App-Dir   : $APP_DIR"
    echo "Port      : $APP_PORT"
    echo "====================================================================="
  } >&2
  if command -v docker >/dev/null 2>&1 && [[ -f "$APP_DIR/compose.yaml" ]]; then
    ( cd "$APP_DIR" && docker compose ps 2>&1 | sed 's/^/  /' ) >&2 || true
    ( cd "$APP_DIR" && docker compose logs --tail=60 2>&1 | sed 's/^/  /' ) >&2 || true
  fi
  exit "$code"
}
rc=0
trap 'rc=$?; trap - ERR; on_error "$rc" "$LINENO" "$BASH_COMMAND"' ERR

validate_inputs() {
  if ! [[ "$APP_PORT" =~ ^[0-9]+$ ]] || (( 10#$APP_PORT < 1024 || 10#$APP_PORT > 65535 )); then
    die "Ungültiger Port: '${APP_PORT}' (erlaubt 1024–65535)."
  fi
  [[ "$APP_DIR" == /* ]] || die "APP_DIR muss ein absoluter Pfad sein: '${APP_DIR}'."
  [[ "$UPSTREAM_REF" =~ ^[A-Za-z0-9._/-]*$ ]] || die "Ungültiger Upstream-Ref: '${UPSTREAM_REF}'."
  [[ "$PINNED_REF" =~ ^[A-Za-z0-9._/-]+$ ]] || die "Ungültiger PINNED_REF: '${PINNED_REF}'."
  case "$UPDATE" in
    0|1) ;;
    *) die "UPDATE muss 0 oder 1 sein (ist: '${UPDATE}')." ;;
  esac
  [[ "$HEALTH_PATH" == /* ]] || die "HEALTH_PATH muss mit / beginnen."
}

# ── apt (Lock-sicher, mit dpkg-Prüfung) ──────────────────────────────────────
apt_install() {
  local okflag=0 attempt
  for attempt in 1 2 3 4 5; do
    if apt-get update -qq -o Acquire::Retries=3 \
      && apt-get install -y -qq --no-install-recommends "$@"; then
      okflag=1
      break
    fi
    info "apt-Versuch ${attempt} fehlgeschlagen (evtl. Lock) – warte 10 s"
    sleep 10
  done
  [[ "$okflag" -eq 1 ]] || die "apt-Installation nach 5 Versuchen fehlgeschlagen: $*"
  apt-get check >/dev/null || die "apt-get check fehlgeschlagen"
}

# ── Docker CE + Compose-Plugin (idempotent) ──────────────────────────────────
install_docker() {
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    info "Docker bereits vorhanden: $(docker --version 2>/dev/null | head -n1)"
    return 0
  fi
  info "Installiere Docker CE + Compose-Plugin (offizielles Docker-Repo für Debian)"
  apt_install curl ca-certificates gnupg
  mkdir -p "$KEYRING_DIR" "$SOURCES_DIR"
  curl -fsSL --retry 3 --retry-delay 2 --max-time 60 -o "${KEYRING_DIR}/docker.asc" \
    https://download.docker.com/linux/debian/gpg \
    || die "Docker-GPG-Key nicht ladbar (download.docker.com)"
  chmod a+r "${KEYRING_DIR}/docker.asc"

  local codename arch
  codename=$(awk -F= '/^VERSION_CODENAME=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null || true)
  codename="${codename:-trixie}"
  arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
  printf 'deb [arch=%s signed-by=%s/docker.asc] https://download.docker.com/linux/debian %s stable\n' \
    "$arch" "$KEYRING_DIR" "$codename" > "${SOURCES_DIR}/docker.list"

  apt_install docker-ce docker-ce-cli containerd.io docker-compose-plugin
  command -v docker >/dev/null 2>&1 || die "docker fehlt nach Installation"
  docker compose version >/dev/null 2>&1 || die "docker compose (v2-Plugin) fehlt"
  ok "Docker CE installiert: $(docker --version 2>/dev/null | head -n1)"
}

start_docker() {
  systemctl enable docker >/dev/null 2>&1 || true
  if ! docker info >/dev/null 2>&1; then
    systemctl start docker >/dev/null 2>&1 || true
    local i
    for (( i = 1; i <= 60; i++ )); do
      docker info >/dev/null 2>&1 && break
      sleep 1
    done
  fi
  docker info >/dev/null 2>&1 \
    || die "Docker-Daemon antwortet nicht – unprivilegierter LXC braucht features nesting=1,keyctl=1."
  ok "Docker-Daemon läuft: $(docker --version 2>/dev/null | head -n1)"
}

# ── Upstream-Ref: Release-Tag über GitHub-Redirect (ohne API-Rate-Limit) ─────
resolve_upstream_ref() {
  if [[ -n "$UPSTREAM_REF" ]]; then
    printf '%s\n' "$UPSTREAM_REF"
    return 0
  fi
  local eff="" tag=""
  eff=$(curl -fsSLI --max-time 20 -o /dev/null -w '%{url_effective}' \
    "https://github.com/${UPSTREAM_REPO}/releases/latest" 2>/dev/null || true)
  tag="${eff##*/tag/}"
  if [[ "$eff" == */tag/* && "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    printf '%s\n' "$tag"
    return 0
  fi
  printf '%s\n' "$PINNED_REF"
}

# ── compose.yaml vom Upstream-Repo (Tag-Ref, GitHub Raw → jsDelivr) ──────────
download_compose() { # <ref>
  local ref="$1" tmp="${APP_DIR}/compose.yaml.tmp" url
  for url in \
    "https://raw.githubusercontent.com/${UPSTREAM_REPO}/${ref}/compose.yaml" \
    "https://cdn.jsdelivr.net/gh/${UPSTREAM_REPO}@${ref}/compose.yaml"; do
    rm -f "$tmp"
    if curl -fsSL --retry 2 --retry-delay 2 --max-time 60 -o "$tmp" "$url" 2>/dev/null \
      && grep -q 'services:' "$tmp" 2>/dev/null \
      && grep -q "${UPSTREAM_REPO}" "$tmp" 2>/dev/null; then
      mv "$tmp" "${APP_DIR}/compose.yaml"
      return 0
    fi
  done
  rm -f "$tmp"
  return 1
}

write_config_files() { # <ref>
  local ref="$1"
  mkdir -p "$APP_DIR" "$(dirname "$CONF_FILE")"

  if ! download_compose "$ref"; then
    if [[ -s "${APP_DIR}/compose.yaml" ]] && grep -q 'services:' "${APP_DIR}/compose.yaml" 2>/dev/null; then
      warn "compose.yaml für ${ref} konnte nicht geladen werden – behalte vorhandene Datei."
    else
      die "compose.yaml für ${UPSTREAM_REPO}@${ref} konnte nicht geladen werden (GitHub Raw und jsDelivr fehlgeschlagen)."
    fi
  fi

  cat > "${APP_DIR}/.env" <<EOF
# plMail – verwaltet vom Proxmox-Installer (PlMailServer)
# Keine Secrets hier: APP_SECRET, APP_ENCRYPTION_KEY, POSTGRES_PASSWORD,
# MERCURE_JWT_SECRET, VAPID und JMAP-JWT-Keypair erzeugt plMail beim ersten
# Start selbst (Docker-Volume app_secrets).
COMPOSE_PROJECT_NAME=plmail
SERVER_NAME=:80
HTTP_PORT=${APP_PORT}
POSTGRES_VERSION=18
EOF
  chmod 600 "${APP_DIR}/.env"

  cat > "${APP_DIR}/compose.override.yaml" <<'EOF'
# Vom Proxmox-Installer (PlMailServer) – nicht löschen.
# plMail läuft im LAN-HTTP-Modus: nur Container-Port 80 wird veröffentlicht,
# TLS/HTTPS übernimmt bei Bedarf ein Reverse-Proxy davor.
services:
  php:
    ports: !override
      - target: 80
        published: ${HTTP_PORT:-8803}
        protocol: tcp
EOF
  chmod 644 "${APP_DIR}/compose.override.yaml"

  cat > "$CONF_FILE" <<EOF
PORT=${APP_PORT}
UPSTREAM_REF=${ref}
EOF
  chmod 644 "$CONF_FILE"

  ok "Konfiguration: ${APP_DIR}/compose.yaml (${ref}), .env (HTTP, Port ${APP_PORT}), ${CONF_FILE}"
}

# ── systemd-Unit: Compose-Wrapper (Autostart, Restart bei Fehler) ────────────
write_systemd_unit() {
  mkdir -p "$SYSTEMD_DIR"
  cat > "${SYSTEMD_DIR}/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=plMail – selbstgehosteter Mail-Client (Docker Compose)
Documentation=https://github.com/${UPSTREAM_REPO}
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${APP_DIR}
ExecStart=/usr/bin/docker compose up -d --remove-orphans --wait
ExecStop=/usr/bin/docker compose stop
ExecReload=/usr/bin/docker compose up -d --remove-orphans --wait
TimeoutStartSec=900
TimeoutStopSec=180
Restart=on-failure
RestartSec=15
StandardOutput=journal
StandardError=journal
SyslogIdentifier=${SERVICE_NAME}

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "${SYSTEMD_DIR}/${SERVICE_NAME}.service"
  ok "systemd-Unit: ${SYSTEMD_DIR}/${SERVICE_NAME}.service"
}

# ── Secrets-Hash (nur SHA256, niemals Inhalt ausgeben) ───────────────────────
hash_secrets() {
  local content="" hash=""
  content=$( cd "$APP_DIR" && docker compose exec -T php sh -c 'cat /app/var/secrets/generated.env' 2>/dev/null ) || true
  [[ -n "$content" ]] || { printf ''; return 0; }
  hash=$(printf '%s' "$content" | sha256sum | awk '{print $1}')
  printf '%s' "$hash"
}

# ── Images ziehen ────────────────────────────────────────────────────────────
pull_images() {
  local attempt pulled=0
  info "Ziehe plMail-Images (ghcr.io/karatektus/pl_mail + postgres:18-alpine, ca. 400–500 MB)"
  for attempt in 1 2 3; do
    if ( cd "$APP_DIR" && docker compose pull ); then
      pulled=1
      break
    fi
    warn "docker compose pull fehlgeschlagen (Versuch ${attempt}/3) – warte 5 s"
    sleep 5
  done
  [[ "$pulled" -eq 1 ]] || die "docker compose pull nach 3 Versuchen fehlgeschlagen (GHCR/Docker Hub erreichbar?)."
}

start_service() {
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
  info "Starte plMail-Stack (Datenbank-Migrationen laufen beim Boot automatisch) ..."
  systemctl restart "$SERVICE_NAME"
}

wait_health() {
  local code="000" i body="${APP_DIR}/.health.json"
  for (( i = 1; i <= HEALTH_TRIES; i++ )); do
    code=$(curl -sS -o "$body" -w '%{http_code}' --max-time 5 \
      "http://127.0.0.1:${APP_PORT}${HEALTH_PATH}" 2>/dev/null || true)
    [[ "$code" == "200" ]] && break
    sleep "$HEALTH_SLEEP"
  done
  if [[ "$code" != "200" ]]; then
    ( cd "$APP_DIR" && docker compose ps 2>&1 || true ) >&2
    ( cd "$APP_DIR" && docker compose logs --tail=80 2>&1 || true ) >&2
    rm -f "$body"
    die "plMail antwortet nicht: http://127.0.0.1:${APP_PORT}${HEALTH_PATH} → HTTP ${code:-000}"
  fi
  rm -f "$body"
  ok "Healthcheck: ${HEALTH_PATH} → HTTP 200 (Port ${APP_PORT})"
}

main() {
  validate_inputs
  install_docker
  start_docker
  timedatectl set-timezone "$TZ_NAME" >/dev/null 2>&1 || true

  mkdir -p "$APP_DIR"
  local ref before_hash="" after_hash=""
  ref=$(resolve_upstream_ref)
  info "Upstream: ${UPSTREAM_REPO} @ ${ref} (Update=${UPDATE})"
  write_config_files "$ref"
  write_systemd_unit

  if [[ "$UPDATE" == "1" ]]; then
    info "Update: Stelle laufenden Stack sicher und merke Secrets-Hash ..."
    ( cd "$APP_DIR" && docker compose up -d --wait >/dev/null 2>&1 ) || true
    before_hash=$(hash_secrets)
  fi

  pull_images
  start_service
  wait_health

  if [[ "$UPDATE" == "1" && -n "$before_hash" ]]; then
    after_hash=$(hash_secrets)
    if [[ -n "$after_hash" && "$before_hash" == "$after_hash" ]]; then
      ok "Secrets unverändert (sha256 ${after_hash:0:12}…), Docker-Volumes erhalten"
    else
      warn "Secrets-Hash geändert (vorher ${before_hash:0:12}…, nachher ${after_hash:0:12}…) – bitte prüfen!"
    fi
  fi

  if ! ( cd "$APP_DIR" && docker compose ps --format '{{.Service}}={{.State}}' ); then
    ( cd "$APP_DIR" && docker compose ps ) || true
  fi
  ok "Fertig: plMail ${ref} auf Port ${APP_PORT} (Update=${UPDATE})"
}

main "$@"
