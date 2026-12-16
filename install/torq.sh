#!/usr/bin/env bash
# =============================================================================
#  🔧 torq – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/Torq-VehicleServer
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin torq
#  (https://github.com/app-torq/torq, MIT): ein self-hosted Wartungs-Logbuch
#  und DIY-Reparatur-Tracker für Autos, Motorräder und Maschinen – Service-
#  Heft, Serviceplan, Reparatur-Board, Tyres/Zubehör, Erinnerungen, PDF-
#  Historie, geteilte Garagen mit Rollen/Passkeys/2FA/SSO und REST-API.
#  Ein statisches Go-Binary mit eingebetteter React-SPA und SQLite, ~30 MB
#  RAM, keine Cloud-Pflicht, offline-fähiger Fahrzeugkatalog. Nach dem
#  Vorbild der Proxmox VE Community Scripts.
#
#  Architektur im Container: Docker CE + das offizielle Image
#  ghcr.io/app-torq/torq (distroless, nonroot UID 65532) per Compose, kein
#  Build im CT. Daten liegen als Bind-Mount unter /opt/torq/data (SQLite,
#  Uploads, secret.key, Backups). Kein Standard-Passwort: direkt nach dem
#  ersten Aufruf muss ein Administrator-Konto angelegt werden.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Torq-VehicleServer/main/install/torq.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 214 --memory 2048 --port 8080
#
#  Update / Deinstall / Status / Debug:
#    ... " --update        |  ... " --uninstall  |  ... " --status  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"   # wird in --status/-Logs ausgegeben – hilft bei Fehlersuche
APP_NAME="torq"
UPSTREAM_OWNER="app-torq"
UPSTREAM_REPO="torq"
REPO_OWNER="HatchetMan111"
REPO_NAME="Torq-VehicleServer"
REPO_REF="main"             # Ref, aus dem der Container die Stack-Dateien lädt
APP_DIR="/opt/torq"         # Projektverzeichnis im Container
IMAGE_REPO="ghcr.io/app-torq/torq"
IMAGE_TAG="latest"          # --version pinnt z. B. 1.35.0 (ohne „v“); --ocr → Suffix -ocr
OCR=0                       # 1 = OCR-Variante des Images (tesseract eng+deu)
CT_ID=""                    # leer = nächste freie ID (pvesh get /cluster/nextid)
CT_HOSTNAME="torq"
CT_STORAGE=""               # leer = automatisch (Thin-Pools vor dir-Storages)
CT_ROOTFS=8                 # GB – Docker (~0,6 GB) + Image (~0,1 GB) + Uploads/PDFs/Backups
CT_CORES=1                  # Go-Binary + SQLite: ein Kern reicht
CT_MEMORY=1024              # MB – torq braucht ~30 MB, bis ~200 MB beim Katalog-Update
CT_SWAP=512                 # MB Puffer für Pull-/Entpack-Spitzen
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""               # nur bei statischer IP nötig, z. B. 192.168.178.1
CT_PASSWORD=""              # leer = automatisch generieren
CT_SSHKEY=""                # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""             # aufgelöste Key-Datei für pct create
UI_PORT=8080                # torq-Port (Upstream-Default 8080)
BASE_URL=""                 # TORQ_BASE_URL (öffentliche URL, optional im LAN)
TORQ_TZ="Europe/Berlin"     # Zeitzone für Erinnerungen/Digests
BACKUP_INTERVAL="24h"       # TORQ_BACKUP_INTERVAL (mind. 1h) oder "0"/"off" = aus
BACKUP_KEEP=7               # TORQ_BACKUP_KEEP
ADMIN_USER="admin"          # torq-Admin (3–32 Zeichen: A–Z a–z 0–9 . _ -)
ADMIN_PASSWORD=""           # leer = zufällig generieren und am Ende anzeigen
ADMIN_DISPLAY_NAME="Administrator"
ADMIN_CREATE=1              # 1 = Admin-Konto anlegen, wenn die Ersteinrichtung offen ist
ADMIN_CREATED=0             # 1 = in diesem Lauf neu angelegt → Passwort in Summary
PORT_SET=0
VERSION_SET=0
TZ_SET=0
URL_MODE="keep"             # keep = lassen | set = --url gesetzt | auto = --url auto
BACKUP_INTERVAL_SET=0
BACKUP_KEEP_SET=0
FORCE_RECREATE=false
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
ASSUME_YES=false
TMP_DIR=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar (Optionen
# hinter dem schließenden Anführungszeichen; der Installer erkennt sie via $0-Fallback)
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Torq-VehicleServer/main/install/torq.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerem TMP_DIR Exit-Code 1
    # zurück und überschreibt den eigentlichen Exit-Status des Scripts.
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
    # `exec > >(tee …)` ist ein Prozess-Substitutions-Hintergrundjob: ohne
    # Flush-Chance kann der letzte Puffer (Summary!) beim Verlassen verloren
    # gehen.
    sleep 0.3 2>/dev/null || true
}
trap cleanup EXIT

# Gibt bei Fehlern die KOMPLETTE Fehlerkette aus: Zeile, Befehl, Exit-Code,
# letzte Logzeilen sowie Container-Logs (Setup + Docker), falls schon ein
# Container existiert.
on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 30 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Docker):"
        # timeout an jedem compose-Aufruf: nie auf einen Lock endlos warten
        pct exec "$CT_ID" -- sh -c '
            tail -n 40 /var/log/torq-setup.log 2>/dev/null
            echo "--- docker compose ps -a ---"
            timeout 20 docker compose -f /opt/torq/docker-compose.yml ps -a 2>&1 || true
            echo "--- docker compose logs (letzte 40 Zeilen) ---"
            timeout 20 docker compose -f /opt/torq/docker-compose.yml logs --tail 40 2>&1 || true
            echo "--- journalctl -u torq -u docker ---"
            journalctl -u torq --no-pager 2>/dev/null | tail -n 15 || true
            journalctl -u docker --no-pager 2>/dev/null | tail -n 10 || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
ct_hostname_of() {
    # Hostname eines CT (pct config), leer wenn unbekannt
    pct config "$1" 2>/dev/null | awk -F': ' '$1 == "hostname" {print $2}' || true
}

find_ct_id_by_hostname() {
    local id
    id=$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}' || true)
    if [[ -n "$id" ]]; then
        echo "$id"
        return 0
    fi
    # `pct list` zeigt nicht überall den Hostname in der letzten Spalte →
    # jede CT-Konfiguration prüfen (Exit-Code bewusst sauber halten).
    for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}' || true); do
        if [[ "$(ct_hostname_of "$id")" == "$CT_HOSTNAME" ]]; then
            echo "$id"
            return 0
        fi
    done
    return 0
}

find_free_id() {
    # Die nächste freie ID liefert Proxmox selbst (kleinste unbenutzte VMID).
    local id="" used
    if command -v pvesh >/dev/null 2>&1; then
        id=$(pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]' || true)
    fi
    if [[ "$id" =~ ^[0-9]+$ && "$id" -ge 100 ]]; then
        echo "$id"
        return 0
    fi
    # Fallback: kleinste unbenutzte ID ab 100 über CT- und VM-Liste
    used=$({ pct list 2>/dev/null; qm list 2>/dev/null; } | awk 'NR>1 {print $1}' || true)
    id=100
    while grep -qx "$id" <<< "$used"; do
        id=$((id + 1))
    done
    echo "$id"
}

get_ct_ip() {
    # Grube (pipefail): bei pct-exec-Fehlschlag stirbt die Substitution –
    # deshalb || true INNERHALB von $(). Bei statischer IP direkt nutzen.
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

wait_for_ct_network() {
    # Nach pct create --start nicht blind sleep 3 (DHCP/DNS-Race) – aktiv pollen.
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    # IP allein reicht nicht – Docker-Images + GitHub brauchen Namensauflösung.
    # 3 Erfolge in Folge verlangen (ein einzelner getent-Erfolg winkt flaky DNS durch).
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts ghcr.io >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    # Fallback: DNS des Hosts (falls nicht loopback) + öffentliche Resolver eintragen
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts ghcr.io >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    # Update-/Verwaltungspfade müssen einen GESTOPPTEN CT selbst starten –
    # pct exec auf gestopptem CT scheitert kryptisch (Exit 255).
    local ct_id="$1"
    local state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    state="${state#status: }"
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    info "Warte auf Netzwerk des Containers ..."
    local i ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

host_arch() {
    # Host-Architektur auf die Template-Suffixe mappen (auf einem x86-Host darf
    # NIE ein arm64-Template gewählt werden, auch wenn es die neuere Version trägt).
    case "$(uname -m 2>/dev/null || echo unbekannt)" in
        x86_64)          echo "amd64" ;;
        aarch64|arm64)   echo "arm64" ;;
        *)               echo "" ;;
    esac
}

verify_ct_started() {
    # Exit-0-Täuschung: `pct create --start 1` kann Exit 0 liefern, obwohl der
    # Start intern scheitert (Architektur-Mismatch). Deshalb Status-Check.
    local id="$1" state out=""
    state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" == "running" ]]; then
        ok "Container $id läuft (Status: running)"
        return 0
    fi
    warn "Container $id läuft NICHT (Status: ${state:-unbekannt}) – 'pct create --start 1' hat es nicht gestartet."
    info "Start-Versuch mit vollständiger Fehlerausgabe:"
    out=$(pct start "$id" 2>&1 || true)
    while IFS= read -r line; do
        echo "    $line"
    done <<< "$out"
    if pct status "$id" 2>/dev/null | grep -q 'status: running'; then
        warn "Container $id läuft nach manuellem pct start – fahre fort."
        return 0
    fi
    die "Container $id startet nicht.\n  pct start sagte: ${out:-<keine Ausgabe>}\n  Häufigste Ursache: Template-Architektur ≠ Host-Architektur ($(uname -m) → $(host_arch || echo unbekannt)) – dies ist ein Installer-Bug, bitte melden.\n  Manuell prüfen: pct start $id && pct status $id && journalctl -u pveproxy -n 50"
}

# ── Storage-Wahl: Thin-Pools vor dir-Storages ──────────────────────────────
storage_rank() {
    case "$1" in
        lvmthin)                            echo 0 ;;
        zfspool)                            echo 1 ;;
        btrfs)                              echo 2 ;;
        lvm)                                echo 3 ;;
        cephfs)                             echo 4 ;;
        rbd)                                echo 5 ;;
        nfs|cifs|glusterfs|sheepdog)        echo 6 ;;
        dir)                                echo 9 ;;
        *)                                  echo 7 ;;
    esac
}

size_to_mb() {
    # pvesm-Größenangabe: rohe KiB-Zahl (23292604, Proxmox 8/9) oder
    # formatierte Angabe (157.00G, 512.00M, 900.00K, 12.50T) → MB
    local v="$1" unit n
    if [[ "$v" =~ ^[0-9]+$ ]]; then
        echo $(( v / 1024 ))
        return 0
    fi
    unit="${v: -1}"
    n="${v%[A-Za-z]}"
    n="${n%%.*}"
    if ! [[ "$n" =~ ^[0-9]+$ ]]; then
        echo 0
        return 0
    fi
    case "$unit" in
        K|k) echo $(( n / 1024 )) ;;
        M|m) echo "$n" ;;
        G|g) echo $(( n * 1024 )) ;;
        T|t) echo $(( n * 1024 * 1024 )) ;;
        *)   echo 0 ;;
    esac
}

detect_storage() {
    # Automatische Storage-Wahl: Thin-Pools (local-lvm, ZFS) statt dir-Storages
    # → neue Container landen nie aus Versehen auf der Host-Root-Platte.
    # Bei gleichem Rang gewinnt der Speicher mit dem meisten freien Platz.
    local out="" best="" best_rank=99 best_avail=-1
    local line name type avail rank mb
    local -a cols=()
    out=$(pvesm status --content rootdir 2>/dev/null || true)
    if [[ -z "$out" ]]; then
        out=$(pvesm status 2>/dev/null || true)
    fi
    while IFS= read -r line; do
        if [[ -z "$line" ]]; then
            continue
        fi
        read -r -a cols <<< "$line"
        name="${cols[0]:-}"
        type="${cols[1]:-}"
        if [[ -z "$name" || "$name" == "Name" ]]; then
            continue
        fi
        # Proxmox 8/9: Name Type Status Total Used Available %  (7 Spalten)
        # ältere/vereinfachte Ausgabe: Name Type Total Used Available % (6)
        if (( ${#cols[@]} >= 7 )); then
            avail="${cols[5]:--}"
        else
            avail="${cols[4]:--}"
        fi
        mb=$(size_to_mb "$avail")
        rank=$(storage_rank "$type")
        if [[ $rank -lt $best_rank || ( $rank -eq $best_rank && $mb -gt $best_avail ) ]]; then
            best="$name"
            best_rank=$rank
            best_avail=$mb
        fi
    done <<< "$out"
    echo "$best"
}

storage_free_mb() {
    local storage="$1" line avail
    local -a cols=()
    line=$(pvesm status 2>/dev/null | awk -v s="$storage" '$1==s {print; exit}' || true)
    if [[ -z "$line" ]]; then
        echo 0
        return 0
    fi
    read -r -a cols <<< "$line"
    if (( ${#cols[@]} >= 7 )); then
        avail="${cols[5]:--}"
    else
        avail="${cols[4]:--}"
    fi
    size_to_mb "$avail"
}

storage_type() {
    pvesm status 2>/dev/null | awk -v s="$1" '$1==s {print $2; exit}' || true
}

ct_uses_dhcp() {
    pct config "$1" 2>/dev/null | grep -q 'ip=dhcp'
}

get_env_value() { # CT-ID KEY – Wert aus der Stack-.env im Container (leer = nicht gesetzt)
    pct exec "$1" -- sed -n "s/^$2=//p" "${APP_DIR}/.env" 2>/dev/null | head -1 || true
}

setup_pending() { # CT-ID PORT – true, solange noch kein Administrator existiert
    local ct_id="$1" port="$2" body=""
    body=$(pct exec "$ct_id" -- curl -fsS --max-time 5 \
        "http://127.0.0.1:${port}/api/v1/setup/status" 2>/dev/null || true)
    grep -q '"setup_required": *true' <<< "$body"
}

find_template_storage() {
    # Template-Speicher = Storage mit Inhaltstyp vmtmpl (meist „local“).
    local s=""
    s=$(pvesm status --content vmtmpl 2>/dev/null | awk 'NR>1 && $1=="local" {print $1; exit}' || true)
    if [[ -z "$s" ]]; then
        s=$(pvesm status --content vmtmpl 2>/dev/null | awk 'NR>1 {print $1; exit}' || true)
    fi
    echo "${s:-local}"
}

pick_template() {
    # Debian 13 bevorzugt, Fallback 12 – gefiltert auf die Host-Architektur
    grep -o "debian-1[23]-standard[^ ]*_${1}\.tar[^ ]*" | sort -rV | head -1 || true
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde still
    # geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    # Grube (--): `... " -- --update` belegt $0 mit "--" → extra case.
    PARSE_ARGS=("$@")
    if [[ "$0" == -* ]]; then
        PARSE_ARGS=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#PARSE_ARGS[@]} ]]; do
        case "${PARSE_ARGS[$i]}" in
            --id)             val $((i+1)) --id;             CT_ID="$REPLY"; i=$((i+2)) ;;
            --hostname)       val $((i+1)) --hostname;       CT_HOSTNAME="$REPLY"; i=$((i+2)) ;;
            --storage)        val $((i+1)) --storage;        CT_STORAGE="$REPLY"; i=$((i+2)) ;;
            --rootfs)         val $((i+1)) --rootfs;         CT_ROOTFS="$REPLY"; i=$((i+2)) ;;
            --cores)          val $((i+1)) --cores;          CT_CORES="$REPLY"; i=$((i+2)) ;;
            --memory)         val $((i+1)) --memory;         CT_MEMORY="$REPLY"; i=$((i+2)) ;;
            --swap)           val $((i+1)) --swap;           CT_SWAP="$REPLY"; i=$((i+2)) ;;
            --bridge)         val $((i+1)) --bridge;         CT_BRIDGE="$REPLY"; i=$((i+2)) ;;
            --ip)             val $((i+1)) --ip;             CT_IP="$REPLY"; i=$((i+2)) ;;
            --gateway)        val $((i+1)) --gateway;        CT_GATEWAY="$REPLY"; i=$((i+2)) ;;
            --password)       val $((i+1)) --password;       CT_PASSWORD="$REPLY"; i=$((i+2)) ;;
            --sshkey)         val $((i+1)) --sshkey;         CT_SSHKEY="$REPLY"; i=$((i+2)) ;;
            --port)           val $((i+1)) --port;           UI_PORT="$REPLY"; PORT_SET=1; i=$((i+2)) ;;
            --version)        val $((i+1)) --version;        IMAGE_TAG="$REPLY"; VERSION_SET=1; i=$((i+2)) ;;
            --ocr)            OCR=1; i=$((i+1)) ;;
            --url)            val $((i+1)) --url
                              if [[ "$REPLY" == "auto" ]]; then URL_MODE="auto"; BASE_URL=""
                              else URL_MODE="set"; BASE_URL="$REPLY"; fi
                              i=$((i+2)) ;;
            --tz)             val $((i+1)) --tz;             TORQ_TZ="$REPLY"; TZ_SET=1; i=$((i+2)) ;;
            --backup-interval) val $((i+1)) --backup-interval; BACKUP_INTERVAL="$REPLY"; BACKUP_INTERVAL_SET=1; i=$((i+2)) ;;
            --backup-keep)    val $((i+1)) --backup-keep;    BACKUP_KEEP="$REPLY"; BACKUP_KEEP_SET=1; i=$((i+2)) ;;
            --admin-user)     val $((i+1)) --admin-user;     ADMIN_USER="$REPLY"; i=$((i+2)) ;;
            --admin-password) val $((i+1)) --admin-password; ADMIN_PASSWORD="$REPLY"; i=$((i+2)) ;;
            --force)          FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)         ASSUME_YES=true; i=$((i+1)) ;;
            --update)         UPDATE=true; i=$((i+1)) ;;
            --uninstall)      UNINSTALL=true; i=$((i+1)) ;;
            --status)         STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)          set -x; i=$((i+1)) ;;
            # Nackter `--`-Trenner (`... " -- --update`). WICHTIG: hier das
            # ARRAY hochzählen, NICHT `shift`.
            --)               i=$((i+1)) ;;
            --help|-h)        print_help; exit 0 ;;
            *) die "Unbekannte Option: ${PARSE_ARGS[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done
    validate_args
}

val() {
    # Wert einer Option aus PARSE_ARGS in REPLY legen; fehlt er → Abbruch
    # (läuft in der Hauptshell, nicht in einer Subshell – die kann nicht sterben).
    local idx="$1" opt="$2"
    if (( idx >= ${#PARSE_ARGS[@]} )); then
        die "Option ${opt} braucht einen Wert"
    fi
    REPLY="${PARSE_ARGS[$idx]}"
}

print_help() {
    cat <<'EOF'
🔧 torq – Proxmox-Installer (Wartungs-Logbuch, app-torq/torq)

Installation:   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Torq-VehicleServer/main/install/torq.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 214):
  --id ID            Container-ID (Default: nächste freie ID)
  --hostname NAME    Container-Hostname (Default: torq)
  --storage NAME     Storage für rootfs (Default: automatisch – Thin-Pools vor
                     dir-Storages, z. B. local-lvm statt local)
  --rootfs GB        Disk-Größe (Default: 8, mindestens 4)
  --cores N          vCPUs (Default: 1)
  --memory MB        RAM (Default: 1024, mindestens 512)
  --swap MB          Swap (Default: 512)
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR          Statt DHCP, z. B. 192.168.178.50/24 (+ --gateway 192.168.178.1)
                     Empfohlen (oder DHCP-Reservierung), damit die URL stabil bleibt.
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort (Default: automatisch generiert)
  --sshkey PFAD      Public-Key-Datei oder URL – ssh-key-Login als root im CT
  --port PORT        torq-Port (Default: 8080)
  --version V        Image-Pin (Default: latest; z. B. 1.35.0 oder v1.35.0)
  --ocr              OCR-Image-Variante nutzen (:latest-ocr bzw. :VERSION-ocr,
                     tesseract eng+deu) und TORQ_OCR=true setzen
  --url URL          Öffentliche Basis-URL (TORQ_BASE_URL), z. B.
                     https://torq.example.com (leer = LAN-Betrieb; 'auto' entfernt sie)
  --tz ZONE          Zeitzone für Erinnerungen (Default: Europe/Berlin)
  --backup-interval D  Automatische Backups im Betrieb (Default: 24h; mind. 1h
                     bzw. 60m; 'off' oder '0' schaltet sie aus)
  --backup-keep N    Wie viele Backup-Archive behalten werden (Default: 7)
  --admin-user NAME  torq-Admin-Benutzername (Default: admin; 3–32 Zeichen:
                     A–Z, a–z, 0–9, . _ -)
  --admin-password PW  torq-Admin-Passwort (Default: zufällig generiert, mind.
                     10 Zeichen). Beim Installieren wird das Admin-Konto
                     automatisch angelegt und am Ende angezeigt (Update legt es
                     nur an, solange die Ersteinrichtung noch offen ist).
  --force            Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y         Rückfragen überspringen
  --update           torq im bestehenden Container aktualisieren (.env + Daten bleiben)
  --uninstall        Container stoppen und löschen (ALLE Daten gehen verloren!)
  --status           Status anzeigen
  --debug            Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug
EOF
}

validate_port() { # WERT OPTION
    local p="$1" opt="$2"
    if ! [[ "$p" =~ ^[0-9]+$ ]] || [[ "$p" -lt 1 || "$p" -gt 65535 ]]; then
        die "Ungültiger Port für ${opt}: '$p' (1–65535 erwartet)"
    fi
}

validate_args() {
    validate_port "$UI_PORT" "--port"
    for p in "$CT_ROOTFS" "$CT_CORES" "$CT_MEMORY" "$CT_SWAP"; do
        if ! [[ "$p" =~ ^[0-9]+$ ]]; then
            die "Ungültiger Zahlenwert: '$p'"
        fi
    done
    if [[ "$CT_ROOTFS" -lt 4 ]]; then
        die "--rootfs: mindestens 4 GB (Docker + Image + Daten)."
    fi
    if [[ "$CT_CORES" -lt 1 ]]; then
        die "--cores: mindestens 1."
    fi
    if [[ "$CT_MEMORY" -lt 512 ]]; then
        die "--memory: mindestens 512 MB (Docker + torq)."
    fi
    if ! [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]]; then
        die "Ungültiger Hostname: '$CT_HOSTNAME' (kleinbuchstaben, Ziffern, Bindestrich)"
    fi
    if [[ -n "$CT_ID" ]] && ! [[ "$CT_ID" =~ ^[0-9]+$ && "$CT_ID" -ge 100 ]]; then
        die "Ungültige CT-ID: '$CT_ID' (ab 100)"
    fi
    if [[ -n "$CT_IP" && "$CT_IP" != "dhcp" ]]; then
        if ! [[ "$CT_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]]; then
            die "--ip: erwartet dhcp oder CIDR wie 192.168.178.50/24 – erhalten: '$CT_IP'"
        fi
        if [[ -n "$CT_GATEWAY" ]] && ! [[ "$CT_GATEWAY" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
            die "--gateway: erwartet IPv4 wie 192.168.178.1 – erhalten: '$CT_GATEWAY'"
        fi
    fi
    if [[ -n "$CT_GATEWAY" && "$CT_IP" == "dhcp" ]]; then
        die "--gateway braucht eine statische --ip (z. B. --ip 192.168.178.50/24)."
    fi
    # Image-Pin: Versionsnummern der Images tragen KEIN „v“ (ghcr: 1.35.0).
    IMAGE_TAG="${IMAGE_TAG#v}"
    if ! [[ "$IMAGE_TAG" =~ ^[0-9A-Za-z._-]+$ ]]; then
        die "Ungültiger Image-Pin: '$IMAGE_TAG' (erwartet z. B. latest oder 1.35.0)"
    fi
    if [[ "$OCR" == "1" && "$IMAGE_TAG" != *-ocr ]]; then
        IMAGE_TAG="${IMAGE_TAG}-ocr"
    fi
    # Feste öffentliche URL: http(s)://… ohne Leerzeichen, Anführungszeichen.
    if [[ "$URL_MODE" == "set" ]]; then
        BASE_URL="${BASE_URL%/}"
        if [[ "$BASE_URL" != http://* && "$BASE_URL" != https://* ]]; then
            die "--url muss mit http:// oder https:// beginnen (oder 'auto' zum Entfernen) – erhalten: '$BASE_URL'"
        fi
        if ! [[ "$BASE_URL" =~ ^https?://[A-Za-z0-9._:/@%+-]+$ ]]; then
            die "--url enthält ungültige Zeichen: '$BASE_URL'"
        fi
    fi
    if ! [[ "$TORQ_TZ" =~ ^[A-Za-z][A-Za-z0-9_+/-]*$ ]]; then
        die "Ungültige Zeitzone: '$TORQ_TZ' (z. B. Europe/Berlin)"
    fi
    if [[ "$BACKUP_INTERVAL" == "off" || "$BACKUP_INTERVAL" == "0" ]]; then
        BACKUP_INTERVAL="0"
    elif [[ "$BACKUP_INTERVAL" =~ ^([0-9]+)h$ ]]; then
        if (( BASH_REMATCH[1] < 1 )); then
            die "--backup-interval: mindestens 1h (oder 'off') – erhalten: '$BACKUP_INTERVAL'"
        fi
    elif [[ "$BACKUP_INTERVAL" =~ ^([0-9]+)m$ ]]; then
        if (( BASH_REMATCH[1] < 60 )); then
            die "--backup-interval: mindestens 60m (oder z. B. 24h, 'off') – erhalten: '$BACKUP_INTERVAL'"
        fi
    else
        die "--backup-interval: erwartet z. B. 24h, 12h, 90m oder off – erhalten: '$BACKUP_INTERVAL'"
    fi
    if ! [[ "$BACKUP_KEEP" =~ ^[0-9]+$ ]] || [[ "$BACKUP_KEEP" -lt 1 ]]; then
        die "--backup-keep: ganze Zahl ≥ 1 erwartet – erhalten: '$BACKUP_KEEP'"
    fi
    if ! [[ "$ADMIN_USER" =~ ^[A-Za-z0-9._-]{3,32}$ ]]; then
        die "--admin-user: 3–32 Zeichen aus A–Z, a–z, 0–9, Punkt, Unterstrich, Bindestrich erwartet – erhalten: '$ADMIN_USER'"
    fi
    if [[ -n "$ADMIN_PASSWORD" ]]; then
        if (( ${#ADMIN_PASSWORD} < 10 )); then
            die "--admin-password: mindestens 10 Zeichen (torq-Regel) – erhaltene Länge: ${#ADMIN_PASSWORD}"
        fi
        if (( ${#ADMIN_PASSWORD} > 128 )); then
            die "--admin-password: höchstens 128 Zeichen"
        fi
        if [[ "$ADMIN_PASSWORD" == *$'\n'* || "$ADMIN_PASSWORD" == *$'\r'* ]]; then
            die "--admin-password: darf keine Zeilenumbrüche enthalten"
        fi
    fi
}

generate_admin_password() {
    # 16 Zeichen A–Z a–z 0–9 – ohne Sonderzeichen, damit es sich am Ende der
    # Installation leicht abtippen lässt (torq verlangt mindestens 10 Zeichen).
    local pw=""
    if command -v openssl >/dev/null 2>&1; then
        pw=$(openssl rand -base64 48 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 16 || true)
    fi
    if (( ${#pw} < 12 )); then
        pw="Torq$(date +%s)Ab7"
    fi
    printf '%s' "$pw"
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle Werte kommen als Umgebungsvariablen via `pct exec -- env …` in den
# Container. Das vermeidet Escaping-Gruben komplett.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# torq In-Container-Setup (idempotent – sicher für Update & Re-Run)
# Variablen via env: APP_DIR, IMAGE, IMAGE_MODE, OCR, TORQ_PORT, PORT_MODE,
#   TORQ_TZ, TZ_MODE, BASE_URL, URL_MODE, BACKUP_INTERVAL,
#   BACKUP_INTERVAL_MODE, BACKUP_KEEP, BACKUP_KEEP_MODE, ARCHIVE_URL,
#   INSTALLER_VERSION, UPDATE_MODE, ADMIN_CREATE, ADMIN_USER,
#   ADMIN_PASSWORD, ADMIN_DISPLAY_NAME
# =============================================================================
# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C   # verhindert perl/locale-Warnungen im frischen Debian-CT
# PATH nur ERGÄNZEN (nie überschreiben): /usr/local/bin ist im pct-exec-PATH
# nicht garantiert.
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin"

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt (env)}"
: "${IMAGE:?IMAGE fehlt (env)}"
: "${TORQ_PORT:?TORQ_PORT fehlt (env)}"
: "${TORQ_TZ:?TORQ_TZ fehlt (env)}"
: "${ARCHIVE_URL:?ARCHIVE_URL fehlt (env)}"
: "${INSTALLER_VERSION:?INSTALLER_VERSION fehlt (env)}"
IMAGE_MODE="${IMAGE_MODE:-set}"
OCR="${OCR:-0}"
PORT_MODE="${PORT_MODE:-set}"
TZ_MODE="${TZ_MODE:-set}"
BASE_URL="${BASE_URL:-}"
URL_MODE="${URL_MODE:-keep}"
BACKUP_INTERVAL="${BACKUP_INTERVAL:-24h}"
BACKUP_INTERVAL_MODE="${BACKUP_INTERVAL_MODE:-set}"
BACKUP_KEEP="${BACKUP_KEEP:-7}"
BACKUP_KEEP_MODE="${BACKUP_KEEP_MODE:-set}"
UPDATE_MODE="${UPDATE_MODE:-0}"
ADMIN_CREATE="${ADMIN_CREATE:-0}"
ADMIN_USER="${ADMIN_USER:-admin}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
ADMIN_DISPLAY_NAME="${ADMIN_DISPLAY_NAME:-Administrator}"
DATA_DIR="${APP_DIR}/data"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
ENV_FILE="${APP_DIR}/.env"
# Das Image läuft als nonroot (distroless UID/GID 65532) – der Bind-Mount
# ./data:/data muss ihm gehören.
DATA_UID=65532
DATA_GID=65532

echo ">>> Resolver-Dateien lesbar für den apt-Sandbox-Benutzer _apt stellen (getent-ok/apt-tot-Grube) ..."
chmod 0644 /etc/resolv.conf /etc/hosts /etc/hostname 2>/dev/null || true

apt_update() {
    # apt lädt als Benutzer _apt – kann der die Resolver-Dateien nicht lesen,
    # stirbt apt trotz funktionierendem DNS. Dann: Sandbox ab, erneut.
    if ! apt-get update -qq; then
        warn "apt-get update fehlgeschlagen – schalte die apt-Sandbox ab und versuche es erneut"
        mkdir -p /etc/apt/apt.conf.d
        echo 'APT::Sandbox::User "root";' > /etc/apt/apt.conf.d/99torq-sandbox
        apt-get update -qq || return 1
    fi
}

echo ">>> curl sicherstellen (nacktes Debian-Template hat KEIN curl) ..."
apt_update || die "apt-get update schlägt auch mit abgeschalteter Sandbox fehl.\n  Debug: pct enter <CT> && apt-get update && cat /etc/resolv.conf"
if ! command -v curl >/dev/null 2>&1; then
    apt-get install -y -qq curl ca-certificates >/dev/null \
        || die "curl lässt sich nicht installieren.\n  Debug: pct enter <CT> && apt-get install curl"
fi
command -v curl >/dev/null 2>&1 || die "curl fehlt nach apt-get install."
ok "curl vorhanden"

echo ">>> DNS festschreiben (DHCP-DNS des Netzes ist unzuverlässig) ..."
# Der Host hat DNS geprüft (verify_ct_dns) und nötigenfalls Fallbacks gesetzt.
# Die übernommenen Nameserver bleiben nun fix: die DHCP-Lease darf resolv.conf
# bei Erneuerung nicht mehr überschreiben (Grube: DNS ging erst NACH Boot kaputt).
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# torq: resolv.conf nicht von DHCP überschreiben lassen\n# (DNS im LAN geändert? diese Datei entfernen und resolv.conf anpassen)\nmake_resolv_conf() { :; }\n' \
    > /etc/dhcp/dhclient-enter-hooks.d/no-dns
chmod 0644 /etc/resolv.conf /etc/hosts /etc/hostname 2>/dev/null || true

echo ">>> Basis-Pakete installieren ..."
apt-get install -y -qq curl ca-certificates >/dev/null \
    || die "Basis-Pakete lassen sich nicht installieren.\n  Debug: pct enter <CT> && apt-get install curl ca-certificates"
ok "Basis-Pakete vorhanden"

echo ">>> Docker installieren / prüfen ..."
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    echo "    lade get.docker.com ..."
    curl -fsSL --retry 3 --retry-delay 2 -o /tmp/get-docker.sh https://get.docker.com \
        || die "get.docker.com nicht ladbar.\n  Debug: pct enter <CT> && curl -fsSL https://get.docker.com | head"
    sh /tmp/get-docker.sh || die "Docker-Installation (get.docker.com) fehlgeschlagen.\n  Debug: pct enter <CT> && sh -x /tmp/get-docker.sh"
else
    echo "    Docker bereits vorhanden: $(docker --version 2>/dev/null || echo unbekannt)"
fi
command -v docker >/dev/null 2>&1 || die "docker fehlt nach der Installation (PATH: $PATH).\n  Debug: pct enter <CT> && ls -l /usr/bin/docker"
docker compose version >/dev/null 2>&1 || die "docker compose (v2-Plugin) fehlt – get.docker.com hätte es installieren müssen.\n  Debug: ls /usr/libexec/docker/cli-plugins/"
systemctl enable docker >/dev/null 2>&1 || true
if ! docker info >/dev/null 2>&1; then
    systemctl start docker
    for _ in $(seq 1 30); do
        if docker info >/dev/null 2>&1; then break; fi
        sleep 1
    done
    docker info >/dev/null 2>&1 || die "Docker-Daemon startet nicht.\n  Debug: journalctl -u docker -e"
fi
ok "Docker bereit: $(docker --version 2>/dev/null | head -1)"

echo ">>> Stack-Dateien aus dem Repository laden (${ARCHIVE_URL}) ..."
# GitHub-first: Compose und Unit kommen als Archiv aus diesem Repo (gleicher
# Ref wie der Installer).
SRC="$(mktemp -d /tmp/torq-src.XXXXXX)"
fetch() { # URL OUTFILE – mit Retry
    curl -fsSL --proto-redir =https --retry 3 --retry-delay 2 -o "$2" "$1"
}
fetch "$ARCHIVE_URL" "$SRC/repo.tar.gz" \
    || die "Repository-Archiv nicht ladbar (${ARCHIVE_URL}).\n  Debug: pct enter <CT> && curl -fsSL --proto-redir =https --retry 3 -o /tmp/repo.tar.gz ${ARCHIVE_URL}\n  Prüfen: existiert das Repo/der Ref? DNS im Container? (getent hosts github.com)"
tar -xzf "$SRC/repo.tar.gz" -C "$SRC" --strip-components=1 \
    || die "Repository-Archiv lässt sich nicht entpacken.\n  Debug: ls -l $SRC/repo.tar.gz"
for f in deploy/docker-compose.yml deploy/torq.service; do
    if [[ ! -f "$SRC/$f" ]]; then
        die "Repository-Archiv unvollständig: $f fehlt."
    fi
done
ok "Stack-Dateien geladen"

echo ">>> Stack-Dateien installieren (${APP_DIR}) ..."
install -d -m 0755 "$APP_DIR"
install -d -m 0750 "$DATA_DIR"
chown -R "${DATA_UID}:${DATA_GID}" "$DATA_DIR" \
    || die "Datenverzeichnis ${DATA_DIR} lässt sich nicht auf ${DATA_UID}:${DATA_GID} umstellen.\n  Debug: pct enter <CT> && ls -ld $DATA_DIR"
install -o root -g root -m 0644 "$SRC/deploy/docker-compose.yml" "$COMPOSE_FILE"
install -o root -g root -m 0644 "$SRC/deploy/torq.service" /etc/systemd/system/torq.service

# ── .env erzeugen (idempotent) ────────────────────────────────────────────
# dotenv_set: KEY VALUE – ersetzt vorhandene Zeile oder hängt an (idempotent).
touch "$ENV_FILE"
chmod 600 "$ENV_FILE"
if [[ -s "$ENV_FILE" && -n "$(tail -c 1 "$ENV_FILE")" ]]; then
    printf '\n' >> "$ENV_FILE"   # Datei ohne Zeilenende -> sonst klebt der nächste Eintrag dran
fi
dotenv_set() {
    local key="$1" value="$2" found=0 line
    local tmp="${ENV_FILE}.tmp.$$"
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "$key"=*) printf '%s=%s\n' "$key" "$value"; found=1 ;;
            *)         printf '%s\n' "$line" ;;
        esac
    done < "$ENV_FILE" > "$tmp"
    if [[ "$found" -eq 0 ]]; then
        printf '%s=%s\n' "$key" "$value" >> "$tmp"
    fi
    chmod 600 "$tmp"
    mv -f "$tmp" "$ENV_FILE"
}
dotenv_set_if_missing() { # KEY VALUE
    if ! grep -q "^$1=" "$ENV_FILE"; then
        printf '%s=%s\n' "$1" "$2" >> "$ENV_FILE"
    fi
}
get_env_from_file() { # KEY – Wert aus .env (leer = fehlt)
    sed -n "s/^$1=//p" "$ENV_FILE" 2>/dev/null | tail -n 1 || true
}

echo ">>> .env schreiben (Update lässt eigene Werte stehen) ..."
if [[ "$PORT_MODE" == "set" ]]; then
    dotenv_set TORQ_PORT "${TORQ_PORT}"
else
    dotenv_set_if_missing TORQ_PORT "8080"
fi
CHECK_PORT="$(get_env_from_file TORQ_PORT)"
if ! [[ "$CHECK_PORT" =~ ^[0-9]+$ ]]; then
    CHECK_PORT="8080"
fi
if [[ "$IMAGE_MODE" == "set" ]]; then
    dotenv_set TORQ_IMAGE "${IMAGE}"
else
    dotenv_set_if_missing TORQ_IMAGE "${IMAGE}"
fi
if [[ "$OCR" == "1" ]]; then
    dotenv_set TORQ_OCR "true"
else
    dotenv_set_if_missing TORQ_OCR "false"
fi
if [[ "$TZ_MODE" == "set" ]]; then
    dotenv_set TORQ_TZ "${TORQ_TZ}"
else
    dotenv_set_if_missing TORQ_TZ "Europe/Berlin"
fi
case "$URL_MODE" in
    set)  dotenv_set TORQ_BASE_URL "${BASE_URL}" ;;
    auto) dotenv_set TORQ_BASE_URL "" ;;
    keep) dotenv_set_if_missing TORQ_BASE_URL "" ;;
esac
dotenv_set_if_missing TORQ_TRUSTED_PROXIES ""
if [[ "$BACKUP_INTERVAL_MODE" == "set" ]]; then
    dotenv_set TORQ_BACKUP_INTERVAL "${BACKUP_INTERVAL}"
else
    dotenv_set_if_missing TORQ_BACKUP_INTERVAL "24h"
fi
if [[ "$BACKUP_KEEP_MODE" == "set" ]]; then
    dotenv_set TORQ_BACKUP_KEEP "${BACKUP_KEEP}"
else
    dotenv_set_if_missing TORQ_BACKUP_KEEP "7"
fi
chmod 600 "$ENV_FILE"
ok ".env bereit (TORQ_IMAGE=$(get_env_from_file TORQ_IMAGE), Port ${CHECK_PORT})"

echo ">>> Compose-Konfiguration prüfen ..."
docker compose -f "$COMPOSE_FILE" config -q \
    || die "docker compose config meldet Fehler (Compose-Datei/.env prüfen).\n  Debug: cd $APP_DIR && docker compose config"

echo ">>> Docker-Image ziehen ($(get_env_from_file TORQ_IMAGE)) ..."
pull_ok=0
for attempt in 1 2 3; do
    if docker compose -f "$COMPOSE_FILE" pull; then
        pull_ok=1
        break
    fi
    echo "    Pull-Versuch ${attempt}/3 fehlgeschlagen – warte 10 s und retry ..."
    sleep 10
done
if [[ "$pull_ok" -ne 1 ]]; then
    die "docker compose pull nach 3 Versuchen fehlgeschlagen.\n  Debug: cd $APP_DIR && docker compose pull\n  (Exit 137 = OOM/externer Kill: CT-RAM erhöhen, z. B. --memory 2048)"
fi
ok "Image gepullt"

echo ">>> systemd-Unit aktivieren und Stack starten ..."
systemctl daemon-reload
systemctl enable docker >/dev/null 2>&1 || true
systemctl enable torq >/dev/null 2>&1 || true
# restart statt start: bei --update sollen geänderte Compose-Datei/.env/Image
# greifen. Die Unit (Type=oneshot) zieht den Stack hoch und wartet auf healthy.
systemctl restart torq \
    || die "Service torq startet nicht.\n  Debug: systemctl status torq; journalctl -u torq -e -n 50"

# ── Warten auf Bereitschaft ────────────────────────────────────────────────
wait_http() { # URL VERSUCHE PAUSE_S – 2xx/3xx nötig (zählt Versuche statt Uhrzeit)
    local url="$1" tries="$2" pause="$3" i="" code
    for (( i=0; i<tries; i++ )); do
        code=$(curl -s -o /dev/null --max-time 4 -L -w '%{http_code}' "$url" || true)
        if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
            return 0
        fi
        sleep "$pause"
    done
    return 1
}

echo ">>> Warte auf torq (http://127.0.0.1:${CHECK_PORT}/healthz) ..."
# 80 × 3 s = rund 4 Minuten: torq startet in Sekunden, nach einem Reboot mit
# langsamer Platte darf es länger dauern.
if ! wait_http "http://127.0.0.1:${CHECK_PORT}/healthz" 80 3; then
    die "torq antwortet nicht (Health-Check nach rund 240 s fehlgeschlagen).\n  Debug: docker compose -f $COMPOSE_FILE ps -a && docker compose -f $COMPOSE_FILE logs --tail 60 torq"
fi
HEALTH_BODY="$(curl -fsS --max-time 5 "http://127.0.0.1:${CHECK_PORT}/healthz" 2>/dev/null || true)"
if ! grep -q '"status": *"ok"' <<< "$HEALTH_BODY"; then
    die "Health-Endpunkt liefert nicht status=ok.\n  Debug: curl -s http://127.0.0.1:${CHECK_PORT}/healthz"
fi
if ! wait_http "http://127.0.0.1:${CHECK_PORT}/" 20 3; then
    die "torq-Web-UI antwortet nicht auf /.\n  Debug: curl -sI http://127.0.0.1:${CHECK_PORT}/ && docker compose -f $COMPOSE_FILE logs --tail 40 torq"
fi
ok "torq antwortet (Health + Web-UI auf Port ${CHECK_PORT})"

# ── Ersteinrichtung: Administrator-Konto automatisch anlegen ───────────────
# Damit das Passwort am Ende der Installation angezeigt werden kann, legt der
# Installer das erste Admin-Konto über die öffentliche Setup-API an, solange
# die Ersteinrichtung offen ist. Bei Updates auf bereits eingerichteten
# Instanzen bleibt das bestehende Konto unangetastet.
if [[ "$ADMIN_CREATE" == "1" ]]; then
    echo ">>> Administrator-Konto anlegen ..."
    if [[ -z "$ADMIN_PASSWORD" ]]; then
        die "ADMIN_PASSWORD fehlt (Installer-Fehler)."
    fi
    SETUP_STATUS="$(curl -fsS --max-time 5 "http://127.0.0.1:${CHECK_PORT}/api/v1/setup/status" 2>/dev/null || true)"
    if grep -q '"setup_required": *true' <<< "$SETUP_STATUS"; then
        # JSON-Escaping für Backslash und Anführungszeichen (das Passwort darf
        # Sonderzeichen enthalten; der Benutzername ist per Regex unkritisch).
        jesc() {
            local s="$1"
            s="${s//\\/\\\\}"
            s="${s//\"/\\\"}"
            printf '%s' "$s"
        }
        SETUP_BODY="$(printf '{"username":"%s","password":"%s","display_name":"%s"}' \
            "$ADMIN_USER" "$(jesc "$ADMIN_PASSWORD")" "$(jesc "$ADMIN_DISPLAY_NAME")")"
        SETUP_OUT="$(mktemp /tmp/torq-setup.XXXXXX)"
        SETUP_CODE="$(curl -s -o "$SETUP_OUT" -w '%{http_code}' --max-time 15 \
            -X POST -H 'Content-Type: application/json' -H 'X-Torq-Request: 1' \
            --data "$SETUP_BODY" "http://127.0.0.1:${CHECK_PORT}/api/v1/setup" || true)"
        if [[ "$SETUP_CODE" != "201" ]]; then
            die "Administrator-Konto '${ADMIN_USER}' konnte nicht angelegt werden (HTTP ${SETUP_CODE:-000}): $(cat "$SETUP_OUT" 2>/dev/null)\n  Debug: curl -s http://127.0.0.1:${CHECK_PORT}/api/v1/setup/status"
        fi
        rm -f "$SETUP_OUT"
        printf 'created\n' > "${APP_DIR}/.admin-setup"
        chmod 600 "${APP_DIR}/.admin-setup"
        ok "Administrator-Konto '${ADMIN_USER}' angelegt"
    else
        printf 'existing\n' > "${APP_DIR}/.admin-setup"
        chmod 600 "${APP_DIR}/.admin-setup"
        echo "    Ersteinrichtung bereits abgeschlossen – bestehendes Admin-Konto bleibt unverändert."
    fi
fi

echo ">>> Aufräumen ..."
rm -rf "$SRC" /tmp/get-docker.sh

echo ">>> Setup abgeschlossen (Update-Modus ${UPDATE_MODE}, Installer v${INSTALLER_VERSION})."
INNEREOF
}

run_inner_setup() {
    local ct_id="$1" update_mode="0"
    local port_mode="set" image_mode="set" tz_mode="set" bi_mode="set" bk_mode="set"
    if $UPDATE; then
        update_mode="1"
        ((PORT_SET)) || port_mode="keep"
        ((VERSION_SET)) || image_mode="keep"
        ((TZ_SET)) || tz_mode="keep"
        ((BACKUP_INTERVAL_SET)) || bi_mode="keep"
        ((BACKUP_KEEP_SET)) || bk_mode="keep"
        # --ocr ohne --version soll das Image wechseln (set), auch wenn VERSION_SET=0:
        if [[ "$OCR" == "1" ]]; then
            image_mode="set"
        fi
    fi
    header "⚙️  Richte torq im Container $ct_id ein"
    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    # Variablen via env in den Container (kein Expansion-Heredoc → keine
    # Escaping-Gruben). set -o pipefail: ein Crash im Inner-Script darf nicht
    # durch `tee` maskiert werden.
    pct exec "$ct_id" -- env \
        APP_DIR="$APP_DIR" IMAGE="$IMAGE_REPO:$IMAGE_TAG" IMAGE_MODE="$image_mode" OCR="$OCR" \
        TORQ_PORT="$UI_PORT" PORT_MODE="$port_mode" \
        TORQ_TZ="$TORQ_TZ" TZ_MODE="$tz_mode" \
        BASE_URL="$BASE_URL" URL_MODE="$URL_MODE" \
        BACKUP_INTERVAL="$BACKUP_INTERVAL" BACKUP_INTERVAL_MODE="$bi_mode" \
        BACKUP_KEEP="$BACKUP_KEEP" BACKUP_KEEP_MODE="$bk_mode" \
        ARCHIVE_URL="https://github.com/${REPO_OWNER}/${REPO_NAME}/archive/${REPO_REF}.tar.gz" \
        INSTALLER_VERSION="$INSTALLER_VERSION" UPDATE_MODE="$update_mode" \
        ADMIN_CREATE="${ADMIN_CREATE:-1}" ADMIN_USER="$ADMIN_USER" \
        ADMIN_PASSWORD="$ADMIN_PASSWORD" ADMIN_DISPLAY_NAME="$ADMIN_DISPLAY_NAME" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/torq-setup.log'
    # Hat der In-Container-Lauf das Admin-Konto neu angelegt? (Marker-Datei im
    # APP_DIR; "existing" bei bereits eingerichteten Instanzen)
    if [[ "${ADMIN_CREATE:-1}" == "1" ]]; then
        local admin_result=""
        admin_result=$( (pct exec "$ct_id" -- cat "${APP_DIR}/.admin-setup" 2>/dev/null || true) | tr -d '[:space:]' )
        if [[ "$admin_result" == "created" ]]; then
            ADMIN_CREATED=1
        else
            ADMIN_CREATED=0
        fi
    fi
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code="" port=""

    header "✅ Verifikation"

    # systemd-Service aktiv?
    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet torq 2>/dev/null; then
            ok "Service torq läuft (systemctl is-active)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Service torq läuft nicht.\n  Debug: pct exec $ct_id -- journalctl -u torq -e && pct exec $ct_id -- systemctl status torq"
        fi
        sleep 1
    done

    port=$(get_env_value "$ct_id" TORQ_PORT)
    if ! [[ "$port" =~ ^[0-9]+$ ]]; then
        port="$UI_PORT"
    fi

    # Health-Endpunkt + Web-UI im CT? (Grube: curl -w gibt bei Verbindungsfehler
    # bereits 000 aus – NIE zusätzlich || echo 000 anhängen, sonst falsch-positiv.)
    tries=0
    code="000"
    while true; do
        code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 4 -L -w '%{http_code}' \
               "http://127.0.0.1:${port}/healthz" || true)
        if [[ "$code" =~ ^[2][0-9][0-9]$ ]]; then
            ok "Health-Endpunkt antwortet im Container (HTTP ${code} auf Port ${port})"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Health-Endpunkt antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).\n  Debug: pct exec $ct_id -- docker compose -f ${APP_DIR}/docker-compose.yml logs --tail 50 torq"
        fi
        sleep 2
    done
    local health_body=""
    health_body=$(pct exec "$ct_id" -- curl -fsS --max-time 5 "http://127.0.0.1:${port}/healthz" 2>/dev/null || true)
    if grep -q '"status": *"ok"' <<< "$health_body"; then
        ok "Health-Endpunkt meldet status=ok"
    else
        die "Health-Endpunkt liefert nicht status=ok.\n  Debug: pct exec $ct_id -- curl -s http://127.0.0.1:${port}/healthz"
    fi

    tries=0
    code="000"
    while true; do
        code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 4 -L -w '%{http_code}' \
               "http://127.0.0.1:${port}/" || true)
        if [[ "$code" =~ ^[2][0-9][0-9]$ ]]; then
            ok "Web-UI antwortet im Container (HTTP ${code} auf Port ${port})"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Web-UI antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).\n  Debug: pct exec $ct_id -- curl -sI http://127.0.0.1:${port}/ && pct exec $ct_id -- docker compose -f ${APP_DIR}/docker-compose.yml logs --tail 40 torq"
        fi
        sleep 2
    done

    # Erreichbarkeit vom PROXMOX-HOST aus (die Nutzer-URL läuft über die CT-IP;
    # im CT-Loopback kann alles OK sein, während eine Firewall draußen blockt).
    local ct_ip="" host_code=""
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ct_ip" ]]; then
        host_code=$(curl -s -o /dev/null -L -w '%{http_code}' --max-time 5 \
                    "http://${ct_ip}:${port}/healthz" || true)
        if [[ "$host_code" == "200" ]]; then
            ok "Vom Host erreichbar: http://${ct_ip}:${port} (HTTP ${host_code})"
        else
            warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000} über http://${ct_ip}:${port})."
            info "Prüfe CT-Firewall (pct config $ct_id | grep -E 'net0|firewall') und Bridge-Setup."
        fi
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    local ct_id="$1"
    header "🔧 torq ist bereit!"

    local ct_ip="" port="" base_url="" image="" tz="" backup_iv="" backup_keep=""
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -z "$ct_ip" ]]; then
        ct_ip="<IP-ADRESSE>"
    fi
    port=$(get_env_value "$ct_id" TORQ_PORT)
    if ! [[ "$port" =~ ^[0-9]+$ ]]; then
        port="$UI_PORT"
    fi
    base_url=$(get_env_value "$ct_id" TORQ_BASE_URL)
    image=$(get_env_value "$ct_id" TORQ_IMAGE)
    tz=$(get_env_value "$ct_id" TORQ_TZ)
    backup_iv=$(get_env_value "$ct_id" TORQ_BACKUP_INTERVAL)
    backup_keep=$(get_env_value "$ct_id" TORQ_BACKUP_KEEP)
    local lan_url="http://${ct_ip}:${port}"
    local show_url="${base_url:-$lan_url}"
    local pending=0
    if setup_pending "$ct_id" "$port"; then
        pending=1
    fi

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🔧 torq:         ${show_url}${NC}"
    if [[ -n "$base_url" && "$base_url" != *"$ct_ip"* ]]; then
        echo -e "  ${GREEN}  🖧  Im LAN:       ${lan_url}${NC}"
    fi
    echo -e "  ${GREEN}  🐚 Terminal:      pct enter ${ct_id}${NC}"
    if [[ -n "${CT_PASSWORD:-}" ]]; then
        echo -e "  ${GREEN}  🔑 Root-PW:       ${CT_PASSWORD}${NC}"
    fi
    if [[ "${ADMIN_CREATED:-0}" == "1" && -n "${ADMIN_PASSWORD:-}" ]]; then
        echo -e "  ${GREEN}  👤 torq-Login:    ${ADMIN_USER} / ${ADMIN_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer:     v${INSTALLER_VERSION} (Upstream ${UPSTREAM_OWNER}/${UPSTREAM_REPO})${NC}"
    echo -e "  ${GREEN}  📦 Image:         ${image:-ghcr.io/app-torq/torq:latest}${NC}"
    echo -e "  ${GREEN}  🗄️  Daten:         ${APP_DIR}/data im CT (SQLite, Uploads, secret.key)${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"

    echo ""
    if [[ "${ADMIN_CREATED:-0}" == "1" ]]; then
        echo -e "  ${GREEN}${BOLD}✔ Einrichtung abgeschlossen – Administrator-Konto '${ADMIN_USER}' angelegt.${NC}"
        echo "  Benutzername: ${ADMIN_USER}"
        echo "  Passwort:     ${ADMIN_PASSWORD}"
        echo "  Bitte nach der ersten Anmeldung unter ${show_url} ändern."
    elif (( pending )); then
        echo -e "  ${YELLOW}${BOLD}⚠ Erster Aufruf – sofort Administrator-Konto anlegen!${NC}"
        echo "  torq hat KEIN Standard-Passwort und keinen Admin. Solange kein Administrator"
        echo "  existiert, kann JEDE Person, die ${show_url} erreicht, das Konto anlegen."
        echo "  Also direkt nach der Installation öffnen und das Admin-Konto erstellen."
    else
        echo -e "  ${GREEN}✔ Einrichtung abgeschlossen – Administrator-Konto vorhanden.${NC}"
        echo "  Anmeldung unter ${show_url} (Passwort wie bei der Einrichtung)."
    fi

    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    if [[ "${ADMIN_CREATED:-0}" == "1" ]]; then
        echo "  1. ${show_url} öffnen und mit Benutzer ${ADMIN_USER} / Passwort ${ADMIN_PASSWORD} anmelden."
    elif (( pending )); then
        echo "  1. ${show_url} öffnen und sofort das Administrator-Konto anlegen."
    else
        echo "  1. ${show_url} öffnen und anmelden."
    fi
    echo "  2. Fahrzeug/Garage einrichten, Serviceplan und Erinnerungen pflegen."
    echo "  3. Optional: Android-App torq-mobile (QR-Pairing unter Einstellungen →"
    echo "     Geräte) oder die Web-App als PWA installieren; REST-API unter /api/v1."
    echo "     Rückwärts-Proxy/HTTPS: --url https://torq.example.com (TORQ_BASE_URL),"
    echo "     für Proxy-IPs TORQ_TRUSTED_PROXIES in ${APP_DIR}/.env setzen."

    echo ""
    echo -e "  ${CYAN}Backups:${NC}"
    if [[ "$backup_iv" == "0" || -z "$backup_iv" ]]; then
        echo "  Automatische Backups sind AUS (TORQ_BACKUP_INTERVAL=0)."
    else
        echo "  Automatisch alle ${backup_iv} nach ${APP_DIR}/data/backups (behalte ${backup_keep:-7} Archive)."
    fi
    echo "  Archiv enthält SQLite-DB, Uploads und secret.key (ohne secret.key funktionieren"
    echo "  Authenticator-Codes nicht mehr). Im selben Volume liegend – regelmäßig wegsichern!"
    echo "  Manuell:   pct exec ${ct_id} -- docker exec torq /torq backup"
    echo "  Auf Host:  pct exec ${ct_id} -- docker exec torq /torq backup -o - > torq-backup.tar.gz"
    echo "  Backup aller Daten: pct backup ${ct_id} <storage>  bzw. vzdump ${ct_id}"
    echo "  Zeitzone ${tz:-Europe/Berlin} | Einstellungen: pct exec ${ct_id} -- nano ${APP_DIR}/.env"
    echo "  Nach .env-Änderung: pct exec ${ct_id} -- systemctl restart torq"

    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:      ${ONE_LINER} --status"
    echo "  Update:      ${ONE_LINER} --update"
    echo "  Deinstall:   ${ONE_LINER} --uninstall"
    echo "  Stack-Logs:  pct exec ${ct_id} -- docker compose -f ${APP_DIR}/docker-compose.yml logs -f"
    echo ""
    warn "Die Daten liegen in ${APP_DIR}/data im CT – --update erhält sie,"
    warn "--uninstall löscht sie. Für Backups: pct backup / vzdump."
    if ct_uses_dhcp "$ct_id"; then
        warn "CT hat DHCP – die URL ändert sich, wenn der Router eine neue IP vergibt;"
        warn "empfohlen: DHCP-Reservierung im Router (oder --ip), damit die URL stabil bleibt."
    fi
    warn "torq ist für LAN/VPN gedacht – Port ${port} nicht ungeschützt ins Internet"
    warn "stellen. Bei HTTPS über Reverse-Proxy --url setzen und TORQ_TRUSTED_PROXIES pflegen."
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "🔧 Installiere torq (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    # Bereits vorhanden?
    local existing
    existing=$(find_ct_id_by_hostname)
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            if ! $ASSUME_YES; then
                local answer=""
                warn "Container $existing ($CT_HOSTNAME) wird mit ALLEN Daten gelöscht."
                if ! read -r -t 60 -p "Wirklich neu aufsetzen? (ja/NEIN): " answer; then
                    die "Keine Bestätigung erhalten – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --force --yes"
                fi
                if [[ "$answer" != "ja" ]]; then
                    die "Abgebrochen – nichts gelöscht."
                fi
            fi
            warn "--force: stoppe und lösche Container $existing."
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        else
            die "Container $existing ($CT_HOSTNAME) existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen:  ${ONE_LINER} --force"
        fi
    fi
    if [[ -n "$CT_ID" ]]; then
        if pct status "$CT_ID" &>/dev/null || qm status "$CT_ID" &>/dev/null; then
            die "Die ID $CT_ID ist bereits vergeben.\n  Frei lassen (nächste freie ID) oder eine andere --id wählen."
        fi
    fi

    # Debian-Template sicherstellen (13 bevorzugt; Arch-Filter gegen Fremd-Arch!).
    header "🧱 Container-Template"
    local arch template="" t_arch tmpl_storage
    arch=$(host_arch)
    if [[ -z "$arch" ]]; then
        die "Host-Architektur $(uname -m) wird nicht unterstützt (amd64/arm64 erwartet)."
    fi
    info "Host-Architektur: $(uname -m) → Template-Suffix '${arch}'"
    tmpl_storage=$(find_template_storage)
    template=$(pveam list "$tmpl_storage" 2>/dev/null | pick_template "$arch")
    if [[ -z "$template" ]]; then
        info "Kein passendes Debian-12/13-Template (${arch}) auf '${tmpl_storage}' vorhanden – lade es herunter ..."
        pveam update
        template=$(pveam available --section system 2>/dev/null | pick_template "$arch")
        if [[ -z "$template" ]]; then
            die "Kein debian-12/13-standard-Template für ${arch} gefunden (pveam available leer?)."
        fi
        pveam download "$tmpl_storage" "$template"
    fi
    ok "Template: $tmpl_storage:$template"

    # Gegenprobe: geladenes Template muss zur Host-Architektur passen.
    t_arch="${template%.tar*}"      # debian-13-standard_13.6-1_amd64
    t_arch="${t_arch##*_}"          # amd64
    if [[ "$t_arch" != "$arch" ]]; then
        die "Template '${template}' passt nicht zur Host-Architektur ($(uname -m) → ${arch}).\n  Bitte ein ${arch}-Template bereitstellen: pveam available --section system | grep ${arch}"
    fi

    # Storage: automatisch (Thin-Pool vor dir) oder --storage
    header "💾 Storage"
    if [[ -z "$CT_STORAGE" ]]; then
        CT_STORAGE=$(detect_storage)
        if [[ -z "$CT_STORAGE" ]]; then
            die "Kein Storage für Container (rootdir) gefunden.\n  Übersicht: pvesm status   – dann: ${ONE_LINER} --storage NAME"
        fi
        info "Automatisch gewählt: ${CT_STORAGE} (Typ $(storage_type "$CT_STORAGE"))"
    fi
    if [[ "$(storage_type "$CT_STORAGE")" == "dir" ]]; then
        warn "Storage '${CT_STORAGE}' ist ein dir-Storage (liegt auf dem Dateisystem des Hosts,"
        warn "meist der Host-Root-Platte). Kein Thin-Pool (local-lvm/ZFS) gefunden –"
        warn "bei Bedarf: ${ONE_LINER} --storage local-lvm"
    fi
    if ! pvesm status 2>/dev/null | awk -v s="$CT_STORAGE" '$1==s {f=1} END {exit f ? 0 : 1}'; then
        die "Storage '$CT_STORAGE' existiert nicht auf diesem Host.\n  Übersicht: pvesm status"
    fi
    local free_mb
    free_mb=$(storage_free_mb "$CT_STORAGE")
    if [[ "$free_mb" -gt 0 && "$free_mb" -lt $(( CT_ROOTFS * 1024 )) ]]; then
        warn "Storage '${CT_STORAGE}' hat nur ~${free_mb} MB frei – ${CT_ROOTFS} GB angefragt."
    fi
    ok "Container-Disk: ${CT_STORAGE}, ${CT_ROOTFS} GB"

    # ID & Passwort
    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="torq-$(date +%s)"
        fi
    fi

    # Container anlegen
    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    if [[ -n "$CT_GATEWAY" ]]; then
        net0+=",gw=${CT_GATEWAY}"
    fi
    net0+=",firewall=0"
    local ssh_keys_args=()
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            if command -v curl >/dev/null 2>&1; then
                curl -fsSL --retry 3 -o "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" \
                    || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
            elif command -v wget >/dev/null 2>&1; then
                wget -q --tries=3 -O "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" \
                    || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
            else
                die "Weder curl noch wget vorhanden – SSH-Key-URL nicht ladbar.\n  curl/wget installieren oder --sshkey mit einer lokalen Datei nutzen."
            fi
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        if [[ ! -s "$TMP_DIR/sshkey.pub" ]]; then
            die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        fi
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
        ssh_keys_args=(--ssh-public-keys "$SSH_KEY_FILE")
    fi
    pct create "$CT_ID" "${tmpl_storage}:vztmpl/${template}" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged 1 \
        --features nesting=1,keyctl=1 \
        --onboot 1 \
        --start 1 \
        --password "$CT_PASSWORD" \
        "${ssh_keys_args[@]}"
    verify_ct_started "$CT_ID"

    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    ADMIN_CREATE=1
    if [[ -z "$ADMIN_PASSWORD" ]]; then
        ADMIN_PASSWORD=$(generate_admin_password)
    fi
    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary "$CT_ID"
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update torq (Image ziehen, .env + Daten bleiben erhalten)"

    local ct_id
    ct_id=$(resolve_ct_id)
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER}\n  Oder per ID:  ${ONE_LINER} --update --id <CT-ID>"
    fi
    CT_ID="$ct_id"

    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    # Admin nur anlegen, solange die Ersteinrichtung offen ist (entscheidet das
    # In-Container-Setup anhand von /api/v1/setup/status).
    ADMIN_CREATE=1
    if [[ -z "$ADMIN_PASSWORD" ]]; then
        ADMIN_PASSWORD=$(generate_admin_password)
    fi
    run_inner_setup "$ct_id"
    verify_installation "$ct_id"

    ok "Update abgeschlossen – Daten (${APP_DIR}/data) blieben erhalten."
    print_summary "$ct_id"
}

# ── CT finden (Hostname oder --id) ─────────────────────────────────────────
resolve_ct_id() {
    # Gibt die CT-ID zurück; leer, wenn nichts gefunden. --id gewinnt.
    if [[ -n "$CT_ID" ]]; then
        if pct status "$CT_ID" &>/dev/null; then
            echo "$CT_ID"
        else
            warn "Kein Container mit ID $CT_ID gefunden."
        fi
        return 0
    fi
    find_ct_id_by_hostname
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere torq"

    local ct_id
    ct_id=$(resolve_ct_id)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container $ct_id wird GESTOPPT und GELÖSCHT."
    warn "ALLE Daten gehen verloren: SQLite-DB, Uploads, secret.key, Backup-Archive (${APP_DIR}/data)."
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status torq"
    info "Installer-Version: v${INSTALLER_VERSION}"

    local ct_id
    ct_id=$(resolve_ct_id)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    pct list 2>/dev/null | awk -v id="$ct_id" '$1==id {print "Container:  " $1 " (" $2 ") – " $NF}'

    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Service/Stack/Web-UI ohne Start nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    local port=""
    port=$(get_env_value "$ct_id" TORQ_PORT)
    if ! [[ "$port" =~ ^[0-9]+$ ]]; then
        port="$UI_PORT"
    fi

    if pct exec "$ct_id" -- systemctl is-active --quiet torq 2>/dev/null; then
        ok "Service:    torq läuft (systemctl is-active)"
    else
        err "Service:    torq läuft NICHT"
        info "Logs:       pct exec $ct_id -- journalctl -u torq -e"
    fi

    # Stack-Zustand lockfrei (docker ps mit Compose-Label, kein compose-Lock)
    local ps_out=""
    ps_out=$(pct exec "$ct_id" -- docker ps -a --filter label=com.docker.compose.project=torq \
             --format '{{.Names}} {{.Status}}' 2>/dev/null || true)
    if [[ -n "$ps_out" ]]; then
        info "Stack:"
        while IFS= read -r line; do
            echo "    $line"
        done <<< "$ps_out"
        if grep -q 'exited\|dead\|restarting\|unhealthy' <<< "$ps_out"; then
            warn "           Achtung: Container nicht gesund – Logs: pct exec $ct_id -- docker compose -f ${APP_DIR}/docker-compose.yml logs --tail 50"
        fi
    else
        warn "Stack:      kein Container des Stacks gefunden (noch nie gestartet?)"
    fi

    # Health des Servers (Version, Status)
    local health_json="" ver="" status=""
    health_json=$(pct exec "$ct_id" -- curl -fsS --max-time 5 "http://127.0.0.1:${port}/healthz" 2>/dev/null || true)
    if [[ -n "$health_json" ]]; then
        ver=$(printf '%s' "$health_json" | sed -n 's/.*"version": *"\([^"]*\)".*/\1/p')
        status=$(printf '%s' "$health_json" | sed -n 's/.*"status": *"\([^"]*\)".*/\1/p')
        info "Server:     torq ${ver:-Version unbekannt} (Health: ${status:-unbekannt})"
    else
        warn "Server:     Health-Endpunkt antwortet nicht"
    fi

    # Konfiguration aus .env
    local img="" base="" backup_iv="" backup_keep="" tz=""
    img=$(get_env_value "$ct_id" TORQ_IMAGE)
    base=$(get_env_value "$ct_id" TORQ_BASE_URL)
    backup_iv=$(get_env_value "$ct_id" TORQ_BACKUP_INTERVAL)
    backup_keep=$(get_env_value "$ct_id" TORQ_BACKUP_KEEP)
    tz=$(get_env_value "$ct_id" TORQ_TZ)
    info "Image:      ${img:-ghcr.io/app-torq/torq:latest}"
    info "Port:       ${port}"
    info "Basis-URL:  ${base:-<leer – LAN-Betrieb>}"
    info "Zeitzone:   ${tz:-Europe/Berlin}"
    if [[ "$backup_iv" == "0" || -z "$backup_iv" ]]; then
        info "Backups:    automatisch aus"
    else
        info "Backups:    alle ${backup_iv}, behalte ${backup_keep:-7} (${APP_DIR}/data/backups)"
    fi

    local ip code=""
    ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ip" ]]; then
        code=$(curl -s -o /dev/null -L -w '%{http_code}' --max-time 5 \
               "http://${ip}:${port}/" || true)
        if [[ "$code" =~ ^[2][0-9][0-9]$ ]]; then
            ok "Web-UI:     http://${ip}:${port}  (HTTP ${code})"
        else
            warn "Web-UI:     HTTP-Code ${code:-unbekannt} von http://${ip}:${port}"
        fi
        code=$(curl -s -o /dev/null -L -w '%{http_code}' --max-time 5 \
               "http://${ip}:${port}/healthz" || true)
        if [[ "$code" == "200" ]]; then
            ok "Health:     http://${ip}:${port}/healthz  (HTTP ${code})"
        else
            warn "Health:     HTTP-Code ${code:-unbekannt} von http://${ip}:${port}/healthz"
        fi
    else
        warn "Container hat keine IP (läuft er?)."
    fi
    if setup_pending "$ct_id" "$port"; then
        info "Hinweis:    Solange kein Administrator existiert, kann jeder die Ersteinrichtung"
        info "            unter http://${ip:-<IP>}:${port} übernehmen – Konto sofort anlegen."
    else
        info "Einrichtung: Administrator vorhanden – Anmeldung unter http://${ip:-<IP>}:${port}."
    fi
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
