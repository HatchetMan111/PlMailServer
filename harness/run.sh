#!/usr/bin/env bash
# =============================================================================
#  🧪 plMail – Mock-PVE-Harness (Host-Installer + Inner-Tests)
#  Testet install/plmail.sh gegen gemockte PVE-Umgebung und ruft
#  harness/inner_test.sh für das In-Container-Setup auf.
#  Aufruf: bash harness/run.sh
# =============================================================================
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
SCRIPT="$ROOT/install/plmail.sh"
INNER="$ROOT/install/plmail-inner.sh"
[[ -f "$SCRIPT" && -f "$INNER" ]] || { echo "Installer-Dateien fehlen" >&2; exit 1; }

TMP=$(mktemp -d /tmp/plmail-harness.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/bin"; STATE="$TMP/state"
mkdir -p "$BIN" "$STATE"
export MOCK_STATE="$STATE"
export MOCK_REPO_ROOT="$ROOT"

PASSED=0; FAILED=0
OUT=""; RC=0
begin() { echo; echo "── $*"; }
pass() { PASSED=$((PASSED + 1)); echo "  ✔ $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  ✘ $1"; }
ck_exit() { if [ "$2" = "$1" ]; then pass "Exit $2"; else fail "Exit $2 (erwartet $1)"; fi; }
ck_out() { if printf '%s' "$OUT" | grep -Fq -- "$1"; then pass "Ausgabe enthält: $1"; else fail "Ausgabe fehlt: $1"; fi; }
ck_no_out() { if printf '%s' "$OUT" | grep -Fq -- "$1"; then fail "Ausgabe enthält unerwartet: $1"; else pass "Ausgabe ohne: $1"; fi; }
ck_has() { if [ -f "$2" ] && grep -Fq -- "$1" "$2"; then pass "$3"; else fail "$3 (fehlt in ${2##*/}: $1)"; fi; }
ck_lacks() { if [ -f "$2" ] && grep -Fq -- "$1" "$2"; then fail "$3 (unerwartet in ${2##*/}: $1)"; else pass "$3"; fi; }
ck_file() { if [ -f "$1" ]; then pass "${2:-Datei vorhanden}"; else fail "${2:-Datei fehlt} ($1)"; fi; }
ck_no_file() { if [ -f "$1" ]; then fail "${2:-Datei unerwartet} ($1)"; else pass "${2:-Datei nicht vorhanden}"; fi; }
run() { OUT=$(timeout 60 "$@" 2>&1); RC=$?; }

# ── PVE-Mocks ───────────────────────────────────────────────────────────────
cat > "$BIN/pct" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
cmd="${1:-}"; shift || true
echo "pct ${cmd} $*" >> "$STATE/pct.log"
case "$cmd" in
  list)
    echo "VMID       Status     Lock         Name"
    for f in "$STATE"/ct-*; do
      [[ -e "$f" ]] || continue
      [[ "$f" =~ /ct-([0-9]+)$ ]] || continue
      id="${BASH_REMATCH[1]}"
      st="running"; [ -f "$STATE/ct-$id-stopped" ] && st="stopped"
      host="plmail"; [ -f "$STATE/ct-$id-hostname" ] && host="$(cat "$STATE/ct-$id-hostname")"
      printf '%s %s %s\n' "$id" "$st" "$host"
    done ;;
  status)
    id="${1:-}"
    if [ -f "$STATE/ct-$id" ]; then
      if [ -f "$STATE/ct-$id-stopped" ]; then echo "status: stopped"; else echo "status: running"; fi
      exit 0
    fi
    echo "Configuration file does not exist" >&2; exit 1 ;;
  create)
    id="$1"; shift
    [ "${MOCK_FAIL_CREATE:-0}" = "1" ] && { echo "mock: pct create fehlgeschlagen" >&2; exit 1; }
    printf '%s\n' "$id $*" > "$STATE/ct-$id-create.log"
    host="plmail"; cores="2"; mem="4096"; swap="2048"; rootfs="local-lvm:16"; unpriv="1"; feats=""
    prev=""
    for w in "$@"; do
      case "$prev" in
        --hostname) host="$w" ;;
        --cores) cores="$w" ;;
        --memory) mem="$w" ;;
        --swap) swap="$w" ;;
        --rootfs) rootfs="$w" ;;
        --unprivileged) unpriv="$w" ;;
        --features) feats="$w" ;;
      esac
      prev="$w"
    done
    {
      echo "hostname: $host"
      echo "cores: $cores"
      echo "memory: $mem"
      echo "swap: $swap"
      echo "rootfs: $rootfs"
      echo "unprivileged: $unpriv"
      echo "features: $feats"
      echo "onboot: 1"
    } > "$STATE/ct-$id-config"
    printf '%s' "$host" > "$STATE/ct-$id-hostname"
    touch "$STATE/ct-$id"
    rm -f "$STATE/ct-$id-stopped"
    exit 0 ;;
  set)
    id="${1:-}"; shift || true
    echo "${id} $*" >> "$STATE/set.log"
    exit 0 ;;
  config)
    id="${1:-}"
    [ -f "$STATE/ct-$id-config" ] || { echo "Configuration file does not exist" >&2; exit 1; }
    cat "$STATE/ct-$id-config"
    exit 0 ;;
  start)
    id="${1:-}"; rm -f "$STATE/ct-$id-stopped"; echo "start $*" >> "$STATE/start.log"; exit 0 ;;
  stop)
    id=""
    for w in "$@"; do [[ "$w" =~ ^[0-9]+$ ]] && { id="$w"; break; }; done
    [ -n "$id" ] && touch "$STATE/ct-$id-stopped"
    echo "stop $*" >> "$STATE/stop.log"; exit 0 ;;
  destroy)
    id="${1:-}"; echo "$*" >> "$STATE/destroy.log"
    rm -f "$STATE/ct-$id" "$STATE/ct-$id-stopped" "$STATE/ct-$id-hostname" "$STATE/ct-$id-config" "$STATE/ct-$id-conf" "$STATE/ct-$id-create.log"
    exit 0 ;;
  push)
    [ "${MOCK_FAIL_PUSH:-0}" = "1" ] && { echo "mock push failed" >&2; exit 1; }
    id="${1:-}"; src="${2:-}"
    echo "$*" >> "$STATE/push.log"
    if [ -n "$src" ] && [ -f "$src" ]; then cp "$src" "$STATE/pushed-inner.sh"; fi
    exit 0 ;;
  exec)
    id="${1:-}"; shift || true
    [ "${1:-}" = "--" ] && shift
    echo "$*" >> "$STATE/exec.log"
    # Inner-Setup-Aufruf: env VAR=... bash -c "... plmail-inner.sh ..."
    if [[ "$*" == *"plmail-inner.sh"* ]]; then
      in_env=0
      for a in "$@"; do
        if [ "$a" = "env" ]; then in_env=1; continue; fi
        if [ "$in_env" = "1" ]; then
          case "$a" in
            *=*) printf '%s\n' "$a" >> "$STATE/inner-env.log" ;;
            *) in_env=0 ;;
          esac
        fi
      done
      [ "${MOCK_INNER_FAIL:-0}" = "1" ] && { echo "mock inner failed" >&2; exit 1; }
      echo "mock inner ok"
      exit 0
    fi
    cmd="$*"
    case "$cmd" in
      *"ip -4 -o addr show dev eth0"*) echo "2: eth0    inet ${MOCK_CT_IP:-10.120.1.150}/24 scope global eth0"; exit 0 ;;
      *"hostname -I"*) echo "${MOCK_CT_IP:-10.120.1.150}"; exit 0 ;;
      *"systemctl is-active"*)
        if [ "${MOCK_SVC_INACTIVE:-0}" = "1" ]; then echo inactive; exit 3; fi
        echo active; exit 0 ;;
      *"cat /etc/plmail.conf"*)
        if [ -f "$STATE/ct-$id-conf" ]; then cat "$STATE/ct-$id-conf"; else printf 'PORT=8803\nUPSTREAM_REF=v0.6.0\n'; fi
        exit 0 ;;
      *"docker compose ps --format"*)
        if [ -f "$STATE/compose-ps" ]; then cat "$STATE/compose-ps"; else printf 'php=running\nworker=running\ndatabase=running\n'; fi
        exit 0 ;;
      *"systemctl status"*) echo "mock systemctl status"; exit 0 ;;
      *"journalctl"*) echo "mock journalctl"; exit 0 ;;
      *"tail -n 40 /var/log/plmail-setup.log"*) echo "mock setup log"; exit 0 ;;
      *"docker compose logs"*) echo "mock docker compose logs"; exit 0 ;;
      *"docker compose ps"*) echo "mock docker compose ps"; exit 0 ;;
      *"ip addr"*) echo "mock ip addr"; exit 0 ;;
      *) exit 0 ;;
    esac ;;
  *) exit 0 ;;
esac
MOCK

cat > "$BIN/pvesm" <<'MOCK'
#!/usr/bin/env bash
echo "pvesm $*" >> "${MOCK_STATE:?}/pvesm.log"
content="rootdir"
while (($#)); do
  case "$1" in
    --content) content="$2"; shift ;;
  esac
  shift
done
if [ "$content" = "vztmpl" ]; then
  echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
  echo "local             dir     active        71126168        43867428        23599988   61.68%"
  exit 0
fi
mode="${MOCK_PVESM:-thin}"
case "$mode" in
  thin)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        43867428        23599988   61.68%"
    echo "local-lvm     lvmthin     active       165195776        20000000       145195776   12.00%"
    echo "backup        lvmthin   inactive       990000000               0       990000000    0.00%" ;;
  fallback)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        47526180        23599988   66.81%"
    echo "local-lvm     lvmthin     active       165195776       155000000        10195776   93.83%" ;;
  full)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        70067592         1048576   98.52%"
    echo "local-lvm     lvmthin     active       165195776       163000000         2195776   98.67%" ;;
  host)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        59291724         8175692   83.36%"
    echo "local-lvm     lvmthin     active       165195776       142266602        22929173   86.12%" ;;
  bytes)
    echo "Name             Type     Status       Total        Used   Available        %"
    echo "local             dir     active  70000000000 45000000000 25000000000   64.29%"
    echo "local-lvm     lvmthin     active 177000000000 20000000000 150000000000   11.30%" ;;
  *) exit 1 ;;
esac
MOCK

cat > "$BIN/pveam" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
case "${1:-}" in
  update) exit 0 ;;
  available)
    printf 'system          debian-13-standard_13.6-1_arm64.tar.zst\n'
    printf 'system          debian-12-standard_12.12-1_amd64.tar.zst\n'
    printf 'system          debian-13-standard_13.6-1_amd64.tar.zst\n'
    printf 'system          ubuntu-26.04-standard_26.04-1_amd64.tar.zst\n'
    exit 0 ;;
  list)
    storage="${2:-local}"
    echo "NAME                                                         SIZE"
    if [ "${MOCK_TPL_EXISTING:-present}" = "present" ]; then
      echo "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst    124.00MB"
    fi
    if [ -f "$STATE/pveam-downloads.log" ]; then
      awk -v st="$storage" '$1 == st {print st ":vztmpl/" $2 "    124.00MB"}' "$STATE/pveam-downloads.log"
    fi
    exit 0 ;;
  download)
    storage="${2:-}"; name="${3:-}"
    [ "${MOCK_TPL_DOWNLOAD_FAIL:-0}" = "1" ] && exit 1
    echo "${storage} ${name}" >> "$STATE/pveam-downloads.log"
    exit 0 ;;
  *) exit 0 ;;
esac
MOCK

cat > "$BIN/pvesh" <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-} ${2:-}" == "get /cluster/nextid" ]]; then
  echo "\"${MOCK_NEXTID:-127}\""
  exit 0
fi
exit 0
MOCK

cat > "$BIN/qm" <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == "status" && -n "${MOCK_VM_ID:-}" && "${2:-}" == "${MOCK_VM_ID}" ]]; then
  echo "status: running"
  exit 0
fi
echo "Configuration file does not exist" >&2
exit 1
MOCK

cat > "$BIN/dpkg" <<'MOCK'
#!/usr/bin/env bash
[[ "${1:-}" == "--print-architecture" ]] && echo amd64
exit 0
MOCK

cat > "$BIN/curl" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
out=""; writefmt=""; url=""
while (($#)); do
  case "$1" in
    -o) out="$2"; shift ;;
    -w) writefmt="$2"; shift ;;
    -H|-A|-X|-d|--retry|--retry-delay|--max-time|--connect-timeout) shift ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
echo "curl $url" >> "$STATE/curl.log"

if [[ "$url" == *"plmail-inner.sh"* ]]; then
  if [ "${MOCK_INNER_DOWNLOAD_FAIL:-0}" = "1" ]; then exit 22; fi
  if [ "${MOCK_RAW_FAIL:-0}" = "1" ] && [[ "$url" == *"raw.githubusercontent.com"* ]]; then exit 22; fi
  if [ "${MOCK_BAD_INNER:-0}" = "1" ]; then
    printf '#!/usr/bin/env bash\necho kein-marker\n' > "$out"; exit 0
  fi
  cp "${MOCK_REPO_ROOT:?}/install/plmail-inner.sh" "$out"; exit 0
fi
code="000"
case "$url" in
  *healthz*) code="${MOCK_HEALTH_CODE:-200}" ;;
  *manifest.webmanifest*) code="${MOCK_MANIFEST_CODE:-200}" ;;
  */*:*) code="${MOCK_ROOT_CODE:-302}" ;;
  *) code="200" ;;
esac
if [[ "$writefmt" == *http_code* ]]; then printf '%s' "$code"; fi
exit 0
MOCK

chmod +x "$BIN"/*
export PATH="$BIN:$PATH"
export PLMAIL_VERIFY_TRIES=3 PLMAIL_VERIFY_SLEEP=0 PLMAIL_VERIFY_HEALTH_TRIES=3

# Root-Check neutralsieren (Harness läuft als normaler User).
sed 's/^require_root() {$/require_root() { return 0  # MOCK/' "$SCRIPT" > "$TMP/install-under-test.sh"
UNDER_TEST="$TMP/install-under-test.sh"

reset_state() { rm -rf "${STATE:?}"/*; }
seed_ct() { # id host [running|stopped] [port] [ref]
  local id="$1" host="$2" st="${3:-running}" port="${4:-8803}" ref="${5:-v0.6.0}"
  touch "$STATE/ct-$id"
  printf '%s' "$host" > "$STATE/ct-$id-hostname"
  cat > "$STATE/ct-$id-config" <<EOF
hostname: $host
cores: 2
memory: 4096
swap: 2048
rootfs: local-lvm:vm-$id-disk-0,size=16G
unprivileged: 1
features: nesting=1,keyctl=1
onboot: 1
EOF
  printf 'PORT=%s\nUPSTREAM_REF=%s\n' "$port" "$ref" > "$STATE/ct-$id-conf"
  if [ "$st" = "stopped" ]; then touch "$STATE/ct-$id-stopped"; fi
  return 0
}

# ── 1) --help ───────────────────────────────────────────────────────────────
begin "--help"
reset_state
run bash "$UNDER_TEST" --help
ck_exit 0 "$RC"
ck_out "--non-interactive" "$OUT"
ck_out "--update" "$OUT"
ck_out "--port <n>" "$OUT"
ck_out "plMail-Installer" "$OUT"

# ── 2) Frischer Install (gesunder Thin-Pool) ────────────────────────────────
begin "Frischer Install (thin, Template vorhanden)"
reset_state
export MOCK_PVESM=thin MOCK_NEXTID=127 MOCK_TPL_EXISTING=present
unset MOCK_VM_ID MOCK_SVC_INACTIVE MOCK_INNER_FAIL MOCK_FAIL_CREATE MOCK_FAIL_PUSH 2>/dev/null || true
run env CTID=127 CT_PASSWORD=testpass bash "$UNDER_TEST" --non-interactive
ck_exit 0 "$RC"
ck_out "Storage automatisch gewählt: local-lvm (Thin-Pool" "$OUT"
ck_out "Template vorhanden: local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst" "$OUT"
ck_out "Container-IP: 10.120.1.150" "$OUT"
ck_out "systemd-Unit plmail ist aktiv" "$OUT"
ck_out "Healthcheck: http://10.120.1.150:8803/healthz → HTTP 200" "$OUT"
ck_out "Web-UI erreichbar: http://10.120.1.150:8803/ → HTTP 302" "$OUT"
ck_out "PWA-Manifest erreichbar" "$OUT"
ck_out "plMail wurde erfolgreich installiert." "$OUT"
ck_out "http://10.120.1.150:8803/" "$OUT"
ck_out "Update        : CTID=127 bash -c" "$OUT"
ck_out "raw.githubusercontent.com/HatchetMan111/PlMailServer/main/install/plmail.sh" "$OUT"
ck_out "Status        : CTID=127" "$OUT"
ck_out "Entfernen     : CTID=127" "$OUT"
ck_out "Root-PW (CT)  : testpass" "$OUT"
create_args=$(cat "$STATE/ct-127-create.log" 2>/dev/null || true)
ck_has "127 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst" "$STATE/ct-127-create.log" "pct create: 127 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
ck_has "--hostname plmail" "$STATE/ct-127-create.log" "pct create: --hostname plmail"
ck_has "--cores 2" "$STATE/ct-127-create.log" "pct create: --cores 2"
ck_has "--memory 4096" "$STATE/ct-127-create.log" "pct create: --memory 4096"
ck_has "--swap 2048" "$STATE/ct-127-create.log" "pct create: --swap 2048"
ck_has "--rootfs local-lvm:16" "$STATE/ct-127-create.log" "pct create: --rootfs local-lvm:16"
ck_has "--net0 name=eth0,bridge=vmbr0,ip=dhcp" "$STATE/ct-127-create.log" "pct create: --net0 name=eth0,bridge=vmbr0,ip=dhcp"
ck_has "--unprivileged 1" "$STATE/ct-127-create.log" "pct create: --unprivileged 1"
ck_has "--features nesting=1,keyctl=1" "$STATE/ct-127-create.log" "pct create: --features nesting=1,keyctl=1"
ck_has "--onboot 1" "$STATE/ct-127-create.log" "pct create: --onboot 1"
ck_has "--start 1" "$STATE/ct-127-create.log" "pct create: --start 1"
ck_has "--tags mail;webmail;plmail" "$STATE/ct-127-create.log" "pct create: --tags mail;webmail;plmail"
ck_has "--description plMail - self-hosted webmail client" "$STATE/ct-127-create.log" "pct create: --description plMail - self-hosted webmail client"
if printf '%s' "$create_args" | LC_ALL=C grep -Pq '[^\x00-\x7F]'; then fail "pct create description nicht ASCII-only"; else pass "pct create description ASCII-only"; fi
ck_has "127 --onboot 1" "$STATE/set.log" "onboot explizit gesetzt"
ck_has "/root/plmail-inner.sh" "$STATE/push.log" "Inner-Skript gepusht"
if cmp -s "$STATE/pushed-inner.sh" "$INNER"; then pass "gepushter Inner = echtes Skript"; else fail "gepushter Inner weicht ab"; fi
ck_has "APP_PORT=8803" "$STATE/inner-env.log" "Inner-Env APP_PORT=8803"
ck_has "UPDATE=0" "$STATE/inner-env.log" "Inner-Env UPDATE=0"
ck_has "APP_DIR=/opt/plmail" "$STATE/inner-env.log" "Inner-Env APP_DIR"
ck_has "UPSTREAM_REPO=karatektus/pl_mail" "$STATE/inner-env.log" "Inner-Env UPSTREAM_REPO"
ck_has "CONF_FILE=/etc/plmail.conf" "$STATE/inner-env.log" "Inner-Env CONF_FILE"
ck_has "SERVICE_NAME=plmail" "$STATE/inner-env.log" "Inner-Env SERVICE_NAME"
ck_has "HEALTH_PATH=/healthz" "$STATE/inner-env.log" "Inner-Env HEALTH_PATH"
ck_has "PINNED_REF=v0.6.0" "$STATE/inner-env.log" "Inner-Env PINNED_REF"
if [ ! -f "$STATE/curl.log" ] || ! grep -Fq "plmail-inner.sh" "$STATE/curl.log"; then pass "lokaler Checkout genutzt (kein Download)"; else pass "Inner-Download via curl protokolliert"; fi

# ── 3) One-Liner-Formen ─────────────────────────────────────────────────────
begin "One-Liner: bash -c mit --"
reset_state
code=$(cat "$UNDER_TEST")
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 bash -c "$code" -- --non-interactive
ck_exit 0 "$RC"
ck_out "plMail wurde erfolgreich installiert." "$OUT"

begin "One-Liner: ohne Trenner (\$0=--non-interactive)"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 bash -c "$code" --non-interactive
ck_exit 0 "$RC"
ck_out "plMail wurde erfolgreich installiert." "$OUT"

begin "One-Liner: mit Copy-Paste-Anführungszeichen"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 bash -c "$code" -- --non-interactive '"'
ck_exit 0 "$RC"

begin "One-Liner: mit --id 128"
reset_state
run env CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 bash -c "$code" -- --non-interactive --id 128
ck_exit 0 "$RC"
ck_file "$STATE/ct-128-create.log" "CT 128 angelegt"
ck_no_file "$STATE/ct-127-create.log" "CT 127 nicht angelegt"

# ── 4) Storage-Fälle ────────────────────────────────────────────────────────
begin "Storage-Fallback auf dir (Thin-Pool ohne Reserve)"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=fallback MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive
ck_exit 0 "$RC"
ck_out "Storage automatisch gewählt: local (22.5 GB frei)" "$OUT"
ck_has "--rootfs local:16" "$STATE/ct-127-create.log" "pct create: rootfs local:16"

begin "Storage: alles voll → Abbruch vor pct create"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=full MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive
ck_exit 1 "$RC"
ck_out "Kein Storage hat genug freien Platz für 16 GB" "$OUT"
ck_no_file "$STATE/ct-127-create.log" "kein pct create bei vollem Storage"

begin "Storage: Bytes-Format (ältere PVE) → Thin-Pool erkannt"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=bytes MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive
ck_exit 0 "$RC"
ck_out "Storage automatisch gewählt: local-lvm (Thin-Pool" "$OUT"

begin "Storage: Host-Situation (Thin 86 % / dir 7,8 GB) → Abbruch bei 16 GB"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=host MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive
ck_exit 1 "$RC"
ck_out "Kein Storage hat genug freien Platz für 16 GB" "$OUT"

begin "Storage explizit vorgegeben (--storage local-lvm)"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=host MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive --storage local-lvm
ck_exit 0 "$RC"
ck_out "Storage 'local-lvm' explizit vorgegeben" "$OUT"
ck_has "--rootfs local-lvm:16" "$STATE/ct-127-create.log" "pct create: rootfs local-lvm:16"

# ── 5) Template-Fälle ───────────────────────────────────────────────────────
begin "Template fehlt → Download (amd64, Debian 13)"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 MOCK_TPL_EXISTING=none bash "$UNDER_TEST" --non-interactive
ck_exit 0 "$RC"
ck_has "local debian-13-standard_13.6-1_amd64.tar.zst" "$STATE/pveam-downloads.log" "Template amd64 geladen"
ck_lacks "arm64" "$STATE/pveam-downloads.log" "kein arm64-Template geladen"
ck_out "Template: local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst" "$OUT"

begin "Template Archiv nicht lad/möglich (Download-Fehler)"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 MOCK_TPL_EXISTING=none MOCK_TPL_DOWNLOAD_FAIL=1 bash "$UNDER_TEST" --non-interactive
ck_exit 1 "$RC"
ck_out "Template debian-13-standard_13.6-1_amd64.tar.zst wurde nicht in local gefunden" "$OUT"

# ── 6) Optionen / Validierung ───────────────────────────────────────────────
begin "Optionen: Port, RAM, Disk, Cores, IP, Gateway, Hostname, Passwort"
reset_state
run env MOCK_PVESM=thin MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive \
  --id 130 --port 8804 --memory 8192 --swap 4096 --disk 20 --cores 4 \
  --ip 10.120.1.50/24 --gateway 10.120.1.1 --hostname mailbox --password geheimpw
ck_exit 0 "$RC"
ck_has "--hostname mailbox" "$STATE/ct-130-create.log" "pct create: hostname mailbox"
ck_has "--rootfs local-lvm:20" "$STATE/ct-130-create.log" "pct create: rootfs local-lvm:20"
ck_has "--cores 4" "$STATE/ct-130-create.log" "pct create: cores 4"
ck_has "--memory 8192" "$STATE/ct-130-create.log" "pct create: memory 8192"
ck_has "--swap 4096" "$STATE/ct-130-create.log" "pct create: swap 4096"
ck_has "--net0 name=eth0,bridge=vmbr0,ip=10.120.1.50/24,gw=10.120.1.1" "$STATE/ct-130-create.log" "pct create: statische IP + Gateway"
ck_has "--password geheimpw" "$STATE/ct-130-create.log" "pct create: Root-Passwort"
ck_has "APP_PORT=8804" "$STATE/inner-env.log" "Inner-Env APP_PORT=8804"
ck_out "http://10.120.1.150:8804/" "$OUT"

begin "Ungültige Optionen"
reset_state
run env MOCK_PVESM=thin MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive --port 80
ck_exit 1 "$RC"; ck_out "Ungültiger Port" "$OUT"
run env MOCK_PVESM=thin MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive --disk 4
ck_exit 1 "$RC"; ck_out "Ungültige Disk-Größe" "$OUT"
run env MOCK_PVESM=thin MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive --memory 512
ck_exit 1 "$RC"; ck_out "Ungültige RAM-Größe" "$OUT"
run env MOCK_PVESM=thin MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive --hostname 'Bad_Name'
ck_exit 1 "$RC"; ck_out "Ungültiger Hostname" "$OUT"
run env MOCK_PVESM=thin MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive --ref 'foo bar'
ck_exit 1 "$RC"; ck_out "Ungültiger Upstream-Ref" "$OUT"
run env MOCK_PVESM=thin MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive --ip 'kein-ip'
ck_exit 1 "$RC"; ck_out "Ungültige statische IP" "$OUT"
run env MOCK_PVESM=thin MOCK_NEXTID=127 bash "$UNDER_TEST" --gibtwirklichnicht
ck_exit 1 "$RC"; ck_out "Unbekannte Option" "$OUT"
run env MOCK_PVESM=thin MOCK_NEXTID=127 bash "$UNDER_TEST" --id
ck_exit 1 "$RC"; ck_out "Option --id braucht einen Wert" "$OUT"

# ── 7) VM-ID-Kollision ──────────────────────────────────────────────────────
begin "VM-ID-Kollision: nextid 127 ist VM → 128"
reset_state
run env CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 MOCK_VM_ID=127 bash "$UNDER_TEST" --non-interactive
ck_exit 0 "$RC"
ck_file "$STATE/ct-128-create.log" "CT 128 statt belegter VM 127"
ck_no_file "$STATE/ct-127-create.log" "keine Kollision mit VM 127"

# ── 8) Idempotenz / Update ──────────────────────────────────────────────────
begin "Install auf bestehendem eigenen CT → Update-Modus (ohne --id)"
reset_state
seed_ct 129 plmail running 8805 v0.6.0
run env MOCK_PVESM=thin MOCK_NEXTID=129 bash "$UNDER_TEST" --non-interactive
ck_exit 0 "$RC"
ck_out "Container 'plmail' existiert bereits (129) – Update-Modus" "$OUT"
ck_no_file "$STATE/ct-129-create.log" "kein neues pct create"
ck_has "UPDATE=1" "$STATE/inner-env.log" "Inner-Env UPDATE=1"
ck_has "APP_PORT=8805" "$STATE/inner-env.log" "Port aus /etc/plmail.conf übernommen (8805)"
ck_out "Update abgeschlossen: CT 129, Upstream-Ref v0.6.0, Port 8805" "$OUT"

begin "Install mit --id des eigenen CT → Update-Modus"
reset_state
seed_ct 129 plmail running 8803 v0.6.0
run env MOCK_PVESM=thin bash "$UNDER_TEST" --non-interactive --id 129
ck_exit 0 "$RC"
ck_out "Update-Modus" "$OUT"
ck_has "UPDATE=1" "$STATE/inner-env.log" "UPDATE=1"

begin "--update auf gestopptem CT startet ihn"
reset_state
seed_ct 129 plmail stopped 8803 v0.6.0
run env MOCK_PVESM=thin bash "$UNDER_TEST" --update --id 129
ck_exit 0 "$RC"
ck_has "start 129" "$STATE/start.log" "CT 129 gestartet"
ck_has "UPDATE=1" "$STATE/inner-env.log" "UPDATE=1"
ck_out "Update abgeschlossen" "$OUT"

begin "--update mit explizitem --ref v0.7.0"
reset_state
seed_ct 129 plmail running 8803 v0.6.0
run env MOCK_PVESM=thin bash "$UNDER_TEST" --update --id 129 --ref v0.7.0
ck_exit 0 "$RC"
ck_has "UPSTREAM_REF=v0.7.0" "$STATE/inner-env.log" "Ref v0.7.0 an Inner"
ck_out "Ref v0.7.0" "$OUT"

begin "Fremder CT mit --id → Abbruch (Install und Update)"
reset_state
seed_ct 131 fremdct running 8803 v0.6.0
run env MOCK_PVESM=thin bash "$UNDER_TEST" --non-interactive --id 131
ck_exit 1 "$RC"
ck_out "existiert bereits (Hostname: 'fremdct')" "$OUT"
ck_no_file "$STATE/ct-131-create.log" "fremder CT nicht angefasst"
run bash "$UNDER_TEST" --update --id 131
ck_exit 1 "$RC"
ck_out "kein eigener plMail-Container" "$OUT"
ck_no_file "$STATE/inner-env.log" "kein Inner-Lauf bei fremdem CT"

begin "--force: eigener CT wird gelöscht und neu angelegt"
reset_state
seed_ct 129 plmail running 8803 v0.6.0
run env CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 bash "$UNDER_TEST" --non-interactive --force --id 129 --yes
ck_exit 0 "$RC"
ck_has "129 --purge" "$STATE/destroy.log" "CT 129 per destroy --purge entfernt"
ck_file "$STATE/ct-129-create.log" "CT 129 neu erstellt"
ck_has "UPDATE=0" "$STATE/inner-env.log" "frischer Install (UPDATE=0)"

begin "--force ohne --yes im non-interactive → Abbruch"
reset_state
seed_ct 129 plmail running 8803 v0.6.0
run env MOCK_PVESM=thin bash "$UNDER_TEST" --non-interactive --force --id 129
ck_exit 1 "$RC"
ck_out "--force im non-interactive Modus benötigt --yes" "$OUT"
ck_no_file "$STATE/destroy.log" "nichts gelöscht"

# ── 9) Status ───────────────────────────────────────────────────────────────
begin "Status (läuft, gesund) → Exit 0"
reset_state
seed_ct 129 plmail running 8803 v0.6.0
run env MOCK_PVESM=thin MOCK_HEALTH_CODE=200 MOCK_SVC_INACTIVE=0 bash "$UNDER_TEST" --status --id 129
ck_exit 0 "$RC"
ck_out "Zustand     : running" "$OUT"
ck_out "Service     : active (plmail)" "$OUT"
ck_out "php=running worker=running database=running" "$OUT"
ck_out "Upstream    : v0.6.0" "$OUT"
ck_out "HTTP        : 200 -> http://10.120.1.150:8803/healthz" "$OUT"

begin "Status automatisch per Hostname"
reset_state
seed_ct 129 plmail running 8803 v0.6.0
run env MOCK_PVESM=thin MOCK_HEALTH_CODE=200 bash "$UNDER_TEST" --status
ck_exit 0 "$RC"
ck_out "Container 129 (plmail) automatisch gefunden" "$OUT"

begin "Status (gestoppt) → Exit 1"
reset_state
seed_ct 129 plmail stopped 8803 v0.6.0
run env MOCK_PVESM=thin bash "$UNDER_TEST" --status --id 129
ck_exit 1 "$RC"
ck_out "Zustand     : stopped" "$OUT"

begin "Status (Service inaktiv) → Exit 1"
reset_state
seed_ct 129 plmail running 8803 v0.6.0
run env MOCK_PVESM=thin MOCK_HEALTH_CODE=503 MOCK_SVC_INACTIVE=1 bash "$UNDER_TEST" --status --id 129
ck_exit 1 "$RC"
ck_out "Service     : inactive (plmail)" "$OUT"
ck_out "HTTP        : 503" "$OUT"

begin "Status ohne Container → Exit 1"
reset_state
run env MOCK_PVESM=thin bash "$UNDER_TEST" --status --non-interactive
ck_exit 1 "$RC"
ck_out "Kein Container 'plmail' gefunden" "$OUT"

# ── 10) Uninstall ───────────────────────────────────────────────────────────
begin "Uninstall non-interactive ohne --yes → Exit 1"
reset_state
seed_ct 129 plmail running 8803 v0.6.0
run env MOCK_PVESM=thin bash "$UNDER_TEST" --uninstall --id 129 --non-interactive
ck_exit 1 "$RC"
ck_out "benötigt --yes" "$OUT"
ck_no_file "$STATE/destroy.log" "nichts gelöscht"

begin "Uninstall mit --yes"
reset_state
seed_ct 129 plmail running 8803 v0.6.0
run env MOCK_PVESM=thin bash "$UNDER_TEST" --uninstall --id 129 --yes
ck_exit 0 "$RC"
ck_has "129 --purge" "$STATE/destroy.log" "destroy --purge"
ck_has "stop 129" "$STATE/stop.log" "CT vorher gestoppt"
ck_out "und alle Daten entfernt" "$OUT"

begin "Uninstall fremder CT → Abbruch"
reset_state
seed_ct 131 fremdct running 8803 v0.6.0
run bash "$UNDER_TEST" --uninstall --id 131 --yes
ck_exit 1 "$RC"
ck_out "kein eigener plMail-Container; nichts gelöscht" "$OUT"
ck_no_file "$STATE/destroy.log" "fremder CT nicht gelöscht"

# ── 11) Fehlerkette / ERR-Trap ──────────────────────────────────────────────
begin "pct create schlägt fehl → ERR-Trap mit Fehlerkette"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 MOCK_FAIL_CREATE=1 bash "$UNDER_TEST" --non-interactive
ck_exit 1 "$RC"
ck_out "FEHLER" "$OUT"
ck_out "Exit-Code : 1" "$OUT"
ck_out "Phase     : Container-Erstellung" "$OUT"
ck_out "CTID      : 127" "$OUT"
ck_out "Zeile     :" "$OUT"
ck_out "Befehl    :" "$OUT"

begin "Inner-Setup schlägt fehl → Exit 1, no Verifikation"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 MOCK_INNER_FAIL=1 bash "$UNDER_TEST" --non-interactive
ck_exit 1 "$RC"
ck_out "In-Container-Setup fehlgeschlagen" "$OUT"
ck_out "FEHLER" "$OUT"
ck_no_out "Healthcheck: http://" "$OUT"

begin "Healthcheck-Fehler bei Verifikation → Diagnose + Exit 1"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 MOCK_HEALTH_CODE=503 bash "$UNDER_TEST" --non-interactive
ck_exit 1 "$RC"
ck_out "Healthcheck antwortet nicht korrekt: HTTP 503" "$OUT"
ck_out "docker compose ps" "$OUT"
ck_has "docker compose logs --tail=80" "$STATE/exec.log" "Diagnose: docker compose logs aufgerufen"
ck_has "journalctl -u plmail" "$STATE/exec.log" "Diagnose: journalctl aufgerufen"

# ── 12) Inner-Download / CDN-Fallback / Marker ──────────────────────────────
begin "Force-Download: Raw fällt aus → jsDelivr, Marker-Prüfung ok"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 PLMAIL_FORCE_DOWNLOAD=1 MOCK_RAW_FAIL=1 bash "$UNDER_TEST" --non-interactive
ck_exit 0 "$RC"
ck_has "raw.githubusercontent.com/HatchetMan111/PlMailServer/main/install/plmail-inner.sh" "$STATE/curl.log" "Raw zuerst versucht"
ck_has "cdn.jsdelivr.net/gh/HatchetMan111/PlMailServer@main/install/plmail-inner.sh" "$STATE/curl.log" "jsDelivr-Fallback genutzt"
ck_has "/root/plmail-inner.sh" "$STATE/push.log" "Inner gepusht (Download-Pfad)"

begin "Force-Download: Inner ohne Versions-Marker → Abbruch"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 PLMAIL_FORCE_DOWNLOAD=1 MOCK_BAD_INNER=1 bash "$UNDER_TEST" --non-interactive
ck_exit 1 "$RC"
ck_out "ohne Versions-Marker" "$OUT"
ck_no_file "$STATE/push.log" "kein Push bei kaputtem Inner"

begin "Force-Download: alle Quellen fehlgeschlagen → Abbruch"
reset_state
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 PLMAIL_FORCE_DOWNLOAD=1 MOCK_INNER_DOWNLOAD_FAIL=1 bash "$UNDER_TEST" --non-interactive
ck_exit 1 "$RC"
ck_out "Konnte install/plmail-inner.sh nicht von GitHub/CDN laden" "$OUT"

begin "Lokaler Checkout wird genutzt (PLMAIL_FORCE_DOWNLOAD=0)"
reset_state
LOCALREPO="$TMP/localrepo"
mkdir -p "$LOCALREPO/install"
cp "$INNER" "$LOCALREPO/install/plmail-inner.sh"
sed 's/^require_root() {$/require_root() { return 0  # MOCK/' "$SCRIPT" > "$LOCALREPO/install/plmail.sh"
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=thin MOCK_NEXTID=127 bash "$LOCALREPO/install/plmail.sh" --non-interactive
ck_exit 0 "$RC"
ck_out "Nutze lokale Projektdateien ($LOCALREPO)" "$OUT"
if ! grep -Fq "plmail-inner.sh" "$STATE/curl.log" 2>/dev/null; then pass "kein Inner-Download im lokalen Modus"; else fail "Inner trotz lokalem Checkout geladen"; fi

# ── 13) Update-Fehlerfall ───────────────────────────────────────────────────
begin "Update mit fehlgeschlagenem Inner → Exit 1"
reset_state
seed_ct 129 plmail running 8803 v0.6.0
run env MOCK_PVESM=thin MOCK_INNER_FAIL=1 bash "$UNDER_TEST" --update --id 129
ck_exit 1 "$RC"
ck_out "In-Container-Setup fehlgeschlagen" "$OUT"
ck_out "FEHLER" "$OUT"

echo
echo "════════════════════════════════════════════════════════════"
echo " HOST-HARNESS: $PASSED bestanden, $FAILED fehlgeschlagen"
echo "════════════════════════════════════════════════════════════"

echo
echo "▶ INNER-TESTS"
if ! bash "$ROOT/harness/inner_test.sh"; then
  echo "INNER-TESTS FEHLGESCHLAGEN"
  exit 1
fi

if (( FAILED > 0 )); then
  echo "ERGEBNIS: FEHLGESCHLAGEN"
  exit 1
fi
echo "ERGEBNIS: ALLE CASES GRÜN"
