# 🔧 Torq-VehicleServer

Ein-Klick-Installer für [torq](https://github.com/app-torq/torq) (MIT) auf Proxmox VE –
im Stil der [Proxmox VE Community Scripts](https://community-scripts.github.io/ProxmoxVE).

torq ist ein self-hosted **Wartungs-Logbuch und DIY-Reparatur-Tracker** für Autos,
Motorräder und Maschinen: Service-Heft, Serviceplan, Reparatur-Board mit Work-Log,
Spezifikationen, Reifen-/Zubehör-Sets, Erinnerungen per Webhook/E-Mail, PDF-Historie
für Kauf oder Garantie, geteilte Garagen mit Rollen, Passkeys, 2FA und SSO sowie
REST-API und Android-App. Ein statisches Go-Binary mit eingebetteter React-SPA und
SQLite – **ein kleiner Container**, ~30 MB RAM, keine Cloud-Pflicht, offline-fähiger
Fahrzeugkatalog (KBA/RDW/ODbL), englisch und deutsch.

Ein offizielles Community-Script gibt es nicht (`ct/torq.sh` HTTP 404). Dieser
Installer bringt den offiziellen Container `ghcr.io/app-torq/torq` in einen
unprivilegierten LXC-Container.

## Der Einzeiler

Auf dem Proxmox-Host als root:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Torq-VehicleServer/main/install/torq.sh)"
```

**Ablauf nach dem Paste:** Abfragen (ID/Ressourcen/optional statische IP, Passwort) →
Debian-Template (13 bevorzugt, Host-Architektur-geprüft) → unprivilegierter CT mit
`nesting=1,keyctl=1` → Docker CE → Compose-Stack mit offiziellem Image → systemd-Unit
`torq.service` → Health-/Web-UI-Prüfung (im CT **und** vom Host) → **Administrator-Konto
automatisch anlegen** → Zusammenfassung mit URL, Datenpfad, Backup-Befehlen und den
**Zugangsdaten (Benutzername + Passwort)**.

Die Zugangsdaten stehen am Ende deutlich in der Zusammenfassung (Box „torq-Login“ und
Block „Einrichtung abgeschlossen“). Ohne `--admin-password` wird ein zufälliges
16-stelliges Passwort (A–Z, a–z, 0–9) erzeugt und angezeigt – bitte nach der ersten
Anmeldung ändern. Bei `--update` wird nur dann ein Konto angelegt, wenn die
Ersteinrichtung noch offen ist; ein bestehendes Konto bleibt unangetastet.

## Was der Container bekommt

| | |
|---|---|
| Container | Unprivilegiert, `nesting=1,keyctl=1`, `onboot=1`, Hostname `torq`, nächste freie ID |
| Ressourcen | 1 vCPU, 1024 MB RAM, 512 MB Swap, 8 GB Disk (Thin-Pool bevorzugt) |
| Stack | `ghcr.io/app-torq/torq` (distroless, nonroot UID 65532), Compose, Docker CE |
| Web-UI | Port **8080** (`http://<CT-IP>:8080`), Health: `/healthz` |
| Daten | `/opt/torq/data` im CT (Bind-Mount nach `/data`): SQLite, Uploads, `secret.key`, Backups |
| systemd | `torq.service` (`docker compose up -d --wait --remove-orphans`, `RemainAfterExit=yes`) |
| Zugang | Admin-Konto wird automatisch angelegt; Benutzername (Default `admin`) + zufälliges Passwort stehen am Ende der Installation (`--admin-user`/`--admin-password`) |
| Backups | automatisch alle **24h** nach `/opt/torq/data/backups`, die letzten **7** Archive |

### Ressourcen-Empfehlung

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| Standard (Haushalt/Garage, Fotos, etwas Historie) | 1 | 1024 MB | 8 GB |
| Viele Uploads/PDF-Bibliothek, mehrere Nutzer | 1–2 | 1024–2048 MB | 16–32 GB |
| Sehr große PDF-Bibliothek / OCR-Variante | 2 | 2048 MB | 32 GB+ |

torq selbst braucht ~30 MB RAM (bis ~200 MB beim Online-Katalog-Update); der
Rest ist Docker und Luft für Uploads. Die Disk wächst mit Fotos, PDFs und
Backup-Archiven (jedes Archiv liegt zunächst im selben Datenverzeichnis).

## Optionen

Hinter das schließende Anführungszeichen anhängen, z. B. `... " --id 214`:

```
--id ID              Container-ID (Default: nächste freie)
--hostname NAME      Hostname (Default: torq)
--storage NAME       Storage (Default: automatisch – Thin-Pool vor dir)
--rootfs GB          Disk (Default: 8, mindestens 4)
--cores N            vCPUs (Default: 1)
--memory MB          RAM (Default: 1024, mindestens 512)
--swap MB            Swap (Default: 512)
--bridge BR          Bridge (Default: vmbr0)
--ip CIDR            Statische IP statt DHCP (+ --gateway 192.168.178.1)
--password PW        Root-Passwort (Default: generiert)
--sshkey PFAD        Public-Key-Datei/URL für ssh-Login als root
--port PORT          torq-Port (Default: 8080)
--version V          Image-Pin (Default: latest; z. B. 1.35.0)
--ocr                OCR-Image (:latest-ocr bzw. :VERSION-ocr, tesseract eng+deu)
                     und TORQ_OCR=true
--url URL            Öffentliche Basis-URL TORQ_BASE_URL, z. B.
                     https://torq.example.com ('auto' entfernt sie wieder)
--tz ZONE            Zeitzone (Default: Europe/Berlin)
--backup-interval D  Automatische Backups: 24h (Default), 12h, 90m … mind. 1h;
                     'off' oder '0' schaltet sie aus
--backup-keep N      Behalte alte Backup-Archive (Default: 7)
--admin-user NAME    torq-Admin-Benutzername (Default: admin; 3–32 Zeichen:
                     A–Z, a–z, 0–9, . _ -)
--admin-password PW  torq-Admin-Passwort (Default: zufällig generiert, mind.
                     10 Zeichen). Wird beim Installieren automatisch angelegt
                     und am Ende der Installation angezeigt; bei --update nur,
                     solange die Ersteinrichtung noch offen ist
--force              Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
--yes / -y           Rückfragen überspringen
--update             Image/Stack aktualisieren (.env + Daten bleiben erhalten)
--uninstall          Container stoppen und löschen (ALLE Daten gehen verloren!)
--status             Status anzeigen
--debug              Vollständiges bash -x-Trace
```

## Update / Status / Uninstall

```bash
# Aktualisieren (Image ziehen, .env + Daten bleiben)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Torq-VehicleServer/main/install/torq.sh)" -- --update

# Status (Service, Container, Health, Version, Port, Backup, Erreichbarkeit)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Torq-VehicleServer/main/install/torq.sh)" -- --status

# Deinstallieren (löscht Container + /opt/torq/data = DB, Uploads, Backups)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Torq-VehicleServer/main/install/torq.sh)" -- --uninstall
```

`--update` behält ohne weitere Flags bestehende Werte aus `/opt/torq/.env`
(Image-Pin, Port, Zeitzone, Basis-URL, Backup-Einstellungen, eigene Variablen wie
`TAVILY_API_KEY`). Mit `--version`, `--port`, `--url`, `--tz`, `--ocr`,
`--backup-interval`, `--backup-keep` werden die jeweiligen Werte gezielt gesetzt.

## Daten & Backups

Alles liegt in `/opt/torq/data` im Container (Bind-Mount `/data`): SQLite-Datenbank,
Uploads, `secret.key` (verschlüsselt die 2FA-Geheimnisse) und Backup-Archive.

```bash
# Sofortiges Backup (Archiv in /opt/torq/data/backups im CT)
pct exec <CTID> -- docker exec torq /torq backup

# Backup direkt auf den Proxmox-Host schreiben
pct exec <CTID> -- docker exec torq /torq backup -o - > torq-backup.tar.gz
```

> [!TIP]
> **`secret.key` mitsichern!** Ohne die Datei funktionieren Authenticator-Codes
> nach einer Wiederherstellung nicht mehr (Anmeldung dann per Recovery-Code).
> Backup-Archive liegen zunächst im selben Volume – regelmäßig auf ein anderes
> Medium kopieren. Der Container-Backup-Weg über Proxmox: `vzdump <CTID>` bzw.
> `pct backup <CTID> <storage>`.

Automatische Backups sind standardmäßig aktiv (`TORQ_BACKUP_INTERVAL=24h`,
`TORQ_BACKUP_KEEP=7`), abschaltbar per `--backup-interval off` oder in
`/opt/torq/.env`. Schema-Migrationen führt torq beim Start automatisch aus
(nur vorwärts); vorher legt torq Kopien im Datenverzeichnis an. Details:
[docs.torq-app.tech – Data and backups](https://docs.torq-app.tech/docs/operations/data-and-backups).

## Konfiguration

Die Stack-Konfiguration steht in `/opt/torq/.env` im Container; Änderungen werden mit
`pct exec <CTID> -- systemctl restart torq` übernommen. Die vom Installer gesetzten
Schlüssel:

| Schlüssel | Bedeutung |
|---|---|
| `TORQ_IMAGE` | Image inkl. Tag (`ghcr.io/app-torq/torq:latest` bzw. `-ocr`) |
| `TORQ_PORT` | Host-Port im CT (Default 8080) |
| `TORQ_TZ` | Zeitzone → Container-Env `TZ` (Default `Europe/Berlin`) |
| `TORQ_BASE_URL` | Öffentliche Basis-URL; nötig für Links in Benachrichtigungen, Passkeys, SSO, Secure-Cookies |
| `TORQ_TRUSTED_PROXIES` | Proxy-CIDRs bei Reverse-Proxy (z. B. `172.16.0.0/12`), sonst leer |
| `TORQ_BACKUP_INTERVAL`, `TORQ_BACKUP_KEEP` | Automatische Backups (`0` = aus; mind. 1h) und Aufbewahrung |
| `TORQ_OCR` | OCR für gescannte PDFs (nur mit `-ocr`-Image wirksam) |

Weitere torq-Variablen (z. B. `TORQ_MAX_UPLOAD_MB`, `TORQ_LIBRARY_MAX_UPLOAD_MB`,
`TAVILY_API_KEY`/`GEMINI_API_KEY` für die optionale Spec-Auto-Befüllung,
`TORQ_SMTP_*`, `TORQ_OIDC_*`) können ergänzt und in
`deploy/docker-compose.yml` durchgereicht werden – die vollständige Liste steht in
[`.env.example`](https://github.com/app-torq/torq/blob/main/.env.example) und in der
[Dokumentation](https://docs.torq-app.tech/docs/getting-started/configuration).
Für HTTPS hinter einem Reverse-Proxy: `--url https://torq.example.com` setzen und
die Proxy-IPs in `TORQ_TRUSTED_PROXIES` eintragen.

## Sicherheit

- **Ersteinrichtung abgesichert:** Der Installer legt das erste Administrator-Konto
  automatisch an, sobald die App gesund ist (über die öffentliche Setup-API mit
  `X-Torq-Request: 1`). Damit bleibt das Zeitfenster, in dem jeder im LAN das Konto
  übernehmen könnte, minimal. Benutzername und Passwort stehen am Ende der
  Installation (Standard `admin` + zufälliges 16-stelliges Passwort); eigene Werte
  per `--admin-user` / `--admin-password`. Das Passwort nach der ersten Anmeldung
  in den Einstellungen ändern.
- torq ist für **LAN/VPN** gedacht – Port 8080 nicht ungeschützt ins Internet stellen.
  Wenn extern, dann über HTTPS-Reverse-Proxy mit passender `TORQ_BASE_URL` und
  `TORQ_TRUSTED_PROXIES` bzw. per VPN.
- Der CT ist **unprivileged**, die App läuft im Container als nonroot (UID 65532);
  der Daten-Bind-Mount gehört 65532:65532.
- Das Root-Passwort des CT wird am Ende einmal angezeigt – danach ändern.
- Vor Änderungen/Updates: `vzdump <CTID>` oder Snapshot.

## Stolpersteine (LXC)

- **Docker im LXC** braucht `nesting=1,keyctl=1` – setzt der Installer automatisch.
  Für dieses kleine Go-Binary mit SQLite ist der unprivilegierte LXC völlig
  ausreichend (kein eigener Kernel, keine GPU).
- **DNS**: Frische Debian-Templates verlieren per DHCP gern die Resolver, gerade
  nach einem Reboot. Der Installer prüft DNS dreimal, setzt notfalls Fallback-
  Nameserver und schützt `/etc/resolv.conf` vor DHCP-Überschreiben.
- **Bind-Mount-Rechte**: `./data` muss UID/GID 65532 gehören – der Installer setzt
  das per `chown`; bei manueller Änderung sonst Startfehler der DB.
- **DHCP**: Die URL kann sich bei neuer Lease ändern – DHCP-Reservierung im Router
  oder `--ip`/`--gateway` nutzen.
- **OCR**: `TORQ_OCR=true` braucht das `-ocr`-Image (`--ocr`). Im normalen Image
  bleibt OCR aus und torq loggt nur eine Warnung.
- **Backups**: siehe oben – Archiv und `secret.key` gehören auf ein anderes Medium.

## Architektur

```
Browser / Android-App / REST-API
              │  HTTP :8080
              ▼
┌───────────────────────── LXC-CT (unprivileged) ─────────────────────────┐
│  systemd: torq.service → docker compose up -d --wait                     │
│  ┌────────────────────── Docker ───────────────────────┐                │
│  │ torq-Container (distroless, nonroot 65532)          │                │
│  │  Go-Binary + React-SPA embedded · SQLite · API      │                │
│  │  /data ── Bind-Mount ──▶ /opt/torq/data (SQLite,    │                │
│  │                          Uploads, secret.key, backups)│               │
│  └─────────────────────────────────────────────────────┘                │
└─────────────────────────────────────────────────────────────────────────┘
```

## Dateien

```
install/torq.sh              Host-Installer (Proxmox) + eingebettetes In-Container-Setup
deploy/docker-compose.yml    Compose-Stack mit dem offiziellen torq-Image
deploy/torq.service          systemd-Unit (compose up -d --wait, Autostart)
harness/run.sh               Mock-Harness (Fake-PVE, unshare)
README.md
```

## Test

```bash
bash harness/run.sh
```

Der Harness fährt den Installer End-to-End gegen eine gemockte Proxmox-Umgebung
(Fakebin `pct`/`pvesh`/`pveam`/`pvesm`/`qm`/`curl`/`apt-get`/`docker`/`systemctl`/
`install`/`chown`, `unshare -rm` für root). **263/263 Assertions grün** – inklusive
Happy Path, Arch-Falle, statischer IP/Gateway, `--ocr`/`--version`, Backup-Optionen,
Admin-Anlage (automatisch, eigene Zugangsdaten, JSON-Sonderzeichen, Fehlerfall,
Update mit bestehendem Konto), Update mit Erhalt eigener `.env`-Werte, Status,
Uninstall, Fehlerpfaden (Template, Spawn, Archiv, Compose-Config, Pull, Service,
Health, DNS-Fallback, apt-Sandbox) und Einzeiler-/Debug-Form.

**Real-Lauf (Proxmox VE 9.1.1, 2026-12-16):** Der Einzeiler wurde auf einem
Proxmox-Host getestet – CT 112, IP `10.120.1.78`, Port 8080, torq `v1.35.0`
(`healthy`). Geprüft wurden Installation, `--status`, `--update` (Daten und
`.env` bleiben erhalten), `pct reboot` (Autostart auf `onboot=1`, Container nach
~10 s wieder healthy), Backup (`docker exec torq /torq backup`) sowie die
Ersteinrichtung und Anmeldung über die Web-UI in Chromium. Die automatische
Admin-Anlage mit Passwortanzeige wurde in einem temporären CT 113 real geprüft
(generiertes Passwort aus der Zusammenfassung → Login HTTP 200, `--update`
lässt das Konto unverändert); CT 113 wurde danach wieder entfernt.

## Bekannte Einschränkungen

- Kein offizielles Community-Script vorhanden (Stand 2026-12-16; `ct/torq.sh` 404).
- Die optionale Android-App (`torq-mobile`) und PWA-Features (Passkeys, sichere
  Cookies) brauchen für vollen Funktionsumfang HTTPS und eine gesetzte
  `TORQ_BASE_URL`.
- Upstream-Angaben zu Image/Port/Env basieren auf torq `v1.35.0` (2026-12-15);
  der Installer folgt standardmäßig `:latest`.

## Lizenz

Installer-Skripte: MIT (siehe `LICENSE`). torq selbst: MIT; der gebündelte
Fahrzeugkatalog steht unter ODbL 1.0 (Details im Upstream-Repo).
