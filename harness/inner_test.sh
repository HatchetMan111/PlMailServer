#!/usr/bin/env bash
# =============================================================================
#  plMail – Inner-Script-Tests (ohne Docker/LXC, gemockte Umgebung)
#  Testet install/plmail-inner.sh: Docker-Install, Compose-/Env-/Unit-Dateien,
#  Ref-Auflösung, Fallbacks, Secrets-Hash beim Update, Fehlerfälle.
#  Aufruf: bash harness/inner_test.sh
# =============================================================================
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
INNER="$ROOT/install/plmail-inner.sh"
FIXTURE_COMPOSE="$ROOT/harness/fixtures/compose.yaml"
[[ -f "$INNER" && -f "$FIXTURE_COMPOSE" ]] || { echo "Inner-Script/Fixture fehlt" >&2; exit 1; }

TMP=$(mktemp -d /tmp/plmail-inner-harness.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
IBIN="$TMP/bin"
export MOCK_STATE="$TMP/state"
export MOCK_FIXTURE_COMPOSE="$FIXTURE_COMPOSE"
mkdir -p "$IBIN" "$MOCK_STATE"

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
ck_mode() { local m; m=$(stat -c '%a' "$1" 2>/dev/null || true); if [ "$m" = "$2" ]; then pass "Rechte $1 = $2"; else fail "Rechte $1 = ${m:-?} (erwartet $2)"; fi; }
run_inner() { OUT=$(timeout 30 "$@" 2>&1); RC=$?; }

# ── Mocks ───────────────────────────────────────────────────────────────────
cat > "$IBIN/apt-get" <<'MOCK'
#!/usr/bin/env bash
echo "apt-get $*" >> "${MOCK_STATE:?}/apt.log"
if [[ " $* " == *" docker-ce "* ]]; then touch "$MOCK_STATE/docker-installed"; fi
exit 0
MOCK

cat > "$IBIN/dpkg" <<'MOCK'
#!/usr/bin/env bash
[[ "${1:-}" == "--print-architecture" ]] && echo amd64
exit 0
MOCK

cat > "$IBIN/systemctl" <<'MOCK'
#!/usr/bin/env bash
echo "systemctl $*" >> "${MOCK_STATE:?}/systemctl.log"
[[ "${1:-}" == "is-active" ]] && { echo active; exit 0; }
exit 0
MOCK

cat > "$IBIN/timedatectl" <<'MOCK'
#!/usr/bin/env bash
echo "timedatectl $*" >> "${MOCK_STATE:?}/timedatectl.log"
exit 0
MOCK

cat > "$IBIN/sleep" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

cat > "$IBIN/docker" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
echo "docker $*" >> "$STATE/docker.log"
if [[ "${1:-}" == "--version" ]]; then echo "Docker version 29.0.0-mock, build mock"; exit 0; fi
if [[ "${1:-}" == "info" ]]; then [[ -f "$STATE/docker-installed" ]] && exit 0 || exit 1; fi
if [[ "${1:-}" == "compose" ]]; then
  shift
  case "${1:-}" in
    version) [[ -f "$STATE/docker-installed" ]] && { echo "Docker Compose version v2.40.0-mock"; exit 0; } || exit 1 ;;
    pull)
      [[ "${MOCK_PULL_FAIL:-0}" == "1" ]] && { echo "mock pull error" >&2; exit 1; }
      echo "Pulled mock images"; exit 0 ;;
    up)
      echo "compose up ok"; exit 0 ;;
    stop) exit 0 ;;
    ps)
      printf 'php=running\nworker=running\ndatabase=running\n'; exit 0 ;;
    logs)
      echo "mock compose logs"; exit 0 ;;
    exec)
      # hash_secrets: docker compose exec -T php sh -c 'cat /app/var/secrets/generated.env'
      n=0
      [[ -f "$STATE/exec-count" ]] && n=$(cat "$STATE/exec-count")
      n=$((n + 1)); printf '%s' "$n" > "$STATE/exec-count"
      if [[ "${MOCK_SECRETS_EMPTY:-0}" == "1" ]]; then exit 0; fi
      if [[ "${MOCK_SECRETS_CHANGE:-0}" == "1" && "$n" -ge 2 ]]; then
        printf 'APP_SECRET=changed-after-update\n'
      else
        printf 'APP_SECRET=stable-secret\nAPP_ENCRYPTION_KEY=stable-key\n'
      fi
      exit 0 ;;
    *) exit 0 ;;
  esac
fi
exit 0
MOCK

cat > "$IBIN/curl" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
out=""; writefmt=""; url=""
while (($#)); do
  case "$1" in
    -o) out="$2"; shift ;;
    -w) writefmt="$2"; shift ;;
    -H|-A|-X|-d|--retry|--retry-delay|--max-time|--connect-timeout) shift ;;
    -*)
      if [[ "$1" == *I* && "$1" == -* && "$1" != "--"* ]]; then :; fi
      ;;
    *) url="$1" ;;
  esac
  shift
done
echo "curl $url" >> "$STATE/curl.log"

if [[ "$url" == *"releases/latest"* ]]; then
  if [[ "${MOCK_RELEASE_TAG:-v0.6.0}" == "broken" ]]; then
    printf '%s' "https://github.com/karatektus/pl_mail/releases"
  else
    printf '%s' "https://github.com/karatektus/pl_mail/releases/tag/${MOCK_RELEASE_TAG:-v0.6.0}"
  fi
  exit 0
fi
if [[ "$url" == *"compose.yaml"* ]]; then
  if [[ "${MOCK_RAW_FAIL:-0}" == "1" && "$url" == *"raw.githubusercontent.com"* ]]; then exit 22; fi
  if [[ "${MOCK_COMPOSE_BAD:-0}" == "1" ]]; then
    printf 'nonsense: true\n' > "$out"; exit 0
  fi
  cp "${MOCK_FIXTURE_COMPOSE:?}" "$out"; exit 0
fi
if [[ "$url" == *"download.docker.com"* ]]; then
  printf 'MOCK-DOCKER-GPG-KEY\n' > "$out"; exit 0
fi
if [[ "$url" == *"/healthz"* ]]; then
  code="${MOCK_HEALTH_CODE:-200}"
  [[ -n "$out" ]] && printf '{"status":"ok"}\n' > "$out"
  [[ "$writefmt" == *http_code* ]] && printf '%s' "$code"
  exit 0
fi
exit 0
MOCK

chmod +x "$IBIN"/*
export PATH="$IBIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# Wrapper: Default-Env für einen Inner-Lauf (ausführbares Script, kein Shell-Function).
cat > "$IBIN/base_env" <<MOCK
#!/usr/bin/env bash
exec env -u MOCK_RELEASE_TAG -u MOCK_RAW_FAIL -u MOCK_COMPOSE_BAD -u MOCK_HEALTH_CODE \\
  -u MOCK_PULL_FAIL -u MOCK_SECRETS_CHANGE -u MOCK_SECRETS_EMPTY \\
  APP_DIR="$TMP/app" APP_PORT=8803 UPSTREAM_REPO=karatektus/pl_mail PINNED_REF=v0.6.0 \\
  CONF_FILE="$TMP/etc/plmail.conf" SERVICE_NAME=plmail SYSTEMD_DIR="$TMP/systemd" \\
  KEYRING_DIR="$TMP/keyrings" SOURCES_DIR="$TMP/sources" TZ_NAME=Europe/Berlin \\
  HEALTH_TRIES=2 HEALTH_SLEEP=0 "\$@"
MOCK
chmod +x "$IBIN/base_env"

# PATH im Inner-Script auf die Mock-Bin umbiegen (nur Testkopie).
sed "s|^export PATH=.*|export PATH=\"${IBIN}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\"|" \
  "$INNER" > "$TMP/inner-under-test.sh"
UNDER_TEST="$TMP/inner-under-test.sh"

reset_state() {
  rm -rf "${MOCK_STATE:?}"/* "${TMP:?}/app" "${TMP:?}/etc" "${TMP:?}/systemd" "${TMP:?}/keyrings" "${TMP:?}/sources"
  mkdir -p "$MOCK_STATE"
}

# ── 1) Frischer Install (Docker wird installiert) ──────────────────────────
begin "Frischer Install (Docker fehlt, Release v0.6.0)"
reset_state
run_inner base_env bash "$UNDER_TEST"
ck_exit 0 "$RC"
ck_out "Docker CE installiert" "$OUT"
ck_out "Docker CE + Compose-Plugin" "$OUT"
ck_out "Upstream: karatektus/pl_mail @ v0.6.0" "$OUT"
ck_out "Healthcheck: /healthz → HTTP 200 (Port 8803)" "$OUT"
ck_out "Fertig: plMail v0.6.0 auf Port 8803" "$OUT"
ck_has "install -y -qq --no-install-recommends docker-ce docker-ce-cli containerd.io docker-compose-plugin" "$MOCK_STATE/apt.log" "apt installiert Docker CE + Compose-Plugin"
ck_has "install -y -qq --no-install-recommends curl ca-certificates gnupg" "$MOCK_STATE/apt.log" "apt installiert Basiswerkzeuge"
ck_file "$TMP/keyrings/docker.asc" "Docker-GPG-Key geschrieben"
codename=$(awk -F= '/^VERSION_CODENAME=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null || true)
[[ -n "$codename" ]] || codename=trixie
ck_has "arch=amd64 signed-by=$TMP/keyrings/docker.asc] https://download.docker.com/linux/debian ${codename} stable" "$TMP/sources/docker.list" "Docker-Repo korrekt (arch, keyring, codename)"
ck_file "$TMP/app/compose.yaml" "compose.yaml geladen"
if diff -q "$FIXTURE_COMPOSE" "$TMP/app/compose.yaml" >/dev/null 2>&1; then pass "compose.yaml = Upstream-Fixture"; else fail "compose.yaml weicht ab"; fi
ck_has "COMPOSE_PROJECT_NAME=plmail" "$TMP/app/.env" ".env: COMPOSE_PROJECT_NAME=plmail"
ck_has "SERVER_NAME=:80" "$TMP/app/.env" ".env: SERVER_NAME=:80 (LAN-HTTP)"
ck_has "HTTP_PORT=8803" "$TMP/app/.env" ".env: HTTP_PORT=8803"
ck_has "POSTGRES_VERSION=18" "$TMP/app/.env" ".env: POSTGRES_VERSION=18"
ck_lacks "APP_ENCRYPTION_KEY=" "$TMP/app/.env" ".env: keine Secrets"
ck_mode "$TMP/app/.env" 600
ck_has "ports: !override" "$TMP/app/compose.override.yaml" "Override: ports !override"
ck_has "target: 80" "$TMP/app/compose.override.yaml" "Override: Ziel-Port 80"
ck_has 'published: ${HTTP_PORT:-8803}' "$TMP/app/compose.override.yaml" "Override: veröffentlichter Port"
ck_has "PORT=8803" "$TMP/etc/plmail.conf" "conf: PORT=8803"
ck_has "UPSTREAM_REF=v0.6.0" "$TMP/etc/plmail.conf" "conf: UPSTREAM_REF=v0.6.0"
ck_has "Requires=docker.service" "$TMP/systemd/plmail.service" "Unit: Requires=docker.service"
ck_has "After=docker.service network-online.target" "$TMP/systemd/plmail.service" "Unit: After"
ck_has "Type=oneshot" "$TMP/systemd/plmail.service" "Unit: Type=oneshot"
ck_has "WorkingDirectory=$TMP/app" "$TMP/systemd/plmail.service" "Unit: WorkingDirectory"
ck_has "ExecStart=/usr/bin/docker compose up -d --remove-orphans --wait" "$TMP/systemd/plmail.service" "Unit: ExecStart"
ck_has "ExecStop=/usr/bin/docker compose stop" "$TMP/systemd/plmail.service" "Unit: ExecStop"
ck_has "TimeoutStartSec=900" "$TMP/systemd/plmail.service" "Unit: TimeoutStartSec"
ck_has "WantedBy=multi-user.target" "$TMP/systemd/plmail.service" "Unit: WantedBy"
ck_has "compose pull" "$MOCK_STATE/docker.log" "docker compose pull aufgerufen"
ck_has "daemon-reload" "$MOCK_STATE/systemctl.log" "systemctl daemon-reload"
ck_has "enable plmail" "$MOCK_STATE/systemctl.log" "systemctl enable plmail"
ck_has "restart plmail" "$MOCK_STATE/systemctl.log" "systemctl restart plmail"
ck_has "docker compose pull" "$MOCK_STATE/docker.log" "docker compose pull (Log)"
ck_has "set-timezone Europe/Berlin" "$MOCK_STATE/timedatectl.log" "Zeitzone gesetzt"

# ── 2) Zweiter Lauf: Docker vorhanden, idempotent ───────────────────────────
begin "Zweiter Lauf (Docker vorhanden, UPDATE=0)"
: > "$MOCK_STATE/apt.log"
run_inner base_env bash "$UNDER_TEST"
ck_exit 0 "$RC"
ck_out "Docker bereits vorhanden" "$OUT"
if [ ! -s "$MOCK_STATE/apt.log" ]; then pass "kein apt-Aufruf beim zweiten Lauf"; else fail "apt trotz vorhandenem Docker aufgerufen"; fi
ck_file "$TMP/app/compose.yaml" "compose.yaml weiterhin vorhanden"
ck_has "PORT=8803" "$TMP/etc/plmail.conf" "conf unverändert"

begin "Port-Wechsel bei Neuinstallation (8804)"
run_inner base_env APP_PORT=8804 bash "$UNDER_TEST"
ck_exit 0 "$RC"
ck_has "HTTP_PORT=8804" "$TMP/app/.env" ".env: HTTP_PORT=8804"
ck_has "PORT=8804" "$TMP/etc/plmail.conf" "conf: PORT=8804"

# ── 3) Update: Secrets bleiben gleich, neues Release-Tag ───────────────────
begin "Update (v0.7.0, Secrets unverändert)"
reset_state
mkdir -p "$TMP/app" "$TMP/etc"
cp "$FIXTURE_COMPOSE" "$TMP/app/compose.yaml"
printf 'PORT=8803\nUPSTREAM_REF=v0.6.0\n' > "$TMP/etc/plmail.conf"
touch "$MOCK_STATE/docker-installed"
run_inner base_env UPDATE=1 MOCK_RELEASE_TAG=v0.7.0 bash "$UNDER_TEST"
ck_exit 0 "$RC"
ck_out "Secrets unverändert" "$OUT"
ck_has "UPSTREAM_REF=v0.7.0" "$TMP/etc/plmail.conf" "conf: neues Tag v0.7.0"
ck_has "raw.githubusercontent.com/karatektus/pl_mail/v0.7.0/compose.yaml" "$MOCK_STATE/curl.log" "compose.yaml vom Tag v0.7.0 geladen"
ck_has "compose up -d --wait" "$MOCK_STATE/docker.log" "Update: alter Stack vor Hash gesichert"
if [ "$(cat "$MOCK_STATE/exec-count" 2>/dev/null)" = "2" ]; then pass "Secrets-Hash 2× gelesen"; else fail "Secrets-Hash nicht 2× gelesen"; fi

# ── 4) Update mit geändertem Secrets-Hash → Warnung ────────────────────────
begin "Update mit geändertem Secrets-Hash"
reset_state
mkdir -p "$TMP/app" "$TMP/etc"
cp "$FIXTURE_COMPOSE" "$TMP/app/compose.yaml"
printf 'PORT=8803\nUPSTREAM_REF=v0.6.0\n' > "$TMP/etc/plmail.conf"
touch "$MOCK_STATE/docker-installed"
run_inner base_env UPDATE=1 MOCK_SECRETS_CHANGE=1 bash "$UNDER_TEST"
ck_exit 0 "$RC"
ck_out "Secrets-Hash geändert" "$OUT"

# ── 5) Update ohne lesbare Secrets (Stack war gestoppt) → kein Vergleich ───
begin "Update mit leerem Secrets-Hash"
reset_state
mkdir -p "$TMP/app" "$TMP/etc"
cp "$FIXTURE_COMPOSE" "$TMP/app/compose.yaml"
touch "$MOCK_STATE/docker-installed"
run_inner base_env UPDATE=1 MOCK_SECRETS_EMPTY=1 bash "$UNDER_TEST"
ck_exit 0 "$RC"
ck_no_out "Secrets-Hash geändert" "$OUT"

# ── 6) Ref-Auflösung: Fallbacks und explizit ───────────────────────────────
begin "Release-Tag nicht auflösbar → PINNED_REF"
reset_state
touch "$MOCK_STATE/docker-installed"
run_inner base_env MOCK_RELEASE_TAG=broken bash "$UNDER_TEST"
ck_exit 0 "$RC"
ck_out "Upstream: karatektus/pl_mail @ v0.6.0" "$OUT"
ck_has "UPSTREAM_REF=v0.6.0" "$TMP/etc/plmail.conf" "Fallback v0.6.0"

begin "Expliziter Ref v0.5.1 (keine Release-Abfrage)"
reset_state
touch "$MOCK_STATE/docker-installed"
run_inner base_env UPSTREAM_REF=v0.5.1 bash "$UNDER_TEST"
ck_exit 0 "$RC"
ck_out "Upstream: karatektus/pl_mail @ v0.5.1" "$OUT"
ck_has "UPSTREAM_REF=v0.5.1" "$TMP/etc/plmail.conf" "conf: v0.5.1"
if grep -Fq "releases/latest" "$MOCK_STATE/curl.log" 2>/dev/null; then fail "Release-Abfrage trotz explizitem Ref"; else pass "keine Release-Abfrage bei explizitem Ref"; fi

# ── 7) compose.yaml: jsDelivr-Fallback und Fehlerfall ──────────────────────
begin "compose.yaml: GitHub Raw fällt aus → jsDelivr"
reset_state
touch "$MOCK_STATE/docker-installed"
run_inner base_env MOCK_RAW_FAIL=1 bash "$UNDER_TEST"
ck_exit 0 "$RC"
ck_has "raw.githubusercontent.com/karatektus/pl_mail/v0.6.0/compose.yaml" "$MOCK_STATE/curl.log" "Raw zuerst versucht"
ck_has "cdn.jsdelivr.net/gh/karatektus/pl_mail@v0.6.0/compose.yaml" "$MOCK_STATE/curl.log" "jsDelivr-Fallback genutzt"
ck_file "$TMP/app/compose.yaml" "compose.yaml trotz Raw-Ausfall geladen"

begin "compose.yaml: ungültiger Inhalt → Abbruch"
reset_state
touch "$MOCK_STATE/docker-installed"
run_inner base_env MOCK_RAW_FAIL=1 MOCK_COMPOSE_BAD=1 bash "$UNDER_TEST"
ck_exit 1 "$RC"
ck_out "konnte nicht geladen werden" "$OUT"
ck_out "[FAIL] compose.yaml für karatektus/pl_mail@v0.6.0" "$OUT"

# ── 8) Fehlerfälle: Health, Pull, Inputs ───────────────────────────────────
begin "Healthcheck schlägt fehl (503) → Abbruch mit Diagnose"
reset_state
touch "$MOCK_STATE/docker-installed"
run_inner base_env MOCK_HEALTH_CODE=503 bash "$UNDER_TEST"
ck_exit 1 "$RC"
ck_out "plMail antwortet nicht" "$OUT"
ck_has "compose logs" "$MOCK_STATE/docker.log" "Diagnose: compose logs aufgerufen"

begin "docker compose pull schlägt fehl → Abbruch"
reset_state
touch "$MOCK_STATE/docker-installed"
run_inner base_env MOCK_PULL_FAIL=1 bash "$UNDER_TEST"
ck_exit 1 "$RC"
ck_out "docker compose pull nach 3 Versuchen fehlgeschlagen" "$OUT"

begin "Ungültige Eingaben"
run_inner base_env APP_PORT=80 bash "$UNDER_TEST"
ck_exit 1 "$RC"; ck_out "Ungültiger Port" "$OUT"
run_inner base_env UPDATE=2 bash "$UNDER_TEST"
ck_exit 1 "$RC"; ck_out "UPDATE muss 0 oder 1 sein" "$OUT"
run_inner base_env APP_DIR=relativ bash "$UNDER_TEST"
ck_exit 1 "$RC"; ck_out "APP_DIR muss ein absoluter Pfad sein" "$OUT"
run_inner base_env UPSTREAM_REF='bad ref!' bash "$UNDER_TEST"
ck_exit 1 "$RC"; ck_out "Ungültiger Upstream-Ref" "$OUT"

# ── Ergebnis ────────────────────────────────────────────────────────────────
echo
if (( FAILED > 0 )); then
  echo "ERGEBNIS INNER: $PASSED bestanden, $FAILED fehlgeschlagen – FEHLGESCHLAGEN"
  exit 1
fi
echo "ERGEBNIS INNER: $PASSED/$PASSED grün"
