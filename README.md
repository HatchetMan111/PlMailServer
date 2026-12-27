# ✉️ plMail – Proxmox VE Installer

Ein-Klick-Installer (LXC, Community-Scripts-Stil) für **[plMail](https://github.com/karatektus/pl_mail)** (AGPL-3.0, aktuelles Release v0.6.0) – einen selbstgehosteten, Gmail-artigen Webmail-Client mit Kalender, volltextgesuchter lokaler Mail-Datenbank, IMAP-IDLE/Gmail-/Outlook-Push, Filtern, CalDAV/Google/Microsoft-Kalendersync und optionalem LLM (Ollama/OpenAI-kompatibel).

**plMail ist ein Mail-Client, kein Mailserver:** Es holt Postfächer per IMAP ab bzw. verbindet Gmail/Outlook per OAuth, speichert Mails lokal und sendet über die vorhandenen SMTP-Zugänge. Kein Port 25, keine eigene Domain, kein Mailserver-Umzug nötig.

Der Installer legt einen unprivilegierten Debian-13-LXC (Fallback Debian 12) mit Docker CE + Compose-Plugin an (`nesting=1,keyctl=1`) und deployt die offiziellen Multi-Arch-Images (`ghcr.io/karatektus/pl_mail:latest` für FrankenPHP-Web + Worker/Mercure, `postgres:18-alpine`) über die Upstream-`compose.yaml` des aktuellen Release-Tags. Im LAN läuft plMail im **HTTP-Modus** auf Port **8803**; Secrets erzeugt die App beim ersten Start selbst im Docker-Volume `plmail_app_secrets`.

![Vorschaubild der Web-UI von plMail](docs/preview.png)

<details>
<summary>Mobile Ansicht (390 × 844)</summary>

![Mobile Ansicht von plMail](docs/preview-mobile.png)

</details>

## Installation (One-Liner)

Auf dem **Proxmox-VE-Host als root** (Proxmox-Shell oder `sudo -i`):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/PlMailServer/main/install/plmail.sh)"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen oder mit `--`):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/PlMailServer/main/install/plmail.sh)" -- --non-interactive --id 150
```

**Was das Script tut:** Community-Check (kein offizielles Script) → prüft Storage/Template → legt unprivilegierten LXC (`plmail`, Debian 13) an → installiert Docker CE + Compose-Plugin (offizielles Docker-Repo) → lädt die Upstream-`compose.yaml` für das aktuelle Release-Tag (`github.com/karatektus/pl_mail/releases/latest`, Fallback `v0.6.0`) → schreibt `/opt/plmail/{compose.yaml,compose.override.yaml,.env}`, `/etc/plmail.conf` und die systemd-Unit `plmail.service` (Compose-Wrapper mit Autostart) → zieht die Images (~400–500 MB) → startet den Stack (`docker compose up -d --wait`, Migrationen laufen automatisch) → verifiziert `systemctl is-active plmail`, `GET /healthz` (200), `/` (200/302) und `/manifest.webmanifest` (200).

### Ressourcen

| Lastprofil | vCPU | RAM | Disk | Hinweis |
|---|---|---|---|---|
| Standard (empfohlen) | 2 | 4096 MB | 16 GB | Upstream empfiehlt ≥ 4 GB RAM (PHP `memory_limit=2G`, 4 Messenger-Worker à 256 MB, Postgres, Mercure); Images ~1,5 GB entpackt + Mails/Anhänge |
| Knapp / Test | 2 | 2048 MB | 10 GB | Funktioniert für kleine Postfächer; Erstsync großer Mailboxen kann eng werden |
| Großes Postfach / mehrere Konten | 4 | 8192 MB | 32 GB+ | Erster Sync ist der arbeitsreichste Moment (Backlog-Queue) |

Default: **2 vCPU, 4096 MB RAM, 2048 MB Swap, 16 GB Disk**, unprivileged, `onboot: 1`, DHCP auf `vmbr0`, Port **8803**, Zeitzone `Europe/Berlin`. Storage: automatisch (Thin-Pool zuerst, aber nur mit 25 %/min. 5 GB Reserve; sonst `dir`/`lvm` mit genug Platz; sonst Abbruch vor `pct create`).

### Optionen

| Option | Bedeutung | Default |
|---|---|---|
| `--id ID` | Container-ID | `pvesh get /cluster/nextid` (CT- und VM-IDs beachtet) |
| `--hostname NAME` | Container-Hostname | `plmail` |
| `--storage NAME` | Storage für rootfs | automatisch (Thin-Pool mit Reserve zuerst) |
| `--disk GB` | Root-Disk | `16` |
| `--cores N` | vCPUs | `2` |
| `--memory MB` | RAM | `4096` |
| `--swap MB` | Swap | `2048` |
| `--bridge BR` | Netzwerk-Bridge | `vmbr0` |
| `--ip CIDR` | statische IP statt DHCP | `dhcp` |
| `--gateway GW` | Gateway für statische IP | – |
| `--password PW` | Root-Passwort des CT | automatisch generiert |
| `--port PORT` | Web-Port (LAN-HTTP) | `8803` |
| `--ref REF` | Upstream-Branch/Tag von `karatektus/pl_mail` | aktuelles Release-Tag |
| `--force` | bestehenden eigenen CT löschen + neu installieren (braucht `--yes`) | – |
| `--non-interactive` | keine Rückfragen (Defaults / Env-Vars) | – |
| `--update` | neues Release-Tag holen, `compose.yaml` aktualisieren, Images ziehen, Stack neu starten | – |
| `--status` | CT, Dienst, Container, Version, HTTP-`/healthz` anzeigen | – |
| `--uninstall [--yes]` | Container stoppen + löschen (`--purge`, inkl. Docker-Volumes/Mails) | – |
| `--debug` | Bash-Trace (`set -x`) | – |

Umgebungsvariablen: `CTID CPU CORES RAM MEMORY SWAP DISK ROOTFS STORAGE BRIDGE STATIC_IP GATEWAY CT_PASSWORD PORT HOST_PORT TZ UNPRIV UPSTREAM_REF`.

## Update / Status / Deinstall

```bash
# Update über denselben veröffentlichten One-Liner
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/PlMailServer/main/install/plmail.sh)" -- --update --id <CTID>

# Status
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/PlMailServer/main/install/plmail.sh)" -- --status --id <CTID>

# Entfernen (löscht CT und alle Mails/Secrets/Volumes unwiderruflich)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/PlMailServer/main/install/plmail.sh)" -- --uninstall --id <CTID> --yes
```

`--update` ist idempotent: löst das aktuelle GitHub-Release-Tag auf (bzw. `--ref`), lädt die passende Upstream-`compose.yaml`, schreibt `.env`/Override/Unit neu (Port aus `/etc/plmail.conf`), zieht die Images und startet `plmail.service` neu (`docker compose up -d --wait --remove-orphans`). Ein gestoppter CT wird vorher gestartet. **Daten bleiben erhalten** (named Volumes `plmail_app_secrets`, `plmail_database_data`, `plmail_app_attachments`, `plmail_app_raw`, `plmail_app_uploads`); der Installer vergleicht vor/nach dem Update den SHA-256 des Secrets-Files und meldet Abweichungen. Achtung: plMail migriert die Datenbank **automatisch beim Booten** – vor Updates ein Backup machen (siehe unten), Rollback geht nur per Backup.

## Erster Start

1. `http://<CT-IP>:8803/` öffnen → plMail leitet auf die Setup-Seite `/install`.
2. Admin-Konto (Name, E-Mail, Passwort) und die öffentliche URL anlegen. **Dieses Fenster ist bis zum ersten Konto für jeden im LAN offen** – Konto zügig anlegen.
3. Danach unter **Admin → System mail** ein Postfach für Einladungen/Passwort-Resets wählen, unter **Einstellungen** Zeitzone/Sprache prüfen und unter **Postfächer** IMAP/SMTP (oder Gmail/Outlook mit OAuth-Client) verbinden.

Alternativ per Konsole: `pct exec <CTID> -- bash -c "cd /opt/plmail && docker compose exec php php bin/console app:setup"`.

## Architektur im Container

| Pfad / Volume | Inhalt |
|---|---|
| `/opt/plmail/compose.yaml` | Upstream-Compose für das installierte Release-Tag (`php`, `worker`, `database`, `secrets-init`) |
| `/opt/plmail/compose.override.yaml` | Vom Installer: nur Container-Port 80 → `HTTP_PORT` veröffentlichen |
| `/opt/plmail/.env` | `COMPOSE_PROJECT_NAME=plmail`, `SERVER_NAME=:80`, `HTTP_PORT=8803`, `POSTGRES_VERSION=18` (keine Secrets) |
| `/etc/plmail.conf` | `PORT=…`, `UPSTREAM_REF=…` (für `--status`/`--update`) |
| `/etc/systemd/system/plmail.service` | Oneshot-Compose-Wrapper: `ExecStart=/usr/bin/docker compose up -d --remove-orphans --wait`, `ExecStop=docker compose stop`, `TimeoutStartSec=900`, `Restart=on-failure` |
| `plmail_app_secrets` | `generated.env` (APP_SECRET, APP_ENCRYPTION_KEY, POSTGRES_PASSWORD, MERCURE_JWT_SECRET, APP_PUBLIC_URL, VAPID), `postgres_password`, JMAP-JWT-Keypair |
| `plmail_database_data` | PostgreSQL-18-Cluster (alle Mails, Threads, Labels, Filter, Kalender, Benutzer, App-Passwörter) |
| `plmail_app_attachments`, `plmail_app_raw`, `plmail_app_uploads` | Anhänge, Roh-Mails, Uploads (Avatare, Signaturen, Hintergründe) |
| `plmail_caddy_data`, `plmail_mercure_data` | TLS-/Caddy- und Mercure-Hub-Zustand (regenerierbar) |

Container: `php` (FrankenPHP 1/PHP 8.4, Port 80 intern), `worker` (`app:work`: Mercure-1-Hub, IMAP-IDLE-Listener, JMAP-Listener, Scheduler + 9 Messenger-Queue-Worker), `database` (postgres:18-alpine mit `pg_stat_statements`), `secrets-init` (Einmal-Job). Optionales `ntfy`-Profil (Push ohne Google) ist nicht aktiviert.

## LAN-HTTP, HTTPS, Push und PWA

- **LAN-HTTP (Default):** `SERVER_NAME=:80` → Caddy serviert nur HTTP auf Container-Port 80, veröffentlicht als `http://<CT-IP>:8803`. Kein Zertifikats-Warnen; Cookies werden ohne `Secure`-Flag gesetzt, Mercure-Subscriber-Cookie heißt `mercure_access_token` und funktioniert über HTTP. **Live-Updates (Mercure) und Sync per Polling (15 min) laufen**.
- **Was im LAN-HTTP fehlt:** Google-/Microsoft-Push-Registrierung verlangt eine öffentliche `https://`-URL (`APP_PUBLIC_URL`); im LAN wird stattdessen gepollt (15 min, pro Konto einstellbar). Browser-Web-Push/Service Worker und der Chrome-Install-Prompt brauchen einen Secure Context (HTTPS oder `localhost`) – im LAN-HTTP nicht verfügbar.
- **HTTPS/Reverse-Proxy:** Für TLS, OAuth-Callbacks und Push einen Proxy (Caddy/nginx) vor `http://<CT-IP>:8803` setzen, z. B. Caddy: `mail.example.com { reverse_proxy <CT-IP>:8803 }`. In plMail unter **Admin → Address** bzw. per `APP_PUBLIC_URL=https://mail.example.com` die öffentliche URL setzen; `MERCURE_PUBLIC_URL` leitet plMail daraus selbst ab. nginx braucht `client_max_body_size 160m` und für `/.well-known/mercure` `proxy_buffering off` + langen `proxy_read_timeout` (siehe Upstream-`docs/install/reverse-proxy.md`).
- **PWA:** Upstream liefert `/manifest.webmanifest` (Icons 192/512/maskable, `display: standalone`, `start_url: /mail/inbox`) und `/icons/*`; die App setzt die passenden Meta-Tags. Der Service Worker (`/sw.js`) ist **Push-only** – bewusst ohne Offline-Cache („stale cached mail is worse than one that says it is offline“).
- **Offline-Verhalten:** **Online-only** (Mail-Client mit Server-Login). Ohne Netz zeigt der Browser seine Offline-Seite; die App-Shell/Funktionen werden nicht gecacht. Keine Fake-Daten, keine gecachten Auth-Antworten. Für Web-Push/Installierbarkeit auf dem Handy ist HTTPS nötig (Reverse-Proxy oder SSH-Tunnel auf `localhost`).

## Sicherheit & Backups

- Der LXC ist unprivileged; die App-Container laufen intern als root (Upstream-Design), der CT bleibt trotzdem unprivilegiert.
- `/install` ist bis zum ersten Admin-Konto offen → **sofort Konto anlegen**. Keine Portfreigabe ins Internet ohne Reverse-Proxy/TLS; der LAN-Port ist unverschlüsselt.
- **Backup (alle drei Teile: DB + Secrets + Blobs):**
  ```bash
  pct exec <CTID> -- bash -c "cd /opt/plmail && docker compose exec php php bin/console app:backup /tmp/plmail-backup && docker compose cp php:/tmp/plmail-backup /root/plmail-backup"
  ```
  Danach `/root/plmail-backup` aus dem CT sichern. `secrets.env` enthält `APP_ENCRYPTION_KEY` – getrennt vom DB-Dump aufbewahren; ohne den Key sind gespeicherte Postfach-Zugangsdaten unwiederbringlich verloren. Regelmäßige PVE-Backups des CTs sind der einfachste Schutz.
- plMail ist ein Mail-Client: Postfach-Passwörter liegen AES-verschlüsselt (libsodium) in der DB, der Schlüssel im Secrets-Volume. Kein Mailserver, kein Port 25.

## Stolpersteine / Hinweise

- **Storage voll auf ProxSmartHome:** Der Thin-Pool (`local-lvm`, ~22 GB frei von 157 GB) hat aktuell keine 25-%-Reserve und `local` nur ~7,8 GB frei → der Installer bricht mit Default-Disk 16 GB ab. Lösung: `--storage local-lvm` explizit setzen (Platz manuell geprüft) oder Storage aufräumen/erweitern.
- **Erster Sync großer Postfächer:** Queued tausende Jobs; `/healthz` bleibt 200 (Backlog-Schwelle 5000) – kein Fehler. RAM/CPU entsprechend wählen.
- **Image-Tag `latest`:** Upstream bewegt `latest` nur bei Release-Tags (`v*`); `main` ist der unbehobelte Entwicklungsstand und wird nicht verwendet. `--update` zieht `compose.yaml` + Images passend zum neuesten Release.
- **Docker in unprivilegiertem LXC:** benötigt `features: nesting=1,keyctl=1` (setzt der Installer). Läuft auf Proxmox VE 8/9 mit modernem Kernel.
- **Updates mit DB-Migrationen:** Migrationen laufen beim Container-Boot automatisch; Backup vor `--update` empfohlen. Die Admin-Header-Leiste zeigt die laufende Build-/Commit-Ref.
- **Kein Offline-Cache:** Upstream-Service-Worker ist Push-only (siehe oben).
- **`compose.override.yaml` nicht löschen:** Sie begrenzt die veröffentlichten Ports auf HTTP/8803 (Upstream-Compose würde sonst auch 443/tcp+udp mappen). `docker compose up` liest sie automatisch.
- **Benachrichtigungen/E-Mail-Versand:** Einladungen und Passwort-Resets verlassen plMail über ein unter **Admin → System mail** gewähltes Postfach; `MAILER_DSN` bleibt `null://null` (ungenutzt).

## Tests / Verifikation

- **Mock-PVE-Harness:** `bash harness/run.sh` → **269 Prüfungen grün** (187 Host + 82 Inner, 0 Fehler): One-Liner-Formen (`--`, `$0`-Fallback, Copy-Paste-Quote), Storage-Parsing (KiB/Bytes/inaktiv/Reserve/Fallback/Abbruch), Template-Arch-Filter + Download, VM-ID-Kollision, Idempotenz/Update-Modus, gestoppter CT, `--force`, Status/Uninstall, Identity-Guard bei fremden CTs, ERR-Trap-Fehlerkette, CDN-Fallback + Marker-Prüfung, Inner-Setup (Docker-Repo, Compose/Env/Override/Unit, Ref-Auflösung, Secrets-Hash, Health-/Pull-Fehler).
- **`bash -n` + `shellcheck -S warning`:** alle vier Scripts clean.
- **Live-Nachweis:** siehe unten (wird nach dem Lauf auf ProxSmartHome ergänzt).

## Lizenz & Credits

- Installer und Doku: **MIT** (siehe [LICENSE](LICENSE)).
- Upstream [karatektus/pl_mail](https://github.com/karatektus/pl_mail): **AGPL-3.0**, Copyright karatektus. Die App wird nicht in dieses Repo kopiert, sondern als offizielles Image von `ghcr.io/karatektus/pl_mail` bezogen.
