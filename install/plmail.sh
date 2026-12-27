#!/usr/bin/env bash
# =============================================================================
#  ✉️  plMail – Proxmox VE One-Liner Installer (Community-Scripts-Stil)
#  Repo:    https://github.com/HatchetMan111/PlMailServer
#  App:     https://github.com/karatektus/pl_mail (AGPL-3.0)
#
#  Erstellt einen unprivilegierten LXC-Container (Debian 13, Fallback 12) mit
#  Docker CE + Compose-Plugin (features nesting=1,keyctl=1) und deployt die
#  offiziellen plMail-Images (FrankenPHP-Web + Worker/Mercure + PostgreSQL 18)
#  über die Upstream-compose.yaml des aktuellen Release-Tags.
#
#  LAN-HTTP-Modus: SERVER_NAME=:80, nur Container-Port 80 wird auf APP_PORT
#  (Default 8803) veröffentlicht. plMail ist ein Mail-Client (IMAP/Gmail/
#  Outlook), KEIN Mailserver – kein Port 25, keine Domain nötig. Secrets
#  erzeugt die App beim ersten Start selbst (Docker-Volume plmail_app_secrets).
#
#  Architektur im Container:
#    /opt/plmail/compose.yaml          Upstream-Compose (Tag-Ref, z. B. v0.6.0)
#    /opt/plmail/compose.override.yaml Nur HTTP-Port 80 → APP_PORT
#    /opt/plmail/.env                  COMPOSE_PROJECT_NAME, SERVER_NAME=:80,
#                                      HTTP_PORT, POSTGRES_VERSION=18
#    /etc/plmail.conf                  PORT=, UPSTREAM_REF= (Status/Update)
#    /etc/systemd/system/plmail.service Compose-Wrapper (Autostart/Restart)
#    Docker-Volumes plmail_*           app_secrets, database_data, app_attachments,
#                                      app_raw, app_uploads, caddy_*, mercure_*
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/PlMailServer/main/install/plmail.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen oder mit --):
#    ... " --id 150 --port 8803 --memory 4096 --disk 16
#
#  Update / Status / Deinstall / Debug:
#    ... " --update   |  ... " --status  |  ... " --uninstall --yes  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Identität & Defaults ────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_DISPLAY="plMail"
APP_SLUG="plmail"
CT_HOSTNAME="${CT_HOSTNAME:-plmail}"
APP_DIR="/opt/plmail"
CONF_FILE="/etc/plmail.conf"
SERVICE_NAME="plmail"
HEALTH_PATH="/healthz"
REPO_OWNER="HatchetMan111"
REPO_NAME="PlMailServer"
REPO_REF="main"
RAW_URL="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/main/install/plmail.sh"
UPSTREAM_URL="https://github.com/karatektus/pl_mail"
UPSTREAM_REPO="karatektus/pl_mail"
UPSTREAM_PINNED="v0.6.0"
REF_EXPLICIT=0
if [[ -n "${UPSTREAM_REF:-}" ]]; then REF_EXPLICIT=1; fi
UPSTREAM_REF="${UPSTREAM_REF:-}"
# shellcheck disable=SC2016  # Absicht: Literal für Ausgaben/README
ONE_LINER="bash -c \"\$(wget --no-cache --no-cookies -qLO - ${RAW_URL})\""

DEFAULT_PORT=8803
DEFAULT_CORES=2
DEFAULT_RAM=4096          # MB – Upstream empfiehlt ≥4 GB (PHP memory_limit 2G, 4 Messenger-Worker à 256M, Postgres, Mercure)
DEFAULT_SWAP=2048
DEFAULT_DISK=16           # GB – Images ~1,5 GB entpackt + Postgres + Anhänge/Raw-Mails wachsen mit dem Postfach
DEFAULT_BRIDGE="vmbr0"
DEFAULT_TZ="Europe/Berlin"

# ── Zustand (per Umgebungsvariable überschreibbar) ──────────────────────────
CT_ID="${CT_ID:-${CTID:-}}"

PORT_EXPLICIT=0
if [[ -n "${PORT:-}" || -n "${HOST_PORT:-}" || -n "${APP_PORT:-}" ]]; then PORT_EXPLICIT=1; fi
PORT="${PORT:-${HOST_PORT:-${APP_PORT:-$DEFAULT_PORT}}}"
CORES="${CORES:-${CPU:-$DEFAULT_CORES}}"
RAM="${RAM:-${MEMORY:-$DEFAULT_RAM}}"
SWAP="${SWAP:-$DEFAULT_SWAP}"
DISK="${DISK:-${ROOTFS:-$DEFAULT_DISK}}"
STORAGE="${STORAGE:-}"
BRIDGE="${BRIDGE:-$DEFAULT_BRIDGE}"
UNPRIV="${UNPRIV:-${UNPRIVILEGED:-1}}"
STATIC_IP="${STATIC_IP:-}"
GATEWAY="${GATEWAY:-}"
CT_PASSWORD="${CT_PASSWORD:-}"
TZ_NAME="${TZ:-$DEFAULT_TZ}"
TEMPLATE_VOLID=""
CT_IP=""
FORCE=0

MODE="install"
NON_INTERACTIVE=0
YES=0
DEBUG=0
CURRENT_STAGE="Initialisierung"
LOG_FILE="${PLMAIL_LOG_FILE:-/tmp/plmail-installer-$(date +%Y%m%d-%H%M%S).log}"
STAGE_DIR=""

# ── Ausgabe ─────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'; BL=$'\033[1;36m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CL=""
fi
msg_info() { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
msg_ok()   { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
msg_warn() { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*" >&2; }
msg_err()  { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }
die()      { msg_err "$*"; exit 1; }

# Komplettes Log mitschneiden (sofern beschreibbar).
if mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null && : >>"$LOG_FILE" 2>/dev/null; then
  exec > >(tee -a "$LOG_FILE") 2>&1
fi

# ── Fehlerkette: Exit-Code, Zeile, Befehl, Phase, CTID + Container-Diagnose ──
on_error() {
  local rc=$1 line=$2 cmd=$3
  trap - ERR
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$rc"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CT_ID:-<noch nicht gesetzt>}"
    printf 'Log       : %s\n' "$LOG_FILE"
    printf '================================================\n'
  } >&2
  if [[ -n "${CT_ID:-}" ]] && ct_exists "$CT_ID" && ct_running "$CT_ID"; then
    show_container_diag || true
    msg_err "Container ${CT_ID} bleibt zur Inspektion bestehen: pct enter ${CT_ID}"
  fi
  printf 'Für den vollständigen bash-Trace denselben Befehl mit --debug starten.\n' >&2
}
trap 'rc=$?; trap - ERR; on_error "$rc" "$LINENO" "$BASH_COMMAND"; exit "$rc"' ERR

usage() {
  cat <<EOF
${APP_DISPLAY}-Installer für Proxmox VE (Installer v${INSTALLER_VERSION})

  bash $0 [Optionen]

Optionen:
  --update                Vorhandene Installation aktualisieren (neues Release-Tag, Images ziehen, Stack neu starten)
  --status                Status der Installation anzeigen
  --uninstall [--yes]     Container stoppen und löschen (alle Mails/Volumes unwiderruflich weg)
  --force                 Bestehenden eigenen Container löschen und neu installieren (braucht --yes)
  --non-interactive       Keine Rückfragen; Defaults / Umgebungsvariablen verwenden
  --debug                 Bash-Trace (set -x) für die Fehlersuche
  -h, --help              Diese Hilfe

Installations-Optionen:
  --id <CTID>             Container-ID (Default: pvesh get /cluster/nextid)
  --hostname <name>       Container-Hostname (Default: ${CT_HOSTNAME})
  --ip <CIDR>             Statische IP, z. B. 10.120.1.50/24 (Default: DHCP)
  --gateway <IP>          Gateway für statische IP
  --port <n>              Web-Port (Default: ${DEFAULT_PORT}, Bereich 1024–65535)
  --cores <n>             vCPU-Kerne (Default: ${DEFAULT_CORES})
  --memory <MB>           RAM in MB (Default: ${DEFAULT_RAM})
  --swap <MB>             Swap in MB (Default: ${DEFAULT_SWAP})
  --disk <GB>             Root-Disk in GB (Default: ${DEFAULT_DISK})
  --storage <name>        Ziel-Storage (Default: automatisch, Thin-Pool mit Reserve zuerst)
  --bridge <name>         Netzwerk-Bridge (Default: ${DEFAULT_BRIDGE})
  --password <pw>         Root-Passwort im Container (Default: generiert)
  --ref <branch|tag>      Upstream-Ref von ${UPSTREAM_URL} (Default: aktuelles Release-Tag, Fallback ${UPSTREAM_PINNED})

Umgebungsvariablen: CTID CPU CORES RAM MEMORY SWAP DISK ROOTFS STORAGE BRIDGE
                    STATIC_IP GATEWAY CT_PASSWORD PORT HOST_PORT TZ UNPRIV UPSTREAM_REF

Beispiele:
  ${ONE_LINER} -- --non-interactive --id 150
  ${ONE_LINER} -- --update --id 150
  ${ONE_LINER} -- --uninstall --id 150 --yes
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
# Aufruf `bash -c "$(wget ...)" --update` liefert die Option als $0 (ohne `--`).
if [[ "${0:-}" == --* && "${0:-}" != "--" ]]; then
  set -- "$0" "$@"
fi

need_value() { # <option>
  (( $# >= 2 )) || { msg_err "Option $1 braucht einen Wert."; usage >&2; exit 1; }
}

while (($#)); do
  case "$1" in
    ""|"--"|'"'|"'")   ;;
    --update)          MODE="update" ;;
    --status)          MODE="status" ;;
    --uninstall)       MODE="uninstall" ;;
    --force)           FORCE=1 ;;
    --yes|-y)          YES=1 ;;
    --non-interactive) NON_INTERACTIVE=1 ;;
    --debug|-x)        DEBUG=1 ;;
    --id|--ctid)       need_value "$@"; CT_ID="$2"; shift ;;
    --hostname)        need_value "$@"; CT_HOSTNAME="$2"; shift ;;
    --ip|--static-ip)  need_value "$@"; STATIC_IP="$2"; shift ;;
    --gateway|--gw)    need_value "$@"; GATEWAY="$2"; shift ;;
    --port)            need_value "$@"; PORT="$2"; PORT_EXPLICIT=1; shift ;;
    --cores|--cpu)     need_value "$@"; CORES="$2"; shift ;;
    --memory|--ram)    need_value "$@"; RAM="$2"; shift ;;
    --swap)            need_value "$@"; SWAP="$2"; shift ;;
    --disk|--rootfs)   need_value "$@"; DISK="$2"; shift ;;
    --storage)         need_value "$@"; STORAGE="$2"; shift ;;
    --bridge)          need_value "$@"; BRIDGE="$2"; shift ;;
    --password)        need_value "$@"; CT_PASSWORD="$2"; shift ;;
    --ref|--tag)       need_value "$@"; UPSTREAM_REF="$2"; REF_EXPLICIT=1; shift ;;
    -h|--help)         usage; exit 0 ;;
    *)                 msg_err "Unbekannte Option: $1"; usage >&2; exit 1 ;;
  esac
  shift
done

if (( DEBUG )); then set -x; fi

# ── Grundfunktionen ─────────────────────────────────────────────────────────
require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || {
    msg_err "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
    exit 1
  }
  command -v pct >/dev/null 2>&1 || {
    msg_err "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
    exit 1
  }
}

# pct-Wrapper: TTY-stdin abtrennen. pct exec erbt sonst das Terminal der
# SSH-Shell und kann mit SIGHUP (Exit 129) sterben. Pipes bleiben durchgereicht.
pct() {
  if [[ -t 0 ]]; then
    command pct "$@" </dev/null
  else
    command pct "$@"
  fi
}

ct_exists()  { pct status "$1" &>/dev/null; }
ct_running() { [[ "$(pct status "$1" 2>/dev/null || true)" == *running* ]]; }

ct_hostname() {
  pct config "$1" 2>/dev/null | awk -F': ' '/^hostname:/{print $2; exit}' || true
}

ct_cfg_val() { # <key>
  pct config "$CT_ID" 2>/dev/null | awk -F': ' -v k="$1" '$1 == k {print $2; exit}' || true
}

find_ct_by_hostname() {
  local id name
  while read -r id _; do
    [[ -n "$id" ]] || continue
    name=$(ct_hostname "$id")
    if [[ "$name" == "$CT_HOSTNAME" ]]; then
      printf '%s\n' "$id"
      return 0
    fi
  done < <(pct list 2>/dev/null | awk 'NR>1 {print $1}')
  return 1
}

next_free_id() {
  local id
  id=$(pvesh get /cluster/nextid 2>/dev/null | tr -d '"\r\n ' || true)
  [[ "$id" =~ ^[0-9]+$ ]] || id=100
  if (( 10#$id < 100 )); then id=100; fi
  while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
    id=$((id + 1))
  done
  printf '%s\n' "$id"
}

get_ct_ip() { # <ctid> – wartet bis zu 60 s auf eine IPv4-Adresse
  local id=$1 i ip
  for (( i = 1; i <= 60; i++ )); do
    ip=$(pct exec "$id" -- ip -4 -o addr show dev eth0 2>/dev/null \
      | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
    if [[ -n "$ip" ]]; then printf '%s\n' "$ip"; return 0; fi
    sleep 1
  done
  return 1
}

wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for (( i = 1; i <= 60; i++ )); do
    if ct_running "$CT_ID"; then break; fi
    sleep 1
  done
  if ! ct_running "$CT_ID"; then
    msg_err "Container ${CT_ID} läuft nach 60 s nicht."
    pct status "$CT_ID" || true
    exit 1
  fi

  CT_IP=$(get_ct_ip "$CT_ID" || true)
  [[ -n "$CT_IP" ]] || {
    msg_err "Container ${CT_ID} hat keine IPv4-Adresse erhalten."
    pct exec "$CT_ID" -- ip addr || true
    exit 1
  }
  msg_ok "Container-IP: ${CT_IP}"
}

read_conf() { # <KEY> – liest /etc/plmail.conf aus dem Container
  local key="$1" val=""
  val=$(pct exec "$CT_ID" -- cat "$CONF_FILE" 2>/dev/null < /dev/null \
    | LC_ALL=C awk -F= -v k="$key" '$1 == k {print $2; exit}') || true
  printf '%s' "$val"
}

ask() { # <prompt> <default> <zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if (( NON_INTERACTIVE )); then
    printf -v "$__var" '%s' "$default"
    return
  fi
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer || true
  else
    read -erp "${prompt}: " answer || true
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default: y|n>
  local prompt=$1 default=${2:-n} answer=""
  if (( NON_INTERACTIVE )); then
    [[ "$default" == "y" ]]
    return
  fi
  read -r -p "${prompt} [j/N]: " answer || true
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

# ── Validierung ─────────────────────────────────────────────────────────────
validate_ctid_format() {
  local id="${1:-}"
  if ! [[ "$id" =~ ^[0-9]+$ ]] || (( 10#$id < 100 || 10#$id > 999999999 )); then
    msg_err "Ungültige Container-ID: '${id}' (numerisch, Bereich 100–999999999)."
    return 1
  fi
  return 0
}

validate_ctid_free() {
  local id="${1:-}"
  validate_ctid_format "$id" || return 1
  if pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; then
    msg_err "Container-ID ${id} ist bereits belegt (CT oder VM)."
    return 1
  fi
  return 0
}

validate_inputs() {
  if [[ -n "$CT_ID" ]]; then validate_ctid_format "$CT_ID" || exit 1; fi

  if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( 10#$PORT < 1024 || 10#$PORT > 65535 )); then
    msg_err "Ungültiger Port: '${PORT}' (erlaubt 1024–65535)."
    exit 1
  fi
  if ! [[ "$CORES" =~ ^[0-9]+$ ]] || (( 10#$CORES < 1 || 10#$CORES > 64 )); then
    msg_err "Ungültige CPU-Anzahl: '${CORES}' (1–64)."
    exit 1
  fi
  if ! [[ "$RAM" =~ ^[0-9]+$ ]] || (( 10#$RAM < 1024 || 10#$RAM > 131072 )); then
    msg_err "Ungültige RAM-Größe: '${RAM}' MB (1024–131072 – Upstream empfiehlt ≥ 4096)."
    exit 1
  fi
  if (( 10#$RAM < 4096 )); then
    msg_warn "RAM ${RAM} MB liegt unter der Upstream-Empfehlung von 4096 MB – bei großen Postfächern/Erstsync kann es eng werden."
  fi
  if ! [[ "$SWAP" =~ ^[0-9]+$ ]] || (( 10#$SWAP > 65536 )); then
    msg_err "Ungültige Swap-Größe: '${SWAP}' MB (0–65536)."
    exit 1
  fi
  if ! [[ "$DISK" =~ ^[0-9]+$ ]] || (( 10#$DISK < 8 || 10#$DISK > 1024 )); then
    msg_err "Ungültige Disk-Größe: '${DISK}' GB (8–1024 – Images ~1,5 GB + Postgres + Mails)."
    exit 1
  fi
  if ! [[ "$CT_HOSTNAME" =~ ^[a-z][a-z0-9-]{0,62}$ ]]; then
    msg_err "Ungültiger Hostname: '${CT_HOSTNAME}' (klein, a–z/0–9/-, max. 63 Zeichen)."
    exit 1
  fi
  if ! [[ "$BRIDGE" =~ ^[A-Za-z0-9._-]+$ ]]; then
    msg_err "Ungültige Bridge: '${BRIDGE}'."
    exit 1
  fi
  if [[ -n "$STORAGE" ]] && ! [[ "$STORAGE" =~ ^[A-Za-z0-9._-]+$ ]]; then
    msg_err "Ungültiger Storage-Name: '${STORAGE}'."
    exit 1
  fi
  if [[ -n "$UPSTREAM_REF" ]] && ! [[ "$UPSTREAM_REF" =~ ^[A-Za-z0-9._/-]+$ ]]; then
    msg_err "Ungültiger Upstream-Ref: '${UPSTREAM_REF}'."
    exit 1
  fi
  if [[ -n "$STATIC_IP" ]]; then
    if ! [[ "$STATIC_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]]; then
      msg_err "Ungültige statische IP: '${STATIC_IP}' (CIDR erwartet, z. B. 10.120.1.50/24)."
      exit 1
    fi
    if [[ -n "$GATEWAY" ]] && ! [[ "$GATEWAY" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      msg_err "Ungültiges Gateway: '${GATEWAY}'."
      exit 1
    fi
  elif [[ -n "$GATEWAY" ]]; then
    msg_warn "Gateway '${GATEWAY}' ohne --ip angegeben – wird ignoriert (DHCP)."
  fi
  if ! [[ "$UNPRIV" == "0" || "$UNPRIV" == "1" ]]; then
    msg_err "UNPRIV muss 0 oder 1 sein (Default 1 = unprivileged)."
    exit 1
  fi
  if ! [[ "$TZ_NAME" =~ ^[A-Za-z0-9_+/-]+$ ]]; then
    msg_err "Ungültige Zeitzone: '${TZ_NAME}'."
    exit 1
  fi
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve ────────────────────────
select_storage() {
  CURRENT_STAGE="Storage-Auswahl"
  if [[ -n "$STORAGE" ]]; then
    if ! pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$STORAGE"; then
      msg_err "Storage '${STORAGE}' existiert nicht oder unterstützt kein rootdir."
      pvesm status --content rootdir || true
      exit 1
    fi
    msg_warn "Storage '${STORAGE}' explizit vorgegeben – Platz/Reserve selbst geprüft?"
    return
  fi

  # pvesm status: Name Type Status Total Used Available % – PVE 9 in KiB (Header
  # enthält „KiB"), ältere Versionen in Bytes; der Header verrät die Einheit.
  local -a rows=()
  mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4
      avail = $(NF-1)
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
    }')

  local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
  local row name type total_gb avail_gb reserve_gb fits
  for row in "${rows[@]}"; do
    read -r name type total_gb avail_gb <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        # Thin-Pool nur wählen, wenn nach der Disk mind. 25 % (min. 5 GB) frei bleiben.
        reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" -v r="$reserve_gb" \
          'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        if (( fits )) && [[ -z "$thin_pick" ]]; then
          thin_pick="$name"; thin_pick_avail="$avail_gb"
        fi
        ;;
      dir|lvm)
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        if (( fits )) && [[ -z "$other_pick" ]]; then
          other_pick="$name"; other_pick_avail="$avail_gb"
        fi
        ;;
    esac
  done

  if [[ -n "$thin_pick" ]]; then
    STORAGE="$thin_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    STORAGE="$other_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (${other_pick_avail} GB frei)"
    msg_info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${STORAGE}."
  else
    msg_err "Kein Storage hat genug freien Platz für ${DISK} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
    pvesm status --content rootdir || true
    msg_info "pvesm status prüfen, aufräumen, kleineres --disk wählen oder STORAGE explizit setzen."
    exit 1
  fi
}

# ── Template ────────────────────────────────────────────────────────────────
select_template() {
  CURRENT_STAGE="Template"
  msg_info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || msg_warn "pveam update fehlgeschlagen – nutze vorhandene Template-Liste."

  local arch ver tpl="" avail
  arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
  avail=$(pveam available --section system 2>/dev/null || true)
  for ver in 13 12; do
    tpl=$(printf '%s\n' "$avail" | awk -v p="^debian-${ver}-standard_.*_${arch}\\.tar\\.zst$" '$2 ~ p {print $2}' | sort -V | tail -n1)
    [[ -n "$tpl" ]] && break
  done
  [[ -n "$tpl" ]] || {
    msg_err "Kein Debian-Template (13 oder 12, ${arch}) verfügbar (pveam available --section system)."
    exit 1
  }

  local -a tmpl_storages=()
  mapfile -t tmpl_storages < <(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}')
  (( ${#tmpl_storages[@]} > 0 )) || {
    msg_err "Kein Storage mit Content 'vztmpl' gefunden – Container-Template kann nicht geladen werden."
    exit 1
  }

  # Vorhandenes Template in irgendeinem vztmpl-Storage suchen (nichts doppelt laden).
  local st volid
  for st in "${tmpl_storages[@]}"; do
    volid=$(pveam list "$st" 2>/dev/null | awk '{print $1}' | grep -F "/$tpl" | head -n1 || true)
    if [[ -n "$volid" ]]; then
      TEMPLATE_VOLID="$volid"
      msg_ok "Template vorhanden: ${TEMPLATE_VOLID}"
      return
    fi
  done

  # Download-Storage: bevorzugt 'local', sonst der erste aktive vztmpl-Storage.
  local dl_storage=""
  for st in "${tmpl_storages[@]}"; do
    if [[ "$st" == "local" ]]; then dl_storage="$st"; fi
  done
  [[ -n "$dl_storage" ]] || dl_storage="${tmpl_storages[0]}"

  msg_info "Lade Template ${tpl} nach ${dl_storage}"
  pveam download "$dl_storage" "$tpl" >/dev/null 2>&1 || true

  volid=$(pveam list "$dl_storage" 2>/dev/null | awk '{print $1}' | grep -F "/$tpl" | head -n1 || true)
  [[ -n "$volid" ]] || {
    msg_err "Template ${tpl} wurde nicht in ${dl_storage} gefunden (pveam download fehlgeschlagen?)."
    exit 1
  }
  TEMPLATE_VOLID="$volid"
  msg_ok "Template: ${TEMPLATE_VOLID}"
}

# ── Container ───────────────────────────────────────────────────────────────
create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${BRIDGE}"
  if [[ -n "$STATIC_IP" ]]; then
    net+=",ip=${STATIC_IP}"
    if [[ -n "$GATEWAY" ]]; then net+=",gw=${GATEWAY}"; fi
  else
    net+=",ip=dhcp"
  fi

  local -a args=(
    "$CT_ID" "$TEMPLATE_VOLID"
    --hostname "$CT_HOSTNAME"
    --cores "$CORES"
    --memory "$RAM"
    --swap "$SWAP"
    --rootfs "${STORAGE}:${DISK}"
    --net0 "$net"
    --unprivileged "$UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --tags "mail;webmail;${APP_SLUG}"
    --description "plMail - self-hosted webmail client - ${UPSTREAM_URL}"
  )
  if [[ -n "$CT_PASSWORD" ]]; then args+=(--password "$CT_PASSWORD"); fi

  msg_info "Erstelle Container ${CT_ID} (${CT_HOSTNAME}): ${CORES} vCPU, ${RAM} MB RAM, ${DISK} GB Disk, ${STORAGE}${STATIC_IP:+, IP ${STATIC_IP}}"
  pct create "${args[@]}"
  # PVE 9 setzt onboot nicht zuverlässig aus --onboot → explizit setzen und prüfen.
  pct set "$CT_ID" --onboot 1 >/dev/null 2>&1 || true
  msg_ok "Container ${CT_ID} erstellt und gestartet"
}

# ── Repo-Dateien: In-Container-Setup holen (lokal oder GitHub/CDN) ──────────
detect_local_checkout() {
  USE_LOCAL=0
  LOCAL_ROOT=""
  if [[ "${PLMAIL_FORCE_DOWNLOAD:-0}" != "1" && -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    local dir root
    dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    root="$(cd "${dir}/.." && pwd)"
    if [[ -f "${root}/install/plmail-inner.sh" ]]; then
      USE_LOCAL=1
      LOCAL_ROOT="$root"
    fi
  fi
}

fetch_inner() { # <stage-dir>
  local stage="$1" okflag=0 base
  if [[ "$USE_LOCAL" -eq 1 ]]; then
    cp "${LOCAL_ROOT}/install/plmail-inner.sh" "${stage}/plmail-inner.sh"
    msg_info "Nutze lokale Projektdateien (${LOCAL_ROOT})"
  else
    for base in "https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF}" \
                "https://cdn.jsdelivr.net/gh/${REPO_OWNER}/${REPO_NAME}@${REPO_REF}"; do
      if curl -fsSL --retry 2 --retry-delay 2 --max-time 60 -o "${stage}/plmail-inner.sh" \
        "${base}/install/plmail-inner.sh" 2>/dev/null; then
        okflag=1
        break
      fi
    done
    [[ "$okflag" -eq 1 ]] || die "Konnte install/plmail-inner.sh nicht von GitHub/CDN laden."
  fi
  if ! grep -F "PLEMAIL-INNER-VERSION" "${stage}/plmail-inner.sh" >/dev/null 2>&1; then
    die "Inner-Skript ohne Versions-Marker – CDN-Lag? Bitte erneut versuchen."
  fi
}

push_and_run_inner() { # <update_flag 0|1>
  local update_flag="$1"
  STAGE_DIR=$(mktemp -d)
  fetch_inner "$STAGE_DIR"

  msg_info "Übertrage Setup-Skript in Container ${CT_ID}"
  pct push "$CT_ID" "${STAGE_DIR}/plmail-inner.sh" /root/plmail-inner.sh --perms 0700 >/dev/null

  local -a envs=(
    "APP_DIR=${APP_DIR}"
    "APP_PORT=${PORT}"
    "UPSTREAM_REPO=${UPSTREAM_REPO}"
    "UPSTREAM_REF=${UPSTREAM_REF}"
    "PINNED_REF=${UPSTREAM_PINNED}"
    "CONF_FILE=${CONF_FILE}"
    "SERVICE_NAME=${SERVICE_NAME}"
    "TZ_NAME=${TZ_NAME}"
    "UPDATE=${update_flag}"
    "HEALTH_PATH=${HEALTH_PATH}"
  )

  msg_info "Führe Setup im Container ${CT_ID} aus (Docker CE + Images + Stack; erster Lauf ca. 3–6 Minuten)"
  if ! pct exec "$CT_ID" -- env "${envs[@]}" \
      bash -c "set -o pipefail; bash /root/plmail-inner.sh 2>&1 | tee /var/log/plmail-setup.log" < /dev/null
  then
    msg_err "In-Container-Setup fehlgeschlagen – Details siehe /var/log/plmail-setup.log im Container."
    return 1
  fi
  rm -rf "$STAGE_DIR"
  STAGE_DIR=""
}

# ── HTTP-Helfer ─────────────────────────────────────────────────────────────
http_code_from_host() { # <url>
  local url="$1" code=""
  code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null || true)
  printf '%s' "${code:-000}"
}

show_container_diag() {
  msg_err "--- systemctl status ${SERVICE_NAME} ---"
  pct exec "$CT_ID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 < /dev/null | tail -n 25 >&2 || true
  msg_err "--- docker compose ps ---"
  pct exec "$CT_ID" -- bash -c "cd ${APP_DIR} && docker compose ps" 2>&1 < /dev/null | tail -n 30 >&2 || true
  msg_err "--- docker compose logs (letzte 80 Zeilen) ---"
  pct exec "$CT_ID" -- bash -c "cd ${APP_DIR} && docker compose logs --tail=80" 2>&1 < /dev/null | tail -n 100 >&2 || true
  msg_err "--- journalctl -u ${SERVICE_NAME} (letzte 40 Zeilen) ---"
  pct exec "$CT_ID" -- journalctl -u "$SERVICE_NAME" -n 40 --no-pager 2>&1 < /dev/null | tail -n 50 >&2 || true
  msg_err "--- Container-Log /var/log/plmail-setup.log (letzte 40 Zeilen) ---"
  pct exec "$CT_ID" -- tail -n 40 /var/log/plmail-setup.log 2>&1 < /dev/null | tail -n 50 >&2 || true
}

# ── Verifikation ────────────────────────────────────────────────────────────
verify_installation() {
  CURRENT_STAGE="Verifikation"
  local i svc="inactive" active=0 health="000" root="000" manifest="000"
  local base="http://${CT_IP}:${PORT}"
  # Wartezeiten (per Env überschreibbar, z. B. für Tests)
  local tries="${PLMAIL_VERIFY_TRIES:-30}" hsleep="${PLMAIL_VERIFY_SLEEP:-1}"
  local h_tries="${PLMAIL_VERIFY_HEALTH_TRIES:-60}" h_sleep="${PLMAIL_VERIFY_SLEEP:-2}"

  for (( i = 1; i <= tries; i++ )); do
    svc=$(pct exec "$CT_ID" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null < /dev/null | tr -d '\r' || true)
    [[ "$svc" == "active" ]] && { active=1; break; }
    sleep "$hsleep"
  done
  if (( active )); then
    msg_ok "systemd-Unit ${SERVICE_NAME} ist aktiv"
  else
    msg_err "systemd-Unit ${SERVICE_NAME} ist NICHT aktiv (Status: ${svc:-unbekannt})"
  fi

  for (( i = 1; i <= h_tries; i++ )); do
    health=$(http_code_from_host "${base}${HEALTH_PATH}")
    [[ "$health" == "200" ]] && break
    sleep "$h_sleep"
  done
  if [[ "$health" == "200" ]]; then
    msg_ok "Healthcheck: ${base}${HEALTH_PATH} → HTTP 200"
  else
    msg_err "Healthcheck antwortet nicht korrekt: HTTP ${health:-000} auf ${base}${HEALTH_PATH}"
  fi

  for (( i = 1; i <= tries; i++ )); do
    root=$(http_code_from_host "${base}/")
    [[ "$root" =~ ^(200|301|302|303|307|308)$ ]] && break
    sleep "$hsleep"
  done
  if [[ "$root" =~ ^(200|301|302|303|307|308)$ ]]; then
    msg_ok "Web-UI erreichbar: ${base}/ → HTTP ${root}"
  else
    msg_err "Web-UI antwortet nicht korrekt: HTTP ${root:-000} auf ${base}/"
  fi

  manifest=$(http_code_from_host "${base}/manifest.webmanifest")
  if [[ "$manifest" == "200" ]]; then
    msg_ok "PWA-Manifest erreichbar: ${base}/manifest.webmanifest → HTTP 200"
  else
    msg_warn "PWA-Manifest lieferte HTTP ${manifest:-000} (App funktioniert dennoch; Upstream-Pfad prüfen)."
  fi

  if (( ! active )) || [[ "$health" != "200" ]] || ! [[ "$root" =~ ^(200|301|302|303|307|308)$ ]]; then
    show_container_diag || true
    die "Verifikation fehlgeschlagen – Installation unvollständig (siehe Diagnose oben)."
  fi
}

# ── Zusammenfassung ─────────────────────────────────────────────────────────
summary() {
  local url="http://${CT_IP}:${PORT}/" cores memory rootfs storage_info disk_info ref
  cores=$(ct_cfg_val cores); memory=$(ct_cfg_val memory); rootfs=$(ct_cfg_val rootfs)
  [[ -n "$cores" ]] || cores="$CORES"
  [[ -n "$memory" ]] || memory="$RAM"
  storage_info="${STORAGE:-}"
  if [[ -z "$storage_info" && -n "$rootfs" ]]; then storage_info="${rootfs%%:*}"; fi
  disk_info=$(printf '%s\n' "$rootfs" | sed -n 's/.*size=\([^,]*\).*/\1/p')
  [[ -n "$disk_info" ]] || disk_info="${DISK}G"
  ref=$(read_conf UPSTREAM_REF)

  printf '\n'
  msg_ok "${APP_DISPLAY} wurde erfolgreich installiert."
  printf '  URL           : %s%s%s\n' "$BL" "$url" "$CL"
  printf '  Erster Start  : %sinstall – dort Admin-Konto + öffentliche URL anlegen\n' "$url"
  printf '  Container     : %s (%s), %s vCPU, %s MB RAM, %s Disk' "$CT_ID" "$CT_HOSTNAME" "$cores" "$memory" "$disk_info"
  if [[ -n "$storage_info" ]]; then printf ' (%s)' "$storage_info"; fi
  printf '\n'
  printf '  IP / Port     : %s · %s (LAN-HTTP, kein HTTPS)\n' "$CT_IP" "$PORT"
  printf '  Upstream      : %s @ %s (Image ghcr.io/karatektus/pl_mail:latest)\n' "$UPSTREAM_URL" "${ref:-unbekannt}"
  if [[ -n "$CT_PASSWORD" ]]; then
    printf '  Root-PW (CT)  : %s (wird angezeigt – danach ändern)\n' "$CT_PASSWORD"
  fi
  printf '  Daten         : Docker-Volumes plmail_* (app_secrets, database_data, app_attachments, app_raw, app_uploads)\n'
  printf '  Logs          : pct exec %s -- bash -c "cd %s && docker compose logs -f"\n' "$CT_ID" "$APP_DIR"
  printf '  Update        : CTID=%s %s -- --update\n' "$CT_ID" "$ONE_LINER"
  printf '  Status        : CTID=%s %s -- --status\n' "$CT_ID" "$ONE_LINER"
  printf '  Entfernen     : CTID=%s %s -- --uninstall --yes\n' "$CT_ID" "$ONE_LINER"
  printf '  Konsole       : pct enter %s\n' "$CT_ID"
  printf '\n'
  msg_warn "WICHTIG: plMail ist ein Mail-Client (IMAP/Gmail/Outlook), kein Mailserver – kein Port 25, keine eigene Domain nötig."
  msg_warn "Bis zum ersten Admin-Konto ist /install für jeden im LAN erreichbar – Konto zügig anlegen."
  msg_warn "HTTPS/Push (Google/Microsoft) braucht einen Reverse-Proxy davor; im LAN-HTTP läuft Sync per Polling (15 min)."
}

# ── Bestehenden Container finden ────────────────────────────────────────────
resolve_existing_ctid() {
  if [[ -n "$CT_ID" ]]; then
    validate_ctid_format "$CT_ID" || exit 1
    return 0
  fi
  local found=""
  found=$(find_ct_by_hostname || true)
  if [[ -n "$found" ]]; then
    CT_ID="$found"
    msg_info "Container ${CT_ID} (${CT_HOSTNAME}) automatisch gefunden"
    return 0
  fi
  if (( NON_INTERACTIVE )); then
    msg_err "Kein Container '${CT_HOSTNAME}' gefunden – CTID=<id> setzen."
    exit 1
  fi
  ask "Container-ID der bestehenden Installation" "" CT_ID
  [[ -n "$CT_ID" ]] || { msg_err "Keine Container-ID angegeben."; exit 1; }
  validate_ctid_format "$CT_ID" || exit 1
}

confirm_force_destroy() { # <ctid>
  local id="$1"
  if (( ! YES )); then
    if (( NON_INTERACTIVE )); then
      die "--force im non-interactive Modus benötigt --yes (löscht CT ${id} inkl. aller Daten)."
    fi
    if ! ask_yes_no "CT ${id} (${APP_DISPLAY}) inkl. aller Mails/Secrets/Volumes löschen und neu installieren?" n; then
      msg_info "Abgebrochen."
      exit 0
    fi
  fi
  if ct_running "$id"; then
    pct stop "$id" --timeout 60 || pct stop "$id" || true
  fi
  pct destroy "$id" --purge
  msg_ok "Bestehender Container ${id} gelöscht."
}

# ── Update ──────────────────────────────────────────────────────────────────
do_update() {
  CURRENT_STAGE="Update"
  resolve_existing_ctid
  pct status "$CT_ID" &>/dev/null || die "Container ${CT_ID} existiert nicht."
  local existing_host
  existing_host=$(ct_hostname "$CT_ID")
  if [[ "$existing_host" != "$CT_HOSTNAME" ]]; then
    die "CT ${CT_ID} hat Hostname '${existing_host:-unbekannt}' (erwartet: ${CT_HOSTNAME}) – kein eigener plMail-Container; nichts geändert."
  fi

  if ! ct_running "$CT_ID"; then
    msg_info "Container ${CT_ID} ist gestoppt – starte ihn für das Update."
    pct start "$CT_ID" >/dev/null
  fi
  wait_for_container

  if (( ! PORT_EXPLICIT )); then
    local conf_port
    conf_port=$(read_conf PORT)
    if [[ "$conf_port" =~ ^[0-9]+$ ]] && (( 10#$conf_port >= 1024 && 10#$conf_port <= 65535 )); then
      PORT="$conf_port"
    fi
  fi

  if (( REF_EXPLICIT )); then
    msg_info "Update von ${APP_DISPLAY} in CT ${CT_ID} (Ref ${UPSTREAM_REF}, Port ${PORT})"
  else
    msg_info "Update von ${APP_DISPLAY} in CT ${CT_ID} (aktuelles Release-Tag, Port ${PORT})"
  fi
  push_and_run_inner 1
  verify_installation
  local new_ref
  new_ref=$(read_conf UPSTREAM_REF)
  msg_ok "Update abgeschlossen: CT ${CT_ID}, Upstream-Ref ${new_ref:-unbekannt}, Port ${PORT}"
}

# ── Status ──────────────────────────────────────────────────────────────────
status_script() {
  CURRENT_STAGE="Status"
  resolve_existing_ctid
  pct status "$CT_ID" &>/dev/null || { msg_err "Container ${CT_ID} existiert nicht."; exit 1; }

  local state="stopped" ip="" svc="inactive" http_code="000" ref="" cont="" conf_port=""
  ct_running "$CT_ID" && state="running"

  if [[ "$state" == "running" ]]; then
    ip=$(get_ct_ip "$CT_ID" || true)
    svc=$(pct exec "$CT_ID" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null < /dev/null | tr -d '\r' || true)
    cont=$(pct exec "$CT_ID" -- bash -c "cd ${APP_DIR} && docker compose ps --format '{{.Service}}={{.State}}'" 2>/dev/null < /dev/null | tr '\n' ' ' || true)
    ref=$(read_conf UPSTREAM_REF)
    conf_port=$(read_conf PORT)
    if (( ! PORT_EXPLICIT )) && [[ "$conf_port" =~ ^[0-9]+$ ]]; then PORT="$conf_port"; fi
    if [[ -n "$ip" ]]; then
      http_code=$(http_code_from_host "http://${ip}:${PORT}${HEALTH_PATH}")
    fi
  fi

  printf '  Container   : %s (%s)\n' "$CT_ID" "$CT_HOSTNAME"
  printf '  Zustand     : %s\n' "$state"
  printf '  Service     : %s (%s)\n' "${svc:-inactive}" "$SERVICE_NAME"
  printf '  Container   : %s\n' "${cont:-<keine>}"
  printf '  Upstream    : %s\n' "${ref:-unbekannt}"
  printf '  IP          : %s\n' "${ip:-<keine>}"
  printf '  HTTP        : %s -> http://%s:%s%s\n' "$http_code" "${ip:-<ip>}" "$PORT" "$HEALTH_PATH"

  if [[ "$state" == "running" && "$svc" == "active" && "$http_code" == "200" ]]; then
    return 0
  fi
  return 1
}

# ── Uninstall ───────────────────────────────────────────────────────────────
uninstall_script() {
  CURRENT_STAGE="Uninstall"
  resolve_existing_ctid
  pct status "$CT_ID" &>/dev/null || { msg_err "Container ${CT_ID} existiert nicht."; exit 1; }
  local existing_host
  existing_host=$(ct_hostname "$CT_ID")
  if [[ "$existing_host" != "$CT_HOSTNAME" ]]; then
    die "CT ${CT_ID} hat Hostname '${existing_host:-unbekannt}' (erwartet: ${CT_HOSTNAME}) – kein eigener plMail-Container; nichts gelöscht."
  fi

  if (( ! YES )); then
    if (( NON_INTERACTIVE )); then
      msg_err "Uninstall im non-interactive Modus benötigt --yes."
      exit 1
    fi
    if ! ask_yes_no "Container ${CT_ID} (${APP_DISPLAY}) inkl. aller Mails, Secrets und Docker-Volumes wirklich löschen?" n; then
      msg_info "Abgebrochen."
      return 0
    fi
  fi

  if ct_running "$CT_ID"; then
    pct stop "$CT_ID" --timeout 60 || pct stop "$CT_ID" || true
  fi
  pct destroy "$CT_ID" --purge
  msg_ok "Container ${CT_ID} (${APP_DISPLAY}) und alle Daten entfernt."
}

# ── Install ─────────────────────────────────────────────────────────────────
do_install() {
  local existing existing_host

  # Bestehenden Container finden → Update anbieten (oder --force).
  if [[ -n "$CT_ID" ]]; then
    if pct status "$CT_ID" &>/dev/null; then
      existing_host=$(ct_hostname "$CT_ID")
      if [[ "$existing_host" == "$CT_HOSTNAME" ]]; then
        if (( FORCE )); then
          confirm_force_destroy "$CT_ID"
        else
          msg_info "Container '${CT_HOSTNAME}' existiert bereits (${CT_ID}) – Update-Modus"
          do_update
          return 0
        fi
      else
        die "CT ${CT_ID} existiert bereits (Hostname: '${existing_host:-unbekannt}') – andere --id wählen."
      fi
    fi
  else
    existing=$(find_ct_by_hostname || true)
    if [[ -n "$existing" ]]; then
      if (( FORCE )); then
        CT_ID="$existing"
        confirm_force_destroy "$CT_ID"
      else
        msg_info "Container '${CT_HOSTNAME}' existiert bereits (${existing}) – Update-Modus"
        CT_ID="$existing"
        do_update
        return 0
      fi
    fi
  fi

  if [[ -z "$CT_ID" ]]; then
    CT_ID=$(next_free_id)
  fi

  # Interaktive Abfragen (Defaults in Klammern).
  if (( ! NON_INTERACTIVE )); then
    local input
    ask "Container-ID" "$CT_ID" input
    while ! validate_ctid_free "$input"; do
      ask "Container-ID" "$CT_ID" input
    done
    CT_ID="$input"

    ask "CPU-Kerne" "$CORES" CORES
    ask "RAM in MB" "$RAM" RAM
    ask "Swap in MB" "$SWAP" SWAP
    ask "Disk in GB" "$DISK" DISK

    if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
      UNPRIV=1
    else
      UNPRIV=0
      msg_warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
    fi

    ask "Statische IP (CIDR, leer = DHCP)" "$STATIC_IP" STATIC_IP
    if [[ -n "$STATIC_IP" ]]; then
      ask "Gateway" "$GATEWAY" GATEWAY
    fi
    ask "Web-Port" "$PORT" PORT
    ask "Root-Passwort für den Container (leer = generieren)" "$CT_PASSWORD" CT_PASSWORD
    [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD=$(openssl rand -base64 12)
  fi

  validate_inputs
  select_storage
  select_template
  validate_ctid_free "$CT_ID" || exit 1
  create_container
  wait_for_container
  push_and_run_inner 0
  verify_installation
  summary
}

# ── Hauptablauf ─────────────────────────────────────────────────────────────
main() {
  require_root
  detect_local_checkout

  local rc=0
  case "$MODE" in
    update)
      do_update
      summary
      exit 0
      ;;
    status)
      status_script || rc=$?
      exit "$rc"
      ;;
    uninstall)
      uninstall_script
      exit 0
      ;;
  esac

  do_install
}

main "$@"
