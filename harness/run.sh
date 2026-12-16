#!/usr/bin/env bash
# =============================================================================
#  🧪 Torq-VehicleServer – Mock-Harness
#  Testet install/torq.sh End-to-End gegen eine gemockte Proxmox-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/pvesh/pveam/pvesm/qm/curl/apt-get/docker/systemctl/install/chown
#     als Mocks (Fakebin), echte Binaries per Symlink (env -i gegen Profil-Grep)
#   - Inner-Script läuft ECHT (Pfade auf Mock-Root umgeschrieben, Docker &
#     systemctl gemockt) – inkl. Bootstrap (nacktes Debian: kein curl, kein
#     docker → apt "installiert" beides), GitHub-first-Archivdownload,
#     .env idempotent, Compose-Validierung, systemd-Unit, Health-Warte.
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
SCRIPT="$ROOT/install/torq.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }
command -v unshare >/dev/null 2>&1 || { echo "✘ unshare fehlt (util-linux)"; exit 1; }

MK=$(mktemp -d /tmp/torq-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
cleanup() {
    if [[ "$KEEP" == "1" ]]; then
        echo "(Behalten: $MK)"
    else
        rm -rf "$MK"
    fi
}
trap cleanup EXIT

HS="$MK/state"                 # Mock-Status (ct_list, Calls, Hebel)
HOSTBIN="$MK/bin-host"         # Mocks für das HOST-Script
INNERBIN="$MK/bin-inner"       # Mocks für pct-exec (im CT)
CASES="$MK/cases"
MOCKROOT="$MK/mockroot"        # Wurzel für umgeschriebene CT-Pfade
mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" "$MOCKROOT" "$MK/fixtures"

CT_IP="10.120.5.42"
echo "$CT_IP" > "$HS/ct_ip"
: > "$HS/ct_list"                       # Zeilen: "VMID Status Name" (Name = letztes Feld)
echo "x86_64" > "$HS/host_arch"          # Host-Architektur (uname-Mock)

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""; N=0

pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

t()    { N=$((N+1)); CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.$(printf %02d $N).XXXXXX"); KEEP_CASE="${HARNESS_CASE:-0}"; if [[ "$KEEP_CASE" != "0" && "$KEEP_CASE" != "$N" ]]; then SKIP_CASE=1; else SKIP_CASE=0; fi; }
assert_exit() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
    else fail "exit=$got, erwartet $want"; fi
}
assert_out() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_out_re() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
    if /bin/grep -qE -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe matcht: $1"
    else fail "Ausgabe matcht NICHT: $1"; fi
}
assert_no_out() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht: $1"; fi
}
assert_file() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
    if [[ -f "$1" ]]; then pass "Datei: ${1#$MOCKROOT}"
    else fail "Datei fehlt: ${1#$MOCKROOT}"; fi
}
assert_dir() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
    if [[ -d "$1" ]]; then pass "Verzeichnis: ${1#$MOCKROOT}"
    else fail "Verzeichnis fehlt: ${1#$MOCKROOT}"; fi
}
assert_no_file() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
    if [[ -f "$1" ]]; then fail "Datei existiert (sollte nicht): ${1#$MOCKROOT}"
    else pass "Datei fehlt (korrekt): ${1#$MOCKROOT}"; fi
}
assert_fcontains() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "${1#$MOCKROOT} enthält: $2"
    else fail "${1#$MOCKROOT} enthält NICHT: $2"; fi
}
assert_fregex() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
    if [[ -f "$1" ]] && /bin/grep -qE -- "$2" "$1"; then pass "${1#$MOCKROOT} matcht: $2"
    else fail "${1#$MOCKROOT} matcht NICHT: $2"; fi
}
assert_no_fcontains() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "${1#$MOCKROOT} enthält (sollte nicht): $2"
    else pass "${1#$MOCKROOT} enthält nicht (korrekt): $2"; fi
}
assert_calls() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0 # COUNT needle im Host-Call-Log (pct/pvesh/pveam/pvesm/systemctl/chown)
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_no_calls() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
    local needle="$1" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -eq 0 ]]; then pass "keine Calls: $needle"
    else fail "Calls (sollten nicht): $needle ($got)"; fi
}
assert_docker() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0 # COUNT needle im Docker-Call-Log (auch aus dem Inner)
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/docker_calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Docker-Calls ≥$want: $needle (ist $got)"
    else fail "Docker-Calls <$want: $needle (ist $got)"; fi
}
assert_no_docker() {
    [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
    local needle="$1" got
    got=$(/bin/grep -cF -- "$needle" "$HS/docker_calls.log" 2>/dev/null || true)
    if [[ "$got" -eq 0 ]]; then pass "keine Docker-Calls: $needle"
    else fail "Docker-Calls (sollten nicht): $needle ($got)"; fi
}

reset_state() { # frischer CT-Zustand für den nächsten Case
    : > "$HS/ct_list"; : > "$HS/calls.log"; : > "$HS/docker_calls.log"
    rm -f "$HS"/ct_*.status "$HS"/ct_*.create "$HS"/ct_*.hostname "$HS"/ct_*.dhcp \
          "$HS"/*_fail "$HS"/*_down "$HS"/no_ip "$HS"/no_hostname_ip "$HS"/exec_fail \
          "$HS"/create_spawn_fail "$HS"/stack_up "$HS"/health_down \
          "$HS"/docker_active "$HS"/torq_active "$HS"/enabled_units "$HS"/getent_count
    # Persistente Fixture-Flags, die kein "*_fail"/"*_down"-Muster treffen:
    rm -f "$HS"/pveam_empty "$HS"/template_downloaded "$HS"/nextid "$HS"/pvesm_fail \
          "$HS"/no_thin "$HS"/ps_empty "$HS"/torq_down "$HS"/apt_update_fail \
          "$HS"/apt_update_fail_count "$HS"/low_space "$HS"/old_pvesm_format \
          "$HS"/setup_done
    echo "ok" > "$HS/getent_mode"
    # shellcheck disable=SC2115  # MOCKROOT endet auf torq-harness.*, nie auf "/"
    rm -rf "$MOCKROOT"/* "$MK/fixtures"/*
    mkdir -p "$MOCKROOT/etc/systemd/system" "$MOCKROOT/etc/apt/apt.conf.d" \
             "$MOCKROOT/var/log" "$MOCKROOT/root" "$MOCKROOT/opt"
    # Repo-Archiv-Fixture: echter Dateibaum wie im GitHub-Archiv (top-level
    # Ordner + Dateien), damit tar --strip-components=1 ECHT läuft.
    mkdir -p "$MK/fixtures/repo-1.0.0/deploy"
    cp "$ROOT/deploy/docker-compose.yml" "$ROOT/deploy/torq.service" \
       "$MK/fixtures/repo-1.0.0/deploy/"
    # --owner=0 --group=0: GitHub-Archive gehören uid 0; im User-Namespace
    # scheitert tar sonst am chown (uid 1000 unmapped).
    tar --owner=0 --group=0 -czf "$MK/fixtures/repo.tar.gz" -C "$MK/fixtures" repo-1.0.0
    # nacktes Debian: Weder curl noch docker in der Inner-Fakebin
    rm -f "$INNERBIN/curl" "$INNERBIN/docker"
}

# ── Mock-Umgebung bauen (env -i: Profil-Funktionen wie grep→ugrep meiden) ──
realbin() { # absoluten Pfad liefern – auch für Shell-Builtins (test, printf …):
    local p b="$1"
    p=$(env -i /bin/sh -c "command -v $b" 2>/dev/null || true)
    if [[ -z "$p" || "$p" != /* ]]; then
        for p in "/usr/bin/$b" "/bin/$b" "/usr/sbin/$b" "/sbin/$b"; do
            [[ -x "$p" ]] && break
            p=""
        done
    fi
    if [[ -z "$p" ]]; then
        echo "✘ real binary fehlt: $b" >&2; exit 1
    fi
    printf '%s\n' "$p"
}
link_real() { # echte Binaries per Symlink verfügbar halten
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id hostname tar sleep
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname \
    tee openssl wc ln base64 tar sleep mktemp date gzip
link_real "$INNERBIN" python3 timeout
link_real "$HOSTBIN" timeout

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
# Kein echtes Warten: die Warte-Schleifen des Installers zählen Versuche.
# Ausnahme: der 0.3-s-Flush im EXIT-Trap (tee-Prozesssubstitution) wird echt
# geschlafen – sonst liest der Harness das Log vor dem letzten tee-Flush.
case "${1:-}" in
    0.3) exec /bin/sleep 0.3 ;;
esac
exit 0
EOF

cat > "$MK/mock-uname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
arch=$(/bin/cat "$HS/host_arch" 2>/dev/null || echo "x86_64")
if [[ "${1:-}" == "-m" ]]; then echo "$arch"; else echo "Linux"; fi
exit 0
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
# hostname-Mock: -I liefert die CT-IP (DHCP), sonst der Hostname.
set -u
HS="${HARNESS_STATE:-}"
if [[ "${1:-}" == "-I" ]]; then
    if [[ -n "$HS" && -f "$HS/no_hostname_ip" ]]; then exit 0; fi
    /bin/cat "${HS:+$HS/}ct_ip" 2>/dev/null || echo "10.120.5.42"
    exit 0
fi
echo "torq"
exit 0
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
# DNS-Mock: ok | fail | fail_then_ok
set -u
HS="${HARNESS_STATE:?}"
mode="ok"
[[ -f "$HS/getent_mode" ]] && mode=$(/bin/cat "$HS/getent_mode" 2>/dev/null || echo ok)
case "$mode" in
    ok) exit 0 ;;
    fail) exit 2 ;;
    fail_then_ok)
        n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        [[ "$n" -le 9 ]] && exit 2
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
# pvesh-Mock: nächste freie ID (Fixture nextid), sonst 214.
set -u
HS="${HARNESS_STATE:?}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ -s "$HS/nextid" ]]; then /bin/cat "$HS/nextid"; else echo 214; fi
exit 0
EOF

cat > "$MK/mock-qm" <<'EOF'
#!/usr/bin/env bash
# qm-Mock: keine VMs – Status immer „nicht vorhanden“.
set -u
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
exit 1
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
# pct-Mock: State in $HARNESS_STATE, Mock-Root = $MKROOT
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MKROOT="${MKROOT:?MKROOT fehlt}"
MKROOT_HARNESS="$(dirname "$MKROOT")"
INNERBIN="${HARNESS_MK:-$(dirname "$HS")}/bin-inner"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"
case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
        exit 0 ;;
    status)
        id="${2:-}"
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(cat "$f")"; exit 0 ;;
    config)
        id="${2:-}"
        [[ -f "$HS/ct_${id}.status" ]] || exit 2
        echo "hostname: $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)"
        if [[ -f "$HS/ct_${id}.dhcp" ]]; then echo "net0: name=eth0,bridge=vmbr0,ip=dhcp"; fi
        exit 0 ;;
    create)
        id="${2:-}"
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$3"
        tmpl_base="${tmpl##*/}"
        if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
            echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
        fi
        hostname="ct-$id"; prev=""
        for a in "$@"; do
            if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
            prev="$a"
        done
        { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        if [[ -f "$HS/create_spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process (expected sequence number 7)" >&2
            echo '__lxc_start: 2127 Failed to spawn container "'"$id"'"' >&2
            echo "$id stopped $hostname" >> "$HS/ct_list"
            echo "stopped" > "$HS/ct_${id}.status"
            exit 0
        fi
        if /bin/grep -q 'ip=dhcp' <<< "$*"; then touch "$HS/ct_${id}.dhcp"; fi
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        exit 0 ;;
    start)
        id="${2:-}"
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        if [[ -f "$HS/create_spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process (expected sequence number 7)" >&2
            echo '__lxc_start: 2127 Failed to spawn container "'"$id"'"' >&2
            exit 1
        fi
        echo "running" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        id="${2:-}"
        [[ -f "$HS/ct_${id}.status" ]] || exit 2
        echo "stopped" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        id="${2:-}"
        /bin/sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}".hostname "$HS/ct_${id}".dhcp
        exit 0 ;;
    push)
        # pct push <id> <src> <dst> → $1=push $2=id $3=src $4=dst
        src="$3"; dst="$4"
        mkdir -p "$MKROOT$(dirname "$dst")"
        # /tmp NICHT umschreiben: $MKROOT liegt selbst unter /tmp
        /bin/sed -e "s|/opt/torq|$MKROOT/opt/torq|g" \
                 -e "s|/var/log|$MKROOT/var/log|g" \
                 -e "s|/root/|$MKROOT/root/|g" \
                 -e "s|/etc/|$MKROOT/etc/|g" "$src" > "$MKROOT$dst"
        exit 0 ;;
    exec)
        id="${2:-}"; shift 2
        [[ "${1:-}" == "--" ]] && shift
        if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then echo "mock: exec erzwingt Fehler" >&2; exit 255; fi
        envs=()
        if [[ "${1:-}" == "env" ]]; then
            shift
            while [[ $# -gt 0 && "${1:-}" == *=* ]]; do envs+=("$1"); shift; done
        fi
        rewrite_path() {
            local a="$1"
            a="${a//\/opt\/torq/$MKROOT/opt/torq}"
            a="${a//\/root\//$MKROOT/root/}"
            a="${a//\/var\/log/$MKROOT/var/log}"
            a="${a//\/etc\//$MKROOT/etc/}"
            printf '%s' "$a"
        }
        newargs=()
        for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
        newenvs=()
        for a in ${envs[@]+"${envs[@]}"}; do
            k="${a%%=*}"; v="${a#*=}"
            case "$k" in
                APP_DIR)
                    [[ "$v" == "$MKROOT"* ]] || v="$MKROOT$v" ;;
            esac
            newenvs+=("$k=$v")
        done
        if [[ "${HARNESS_DEBUG:-0}" == "1" ]]; then
            { echo "=== pct exec $id: $*"; echo "PATH=$INNERBIN"; ls "$INNERBIN" | tr '\n' ' '; echo; } >> "$HS/debug.log"
        fi
        exec env -i PATH="$INNERBIN" \
            HARNESS_STATE="$HS" MKROOT="$MKROOT" HARNESS_MK="$MKROOT_HARNESS" \
            MKROOT_HARNESS="$MKROOT_HARNESS" \
            HOME="$MKROOT/root" TERM=dumb LANG=C.UTF-8 LC_ALL=C.UTF-8 \
            ${newenvs[@]+"${newenvs[@]}"} \
            "${newargs[@]}"
        ;;
    enter|rollback|clone|resume|suspend|reboot|snapshot|delvolume|mount|resize|move|reindex|set)
        exit 0 ;;
    *)
        echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
# pveam-Mock: Templates je Host-Architektur. amd64-Host bekommt ein passendes
# amd64 + ein NEUERES arm64 (das der Installer ignorieren MUSS).
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
ARCH=$(/bin/cat "$HS/host_arch" 2>/dev/null || echo "x86_64")
case "${1:-}" in
    list)
        if [[ -f "$HS/template_downloaded" && ! -f "$HS/pveam_empty" ]]; then
            if [[ "$ARCH" == "aarch64" ]]; then
                echo "debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            else
                echo "debian-13-standard_13.6-1_amd64.tar.zst  123456789"
                echo "debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            fi
        fi
        exit 0 ;;
    available)
        if [[ ! -f "$HS/pveam_empty" ]]; then
            if [[ "$ARCH" == "aarch64" ]]; then
                echo "system          debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            else
                echo "system          debian-13-standard_13.6-1_amd64.tar.zst  123456789"
                echo "system          debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            fi
        fi
        exit 0 ;;
    update)   exit 0 ;;
    download)
        mkdir -p "$HS/templates"
        if [[ "$ARCH" == "aarch64" ]]; then
            touch "$HS/templates/debian-13-standard_13.9-1_arm64.tar.zst"
        else
            touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
        fi
        touch "$HS/template_downloaded"
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
# pvesm-Mock: Storage-Liste. local = dir (klein), local-lvm = lvmthin (groß),
# zfs = zfspool (noch größer) – die automatische Wahl MUSS local-lvm nehmen.
# Standard = echtes Proxmox-8/9-Format: 7 Datenspalten mit Status, KiB-Zahlen.
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
if [[ -f "$HS/pvesm_fail" ]]; then exit 1; fi
if [[ -f "$HS/old_pvesm_format" ]]; then
    # Alt-/vereinfachtes Format: 6 Spalten mit Einheiten
    printf 'Name            Type     Total           Used       Available     Capacity\n'
    printf 'local           dir      20.00G          3.00G      17.00G            15%%\n'
    printf 'local-lvm       lvmthin  157.00G         10.00G     147.00G             6%%\n'
    exit 0
fi
printf 'Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %%\n'
if [[ -f "$HS/no_thin" ]]; then
    printf 'local             dir     active        71126168        29920176        37547240   42.07%%\n'
    exit 0
fi
if [[ -f "$HS/low_space" ]]; then
    lvm_avail=4096000
else
    lvm_avail=25109757
fi
printf 'local             dir     active        71126168        29920176        37547240   42.07%%\n'
printf 'local-lvm     lvmthin     active       165195776       140086018        %s   84.80%%\n' "$lvm_avail"
printf 'zfs             zfspool     active       209715200        52428800       157286400    25.00%%\n'
exit 0
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
# curl-Mock: GitHub-Archiv, get.docker.com und Health-Checks.
# URL ist NICHT das letzte Argument → aus ALLEN Args extrahieren.
set -u
HS="${HARNESS_STATE:?}"
MKROOT="${MKROOT:-}"
MK="${HARNESS_MK:-$(dirname "$HS")}"
INNERBIN="${HARNESS_MK:-$(dirname "$HS")}/bin-inner"
url=""; outfile=""; prev=""
for a in "$@"; do
    if [[ "$prev" == "-o" ]]; then outfile="$a"; fi
    case "$a" in http://*|https://*) url="$a" ;; esac
    prev="$a"
done
echo "curl $*" >> "$HS/calls.log" 2>/dev/null || true

case "$url" in
    https://github.com/*/archive/*.tar.gz)
        [[ -n "$outfile" ]] || { echo "curl mock: Archiv ohne -o" >&2; exit 1; }
        if [[ -f "$HS/archive_fail" ]]; then echo "curl: (22) error downloading" >&2; exit 22; fi
        /bin/cp "$MK/fixtures/repo.tar.gz" "$outfile"
        exit 0 ;;
    https://get.docker.com)
        [[ -n "$outfile" ]] || { echo "curl mock: get.docker.com ohne -o" >&2; exit 1; }
        # Absolute Pfade einbrennen: der Stub läuft mit env -i (keine HARNESS_MK).
        cat > "$outfile" <<STUB
#!/usr/bin/env bash
# get.docker.com-Mock-Stub: installiert docker-CLI + compose (Mock)
ln -sf "$MK/mock-docker" "$INNERBIN/docker"
ln -sf "$MK/mock-curl"   "$INNERBIN/curl" 2>/dev/null || true
echo "    (mock) docker installiert"
exit 0
STUB
        chmod +x "$outfile"
        exit 0 ;;
esac

# POST /api/v1/setup: Admin-Konto anlegen (Ersteinrichtung, --data im Aufruf)
if [[ "$url" == */api/v1/setup && " $* " == *" --data "* ]]; then
    if [[ -f "$HS/setup_fail" ]]; then
        if [[ -n "$outfile" ]]; then echo '{"error":{"code":"setup.already_completed"}}' > "$outfile"; fi
        if [[ "$*" == *"-w"* ]]; then echo "409"; fi
        exit 0
    fi
    touch "$HS/setup_done"
    if [[ -n "$outfile" ]]; then echo '{"user":{"username":"admin"}}' > "$outfile"; fi
    if [[ "$*" == *"-w"* ]]; then echo "201"; fi
    exit 0
fi

# Health-/HTTP-Checks (2xx zählt als "antwortet").
code="200"
if [[ -f "$HS/health_down" ]]; then code="000"; fi
if [[ -f "$HS/host_curl_fail" && -z "${MKROOT:-}" ]]; then code="000"; fi
# -w '%{http_code}' (Status-Checks): NUR die Zahl ausgeben, kein Body
if [[ "$*" == *"-w"* ]]; then
    echo "$code"
    [[ "$code" == "000" ]] && exit 7 || exit 0
fi
# -fsS auf /healthz: der Installer prüft den Body auf "status":"ok"
if [[ "$url" == */healthz && "$code" == "200" ]]; then
    echo '{"status":"ok","version":"1.35.0"}'
    exit 0
fi
# Ersteinrichtung: setup_done-Fixture schaltet auf "Administrator vorhanden"
if [[ "$url" == */api/v1/setup/status && "$code" == "200" ]]; then
    if [[ -f "$HS/setup_done" ]]; then
        echo '{"setup_required":false}'
    else
        echo '{"setup_required":true}'
    fi
    exit 0
fi
if [[ "$code" == "200" ]]; then
    echo '<!doctype html><title>torq</title>'
    exit 0
fi
exit 7
EOF

cat > "$MK/mock-wget" <<'EOF'
#!/usr/bin/env bash
# wget-Mock: generischer Download (SSH-Key-URL) – Stub in -O-Ziel.
set -u
HS="${HARNESS_STATE:?}"
outfile=""; prev=""
for a in "$@"; do
    if [[ "$prev" == "-O" ]]; then outfile="$a"; fi
    prev="$a"
done
echo "wget $*" >> "$HS/calls.log" 2>/dev/null || true
if [[ -n "$outfile" ]]; then echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKey mock@example" > "$outfile"; fi
exit 0
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
# apt-Mock: installiert curl in der Inner-Fakebin (Bootstrap-Reihenfolge).
set -u
HS="${HARNESS_STATE:?}"
MKROOT="${MKROOT:?}"
INNERBIN_DIR="${HARNESS_MK:-$(dirname "$HS")}/bin-inner"
echo "apt-get $*" >> "$HS/calls.log"
if [[ "${1:-}" == "update" && -f "$HS/apt_update_fail" ]]; then
    n=$(cat "$HS/apt_update_fail_count" 2>/dev/null || echo 0)
    if [[ "$n" -lt 1 ]]; then
        echo $((n+1)) > "$HS/apt_update_fail_count"
        echo "mock: apt update fehlgeschlagen" >&2
        exit 100
    fi
fi
if [[ "${1:-}" == "install" ]]; then
    for a in "$@"; do
        if [[ "$a" == "curl" ]]; then ln -sf "$HARNESS_MK/mock-curl" "$INNERBIN_DIR/curl"; fi
    done
fi
exit 0
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
# docker-Mock: deckt Installer (compose) und Status ab.
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/docker_calls.log"
sub="${1:-}"
case "$sub" in
    --version|-v) echo "Docker version 27.5.1, build mock"; exit 0 ;;
    info) exit 0 ;;
    compose)
        shift
        cf=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --project-directory|--file|-f) cf="${2:-}"; shift 2 ;;
                *) break ;;
            esac
        done
        c="${1:-}"
        case "$c" in
            version) echo "Docker Compose version v2.39.2"; exit 0 ;;
            config)
                [[ -f "$HS/docker_config_fail" ]] && exit 1
                # YAML ECHT prüfen, wenn die Datei im Mock-Root liegt
                [[ -n "$cf" && -f "$cf" ]] && python3 -c "import sys, yaml; yaml.safe_load(open(sys.argv[1]))" "$cf"
                exit $? ;;
            pull)
                [[ -f "$HS/pull_fail" ]] && { echo "mock: pull fehlgeschlagen" >&2; exit 1; }
                exit 0 ;;
            up)    touch "$HS/stack_up"; exit 0 ;;
            stop|down) rm -f "$HS/stack_up"; exit 0 ;;
            ps)
                [[ -f "$HS/ps_empty" ]] && exit 0
                if [[ -f "$HS/stack_up" ]]; then
                    printf 'torq running\n'
                fi
                exit 0 ;;
            logs)  echo "mock-compose-log-line"; exit 0 ;;
            *)     exit 0 ;;
        esac ;;
    ps)
        # Status: "docker ps -a --filter … --format …"
        [[ -f "$HS/ps_empty" ]] && exit 0
        if [[ -f "$HS/stack_up" ]]; then
            printf 'torq Up 2 minutes (healthy)\n'
        elif [[ -f "$HS/torq_down" ]]; then
            printf 'torq Exited (1) 2 minutes ago\n'
        fi
        exit 0 ;;
    logs)
        printf '2026-12-16T00:00:01.000000000Z mock line one\n'
        exit 0 ;;
    *)
        echo "mock-docker: $sub (ignored)"; exit 0 ;;
esac
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MKROOT="${MKROOT:?}"
echo "systemctl $*" >> "$HS/calls.log"
unitdir="$MKROOT/etc/systemd/system"
sub="${1:-}"
case "$sub" in
    daemon-reload) exit 0 ;;
    enable)
        mkdir -p "$unitdir"; echo "${2:-}" >> "$HS/enabled_units"; exit 0 ;;
    start)
        case "${2:-}" in
            torq)
                [[ -f "$unitdir/torq.service" ]] || { echo "mock: torq.service fehlt" >&2; exit 1; }
                touch "$HS/torq_active"; exit 0 ;;
            docker) touch "$HS/docker_active"; exit 0 ;;
        esac
        exit 0 ;;
    restart)
        case "${2:-}" in
            torq)
                [[ -f "$unitdir/torq.service" ]] || { echo "mock: torq.service fehlt" >&2; exit 1; }
                [[ -f "$HS/restart_fail" ]] && { echo "mock: restart fehlgeschlagen" >&2; exit 1; }
                touch "$HS/torq_active"; exit 0 ;;
            docker) touch "$HS/docker_active"; exit 0 ;;
        esac
        exit 0 ;;
    stop)
        case "${2:-}" in
            torq)   rm -f "$HS/torq_active" ;;
            docker) rm -f "$HS/docker_active" ;;
        esac
        exit 0 ;;
    is-active)
        svc="${3:-${2:-}}"
        case "$svc" in
            torq)   [[ -f "$HS/torq_active" ]] && exit 0 ;;
            docker) [[ -f "$HS/docker_active" ]] && exit 0 ;;
        esac
        exit 3 ;;
    status) echo "mock: ${2:-} active-ish"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-install" <<'EOF'
#!/usr/bin/env bash
# install-Mock: wie GNU install ohne chown (User-NS kann nicht chownen).
# -d: Verzeichnisse anlegen; sonst: Quelle(n) in Ziel kopieren, Modus setzen.
set -u
HS="${HARNESS_STATE:?}"
echo "install $*" >> "$HS/calls.log"
mode="0644"
dodir=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -d) dodir=1; shift ;;
        -m) mode="${2:-0644}"; shift 2 ;;
        -o|-g) shift 2 ;;
        *) break ;;
    esac
done
if [[ "$dodir" == "1" ]]; then
    while [[ $# -gt 0 ]]; do /bin/mkdir -p "$1"; shift; done
    exit 0
fi
dst="${!#}"
if [[ $# -ge 2 ]]; then
    if [[ $# -gt 2 ]]; then
        /bin/mkdir -p "$dst"
        for src in "$@"; do
            [[ "$src" == "$dst" ]] && continue
            /bin/cp "$src" "$dst/"
        done
    else
        /bin/cp "$1" "$dst"
    fi
fi
/bin/chmod "$mode" "$dst" 2>/dev/null || true
exit 0
EOF

cat > "$MK/mock-chown" <<'EOF'
#!/usr/bin/env bash
# chown-Mock: User-Namespace kann 65532:65532 nicht setzen – nur loggen.
set -u
HS="${HARNESS_STATE:?}"
echo "chown $*" >> "$HS/calls.log"
exit 0
EOF

# ── Runner: fährt den Installer in der gemockten Umgebung ──────────────────
cat > "$MK/mock-runner.sh" <<'EOF'
#!/usr/bin/env bash
# wird mit env -i gestartet: HARNESS_STATE, MKROOT, SCRIPT, HOSTBIN, INNERBIN
set -u
export PATH="${HARNESS_PATH:-$HOSTBIN}"
# Der Harness-Prozess selbst ist UID 1000; unshare -rm mappt ihn auf 0, und
# setpriv setzt die EUID echt auf 0 (der Installer prüft EUID, nicht UID).
# --keep-groups: setgroups ist im User-Namespace gesperrt.
if [[ "${HARNESS_REALROOT:-0}" != "1" ]] && [[ "$EUID" != "0" ]]; then
    exec /usr/bin/unshare -rm /usr/bin/setpriv --reuid 0 --regid 0 --keep-groups \
        "$HOSTBIN/bash" "$0" "$@"
fi
exec "$HOSTBIN/bash" "$SCRIPT" "$@"
EOF
chmod +x "$MK"/mock-*

# Mocks NACH link_real setzen: sonst überschreibt link_real die
# Symlinks (id, uname …) wieder mit den echten Binaries.
ln -sf "$MK/mock-pct"       "$HOSTBIN/pct"
ln -sf "$MK/mock-pvesh"     "$HOSTBIN/pvesh"
ln -sf "$MK/mock-pveam"     "$HOSTBIN/pveam"
ln -sf "$MK/mock-pvesm"     "$HOSTBIN/pvesm"
ln -sf "$MK/mock-qm"        "$HOSTBIN/qm"
ln -sf "$MK/mock-curl"      "$HOSTBIN/curl"
ln -sf "$MK/mock-wget"      "$HOSTBIN/wget"
ln -sf "$MK/mock-uname"     "$HOSTBIN/uname"
ln -sf "$MK/mock-hostname"  "$HOSTBIN/hostname"
ln -sf "$MK/mock-sleep"     "$HOSTBIN/sleep"

ln -sf "$(realbin sh)"       "$INNERBIN/sh"
ln -sf "$(realbin test)"     "$INNERBIN/test"
ln -sf "$MK/mock-hostname"  "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"    "$INNERBIN/getent"
ln -sf "$MK/mock-install"   "$INNERBIN/install"
ln -sf "$MK/mock-chown"     "$INNERBIN/chown"
ln -sf "$MK/mock-aptget"    "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl" "$INNERBIN/systemctl"
ln -sf "$MK/mock-sleep"     "$INNERBIN/sleep"

run_case() { # UMGEBUNGSVAR=… … -- args…  → setzt CUR_DIR/out.log + Exit-Code
    local out="$CUR_DIR/out.log" rc=0
    if [[ "${SKIP_CASE:-0}" == "1" ]]; then LAST_RC=0; return 0; fi
    env -i \
        HARNESS_STATE="$HS" MKROOT="$MOCKROOT" SCRIPT="$SCRIPT" \
        HOSTBIN="$HOSTBIN" INNERBIN="$INNERBIN" \
        PATH="$HOSTBIN" HOME="$MOCKROOT/root" TERM=dumb \
        HARNESS_DEBUG="${HARNESS_DEBUG:-0}" HARNESS_CASE="${HARNESS_CASE:-0}" \
        "$@" > "$out" 2>&1 || rc=$?
    LAST_RC=$rc
}

# Hilfs-Fixtures
seed_ct() { # ID STATUS HOSTNAME
    echo "$1 $2 $3" >> "$HS/ct_list"
    echo "$2" > "$HS/ct_$1.status"
    echo "$3" > "$HS/ct_$1.hostname"
    if [[ "$2" == "running" ]]; then
        [[ -f "$HS/ct_$1.dhcp" ]] || touch "$HS/ct_$1.dhcp"
    fi
}
write_env() { # [KEY=VAL …] – Standard-.env plus Overrides
    mkdir -p "$MOCKROOT/opt/torq"
    cat > "$MOCKROOT/opt/torq/.env" <<ENVEOF
TORQ_IMAGE=ghcr.io/app-torq/torq:latest
TORQ_PORT=8080
TORQ_TZ=Europe/Berlin
TORQ_BASE_URL=
TORQ_TRUSTED_PROXIES=
TORQ_BACKUP_INTERVAL=24h
TORQ_BACKUP_KEEP=7
TORQ_OCR=false
ENVEOF
    local kv k
    for kv in "$@"; do
        k="${kv%%=*}"
        if /bin/grep -q "^${k}=" "$MOCKROOT/opt/torq/.env"; then
            /bin/sed -i "s|^${k}=.*|${kv}|" "$MOCKROOT/opt/torq/.env"
        else
            echo "$kv" >> "$MOCKROOT/opt/torq/.env"
        fi
    done
}

# ══════════════════════════════ Cases ══════════════════════════════════════

t "Hilfe & Unbekanntes"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --help
assert_exit 0 "$LAST_RC"
assert_out "torq – Proxmox-Installer"
assert_out "--ocr"
assert_out "--backup-interval"
assert_out "--url"
run_case timeout 60 "$MK/mock-runner.sh" --bogus
assert_exit 1 "$LAST_RC"
assert_out "Unbekannte Option: --bogus"
run_case timeout 60 "$MK/mock-runner.sh" --port
assert_exit 1 "$LAST_RC"
assert_out "Option --port braucht einen Wert"

t "Ungültige Argumente"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --admin-user ab
assert_exit 1 "$LAST_RC"; assert_out "3–32 Zeichen"
run_case timeout 60 "$MK/mock-runner.sh" --admin-password short
assert_exit 1 "$LAST_RC"; assert_out "mindestens 10 Zeichen"
run_case timeout 60 "$MK/mock-runner.sh" --port 99999
assert_exit 1 "$LAST_RC"; assert_out "Ungültiger Port"
run_case timeout 60 "$MK/mock-runner.sh" --port abc
assert_exit 1 "$LAST_RC"; assert_out "Ungültiger Port"
run_case timeout 60 "$MK/mock-runner.sh" --memory 256
assert_exit 1 "$LAST_RC"; assert_out "mindestens 512 MB"
run_case timeout 60 "$MK/mock-runner.sh" --rootfs 2
assert_exit 1 "$LAST_RC"; assert_out "mindestens 4 GB"
run_case timeout 60 "$MK/mock-runner.sh" --hostname "schlecht name"
assert_exit 1 "$LAST_RC"; assert_out "Ungültiger Hostname"
run_case timeout 60 "$MK/mock-runner.sh" --id 42
assert_exit 1 "$LAST_RC"; assert_out "Ungültige CT-ID"
run_case timeout 60 "$MK/mock-runner.sh" --version "v1.0;rm"
assert_exit 1 "$LAST_RC"; assert_out "Ungültiger Image-Pin"
run_case timeout 60 "$MK/mock-runner.sh" --url "ftp://x"
assert_exit 1 "$LAST_RC"; assert_out "mit http:// oder https://"
run_case timeout 60 "$MK/mock-runner.sh" --tz "Europe/Berlin;rm"
assert_exit 1 "$LAST_RC"; assert_out "Ungültige Zeitzone"
run_case timeout 60 "$MK/mock-runner.sh" --backup-interval 30m
assert_exit 1 "$LAST_RC"; assert_out "mindestens 60m"
run_case timeout 60 "$MK/mock-runner.sh" --backup-interval 0h
assert_exit 1 "$LAST_RC"; assert_out "mindestens 1h"
run_case timeout 60 "$MK/mock-runner.sh" --backup-interval irgendwas
assert_exit 1 "$LAST_RC"; assert_out "erwartet z. B. 24h"
run_case timeout 60 "$MK/mock-runner.sh" --backup-keep 0
assert_exit 1 "$LAST_RC"; assert_out "ganze Zahl ≥ 1"
run_case timeout 60 "$MK/mock-runner.sh" --ip "kaputt"
assert_exit 1 "$LAST_RC"; assert_out "--ip: erwartet dhcp oder CIDR"
run_case timeout 60 "$MK/mock-runner.sh" --gateway 192.168.1.1
assert_exit 1 "$LAST_RC"; assert_out "braucht eine statische --ip"
assert_no_file "$HS/ct_214.create"

t "Ohne Proxmox (pct fehlt)"
reset_state
mkdir -p "$MK/nopctbin"
for f in "$HOSTBIN"/*; do
    b=$(basename "$f")
    case "$b" in pct|pvesh|pveam|pvesm|qm) continue ;; esac
    ln -sf "$f" "$MK/nopctbin/$b"
done
run_case timeout 60 env HARNESS_PATH="$MK/nopctbin" "$MK/mock-runner.sh"
assert_exit 1 "$LAST_RC"
assert_out "pct nicht gefunden"

t "Installation (Happy Path)"
reset_state
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 0 "$LAST_RC"
assert_out "Nächste freie CT-ID: 214"
assert_out "Automatisch gewählt: local-lvm"
assert_out "Container-Disk: local-lvm, 8 GB"
assert_out "Template: local:debian-13-standard_13.6-1_amd64.tar.zst"
assert_out "curl vorhanden"
assert_out "Docker bereit"
assert_out "Image gepullt"
assert_out "Service torq läuft (systemctl is-active)"
assert_out "Health-Endpunkt antwortet im Container (HTTP 200 auf Port 8080)"
assert_out "Health-Endpunkt meldet status=ok"
assert_out "Web-UI antwortet im Container (HTTP 200 auf Port 8080)"
assert_out "Vom Host erreichbar: http://10.120.5.42:8080 (HTTP 200)"
assert_out "torq ist bereit!"
assert_out "http://10.120.5.42:8080"
assert_out "Administrator-Konto 'admin' angelegt"
assert_out "Einrichtung abgeschlossen – Administrator-Konto 'admin' angelegt."
assert_out_re "torq-Login:    admin / [A-Za-z0-9]{16}"
assert_out_re "Passwort:     [A-Za-z0-9]{16}"
assert_no_out "Erster Aufruf – sofort Administrator-Konto anlegen"
assert_out_re "Root-PW:       [A-Za-z0-9+/=]{12}"
assert_out "Backups:"
assert_out "Automatisch alle 24h"
assert_fcontains "$HS/ct_214.create" "TEMPLATE=local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
assert_fcontains "$HS/ct_214.create" "--hostname torq"
assert_fcontains "$HS/ct_214.create" "--cores 1"
assert_fcontains "$HS/ct_214.create" "--memory 1024"
assert_fcontains "$HS/ct_214.create" "--swap 512"
assert_fcontains "$HS/ct_214.create" "--rootfs local-lvm:8"
assert_fcontains "$HS/ct_214.create" "--unprivileged 1"
assert_fcontains "$HS/ct_214.create" "--features nesting=1,keyctl=1"
assert_fcontains "$HS/ct_214.create" "--onboot 1"
assert_fcontains "$HS/ct_214.create" "--start 1"
assert_file "$MOCKROOT/opt/torq/docker-compose.yml"
assert_fcontains "$MOCKROOT/opt/torq/docker-compose.yml" "ghcr.io/app-torq/torq"
assert_fcontains "$MOCKROOT/opt/torq/docker-compose.yml" "./data:/data"
assert_dir "$MOCKROOT/opt/torq/data"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_IMAGE=ghcr.io/app-torq/torq:latest$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_PORT=8080$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_TZ=Europe/Berlin$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BASE_URL=$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BACKUP_INTERVAL=24h$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BACKUP_KEEP=7$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_OCR=false$"
assert_file "$MOCKROOT/etc/systemd/system/torq.service"
assert_fcontains "$MOCKROOT/etc/systemd/system/torq.service" "RemainAfterExit=yes"
assert_fcontains "$MOCKROOT/etc/systemd/system/torq.service" "Requires=docker.service"
assert_fcontains "$MOCKROOT/etc/systemd/system/torq.service" "up -d --remove-orphans --wait"
assert_calls 1 "pct create 214"
assert_calls 1 "pvesh get /cluster/nextid"
assert_calls 1 "chown -R 65532:65532"
assert_calls 1 "systemctl enable torq"
assert_calls 1 "api/v1/setup"
assert_calls 1 '--data {"username":"admin"'
assert_file "$MOCKROOT/opt/torq/.admin-setup"
assert_fcontains "$MOCKROOT/opt/torq/.admin-setup" "created"
assert_docker 1 "compose"
assert_docker 1 "pull"
assert_docker 1 "config -q"
env_lines=$(/bin/grep -c '^TORQ_' "$MOCKROOT/opt/torq/.env" 2>/dev/null || true)
[[ "$env_lines" -ge 7 ]] && pass ".env hat $env_lines Zeilen (keine Klebe-Einträge)" \
                          || fail ".env hat $env_lines Zeilen" "erwartet ≥7"

t "Arch-Falle (arm64-Template auf arm64-Host)"
reset_state
echo "aarch64" > "$HS/host_arch"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 0 "$LAST_RC"
assert_out "Host-Architektur: aarch64 → Template-Suffix 'arm64'"
assert_out "Template: local:debian-13-standard_13.9-1_arm64.tar.zst"
assert_fcontains "$HS/ct_214.create" "TEMPLATE=local:vztmpl/debian-13-standard_13.9-1_arm64.tar.zst"
echo "x86_64" > "$HS/host_arch"

t "Spawn-Fehler (pct create --start 1 lügt Exit 0)"
reset_state
touch "$HS/create_spawn_fail"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 1 "$LAST_RC"
assert_out "Container 214 startet nicht"
assert_out "Template-Architektur ≠ Host-Architektur"

t "Kein Template vorhanden (pveam leer)"
reset_state
touch "$HS/pveam_empty"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 1 "$LAST_RC"
assert_out "Kein debian-12/13-standard-Template für amd64 gefunden"

t "Archiv-Download scheitert"
reset_state
touch "$HS/archive_fail"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 1 "$LAST_RC"
assert_out "Repository-Archiv nicht ladbar"
assert_out "curl -fsSL --proto-redir =https --retry 3"
assert_out "Container 214 wurde NICHT gelöscht"

t "Compose-Config scheitert"
reset_state
touch "$HS/docker_config_fail"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 1 "$LAST_RC"
assert_out "docker compose config meldet Fehler"

t "Pull scheitert nach 3 Versuchen"
reset_state
touch "$HS/pull_fail"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 1 "$LAST_RC"
assert_out "docker compose pull nach 3 Versuchen fehlgeschlagen"
assert_out "Pull-Versuch 3/3"

t "Service startet nicht (restart_fail)"
reset_state
touch "$HS/restart_fail"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 1 "$LAST_RC"
assert_out "Service torq startet nicht"

t "Health kommt nicht hoch"
reset_state
touch "$HS/health_down"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 1 "$LAST_RC"
assert_out "torq antwortet nicht"

t "Admin-Anlage scheitert → Fehlerkette"
reset_state
touch "$HS/setup_fail"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 1 "$LAST_RC"
assert_out "Administrator-Konto 'admin' konnte nicht angelegt werden (HTTP 409)"
assert_out "Container 214 wurde NICHT gelöscht"

t "apt-Sandbox-Fallback (update scheitert einmal)"
reset_state
touch "$HS/apt_update_fail"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 0 "$LAST_RC"
assert_out "schalte die apt-Sandbox ab"
assert_file "$MOCKROOT/etc/apt/apt.conf.d/99torq-sandbox"

t "Kein Thin-Pool (nur dir-Storage)"
reset_state
touch "$HS/no_thin"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 0 "$LAST_RC"
assert_out "Automatisch gewählt: local (Typ dir)"
assert_out "liegt auf dem Dateisystem des Hosts"
assert_fcontains "$HS/ct_214.create" "--rootfs local:8"

t "Wenig Platz auf Thin-Pool (KiB-Parsing, Proxmox-9-Format)"
reset_state
touch "$HS/low_space"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 0 "$LAST_RC"
assert_out "hat nur ~4000 MB frei – 8 GB angefragt"
assert_no_out "133 MB"
assert_fcontains "$HS/ct_214.create" "--rootfs local-lvm:8"

t "pvesm im Altformat (6 Spalten, mit Einheiten)"
reset_state
touch "$HS/old_pvesm_format"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 0 "$LAST_RC"
assert_out "Automatisch gewählt: local-lvm (Typ lvmthin)"
assert_no_out "MB frei – 8 GB angefragt"

t "DNS-Fallback (getent erst fail, dann ok)"
reset_state
echo "fail_then_ok" > "$HS/getent_mode"
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 0 "$LAST_RC"
assert_out "DNS-Fallback aktiv"
assert_out "torq ist bereit!"

t "Eigene Werte (--id/--port/--memory/--version/--ocr/--url/--tz/--backup)"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --id 230 --port 8085 --memory 2048 --cores 2 \
    --rootfs 12 --version v1.36.0 --ocr --url https://torq.example.com/ \
    --tz Europe/Vienna --backup-interval 12h --backup-keep 3
assert_exit 0 "$LAST_RC"
assert_no_out "Nächste freie CT-ID"
assert_out "Erzeuge Container 230"
assert_out "https://torq.example.com"
assert_out "Im LAN:       http://10.120.5.42:8085"
assert_fcontains "$HS/ct_230.create" "--memory 2048"
assert_fcontains "$HS/ct_230.create" "--cores 2"
assert_fcontains "$HS/ct_230.create" "--rootfs local-lvm:12"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_IMAGE=ghcr.io/app-torq/torq:1.36.0-ocr$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_PORT=8085$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_TZ=Europe/Vienna$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BASE_URL=https://torq.example.com$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BACKUP_INTERVAL=12h$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BACKUP_KEEP=3$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_OCR=true$"

t "Admin-Konto mit eigenen Zugangsdaten"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --admin-user chef --admin-password 'MeinPasswort123!'
assert_exit 0 "$LAST_RC"
assert_out "Administrator-Konto 'chef' angelegt"
assert_out "torq-Login:    chef / MeinPasswort123!"
assert_calls 1 '"username":"chef"'
assert_calls 1 '"password":"MeinPasswort123!"'
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --admin-user chef --admin-password 'Pa"ss\Wort123'
assert_exit 0 "$LAST_RC"
assert_calls 1 '"password":"Pa\"ss\\Wort123"'

t "Backup aus (--backup-interval off)"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --backup-interval off
assert_exit 0 "$LAST_RC"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BACKUP_INTERVAL=0$"
assert_out "Automatische Backups sind AUS"

t "Statische IP + Gateway + SSH-Key"
reset_state
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILocalKey test@host\n' > "$MK/sshkey.pub"
run_case timeout 60 "$MK/mock-runner.sh" --ip 192.168.178.50/24 --gateway 192.168.178.1 \
    --bridge vmbr1 --sshkey "$MK/sshkey.pub"
assert_exit 0 "$LAST_RC"
assert_fcontains "$HS/ct_214.create" "bridge=vmbr1,ip=192.168.178.50/24,gw=192.168.178.1,firewall=0"
assert_fcontains "$HS/ct_214.create" "--ssh-public-keys"
assert_out "http://192.168.178.50:8080"
assert_out "SSH-Public-Key wird in den Container installiert"

t "Vorhandener Container ohne --force"
reset_state
seed_ct 214 running torq
run_case timeout 60 "$MK/mock-runner.sh"
assert_exit 1 "$LAST_RC"
assert_out "existiert bereits"
assert_out "--update"
assert_out "--force"
assert_no_calls "pct create"

t "--force löscht und legt neu an (mit --yes)"
reset_state
seed_ct 214 running torq
run_case timeout 60 "$MK/mock-runner.sh" --force --yes
assert_exit 0 "$LAST_RC"
assert_out "stoppe und lösche Container 214"
assert_calls 1 "pct destroy 214 --purge"
assert_calls 1 "pct create 214"

t "Belegte --id"
reset_state
seed_ct 215 running anderes
run_case timeout 60 "$MK/mock-runner.sh" --id 215
assert_exit 1 "$LAST_RC"
assert_out "bereits vergeben"
assert_no_calls "pct create 215"

t "Update (bestehender CT, .env bleibt)"
reset_state
seed_ct 214 running torq
write_env TORQ_IMAGE=ghcr.io/app-torq/torq:1.30.0 TORQ_PORT=8090 \
    TORQ_TZ=Europe/Vienna TORQ_BASE_URL=https://alt.example.com \
    TORQ_BACKUP_INTERVAL=6h TORQ_BACKUP_KEEP=4 TORQ_OCR=true \
    TAVILY_API_KEY=mein-geheimer-wert TORQ_TRUSTED_PROXIES=172.16.0.0/12
run_case timeout 60 "$MK/mock-runner.sh" --update
assert_exit 0 "$LAST_RC"
assert_fcontains "$MOCKROOT/opt/torq/.env" "TAVILY_API_KEY=mein-geheimer-wert"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_IMAGE=ghcr.io/app-torq/torq:1.30.0$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_PORT=8090$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_TZ=Europe/Vienna$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BASE_URL=https://alt.example.com$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BACKUP_INTERVAL=6h$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BACKUP_KEEP=4$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_OCR=true$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_TRUSTED_PROXIES=172.16.0.0/12$"
assert_out "Update abgeschlossen"
assert_out "http://10.120.5.42:8090"
assert_out "https://alt.example.com"
assert_out "Administrator-Konto 'admin' angelegt"
assert_out_re "torq-Login:    admin / [A-Za-z0-9]{16}"
assert_no_calls "pct create"
assert_docker 1 "pull"

t "Update mit neuen Werten (--version/--ocr/--port/--url/--tz/--backup)"
reset_state
seed_ct 214 running torq
write_env TORQ_IMAGE=ghcr.io/app-torq/torq:1.30.0 TORQ_PORT=8090 \
    TORQ_TZ=Europe/Vienna TORQ_BASE_URL=https://alt.example.com \
    TAVILY_API_KEY=bleibt
run_case timeout 60 "$MK/mock-runner.sh" --update --version 1.36.0 --ocr \
    --port 8095 --url https://neu.example.com --tz Europe/Paris \
    --backup-interval 8h --backup-keep 2
assert_exit 0 "$LAST_RC"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_IMAGE=ghcr.io/app-torq/torq:1.36.0-ocr$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_PORT=8095$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_TZ=Europe/Paris$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BASE_URL=https://neu.example.com$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BACKUP_INTERVAL=8h$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BACKUP_KEEP=2$"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_OCR=true$"
assert_fcontains "$MOCKROOT/opt/torq/.env" "TAVILY_API_KEY=bleibt"

t "Update mit --url auto (Basis-URL entfernen)"
reset_state
seed_ct 214 running torq
write_env TORQ_BASE_URL=https://alt.example.com
run_case timeout 60 "$MK/mock-runner.sh" --update --url auto
assert_exit 0 "$LAST_RC"
assert_fregex "$MOCKROOT/opt/torq/.env" "^TORQ_BASE_URL=$"

t "Update ohne Container"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --update
assert_exit 1 "$LAST_RC"
assert_out "Kein Container mit Hostname 'torq' gefunden"

t "Update findet gestoppten CT und startet ihn"
reset_state
seed_ct 214 stopped torq
write_env
run_case timeout 60 "$MK/mock-runner.sh" --update
assert_exit 0 "$LAST_RC"
assert_out "Container 214 läuft nicht (Status: stopped) – starte ihn"
assert_calls 1 "pct start 214"

t "Status (läuft)"
reset_state
seed_ct 214 running torq
write_env
ln -sf "$MK/mock-docker" "$INNERBIN/docker"
ln -sf "$MK/mock-curl" "$INNERBIN/curl"
touch "$HS/torq_active" "$HS/docker_active" "$HS/stack_up"
run_case timeout 60 "$MK/mock-runner.sh" --status
assert_exit 0 "$LAST_RC"
assert_out "Service:    torq läuft (systemctl is-active)"
assert_out "Stack:"
assert_out "torq Up 2 minutes (healthy)"
assert_out "Server:     torq 1.35.0 (Health: ok)"
assert_out "Image:      ghcr.io/app-torq/torq:latest"
assert_out "Port:       8080"
assert_out "Basis-URL:  <leer – LAN-Betrieb>"
assert_out "Web-UI:     http://10.120.5.42:8080  (HTTP 200)"
assert_out "Health:     http://10.120.5.42:8080/healthz  (HTTP 200)"
assert_out "Konto sofort anlegen"

t "Status (eingerichtet, Admin vorhanden)"
reset_state
seed_ct 214 running torq
write_env
ln -sf "$MK/mock-docker" "$INNERBIN/docker"
ln -sf "$MK/mock-curl" "$INNERBIN/curl"
touch "$HS/torq_active" "$HS/docker_active" "$HS/stack_up" "$HS/setup_done"
run_case timeout 60 "$MK/mock-runner.sh" --status
assert_exit 0 "$LAST_RC"
assert_out "Einrichtung: Administrator vorhanden – Anmeldung unter http://10.120.5.42:8080."
assert_no_out "Konto sofort anlegen"

t "Update auf eingerichteter Instanz (keine Erster-Aufruf-Warnung)"
reset_state
seed_ct 214 running torq
write_env
touch "$HS/setup_done"
run_case timeout 60 "$MK/mock-runner.sh" --update
assert_exit 0 "$LAST_RC"
assert_out "Einrichtung abgeschlossen – Administrator-Konto vorhanden."
assert_no_out "Erster Aufruf – sofort Administrator-Konto anlegen"
assert_no_out "torq-Login:"
assert_no_calls '--data {"username"'

t "Status (Container läuft, Service tot)"
reset_state
seed_ct 214 running torq
write_env
ln -sf "$MK/mock-docker" "$INNERBIN/docker"
ln -sf "$MK/mock-curl" "$INNERBIN/curl"
touch "$HS/docker_active" "$HS/stack_up"
run_case timeout 60 "$MK/mock-runner.sh" --status
assert_exit 0 "$LAST_RC"
assert_out "Service:    torq läuft NICHT"

t "Status (CT gestoppt)"
reset_state
seed_ct 214 stopped torq
run_case timeout 60 "$MK/mock-runner.sh" --status
assert_exit 0 "$LAST_RC"
assert_out "Container 214 ist nicht gestartet (stopped)"

t "Status (unbekannt)"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --status
assert_exit 0 "$LAST_RC"
assert_out "Kein Container mit Hostname 'torq' gefunden"

t "Uninstall (--yes)"
reset_state
seed_ct 214 running torq
run_case timeout 60 "$MK/mock-runner.sh" --uninstall --yes
assert_exit 0 "$LAST_RC"
assert_out "Container 214 entfernt"
assert_calls 1 "pct destroy 214 --purge"

t "Uninstall (ohne Container)"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --uninstall --yes
assert_exit 0 "$LAST_RC"
assert_out "nichts zu tun"

t "Uninstall ohne Bestätigung (nicht-interaktiv)"
reset_state
seed_ct 214 running torq
run_case timeout 60 "$MK/mock-runner.sh" --uninstall
assert_exit 1 "$LAST_RC"
assert_out "Keine Bestätigung erhalten"
assert_no_calls "pct destroy"

t "Einzeiler-Form (\$0-Fallback & -- Trenner)"
reset_state
run_case timeout 60 "$HOSTBIN/bash" -c "$(cat "$SCRIPT")" -- --status
assert_exit 0 "$LAST_RC"
assert_out "Kein Container mit Hostname 'torq' gefunden"
run_case timeout 60 "$HOSTBIN/bash" -c "$(cat "$SCRIPT")" --status
assert_exit 0 "$LAST_RC"
assert_out "Kein Container mit Hostname 'torq' gefunden"

t "Debug-Modus (bash -x)"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --debug --status
assert_exit 0 "$LAST_RC"
assert_out "+ "
assert_out "Kein Container mit Hostname 'torq' gefunden"

echo ""
if [[ $FAILED -eq 0 ]]; then
    echo "✅ Alle $PASSED Assertions grün."
    exit 0
else
    echo "❌ $FAILED von $((PASSED+FAILED)) Assertions rot."
    exit 1
fi
