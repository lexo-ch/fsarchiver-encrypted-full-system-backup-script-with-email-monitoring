#!/bin/bash

#####################################################################
# AUTOMATISCHES BACKUP-SCRIPT MIT FSARCHIVER UND VERSIONIERUNG
#####################################################################
# Dieses Script erstellt automatisierte Backups von Dateisystemen
# mit fsarchiver und unterstützt:
# - Konfigurations-Assistent (erkennt Laufwerke und fragt alle Einstellungen ab)
# - UUID-basierte Erkennung von lokalen Backup-Laufwerken
# - Netzwerk-Laufwerke (SMB/CIFS, NFS) über Netzwerk-Pfad-Erkennung
# - Intelligente Auswahl des optimalen Backup-Laufwerks
# - Automatische Versionierung mit konfigurierbarer Anzahl zu behaltender Versionen
# - Verschlüsselte Archive (optional)
# - E-Mail-Benachrichtigungen über msmtp (optional, übernimmt eine bestehende ssmtp-Einrichtung)
# - Ausschluss bestimmter Pfade vom Backup
# - ZSTD-Kompression mit konfigurierbarem Level
# - Backup-Validierung (Dateigrösse und Existenz)
# - Schutz vor Backup auf das gleiche Laufwerk wie die Quelle
# - Umgang mit temporären fsarchiver Mount-Points
# - Korrekte Behandlung von Unterbrechungen (CTRL+C, SIGTERM, etc.)
#
# AUFRUF:
#   sudo ./fsarchiver-full-backup-de.sh              Backup ausführen
#   sudo ./fsarchiver-full-backup-de.sh --setup      Konfigurations-Assistent starten
#   sudo ./fsarchiver-full-backup-de.sh --mail-setup E-Mail-Versand einrichten oder migrieren (msmtp)
#   sudo ./fsarchiver-full-backup-de.sh --config F   Andere Konfigurationsdatei verwenden
#   sudo ./fsarchiver-full-backup-de.sh --update-config Ältere Konfigurationsdatei vervollständigen
#   ./fsarchiver-full-backup-de.sh --help            Hilfe anzeigen
#
# KONFIGURATION:
# Alle Einstellungen stehen in der Konfigurationsdatei (Standard:
# /etc/fsarchiver-backup.conf): Quellen, Ziele, Versionen, Kompression,
# Verschlüsselung, E-Mail-Texte und die Ausschlussliste. Der Assistent
# (--setup) schreibt sie vollständig und kommentiert; --update-config ergänzt
# Optionen, die in einer älteren Datei fehlen. Das Script selbst enthält nur
# die Startwerte für eine neue Datei und kann unverändert in ein
# Git-Repository eingecheckt werden.
#####################################################################

#####################################################################
# STARTWERTE (für eine neue Konfigurationsdatei und für Optionen, die einer älteren fehlen)
#####################################################################

# Pfad der Konfigurationsdatei (kann mit --config oder der Umgebungsvariable
# FSARCHIVER_BACKUP_CONFIG geändert werden)
CONFIG_FILE="${FSARCHIVER_BACKUP_CONFIG:-/etc/fsarchiver-backup.conf}"

# Startwerte für eine neue Konfigurationsdatei und für Optionen, die einer älteren fehlen.
# Die Beschreibung jeder Option wird in die Konfigurationsdatei geschrieben.
declare -A BACKUP_PARAMETERS=()
BACKUP_DRIVE_UUIDS=()
VERSIONS_TO_KEEP=1
BACKUP_LOG="/var/log/fsarchiver-bkp.log"
PASSWORD_FILE=""
MAIL_ENABLED=false
MAIL_FROM=""
MAIL_TO=""
MAIL_SUBJECT_ERROR='[FEHLER] Fehler bei der Datensicherung von {HOSTNAME}'
MAIL_SUBJECT_SUCCESS='[ERFOLG] Datensicherung von {HOSTNAME} erfolgreich abgeschlossen'
MAIL_SUBJECT_INTERRUPTED='[ABBRUCH] Datensicherung von {HOSTNAME} wurde unterbrochen'
MAIL_BODY_SUCCESS="Datensicherung erfolgreich abgeschlossen am: {BACKUP_DATE}\nLaufzeit: {RUNTIME_MIN} Minuten und {RUNTIME_SEC} Sekunden."
MAIL_BODY_ERROR="Datensicherung fehlgeschlagen!\n\nBackup-Start: {BACKUP_DATE}\nLaufzeit: {RUNTIME_MIN} Minuten und {RUNTIME_SEC} Sekunden.\n\nFEHLERBERICHT:\n{ERROR_DETAILS}"
MAIL_BODY_INTERRUPTED="Datensicherung wurde unterbrochen!\n\nBackup-Start: {BACKUP_DATE}\nUnterbrochen nach: {RUNTIME_MIN} Minuten und {RUNTIME_SEC} Sekunden.\n\nDie Datensicherung wurde durch Benutzereingriff (CTRL+C) oder Systemsignal beendet.\nUnvollständige Backup-Dateien wurden entfernt."
ZSTD_COMPRESSION_VALUE=10

# Standard-Ausschlussliste, wird unverändert (mit Kommentaren) in die Konfigurationsdatei geschrieben
read -r -d '' DEFAULT_EXCLUDES <<'EXCLUDES_EOF' || true
# Pfade die vom Backup ausgeschlossen werden sollen
# 
# WICHTIG: WIE FSARCHIVER AUSSCHLÜSSE FUNKTIONIEREN:
# =====================================================
# 
# fsarchiver verwendet Shell-Wildcards (Glob-Patterns) für Ausschlüsse.
# Die Patterns werden gegen den VOLLSTÄNDIGEN PFAD vom ROOT des gesicherten Dateisystems verglichen.
# 
# CASE-SENSITIVITY (GROSS-/KLEINSCHREIBUNG):
# ==========================================
# Die Patterns sind CASE-SENSITIVE (unterscheiden Gross-/Kleinschreibung)!
# - "*/cache/*" findet NICHT "*/Cache/*" oder "*/CACHE/*"
# - Für beide Varianten: "*/[Cc]ache/*" oder separate Patterns verwenden
# - Häufige Varianten: cache/Cache, temp/Temp, tmp/Tmp, log/Log
# 
# BEISPIELE:
# ---------
# Für einen Pfad wie: /home/user/.var/app/com.adobe.Reader/cache/fontconfig/file.txt
# 
# ✗ FALSCH: "/cache/*"           - Matcht NICHT, da /cache nicht am Root liegt
# ✗ FALSCH: "cache/*"            - Matcht NICHT, da es nicht den vollständigen Pfad abdeckt  
# ✓ RICHTIG: "*/cache/*"         - Matcht JEDE cache-Directory auf jeder Ebene
# ✓ RICHTIG: "/home/*/cache/*"   - Matcht cache-Directories in jedem Benutzerverzeichnis
# ✓ RICHTIG: "*/.var/*/cache/*"  - Matcht spezielle .var-Anwendungscaches
# ✓ RICHTIG: "*[Cc]ache*"        - Matcht sowohl "cache" als auch "Cache"
# 
# WEITERE PATTERN-BEISPIELE:
# -------------------------
# "*.tmp"              - Alle .tmp Dateien
# "/tmp/*"             - Alles im /tmp Verzeichnis
# "*/logs/*"           - Alle logs-Verzeichnisse auf jeder Ebene
# "/var/log/*"         - Alles in /var/log
# "*/.cache/*"         - Alle .cache-Verzeichnisse (häufig in Benutzerverzeichnissen)
# "*/Trash/*"          - Papierkorb-Verzeichnisse
# "*~"                 - Backup-Dateien (mit ~ am Ende)
# "*/tmp/*"            - Alle tmp-Verzeichnisse
# "*/.thumbnails/*"    - Thumbnail-Caches
# 
# PERFORMANCE-TIPP:
# -----------------
# Spezifische Patterns sind effizienter als sehr allgemeine Patterns.
# Verwenden Sie "*/cache/*" statt "*cache*" wenn möglich.
# Allgemeine Patterns vor spezifischen Patterns verwenden.
#
# KONSOLIDIERTE LINUX-AUSSCHLUSS-LISTE:
# =====================================
EXCLUDE_PATHS=(
    # ===========================================
    # CACHE-VERZEICHNISSE (ALLE VARIANTEN)
    # ===========================================
    
    # Allgemeine Cache-Verzeichnisse (deckt die meisten Browser und Apps ab)
    "*/cache/*"                     # Alle cache-Verzeichnisse (Kleinschreibung)
    "*/Cache/*"                     # Alle Cache-Verzeichnisse (Grossschreibung)  
    "*/.cache/*"                    # Versteckte Cache-Verzeichnisse (Linux-Standard)
    "*/.Cache/*"                    # Versteckte Cache-Verzeichnisse (Grossschreibung)
    "*/caches/*"                    # Plural-Form cache-Verzeichnisse
    "*/Caches/*"                    # Plural-Form Cache-Verzeichnisse (Grossschreibung)
    "*/cache2/*"                    # Browser Cache2-Verzeichnisse (Firefox, etc.)
    
    # Spezifische Cache-Verzeichnisse (robustere Patterns)
    "/root/.cache/*"                # Root-Benutzer Cache (spezifisch)
    "/home/*/.cache/*"              # Alle Benutzer-Cache-Verzeichnisse (spezifisch)
    "*/mesa_shader_cache/*"         # Mesa GPU Shader Cache
    
    # Spezielle Cache-Typen
    "*/.thumbnails/*"               # Thumbnail-Caches
    "*/thumbnails/*"                # Thumbnail-Caches (ohne Punkt)
    "*/GrShaderCache/*"             # Graphics Shader Cache (Browser/Games)
    "*/GPUCache/*"                  # GPU-Cache (Browser)
    "*/ShaderCache/*"               # Shader-Cache (Games/Graphics)
    "*/Code\ Cache/*"               # Code Cache (Chrome/Chromium/Electron Apps)
    
    # ===========================================
    # TEMPORÄRE VERZEICHNISSE UND DATEIEN
    # ===========================================
    
    # Standard temporäre Verzeichnisse
    "/tmp/*"                        # Temporäre Dateien
    "/var/tmp/*"                    # Variable temporäre Dateien
    "*/tmp/*"                       # Alle tmp-Verzeichnisse
    "*/Tmp/*"                       # Alle Tmp-Verzeichnisse (Grossschreibung)
    "*/temp/*"                      # Alle temp-Verzeichnisse
    "*/Temp/*"                      # Alle Temp-Verzeichnisse (Grossschreibung)
    "*/TEMP/*"                      # Alle TEMP-Verzeichnisse (Grossschreibung)
    "*/.temp/*"                     # Versteckte temp-Verzeichnisse
    "*/.Temp/*"                     # Versteckte Temp-Verzeichnisse (Grossschreibung)
    
    # Browser-spezifische temporäre Verzeichnisse
    "*/Greaselion/Temp/*"           # Brave Browser Greaselion Temp-Verzeichnisse
    "*/BraveSoftware/*/Cache/*"     # Brave Browser Cache
    "*/BraveSoftware/*/cache/*"     # Brave Browser cache (Kleinschreibung)
    
    # Temporäre Dateien
    "*.tmp"                         # Temporäre Dateien
    "*.temp"                        # Temporäre Dateien
    "*.TMP"                         # Temporäre Dateien (Grossschreibung)
    "*.TEMP"                        # Temporäre Dateien (Grossschreibung)
    
    # ===========================================
    # LOG-VERZEICHNISSE UND DATEIEN
    # ===========================================
    
    # System-Logs
    "/var/log/*"                    # System-Log-Dateien (allgemein)
    "/var/log/journal/*"            # SystemD Journal Logs (können sehr gross werden)
    "*/logs/*"                      # Alle log-Verzeichnisse
    "*/Logs/*"                      # Alle Log-Verzeichnisse (Grossschreibung)
    
    # Log-Dateien
    "*.log"                         # Log-Dateien
    "*.log.*"                       # Rotierte Log-Dateien
    "*.LOG"                         # Log-Dateien (Grossschreibung)
    "*/.xsession-errors*"           # X-Session-Logs
    "*/.wayland-errors*"            # Wayland-Session-Logs
    
    # ===========================================
    # SYSTEM-CACHE UND SPOOL
    # ===========================================
    
    # HINWEIS: Alle /var/cache/* Patterns sind durch */cache/* abgedeckt
    "/var/spool/*"                  # Spool-Verzeichnisse (Druckjobs, etc.)
    
    # ===========================================
    # MOUNT-POINTS UND VIRTUELLE DATEISYSTEME
    # ===========================================
    
    # Externe Laufwerke und Mount-Points
    "/media/*"                      # Externe Laufwerke
    "/mnt/*"                        # Mount-Points
    "/run/media/*"                  # Moderne Mount-Points
    
    # Virtuelle Dateisysteme (sollten nicht in Backups)
    "/proc/*"                       # Prozess-Informationen
    "/sys/*"                        # System-Informationen  
    "/dev/*"                        # Geräte-Dateien
    "/run/*"                        # Laufzeit-Informationen
    "/var/run/*"                    # Runtime Variable Files (meist symlink zu /run)
    "/var/lock/*"                   # Lock Files (meist symlink zu /run/lock)
    
    # ===========================================
    # ENTWICKLUNG UND BUILD-VERZEICHNISSE
    # ===========================================
    
    # Node.js und JavaScript
    "*/node_modules/*"              # Node.js-Pakete
    "*/.npm/*"                      # NPM-Cache
    "*/.yarn/*"                     # Yarn-Cache
    
    # Rust
    "*/target/debug/*"              # Rust Debug Builds
    "*/target/release/*"            # Rust Release Builds
    "*/.cargo/registry/*"           # Rust Cargo Registry Cache
    
    # Go
    "*/.go/pkg/*"                   # Go Package Cache
    
    # Build-Verzeichnisse (allgemein)
    "*/target/*"                    # Rust/Java-Build-Verzeichnisse (allgemein)
    "*/build/*"                     # Build-Verzeichnisse
    "*/Build/*"                     # Build-Verzeichnisse (Grossschreibung)
    "*/.gradle/*"                   # Gradle-Cache
    "*/.m2/repository/*"            # Maven-Repository
    
    # Python
    "*/__pycache__/*"               # Python-Cache
    "*/.pytest_cache/*"             # Pytest-Cache
    "*.pyc"                         # Python-Compiled-Dateien
    
    # ===========================================
    # CONTAINER UND VIRTUALISIERUNG
    # ===========================================
    
    "/var/lib/docker/*"             # Docker-Daten
    "/var/lib/containers/*"         # Podman/Container-Daten
    
    # ===========================================
    # FLATPAK UND SNAP CACHE-VERZEICHNISSE
    # ===========================================
    
    # Flatpak Repository und Cache (sicher ausschliessbar - können neu heruntergeladen werden)
    "/var/lib/flatpak/repo/*"       # OSTree Repository Objects (wie Git Objects)
    "/var/lib/flatpak/.refs/*"      # OSTree References
    "/var/lib/flatpak/system-cache/*" # System Cache
    "/var/lib/flatpak/user-cache/*" # User Cache
    
    # Flatpak App-spezifische Caches (Benutzer-Verzeichnisse)
    "/home/*/.var/app/*/cache/*"    # App-spezifische Caches
    "/home/*/.var/app/*/Cache/*"    # App-spezifische Caches (Grossschreibung)
    "/home/*/.var/app/*/.cache/*"   # Versteckte Caches in Apps
    "*/.var/app/*/cache/*"          # Alle Flatpak App-Caches
    "*/.var/app/*/Cache/*"          # Alle Flatpak App-Caches (Grossschreibung)
    
    # Snap Cache-Verzeichnisse
    "/var/lib/snapd/cache/*"        # Snap Cache
    "/home/*/snap/*/common/.cache/*" # Snap App-Caches
    
    # OPTIONAL - Wenn Sie Flatpak Apps nicht neu installieren möchten, 
    # kommentieren Sie diese Zeilen aus:
    # "/var/lib/flatpak/runtime/*"  # Runtime-Umgebungen (können neu installiert werden)
    # "/var/lib/flatpak/app/*"      # Installierte Apps (können neu installiert werden)
    
    # ===========================================
    # BACKUP- UND ALTE DATEIEN
    # ===========================================
    
    # Backup-Dateien
    "*~"                            # Backup-Dateien (Editor-Backups - immer ausschliessen)
    
    # Backup-Dateien (OPTIONAL - auskommentieren wenn Backup-Dateien behalten werden sollen)
    # "*.bak"                       # Backup-Dateien
    # "*.BAK"                       # Backup-Dateien (Grossschreibung)
    # "*.backup"                    # Backup-Dateien
    # "*.BACKUP"                    # Backup-Dateien (Grossschreibung)
    # "*.old"                       # Alte Dateien
    # "*.OLD"                       # Alte Dateien (Grossschreibung)
    
    # ===========================================
    # PAPIERKORB (OPTIONAL - auskommentiert, da Papierkorb standardmässig gesichert werden soll)
    # ===========================================
    
    # HINWEIS: Papierkorb-Verzeichnisse sind standardmässig NICHT ausgeschlossen,
    # da sie wichtige gelöschte Dateien enthalten können, die wiederhergestellt werden müssen.
    # Entkommentieren Sie diese Zeilen nur wenn Sie sicher sind, dass der Papierkorb 
    # nicht gesichert werden soll:
    
    # "*/.Trash/*"                  # Papierkorb
    # "*/Trash/*"                   # Papierkorb (ohne Punkt)
    # "*/.local/share/Trash/*"      # Papierkorb (moderne Linux-Location)
    # "*/RecycleBin/*"              # Windows-Style Papierkorb (falls vorhanden)
    
    # ===========================================
    # SWAP-DATEIEN
    # ===========================================
    
    "/swapfile"                     # Standard-Swap-Datei
    "/swap.img"                     # Alternative Swap-Datei
    "*.swap"                        # Swap-Dateien
    "*.SWAP"                        # Swap-Dateien (Grossschreibung)
    
    # ===========================================
    # SONSTIGE HÄUFIGE AUSSCHLÜSSE
    # ===========================================
    
    # Sonstige häufige Ausschlüsse
    # HINWEIS: Spezifische Flatpak/Snap-Cache-Patterns sind redundant, da bereits durch 
    # */cache/* und */.cache/* abgedeckt
    
    # Lock- und Socket-Dateien
    "*/.X11-unix/*"                 # X11-Sockets
    "*/lost+found/*"                # Lost+Found-Verzeichnisse
    "*/.gvfs/*"                     # GVFS-Mount-Points
    
    # Multimedia-Caches
    "*/.dvdcss/*"                   # DVD-CSS-Cache
    "*/.mplayer/*"                  # MPlayer-Cache
    "*/.adobe/Flash_Player/*"       # Flash-Player-Cache
    
    # Verschlüsselte Verzeichnisse wenn unmounted
    "*/.ecryptfs/*"                 # eCryptFS
    
    # ===========================================
    # GROSSE IMAGE-DATEIEN (OPTIONAL - auskommentiert da sie sehr gross sein können)
    # ===========================================
    
    # HINWEIS: Diese Patterns sind auskommentiert, da Image-Dateien oft wichtige
    # Daten enthalten können. Entkommentieren Sie diese nur wenn Sie sicher sind,
    # dass diese Dateien nicht gesichert werden sollen:
    
    # "*.iso"                       # ISO Image Files 
    # "*.img"                       # Disk Image Files
    # "*.vdi"                       # VirtualBox Images (können sehr gross sein)
    # "*.vmdk"                      # VMware Images (können sehr gross sein)
    
    # Games und Steam (spezifische Caches/Logs die nicht durch */cache/* abgedeckt werden)
    "*/.steam/steam/logs/*"         # Steam-Logs
    "*/.steam/steam/dumps/*"        # Steam-Crash-Dumps
    "*/.local/share/Steam/logs/*"   # Steam-Logs (alternative Location)
)
EXCLUDES_EOF
eval "$DEFAULT_EXCLUDES"

#####################################################################
# SYSTEM-FUNKTIONEN UND HILFSFUNKTIONEN
#####################################################################

# Farbcodes für formatierte Ausgabe
RED='\033[1;31;43m'     # Fetter roter Text auf gelbem Hintergrund für maximale Sichtbarkeit von Fehlern
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Globale Variablen für Fehlerbehandlung und Signal-Behandlung
ERROR=0
ERROR_MSG=""
SCRIPT_INTERRUPTED=false
CURRENT_BACKUP_FILE=""
CURRENT_FSARCHIVER_PID=""
SCRIPT_PATH="$(readlink -f "$0" 2>/dev/null || echo "$0")"
RUN_SETUP=false
RUN_MAIL_SETUP=false
RUN_UPDATE_CONFIG=false
MAIL_BACKEND=""

# Funktion zum Versenden einer E-Mail (nur wenn MAIL_ENABLED=true)
# Parameter: $1 = Betreff, $2 = Inhalt (\n wird als Zeilenumbruch interpretiert)
send_mail() {
    local subject="${1//\{HOSTNAME\}/$(hostname)}"
    local body="${2//\{HOSTNAME\}/$(hostname)}"

    if [[ "${MAIL_ENABLED:-false}" != true ]]; then
        return 0
    fi

    # ssmtp nur als Übergangslösung, bis --mail-setup migriert hat
    local sender=(msmtp -t)
    [[ "${MAIL_BACKEND:-msmtp}" == ssmtp ]] && sender=(ssmtp -t)

    if printf 'From: %s\nSubject: %s\nTo: %s\nContent-Type: text/plain; charset=UTF-8\n\n%b\n' "$MAIL_FROM" "$subject" "$MAIL_TO" "$body" | timeout 120 "${sender[@]}" 2>/dev/null; then
        echo -e "${GREEN}✓ E-Mail versendet an $MAIL_TO${NC}"
        return 0
    else
        echo -e "${RED}✗ E-Mail konnte nicht versendet werden (prüfen mit: sudo $SCRIPT_PATH --mail-setup)${NC}"
        return 1
    fi
}

show_usage() {
    cat <<EOF
Verwendung: $(basename "$0") [OPTIONEN]

Erstellt versionierte fsarchiver-Backups der konfigurierten Dateisysteme.

Optionen:
  -s, --setup          Konfigurations-Assistent starten (erstellt oder ändert die Konfiguration)
  -m, --mail-setup     E-Mail-Versand über msmtp einrichten (übernimmt eine bestehende ssmtp-Einrichtung)
  -u, --update-config  Alle Optionen in die Konfigurationsdatei schreiben (behält Werte, ergänzt fehlende)
  -c, --config DATEI   Konfigurationsdatei verwenden (Standard: /etc/fsarchiver-backup.conf)
  -h, --help           Diese Hilfe anzeigen

Ohne Konfigurationsdatei startet bei interaktivem Aufruf automatisch der Assistent.
Bei nicht-interaktivem Aufruf (z.B. cron) bricht das Script mit einem Hinweis ab.
EOF
}

# Kommandozeilen-Argumente verarbeiten
while (( $# > 0 )); do
    case "$1" in
        -s|--setup)
            RUN_SETUP=true
            ;;
        -m|--mail-setup)
            RUN_MAIL_SETUP=true
            ;;
        -u|--update-config)
            RUN_UPDATE_CONFIG=true
            ;;
        -c|--config)
            shift
            if [[ -z "${1:-}" ]]; then
                echo -e "${RED}Fehler: --config benötigt einen Dateipfad${NC}" >&2
                exit 1
            fi
            CONFIG_FILE="$1"
            ;;
        --config=*)
            CONFIG_FILE="${1#*=}"
            ;;
        -h|--help)
            show_usage
            exit 0
            ;;
        *)
            echo -e "${RED}Unbekannte Option: $1${NC}" >&2
            show_usage >&2
            exit 1
            ;;
    esac
    shift
done

# Prüfung ob das Script als root ausgeführt wird
if [[ $EUID -ne 0 ]]; then
   echo -e "${RED}Das Script muss als root ausgeführt werden. Beende...${NC}"
   exit 1
fi

#####################################################################
# SIGNAL-BEHANDLUNG UND AUFRÄUMFUNKTIONEN
#####################################################################

# Funktion zum Aufräumen bei Unterbrechung
cleanup_on_interrupt() {
    echo -e "\n${YELLOW}Backup-Unterbrechung erkannt...${NC}"
    SCRIPT_INTERRUPTED=true
    ERROR=1
    ERROR_MSG+="Backup wurde durch Benutzereingriff oder Systemsignal unterbrochen.\n"
    
    # Versuche fsarchiver-Prozess zu beenden, falls noch aktiv
    if [[ -n "$CURRENT_FSARCHIVER_PID" ]]; then
        echo -e "${YELLOW}Beende fsarchiver-Prozess (PID: $CURRENT_FSARCHIVER_PID)...${NC}"
        kill -TERM "$CURRENT_FSARCHIVER_PID" 2>/dev/null
        sleep 2
        # Falls der Prozess immer noch läuft, force kill
        if kill -0 "$CURRENT_FSARCHIVER_PID" 2>/dev/null; then
            echo -e "${YELLOW}Erzwinge Beendigung von fsarchiver-Prozess...${NC}"
            kill -KILL "$CURRENT_FSARCHIVER_PID" 2>/dev/null
        fi
        CURRENT_FSARCHIVER_PID=""
    fi
    
    # Entferne unvollständige Backup-Datei
    if [[ -n "$CURRENT_BACKUP_FILE" && -f "$CURRENT_BACKUP_FILE" ]]; then
        echo -e "${YELLOW}Entferne unvollständige Backup-Datei: $(basename "$CURRENT_BACKUP_FILE")${NC}"
        rm -f "$CURRENT_BACKUP_FILE"
        if [[ $? -eq 0 ]]; then
            echo -e "${GREEN}✓ Unvollständige Backup-Datei entfernt${NC}"
        else
            echo -e "${RED}✗ Fehler beim Entfernen der unvollständigen Backup-Datei${NC}"
            ERROR_MSG+="Fehler beim Entfernen der unvollständigen Backup-Datei: $CURRENT_BACKUP_FILE\n"
        fi
        CURRENT_BACKUP_FILE=""
    fi
    
    # Bereinige fsarchiver Mount-Points bei Unterbrechung
    echo -e "${YELLOW}Bereinige fsarchiver Mount-Points nach Unterbrechung...${NC}"
    cleanup_fsarchiver_mounts true
    
    # Log-Eintrag für Unterbrechung
    if [[ -n "$BACKUP_LOG" ]]; then
        echo "Backup unterbrochen: $(date +%d.%B.%Y,%T)" >> "$BACKUP_LOG"
    fi
    
    echo -e "${YELLOW}Aufräumen abgeschlossen. Script wird beendet.${NC}"
}

# Funktion zum Senden der Abbruch-E-Mail und Beenden
send_interrupted_mail_and_exit() {
    # Laufzeit berechnen
    if [[ -n "$TIME_START" ]]; then
        TIME_DIFF=$(($(date +"%s")-${TIME_START}))
        RUNTIME_MINUTES=$((${TIME_DIFF} / 60))
        RUNTIME_SECONDS=$((${TIME_DIFF} % 60))
    else
        RUNTIME_MINUTES=0
        RUNTIME_SECONDS=0
    fi
    
    # Abbruch-E-Mail senden
    local mail_body="${MAIL_BODY_INTERRUPTED}"
    mail_body="${mail_body//\{BACKUP_DATE\}/${BACKUP_START_DATE:-$(date +%d.%B.%Y,%T)}}"
    mail_body="${mail_body//\{RUNTIME_MIN\}/$RUNTIME_MINUTES}"
    mail_body="${mail_body//\{RUNTIME_SEC\}/$RUNTIME_SECONDS}"
    
    send_mail "$MAIL_SUBJECT_INTERRUPTED" "$mail_body"
    
    echo -e "${RED}========================================${NC}"
    echo -e "${RED}BACKUP WURDE UNTERBROCHEN${NC}"
    echo -e "${RED}Laufzeit: $RUNTIME_MINUTES Minuten und $RUNTIME_SECONDS Sekunden${NC}"
    echo -e "${RED}========================================${NC}"
    
    exit 130  # Standard Exit-Code für SIGINT
}


#####################################################################
# E-MAIL-VERSAND (msmtp, mit Migration vom nicht mehr gepflegten ssmtp)
#####################################################################

MSMTP_CONFIG="/etc/msmtprc"
SSMTP_CONFIG="/etc/ssmtp/ssmtp.conf"
# NixOS: /etc/msmtprc entsteht im für alle lesbaren Nix-Store, deshalb liegt
# das Passwort in dieser nur für root lesbaren Datei und wird per passwordeval gelesen.
NIXOS_MSMTP_PASSWORD_FILE="/etc/msmtp-password"

# Gibt aus: nixos | debian | fedora | arch | suse | unknown
detect_platform() {
    if [[ -f /etc/NIXOS ]] || grep -qs '^ID=nixos' /etc/os-release; then
        echo "nixos"
    elif command -v apt-get &>/dev/null; then
        echo "debian"
    elif command -v dnf &>/dev/null; then
        echo "fedora"
    elif command -v pacman &>/dev/null; then
        echo "arch"
    elif command -v zypper &>/dev/null; then
        echo "suse"
    else
        echo "unknown"
    fi
}

# Rückgabe 0, wenn eine ssmtp-Konfiguration mit Mailserver existiert
ssmtp_is_configured() {
    [[ -r "$SSMTP_CONFIG" ]] && grep -qi '^[[:space:]]*mailhub[[:space:]]*=' "$SSMTP_CONFIG"
}

# Rückgabe 0, wenn msmtp installiert ist und eine Systemkonfiguration hat
msmtp_is_configured() {
    command -v msmtp &>/dev/null && [[ -r "$MSMTP_CONFIG" ]] &&
        grep -qE '^[[:space:]]*host[[:space:]]+' "$MSMTP_CONFIG"
}

# Wert eines ssmtp-Schlüssels (ssmtp ignoriert Gross-/Kleinschreibung). Der letzte gilt.
ssmtp_value() {
    local key="$1" line k v result=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# || "$line" != *=* ]] && continue
        k="${line%%=*}"; v="${line#*=}"
        k="${k//[[:space:]]/}"
        v="${v%$'\r'}"
        v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
        [[ "${k,,}" == "${key,,}" ]] && result="$v"
    done < "$SSMTP_CONFIG"
    printf '%s' "$result"
}

# MS_* aus /etc/ssmtp/ssmtp.conf füllen
load_ssmtp_settings() {
    local hub starttls tls ca
    hub=$(ssmtp_value mailhub)
    MS_HOST="${hub%%:*}"
    if [[ "$hub" == *:* ]]; then MS_PORT="${hub##*:}"; else MS_PORT=25; fi
    [[ "$MS_PORT" =~ ^[0-9]{1,5}$ ]] || MS_PORT=25
    MS_AUTH_USER=$(ssmtp_value AuthUser)
    MS_PASSWORD=$(ssmtp_value AuthPass)
    # services.ssmtp von NixOS hält das Passwort in einer eigenen Datei
    local passfile
    passfile=$(ssmtp_value AuthPassFile)
    if [[ -z "$MS_PASSWORD" && -n "$passfile" && -r "$passfile" ]]; then
        MS_PASSWORD=$(<"$passfile")
    fi
    MS_DOMAIN=$(ssmtp_value hostname)
    starttls=$(ssmtp_value UseSTARTTLS)
    tls=$(ssmtp_value UseTLS)
    ca=$(ssmtp_value TLS_CA_File)
    if [[ "${starttls,,}" == yes ]]; then
        MS_TLS="starttls"
    elif [[ "${tls,,}" == yes ]]; then
        MS_TLS="tls"
    else
        MS_TLS="none"
    fi
    MS_TRUST="$ca"
    if [[ "$MS_AUTH_USER" == *@* ]]; then
        MS_FROM="$MS_AUTH_USER"
    else
        MS_FROM="$MS_FALLBACK_FROM"
    fi
}

# Reine Adresse aus "Name <adresse>" oder "adresse"
mail_address_of() {
    local s="$1"
    if [[ "$s" == *"<"*">"* ]]; then
        s="${s##*<}"; s="${s%%>*}"
    fi
    printf '%s' "$s"
}

# Wert für msmtprc quotieren. msmtp 1.8.24 entfernt nur die äusseren
# Anführungszeichen und kennt keine Escapes (gemessen: "a\\b" wird als a\\b gelesen).
msmtp_quote() {
    printf '"%s"' "$1"
}

# Passwort für die Anzeige maskieren
mask_secret() {
    local s="$1"
    (( ${#s} == 0 )) && { printf '%s' "(keines)"; return; }
    printf '%s' "${s:0:1}$(printf '%*s' $(( ${#s} - 1 )) '' | tr ' ' '*')"
}

# msmtp-Konfiguration aus MS_* auf stdout schreiben (Passwort in der Datei; NixOS nutzt print_nixos_msmtp_block)
generate_msmtprc() {
    echo "# msmtp-Konfiguration für $(basename "$SCRIPT_PATH")"
    echo "# Geschrieben von der Mail-Einrichtung am $(date '+%d.%m.%Y %H:%M:%S')"
    echo "defaults"
    if [[ "$MS_TLS" == none ]]; then
        echo "tls            off"
    else
        echo "tls            on"
        # Ohne tls_trust_file nutzt msmtp den System-Zertifikatsspeicher (Pfad je Distribution verschieden)
        [[ -n "$MS_TRUST" ]] && echo "tls_trust_file $(msmtp_quote "$MS_TRUST")"
        if [[ "$MS_TLS" == starttls ]]; then
            echo "tls_starttls   on"
        else
            echo "tls_starttls   off"
        fi
    fi
    echo "timeout        30"
    echo ""
    echo "account        default"
    echo "host           $(msmtp_quote "$MS_HOST")"
    echo "port           $MS_PORT"
    [[ -n "$MS_DOMAIN" ]] && echo "domain         $(msmtp_quote "$MS_DOMAIN")"
    echo "from           $(msmtp_quote "$MS_FROM")"
    if [[ -n "$MS_AUTH_USER" ]]; then
        echo "auth           on"
        echo "user           $(msmtp_quote "$MS_AUTH_USER")"
        echo "password       $(msmtp_quote "$MS_PASSWORD")"
    else
        echo "auth           off"
    fi
}

# Nix-String-Literal: escapt \, " und ${
nix_string() {
    local s="${1//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//\$\{/\\\$\{}"
    printf '"%s"' "$s"
}

# NixOS: configuration.nix-Block, gleichwertig zu generate_msmtprc
print_nixos_msmtp_block() {
    echo "  programs.msmtp = {"
    echo "    enable = true;"
    echo "    accounts.default = {"
    echo "      host = $(nix_string "$MS_HOST");"
    echo "      port = $MS_PORT;"
    if [[ "$MS_TLS" == none ]]; then
        echo "      tls = \"off\";"
    else
        echo "      tls = \"on\";"
        echo "      tls_starttls = \"$([[ "$MS_TLS" == starttls ]] && echo on || echo off)\";"
        [[ -n "$MS_TRUST" ]] && echo "      tls_trust_file = $(nix_string "$MS_TRUST");"
    fi
    [[ -n "$MS_DOMAIN" ]] && echo "      domain = $(nix_string "$MS_DOMAIN");"
    echo "      from = $(nix_string "$MS_FROM");"
    if [[ -n "$MS_AUTH_USER" ]]; then
        echo "      auth = \"on\";"
        echo "      user = $(nix_string "$MS_AUTH_USER");"
        echo "      passwordeval = \"cat $NIXOS_MSMTP_PASSWORD_FILE\";"
    else
        echo "      auth = \"off\";"
    fi
    echo "    };"
    echo "  };"
}

# msmtp installieren (fragt vorher). NixOS: Deklaration zeigen und auf den Rebuild warten.
ensure_msmtp_installed() {
    local platform="$1"
    command -v msmtp &>/dev/null && { echo -e "${GREEN}✓ msmtp ist installiert${NC}"; return 0; }
    echo -e "${YELLOW}msmtp ist noch nicht installiert.${NC}"
    local cmd=""
    case "$platform" in
        debian) cmd="apt-get update && apt-get install -y msmtp ca-certificates" ;;
        fedora) cmd="dnf install -y msmtp ca-certificates" ;;
        arch)   cmd="pacman -S --noconfirm msmtp ca-certificates" ;;
        suse)   cmd="zypper --non-interactive install msmtp ca-certificates" ;;
        nixos)
            echo "NixOS installiert Pakete deklarativ. Der vollständige Block für"
            echo "/etc/nixos/configuration.nix wird am Ende der Mail-Einrichtung angezeigt;"
            echo "er installiert auch msmtp (programs.msmtp.enable)."
            return 2
            ;;
        *)
            echo -e "${RED}Unbekannter Paketmanager. Bitte msmtp manuell installieren und die Mail-Einrichtung erneut starten.${NC}"
            return 1
            ;;
    esac
    if ! wizard_yes_no "Jetzt installieren: $cmd ?" "j"; then
        echo -e "${YELLOW}msmtp wurde nicht installiert.${NC}"
        return 1
    fi
    if bash -c "$cmd" && command -v msmtp &>/dev/null; then
        echo -e "${GREEN}✓ msmtp installiert ($(msmtp --version | head -n1))${NC}"
        return 0
    fi
    echo -e "${RED}✗ Installation fehlgeschlagen. Bitte msmtp manuell installieren.${NC}"
    return 1
}

# Server-Einstellungen abfragen, MS_* als Vorschläge
mail_ask_server_settings() {
    local choice default_choice pw
    while true; do
        MS_HOST=$(wizard_ask "SMTP-Server (z.B. mail.example.com)" "$MS_HOST")
        [[ "$MS_HOST" =~ ^[A-Za-z0-9.-]+$ ]] && break
        echo -e "${YELLOW}  Bitte einen Hostnamen ohne Protokoll und Port eingeben.${NC}"
    done
    case "$MS_TLS" in tls) default_choice=2 ;; none) default_choice=3 ;; *) default_choice=1 ;; esac
    echo "  Verschlüsselung:"
    echo "    1) STARTTLS (meist Port 587) - empfohlen"
    echo "    2) SSL/TLS  (meist Port 465)"
    echo "    3) keine    (Port 25, nur in einem vertrauenswürdigen Netz)"
    choice=$(wizard_number "Auswahl" "$default_choice" 1 3)
    case "$choice" in
        1) MS_TLS="starttls"; [[ -z "$MS_PORT" || "$MS_PORT" == 465 ]] && MS_PORT=587 ;;
        2) MS_TLS="tls";      [[ -z "$MS_PORT" || "$MS_PORT" == 587 || "$MS_PORT" == 25 ]] && MS_PORT=465 ;;
        3) MS_TLS="none";     [[ -z "$MS_PORT" ]] && MS_PORT=25 ;;
    esac
    MS_PORT=$(wizard_number "Port" "$MS_PORT" 1 65535)
    MS_AUTH_USER=$(wizard_ask "SMTP-Benutzername (leer = ohne Anmeldung)" "$MS_AUTH_USER")
    if [[ "$MS_TLS" == none && -n "$MS_AUTH_USER" ]]; then
        echo -e "${YELLOW}  Warnung: Ohne Verschlüsselung sendet msmtp das Passwort nicht im Klartext.${NC}"
        echo -e "${YELLOW}  STARTTLS oder SSL/TLS wählen, wenn der Server eine Anmeldung verlangt.${NC}"
    fi
    if [[ -n "$MS_AUTH_USER" ]]; then
        while true; do
            IFS= read -e -r -i "$MS_PASSWORD" -p "$(wizard_prompt "SMTP-Passwort (wird beim Tippen angezeigt): ")" pw </dev/tty
            [[ -n "$pw" ]] && { MS_PASSWORD="$pw"; break; }
            echo -e "${YELLOW}  Das Passwort darf nicht leer sein.${NC}"
        done
    else
        MS_PASSWORD=""
    fi
    if [[ -z "$MS_FROM" ]]; then
        if [[ "$MS_AUTH_USER" == *@* ]]; then MS_FROM="$MS_AUTH_USER"; else MS_FROM="$MS_FALLBACK_FROM"; fi
    fi
    while true; do
        MS_FROM=$(wizard_ask "Absenderadresse für den Versand (die meisten Anbieter verlangen die Login-Adresse)" "$MS_FROM")
        [[ "$MS_FROM" == ?*@?*.?* ]] && break
        echo -e "${YELLOW}  Bitte eine gültige E-Mail-Adresse eingeben.${NC}"
    done
}

# MS_* anzeigen (Passwort maskiert)
mail_show_settings() {
    local tls_label
    case "$MS_TLS" in starttls) tls_label="STARTTLS" ;; tls) tls_label="SSL/TLS" ;; *) tls_label="keine" ;; esac
    echo "  Server:          $MS_HOST:$MS_PORT"
    echo "  Verschlüsselung: $tls_label"
    echo "  Benutzer:        ${MS_AUTH_USER:-(ohne Anmeldung)}"
    [[ -n "$MS_AUTH_USER" ]] && echo "  Passwort:        $(mask_secret "$MS_PASSWORD")"
    echo "  Absender:        $MS_FROM"
    [[ -n "$MS_DOMAIN" ]] && echo "  EHLO-Name:       $MS_DOMAIN"
    return 0
}

# Verbindungstest gegen eine Konfigurationsdatei. $1 = Datei
# Prüft DNS, TCP, TLS und Zertifikat (msmtp --serverinfo, ohne Anmeldung).
mail_test_connection() {
    local cfg="$1" out
    echo -e "${BLUE}Teste Verbindung zu $MS_HOST:$MS_PORT...${NC}"
    if out=$(timeout 40 msmtp -C "$cfg" --serverinfo 2>&1); then
        echo -e "${GREEN}✓ Server erreichbar, Verschlüsselung und Zertifikat OK${NC}"
        return 0
    fi
    echo -e "${RED}✗ Verbindungstest fehlgeschlagen:${NC}"
    printf '%s\n' "$out" | sed 's/^/    /' | head -n 15
    if [[ "$out" == *"STARTTLS"* && "$MS_TLS" == starttls ]]; then
        echo -e "${YELLOW}  Hinweis: Der Server bietet auf diesem Port kein STARTTLS an - SSL/TLS auf Port 465 versuchen.${NC}"
    elif [[ "$out" == *"TLS"* && "$MS_TLS" == tls ]]; then
        echo -e "${YELLOW}  Hinweis: Der Port erwartet eventuell STARTTLS - STARTTLS auf Port 587 versuchen.${NC}"
    fi
    return 1
}

# Test-E-Mail über eine Konfigurationsdatei senden (prüft Anmeldung und Zustellung).
# $1 = Datei, $2 = Empfänger, $3 = From-Header
mail_send_test() {
    local cfg="$1" to="$2" from="$3" out
    echo -e "${BLUE}Sende Test-E-Mail an $to...${NC}"
    if out=$(printf 'From: %s\nTo: %s\nSubject: %s\nContent-Type: text/plain; charset=UTF-8\n\n%s\n' \
            "$from" "$to" "[TEST] fsarchiver-Backup auf $(hostname)" \
            "Dies ist eine Test-E-Mail der Mail-Einrichtung des fsarchiver-Backups. Der Versand über msmtp funktioniert." |
            timeout 60 msmtp -C "$cfg" -t 2>&1); then
        echo -e "${GREEN}✓ Test-E-Mail vom Server angenommen. Bitte den Posteingang von $to prüfen.${NC}"
        return 0
    fi
    echo -e "${RED}✗ Test-E-Mail fehlgeschlagen:${NC}"
    printf '%s\n' "$out" | sed 's/^/    /' | head -n 15
    # Absender abgelehnt (Microsoft 365: SendAsDenied / 5.7.60, Postfix: Sender address rejected): Rückgabe 2
    if [[ "$out" == *SendAsDenied* || "$out" == *"5.7.60"* || "$out" == *"Sender address rejected"* ||
          "$out" == *"not allowed to send"* || "$out" == *"not owned by user"* ]]; then
        echo -e "${YELLOW}  Hinweis: Der Server lehnt die Absenderadresse ab. Die meisten Anbieter akzeptieren nur die Login-Adresse als Absender.${NC}"
        return 2
    fi
    [[ "$out" == *"authentication"* || "$out" == *"535"* ]] &&
        echo -e "${YELLOW}  Hinweis: Benutzername oder Passwort wurden abgelehnt.${NC}"
    return 1
}

# Endgültige msmtp-Konfiguration schreiben (ohne NixOS): root, 0600, alte Datei als .bak
mail_write_msmtprc() {
    local tmp
    tmp=$(mktemp "/etc/.msmtprc.XXXXXX") || return 1
    chmod 600 "$tmp"
    generate_msmtprc > "$tmp" || { rm -f "$tmp"; return 1; }
    chown root:root "$tmp" 2>/dev/null
    if [[ -e "$MSMTP_CONFIG" ]]; then
        cp -p "$MSMTP_CONFIG" "$MSMTP_CONFIG.bak" &&
            echo "  Bisherige Konfiguration gesichert als $MSMTP_CONFIG.bak"
    fi
    mv -f "$tmp" "$MSMTP_CONFIG"
}

# Absender aus dem Anzeigenamen von $1 und der Login-Adresse (nur wenn der Login eine Adresse ist)
mail_login_sender() {
    local addr="$MS_FROM" display
    [[ "$MS_AUTH_USER" == *@* ]] && addr="$MS_AUTH_USER"
    if [[ "$1" == *"<"* ]]; then
        display="${1%%<*}"
        display="${display%"${display##*[![:space:]]}"}"
        printf '%s' "${display:+$display }<$addr>"
    else
        printf '%s' "$addr"
    fi
}

# Wert eines Schlüssels der aktiven msmtp-Konfiguration (ohne Anführungszeichen)
msmtp_value() {
    awk -v k="$1" '$1 == k { $1 = ""; sub(/^[ \t]+/, ""); gsub(/^"|"$/, ""); v = $0 } END { print v }' "$MSMTP_CONFIG"
}

# MAIL_FROM in der Konfigurationsdatei ersetzen (nachdem die Mail-Einrichtung den Absender geändert hat)
config_set_mail_from() {
    local file="$1" value="$2" tmp line found=false
    [[ -f "$file" ]] || return 1
    tmp=$(mktemp "$(dirname "$file")/.fsarchiver-backup.conf.XXXXXX") || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == MAIL_FROM=* ]]; then
            line="MAIL_FROM=$(wizard_quote "$value")"
            found=true
        fi
        printf '%s\n' "$line"
    done < "$file" > "$tmp"
    [[ "$found" == true ]] || printf 'MAIL_FROM=%s\n' "$(wizard_quote "$value")" >> "$tmp"
    chown root:root "$tmp" 2>/dev/null
    chmod 600 "$tmp"
    mv -f "$tmp" "$file"
}

# NixOS: Passwortdatei plus configuration.nix-Block, dann auf den Rebuild warten
mail_finish_nixos() {
    local tmp=""
    if [[ -n "$MS_AUTH_USER" ]]; then
        # Bis zur Bestätigung des Rebuilds zwischengelagert, damit die laufende Konfiguration ihr Passwort behält
        tmp=$(mktemp "/etc/.msmtp-password.XXXXXX") || return 1
        MAIL_TMPCFG="$tmp"
        printf '%s' "$MS_PASSWORD" > "$tmp" || { rm -f -- "$tmp"; return 1; }
        chown root:root "$tmp" 2>/dev/null
    fi
    echo ""
    echo -e "${GREEN}Diesen Block in /etc/nixos/configuration.nix einfügen:${NC}"
    echo ""
    print_nixos_msmtp_block
    echo ""
    if ssmtp_is_configured; then
        echo -e "${YELLOW}Im selben Schritt services.ssmtp entfernen - ssmtp und msmtp stellen beide sendmail bereit, sonst scheitert der Rebuild.${NC}"
    fi
    echo "Danach ausführen:  sudo nixos-rebuild switch"
    while true; do
        wizard_yes_no "Rebuild erledigt - Konfiguration jetzt prüfen?" "j" || return 1
        # Nur die neue Konfiguration zählt: Server, Port und Benutzer müssen den Eingaben entsprechen
        if msmtp_is_configured &&
            [[ "$(msmtp_value host)" == "$MS_HOST" && "$(msmtp_value port)" == "$MS_PORT" &&
               "$(msmtp_value user)" == "$MS_AUTH_USER" ]]; then
            if [[ -n "$tmp" ]]; then
                mv -f "$tmp" "$NIXOS_MSMTP_PASSWORD_FILE" || return 1
                MAIL_TMPCFG=""
                echo -e "${GREEN}✓ Passwort gespeichert in $NIXOS_MSMTP_PASSWORD_FILE (nur root, nie im Nix-Store)${NC}"
            fi
            return 0
        fi
        echo -e "${YELLOW}  msmtp oder die neue $MSMTP_CONFIG ($MS_HOST:$MS_PORT, Benutzer ${MS_AUTH_USER:-keiner}) fehlt noch. Wurde der Block eingefügt und war der Rebuild erfolgreich?${NC}"
    done
}

# Nach erfolgreicher Migration anbieten, ssmtp zu ersetzen oder zu entfernen (Standard: ssmtp behalten)
mail_offer_ssmtp_removal() {
    local platform="$1" cmd="" removals
    command -v ssmtp &>/dev/null || return 0
    echo "  Dieses Script benötigt ssmtp nicht mehr."
    case "$platform" in
        debian)
            # Debian/Ubuntu/Mint: nie "apt-get remove ssmtp" - ssmtp ist der mail-transport-agent, von dem
            # Meta-Pakete (mint-meta-core ...) abhängen; apt zieht dann postfix nach und entfernt sie (gemessen
            # auf Linux Mint). msmtp-mta stellt ebenfalls sendmail bereit und ersetzt ssmtp in einem Schritt.
            echo -e "${YELLOW}  Hinweis: Die root=-Weiterleitung von ssmtp wird nicht übernommen - E-Mails anderer Programme an root würden dann abgelehnt.${NC}"
            wizard_yes_no "ssmtp durch msmtp-mta ersetzen (sendmail bleibt verfügbar, sonst wird nichts entfernt)?" "n" || return 0
            # Erst Probelauf: abbrechen, wenn apt ausser ssmtp noch etwas entfernen würde
            local dry
            if ! dry=$(LC_ALL=C apt-get -s install msmtp-mta 2>&1); then
                echo -e "${YELLOW}  Der apt-Probelauf ist fehlgeschlagen - ssmtp bleibt installiert.${NC}"
                return 0
            fi
            removals=$(awk '/^(Remv|Purg) / && $2 != "ssmtp" {print $2}' <<< "$dry")
            if [[ -n "$removals" ]]; then
                echo -e "${YELLOW}  apt würde auch andere Pakete entfernen - ssmtp bleibt installiert:${NC}"
                printf '    %s\n' $removals
                echo "  ssmtp kann installiert bleiben, es stört nicht. Manuell prüfen mit: apt-get -s install msmtp-mta"
                return 0
            fi
            DEBIAN_FRONTEND=noninteractive apt-get install -y msmtp-mta &&
                echo -e "${GREEN}✓ ssmtp durch msmtp-mta ersetzt${NC}"
            return 0
            ;;
        # Ohne -y: der Paketmanager zeigt abhängige Pakete und fragt nach
        fedora) cmd="dnf remove ssmtp" ;;
        arch)   cmd="pacman -R ssmtp" ;;
        suse)   cmd="zypper remove ssmtp" ;;
        nixos)
            echo "  ssmtp kann aus configuration.nix entfernt werden (services.ssmtp / environment.systemPackages)."
            return 0
            ;;
        *) return 0 ;;
    esac
    echo "  Hinweis: Andere Programme versenden eventuell noch über das sendmail von ssmtp."
    if wizard_yes_no "ssmtp jetzt deinstallieren ($cmd)?" "n"; then
        bash -c "$cmd" && echo -e "${GREEN}✓ ssmtp entfernt${NC}"
    fi
    return 0
}

# Interaktive Mail-Einrichtung: migriert ssmtp oder richtet msmtp neu ein.
# $1 = Test-Empfänger, $2 = From-Header. Rückgabe 0, wenn msmtp funktioniert.
run_mail_setup() {
    local test_to="$1" test_from="$2"
    local platform action migrating=false test_sent=false retest=false
    MAIL_SETUP_FROM=""
    platform=$(detect_platform)
    MS_HOST="" MS_PORT="" MS_TLS="starttls" MS_AUTH_USER="" MS_PASSWORD="" MS_FROM="" MS_DOMAIN=""
    MS_TRUST=""
    MS_FALLBACK_FROM=$(mail_address_of "$test_from")
    # Die Test-Konfiguration enthält das Passwort im Klartext: bei jedem Ende löschen
    trap 'rm -f -- "${MAIL_TMPCFG:-}"' EXIT

    echo ""
    echo -e "${GREEN}--- E-Mail-Versand (msmtp) ---${NC}"
    if msmtp_is_configured; then
        echo -e "${GREEN}✓ msmtp ist bereits eingerichtet ($MSMTP_CONFIG).${NC}"
        if ! wizard_yes_no "msmtp neu einrichten?" "n"; then
            MS_HOST=$(msmtp_value host)
            MS_PORT=$(msmtp_value port)
            mail_final_check "$test_to" "$test_from" false "$platform"
            return $?
        fi
    elif ssmtp_is_configured; then
        echo -e "${YELLOW}Eine ssmtp-Konfiguration wurde gefunden ($SSMTP_CONFIG).${NC}"
        echo "ssmtp wird nicht mehr gepflegt. Dieses Script versendet jetzt über msmtp."
        if wizard_yes_no "ssmtp-Einstellungen in msmtp übernehmen?" "j"; then
            load_ssmtp_settings
            migrating=true
            echo "In ssmtp gefundene Einstellungen:"
            mail_show_settings
        fi
    fi

    ensure_msmtp_installed "$platform"
    local install_rc=$?
    if (( install_rc == 1 )); then
        echo -e "${YELLOW}msmtp installieren und erneut ausführen: sudo $SCRIPT_PATH --mail-setup${NC}"
        return 1
    fi

    while true; do
        if [[ "$retest" == true ]]; then
            retest=false
        elif [[ "$migrating" == true && ( -z "$MS_AUTH_USER" || -n "$MS_PASSWORD" ) ]] &&
            wizard_yes_no "Diese Einstellungen unverändert verwenden?" "j"; then
            :
        else
            mail_ask_server_settings
        fi
        migrating=false
        echo ""
        echo "Einstellungen:"
        mail_show_settings

        if ! command -v msmtp &>/dev/null; then
            # NixOS vor dem Rebuild: msmtp kann noch nicht getestet werden
            echo -e "${YELLOW}msmtp ist noch nicht verfügbar - der Test läuft nach dem Rebuild.${NC}"
            break
        fi

        # Eine zwischengelagerte Datei eines früheren Versuchs in diesem Lauf
        rm -f -- "${MAIL_TMPCFG:-}"
        MAIL_TMPCFG=$(mktemp) || return 1
        chmod 600 "$MAIL_TMPCFG"
        generate_msmtprc > "$MAIL_TMPCFG"
        local ok=true
        mail_test_connection "$MAIL_TMPCFG" || ok=false
        if [[ "$ok" == true ]] && wizard_yes_no "Test-E-Mail an $test_to senden?" "j"; then
            local rc=0
            mail_send_test "$MAIL_TMPCFG" "$test_to" "$test_from" || rc=$?
            if (( rc == 0 )); then
                test_sent=true
            else
                ok=false
                if (( rc == 2 )); then
                    local new_from
                    new_from=$(mail_login_sender "$test_from")
                    if [[ "$new_from" != "$test_from" ]] && wizard_yes_no "Ab jetzt $new_from als Absender verwenden?" "j"; then
                        test_from="$new_from"
                        MAIL_SETUP_FROM="$new_from"
                        [[ "$MS_AUTH_USER" == *@* ]] && MS_FROM="$MS_AUTH_USER"
                        rm -f -- "$MAIL_TMPCFG"
                        MAIL_TMPCFG=""
                        retest=true
                        continue
                    fi
                fi
            fi
        fi
        rm -f -- "$MAIL_TMPCFG"
        MAIL_TMPCFG=""
        [[ "$ok" == true ]] && break

        echo "  1) Einstellungen ändern und erneut testen"
        echo "  2) Trotzdem speichern"
        echo "  3) Mail-Einrichtung abbrechen"
        action=$(wizard_number "Auswahl" 1 1 3)
        case "$action" in
            1) continue ;;
            2) break ;;
            3) return 1 ;;
        esac
    done

    if [[ "$platform" == nixos ]]; then
        mail_finish_nixos || { echo -e "${YELLOW}Später abschliessen mit: sudo $SCRIPT_PATH --mail-setup${NC}"; return 1; }
    else
        mail_write_msmtprc || { echo -e "${RED}✗ $MSMTP_CONFIG konnte nicht geschrieben werden${NC}"; return 1; }
        echo -e "${GREEN}✓ $MSMTP_CONFIG geschrieben (nur root, 0600)${NC}"
    fi
    mail_final_check "$test_to" "$test_from" "$test_sent" "$platform"
}

# Abschlussprüfung der aktiven /etc/msmtprc, optionale Test-E-Mail, Angebot ssmtp zu entfernen.
# $1 = Test-Empfänger, $2 = From-Header, $3 = Test-E-Mail schon gesendet (true/false), $4 = Plattform
mail_final_check() {
    local test_to="$1" test_from="$2" test_sent="$3" platform="$4"
    # msmtp -C verweigert eine Datei mit Passwort und Gruppenrechten (gemessen: 0640 scheitert)
    if [[ -f "$MSMTP_CONFIG" && ! -L "$MSMTP_CONFIG" ]] && grep -qE '^[[:space:]]*password[[:space:]]' "$MSMTP_CONFIG" &&
        (( 8#$(stat -c %a "$MSMTP_CONFIG") & 8#077 )); then
        wizard_yes_no "msmtp liest eine Konfiguration mit Passwort nur mit 0600. Rechte jetzt korrigieren (chmod 600 $MSMTP_CONFIG)?" "j" && chmod 600 "$MSMTP_CONFIG"
    fi
    echo ""
    echo -e "${BLUE}Abschlussprüfung der aktiven Konfiguration:${NC}"
    if check_mail_configuration && [[ "$MAIL_BACKEND" == msmtp ]] && mail_test_connection "$MSMTP_CONFIG"; then
        if [[ "$test_sent" != true ]] && wizard_yes_no "Test-E-Mail an $test_to senden?" "j"; then
            local rc=0 new_from
            mail_send_test "$MSMTP_CONFIG" "$test_to" "$test_from" || rc=$?
            if (( rc == 2 )); then
                new_from=$(mail_login_sender "$test_from")
                if [[ "$new_from" != "$test_from" ]] && wizard_yes_no "Ab jetzt $new_from als Absender verwenden?" "j"; then
                    MAIL_SETUP_FROM="$new_from"
                    test_from="$new_from"
                    mail_send_test "$MSMTP_CONFIG" "$test_to" "$test_from" && rc=0
                fi
            fi
            (( rc == 0 )) || { echo -e "${RED}✗ Die aktive Konfiguration funktioniert noch nicht - erneut ausführen: sudo $SCRIPT_PATH --mail-setup${NC}"; return 1; }
        fi
        echo -e "${GREEN}✓ E-Mail-Versand über msmtp ist bereit${NC}"
    else
        echo -e "${RED}✗ Die aktive Konfiguration funktioniert noch nicht - erneut ausführen: sudo $SCRIPT_PATH --mail-setup${NC}"
        return 1
    fi
    ssmtp_is_configured && mail_offer_ssmtp_removal "$platform"
    return 0
}

# E-Mail-Versand vor einem Backup prüfen. Setzt MAIL_BACKEND (msmtp | ssmtp).
# ssmtp ist nur eine Übergangslösung, damit bestehende Cron-Jobs weiter melden.
check_mail_configuration() {
    local perms owner
    MAIL_BACKEND=""
    if msmtp_is_configured; then
        if [[ ! -L "$MSMTP_CONFIG" ]] && grep -qE '^[[:space:]]*password[[:space:]]' "$MSMTP_CONFIG"; then
            perms=$(stat -c %a "$MSMTP_CONFIG" 2>/dev/null)
            owner=$(stat -c %u "$MSMTP_CONFIG" 2>/dev/null)
            if [[ "$owner" != 0 ]] || (( 8#$perms & 8#007 )); then
                echo -e "${RED}FEHLER: $MSMTP_CONFIG enthält ein Passwort, ist aber für alle lesbar.${NC}"
                echo -e "${YELLOW}Behebung: sudo chown root:root $MSMTP_CONFIG && sudo chmod 600 $MSMTP_CONFIG${NC}"
                return 1
            fi
            (( 8#$perms & 8#070 )) &&
                echo -e "${YELLOW}⚠ $MSMTP_CONFIG ist für seine Gruppe lesbar - empfohlen: sudo chmod 600 $MSMTP_CONFIG${NC}"
        fi
        MAIL_BACKEND="msmtp"
        echo -e "${GREEN}✓ msmtp ist installiert und eingerichtet${NC}"
        return 0
    fi
    if command -v ssmtp &>/dev/null && ssmtp_is_configured; then
        MAIL_BACKEND="ssmtp"
        echo -e "${YELLOW}⚠ E-Mails werden noch über ssmtp versendet, das nicht mehr gepflegt wird.${NC}"
        echo -e "${YELLOW}  Auf msmtp umstellen mit: sudo $SCRIPT_PATH --mail-setup${NC}"
        return 0
    fi
    if ! command -v msmtp &>/dev/null; then
        echo -e "${RED}FEHLER: msmtp ist nicht installiert.${NC}"
    else
        echo -e "${RED}FEHLER: keine brauchbare msmtp-Konfiguration ($MSMTP_CONFIG).${NC}"
    fi
    echo -e "${YELLOW}E-Mail-Versand einrichten mit: sudo $SCRIPT_PATH --mail-setup${NC}"
    return 1
}

#####################################################################
# KONFIGURATIONS-ASSISTENT
#####################################################################

# Von fsarchiver unterstützte Dateisysteme (Kandidaten für Backup-Quellen)
WIZARD_SOURCE_FSTYPES="ext2,ext3,ext4,btrfs,xfs,vfat,reiserfs,reiser4,jfs,ntfs,ntfs3"
WIZARD_NETWORK_FSTYPES="nfs,nfs4,cifs,smb3"

# --- Eingabe-Hilfsfunktionen (lesen immer direkt vom Terminal) ---

# Prompt für read -e: Farbcodes in \001/\002 eingeschlossen, damit readline die Breite richtig zählt
wizard_prompt() {
    printf '\001%b\002?\001%b\002 %s' "$BLUE" "$NC" "$1"
}

# Freitext abfragen. Ausgabe: Antwort oder Standardwert
wizard_ask() {
    local prompt="$1"
    local default="${2:-}"
    local answer
    if [[ -n "$default" ]]; then
        # read -e aktiviert die Zeilenbearbeitung (Cursortasten, Einfügen) statt roher Escape-Sequenzen
        read -e -r -p "$(wizard_prompt "${prompt} [${default}]: ")" answer </dev/tty
    else
        read -e -r -p "$(wizard_prompt "${prompt}: ")" answer </dev/tty
    fi
    printf '%s' "${answer:-$default}"
}

# Ja/Nein abfragen. Rückgabe: 0 = ja, 1 = nein. Standard: "j" oder "n"
wizard_yes_no() {
    local prompt="$1"
    local default="${2:-n}"
    local hint answer
    [[ "$default" == "j" ]] && hint="J/n" || hint="j/N"
    while true; do
        read -e -r -p "$(wizard_prompt "${prompt} [${hint}]: ")" answer </dev/tty
        answer="${answer:-$default}"
        case "${answer,,}" in
            j|ja|y|yes) return 0 ;;
            n|nein|no) return 1 ;;
            *) echo -e "${YELLOW}  Bitte 'j' oder 'n' eingeben.${NC}" >&2 ;;
        esac
    done
}

# Ganzzahl in einem Bereich abfragen
wizard_number() {
    local prompt="$1" default="$2" min="$3" max="$4"
    local answer
    while true; do
        answer=$(wizard_ask "$prompt ($min-$max)" "$default")
        if [[ "$answer" =~ ^[0-9]+$ ]] && (( answer >= min && answer <= max )); then
            printf '%s' "$answer"
            return 0
        fi
        echo -e "${YELLOW}  Bitte eine Zahl zwischen $min und $max eingeben.${NC}" >&2
    done
}

# Auswahl wie "1 3" oder "1,3" prüfen. Ausgabe: eindeutige Nummern
wizard_parse_selection() {
    local input="${1//,/ }"
    local max="$2"
    local n
    local result=()
    for n in $input; do
        if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n < 1 || n > max )); then
            return 1
        fi
        [[ " ${result[*]} " == *" $n "* ]] || result+=("$n")
    done
    (( ${#result[@]} > 0 )) || return 1
    echo "${result[@]}"
}

# Text in einfache Anführungszeichen setzen (für die Konfigurationsdatei)
wizard_quote() {
    local s="${1//\'/\'\\\'\'}"
    printf "'%s'" "$s"
}

# Namensvorschlag für eine Backup-Quelle. Ausgabe: "Name Basis-Dateiname"
wizard_suggest_names() {
    local mp="$1"
    local name base part
    case "$mp" in
        /)              name="System"; base="backup-root" ;;
        /boot/efi|/efi) name="EFI";    base="backup-efi" ;;
        /boot)          name="Boot";   base="backup-boot" ;;
        /home)          name="Home";   base="backup-home" ;;
        *)
            part=$(basename "$mp")
            part=$(printf '%s' "$part" | tr -c 'A-Za-z0-9_-' '-')
            name="${part^^}"
            base="backup-${part,,}"
            ;;
    esac
    echo "$name $base"
}

# --- Schritt 1: Backup-Quellen ---
wizard_select_sources() {
    echo ""
    echo -e "${GREEN}=== Schritt 1/6: Was soll gesichert werden? ===${NC}"

    if (( ${#BACKUP_PARAMETERS[@]} > 0 )); then
        echo -e "${BLUE}Aktuell konfiguriert:${NC}"
        local k
        for k in $(printf '%s\n' "${!BACKUP_PARAMETERS[@]}" | sort); do
            echo "  - $k: ${BACKUP_PARAMETERS[$k]}"
        done
        if wizard_yes_no "Diese Auswahl beibehalten?" "j"; then
            for k in "${!BACKUP_PARAMETERS[@]}"; do
                WZ_PARAMS["$k"]="${BACKUP_PARAMETERS[$k]}"
            done
            return 0
        fi
    fi

    # Gemountete Dateisysteme sammeln (pro Gerät nur einmal, z.B. bei btrfs-Subvolumes)
    local -a mps=() devs=() fstypes=()
    local -A seen=()
    local target source fstype dev
    while read -r target source fstype; do
        target=$(printf '%b' "$target")
        source=$(printf '%b' "$source")
        dev="${source%%\[*}"
        [[ "$target" == /tmp/fsa/* ]] && continue
        [[ "$dev" == /dev/* ]] || continue
        [[ -n "${seen[$dev]:-}" ]] && continue
        seen[$dev]=1
        mps+=("$target"); devs+=("$dev"); fstypes+=("$fstype")
    done < <(findmnt -rn -o TARGET,SOURCE,FSTYPE -t "$WIZARD_SOURCE_FSTYPES" 2>/dev/null)

    if (( ${#mps[@]} == 0 )); then
        echo -e "${RED}Keine unterstützten gemounteten Dateisysteme gefunden.${NC}"
        return 1
    fi

    echo "Gefundene Dateisysteme:"
    # Umlaute belegen 2 Bytes, daher Breite +1 bei GERÄT und GRÖSSE
    printf "  %-3s %-28s %-19s %-7s %-9s %s\n" "Nr" "MOUNT-POINT" "GERÄT" "TYP" "GRÖSSE" "BELEGT"
    local i size used defaults=()
    for i in "${!mps[@]}"; do
        read -r size used < <(df -h --output=size,used "${mps[$i]}" 2>/dev/null | tail -n1)
        printf "  %-3s %-28s %-18s %-7s %-8s %s\n" "$((i + 1))" "${mps[$i]}" "${devs[$i]}" "${fstypes[$i]}" "${size:--}" "${used:--}"
        [[ "${mps[$i]}" == "/" || "${mps[$i]}" == "/boot/efi" || "${mps[$i]}" == "/efi" || "${mps[$i]}" == "/boot" ]] && defaults+=("$((i + 1))")
    done
    echo -e "${YELLOW}Hinweis: Externe Backup-Laufwerke hier NICHT auswählen.${NC}"

    local selection
    while true; do
        selection=$(wizard_ask "Nummern der zu sichernden Dateisysteme (z.B. 1 2)" "${defaults[*]}")
        selection=$(wizard_parse_selection "$selection" "${#mps[@]}") && break
        echo -e "${YELLOW}  Ungültige Auswahl. Bitte Nummern aus der Liste eingeben.${NC}"
    done

    local n mp name base suggested used_bases=" "
    for n in $selection; do
        mp="${mps[$((n - 1))]}"
        if [[ "$mp" == *:* ]]; then
            echo -e "${RED}  Mount-Point mit ':' wird nicht unterstützt: $mp${NC}"
            continue
        fi
        read -r name base <<< "$(wizard_suggest_names "$mp")"
        echo -e "${BLUE}Quelle: $mp${NC}"
        while true; do
            suggested=$(wizard_ask "  Name für dieses Backup" "$name")
            if [[ "$suggested" =~ ^[A-Za-z0-9_.-]+$ ]] && [[ -z "${WZ_PARAMS[$suggested]:-}" ]]; then
                name="$suggested"; break
            fi
            echo -e "${YELLOW}  Nur Buchstaben, Zahlen, '.', '_' und '-' erlaubt und Name muss eindeutig sein.${NC}"
        done
        while true; do
            suggested=$(wizard_ask "  Basis-Dateiname" "$base")
            if [[ "$suggested" =~ ^[A-Za-z0-9_.-]+$ ]] && [[ "$used_bases" != *" $suggested "* ]]; then
                base="$suggested"; break
            fi
            echo -e "${YELLOW}  Nur Buchstaben, Zahlen, '.', '_' und '-' erlaubt und Dateiname muss eindeutig sein.${NC}"
        done
        used_bases+="$base "
        WZ_PARAMS["$name"]="$base:$mp"
        WZ_SOURCE_DEVS+=("${devs[$((n - 1))]}")
    done

    (( ${#WZ_PARAMS[@]} > 0 ))
}

# --- Schritt 2: Backup-Ziele ---
wizard_select_targets() {
    echo ""
    echo -e "${GREEN}=== Schritt 2/6: Wohin soll gesichert werden? ===${NC}"
    echo "Sie können mehrere Ziele wählen. Das Script rotiert dann automatisch und"
    echo "verwendet jeweils das verfügbare Ziel mit dem ältesten Backup."

    if (( ${#BACKUP_DRIVE_UUIDS[@]} > 0 )); then
        echo -e "${BLUE}Aktuell konfiguriert:${NC}"
        printf '  - %s\n' "${BACKUP_DRIVE_UUIDS[@]}"
        if wizard_yes_no "Diese Ziele beibehalten?" "j"; then
            WZ_TARGETS=("${BACKUP_DRIVE_UUIDS[@]}")
            return 0
        fi
    fi

    local -a ids=() descs=()
    local source target fstype

    # Netzwerk-Laufwerke
    while read -r source target fstype; do
        source=$(printf '%b' "$source")
        target=$(printf '%b' "$target")
        ids+=("$source")
        descs+=("Netzwerk ($fstype) gemountet unter $target")
    done < <(findmnt -rn -t "$WIZARD_NETWORK_FSTYPES" -o SOURCE,TARGET,FSTYPE 2>/dev/null)

    # Lokale Partitionen (ohne die gewählten Quellen)
    local -A disk_info=()
    local line NAME UUID LABEL SIZE FSTYPE MODEL TRAN MOUNTPOINT TYPE PKNAME
    local -a rows=()
    while IFS= read -r line; do
        rows+=("$line")
    done < <(lsblk -P -p -o NAME,UUID,LABEL,SIZE,FSTYPE,MODEL,TRAN,MOUNTPOINT,TYPE,PKNAME 2>/dev/null)

    local pass
    for pass in disks parts; do
        for line in "${rows[@]}"; do
            NAME="" UUID="" LABEL="" SIZE="" FSTYPE="" MODEL="" TRAN="" MOUNTPOINT="" TYPE="" PKNAME=""
            while [[ $line =~ ^[[:space:]]*([A-Z:]+)=\"([^\"]*)\"(.*)$ ]]; do
                case "${BASH_REMATCH[1]}" in
                    NAME) NAME="${BASH_REMATCH[2]}" ;;
                    UUID) UUID="${BASH_REMATCH[2]}" ;;
                    LABEL) LABEL="${BASH_REMATCH[2]}" ;;
                    SIZE) SIZE="${BASH_REMATCH[2]}" ;;
                    FSTYPE) FSTYPE="${BASH_REMATCH[2]}" ;;
                    MODEL) MODEL="${BASH_REMATCH[2]}" ;;
                    TRAN) TRAN="${BASH_REMATCH[2]}" ;;
                    MOUNTPOINT) MOUNTPOINT="${BASH_REMATCH[2]}" ;;
                    TYPE) TYPE="${BASH_REMATCH[2]}" ;;
                    PKNAME) PKNAME="${BASH_REMATCH[2]}" ;;
                esac
                line="${BASH_REMATCH[3]}"
            done
            if [[ "$pass" == disks ]]; then
                [[ "$TYPE" == disk ]] && disk_info["$NAME"]="$(echo "$MODEL ${TRAN:+($TRAN)}" | xargs 2>/dev/null)"
                continue
            fi
            [[ -z "$UUID" ]] && continue
            case "$FSTYPE" in swap|crypto_LUKS|LVM2_member|linux_raid_member|"") continue ;; esac
            [[ " ${WZ_SOURCE_DEVS[*]} " == *" $NAME "* ]] && continue
            [[ "$MOUNTPOINT" == "/" || "$MOUNTPOINT" == "/boot/efi" ]] && continue
            ids+=("$UUID")
            descs+=("Lokal $NAME, $SIZE, $FSTYPE${LABEL:+, Label '$LABEL'}${disk_info[$PKNAME]:+, ${disk_info[$PKNAME]}}, ${MOUNTPOINT:-nicht gemountet}")
        done
    done

    if (( ${#ids[@]} > 0 )); then
        echo "Gefundene mögliche Ziele:"
        local i
        for i in "${!ids[@]}"; do
            printf "  %-3s %s\n" "$((i + 1))" "${ids[$i]}"
            printf "      %s\n" "${descs[$i]}"
        done
    else
        echo -e "${YELLOW}Keine möglichen Ziele gefunden (Laufwerk anschliessen oder Netzwerk-Laufwerk mounten).${NC}"
    fi
    echo -e "${YELLOW}Hinweis: Netzwerk-Laufwerke müssen beim Backup bereits gemountet sein.${NC}"

    local input selection n
    while true; do
        input=$(wizard_ask "Nummern der Ziele (z.B. 1 2), 'm' für manuelle Eingabe")
        if [[ "${input,,}" == m* ]]; then
            input="${input#[mM]}"
            local manual
            while true; do
                manual=$(wizard_ask "  UUID, //server/share, server:/pfad oder /mount/point (leer = fertig)")
                [[ -z "$manual" ]] && break
                if [[ "$manual" =~ ^[A-Za-z0-9-]+$ || "$manual" == //?*/?* || "$manual" == ?*:/* || "$manual" == /?* ]]; then
                    WZ_TARGETS+=("$manual")
                else
                    echo -e "${YELLOW}  Format nicht erkannt.${NC}"
                fi
            done
        fi
        if [[ -n "${input// /}" ]]; then
            if selection=$(wizard_parse_selection "$input" "${#ids[@]}"); then
                for n in $selection; do WZ_TARGETS+=("${ids[$((n - 1))]}"); done
            else
                echo -e "${YELLOW}  Ungültige Auswahl.${NC}"
                continue
            fi
        fi
        (( ${#WZ_TARGETS[@]} > 0 )) && break
        echo -e "${YELLOW}  Mindestens ein Ziel ist erforderlich.${NC}"
    done
}

# --- Schritt 3: Versionierung, Komprimierung und Log ---
wizard_select_options() {
    echo ""
    echo -e "${GREEN}=== Schritt 3/6: Versionen, Komprimierung und Log ===${NC}"
    echo "Alte Versionen werden erst nach einem erfolgreichen neuen Backup gelöscht."
    echo "Auf dem Ziel muss daher Platz für eine Version mehr vorhanden sein."
    WZ_VERSIONS=$(wizard_number "Anzahl Versionen pro Backup behalten" "${VERSIONS_TO_KEEP:-1}" 1 99)
    WZ_ZSTD=$(wizard_number "ZSTD-Komprimierungslevel (3 = Standard, höher = kleiner aber langsamer)" "${ZSTD_COMPRESSION_VALUE:-3}" 1 22)
    WZ_LOG=$(wizard_ask "Log-Datei" "${BACKUP_LOG:-/var/log/fsarchiver-bkp.log}")
}

# --- Schritt 4: Verschlüsselung ---
wizard_select_encryption() {
    echo ""
    echo -e "${GREEN}=== Schritt 4/6: Verschlüsselung ===${NC}"
    local default="n"
    [[ -n "${PASSWORD_FILE:-}" ]] && default="j"
    WZ_PASSWORD_FILE=""

    if ! wizard_yes_no "Backups verschlüsseln?" "$default"; then
        return 0
    fi

    local pf pw1
    pf=$(wizard_ask "Pfad der Passwort-Datei (nur für root lesbar)" "${PASSWORD_FILE:-/root/.fsarchiver-backup.pass}")

    if [[ -f "$pf" ]]; then
        local len
        len=$(tr -d '\n' < "$pf" | wc -c)
        if (( len < 6 || len > 64 )); then
            echo -e "${RED}  Das Passwort in $pf muss 6 bis 64 Zeichen lang sein (aktuell: $len).${NC}"
        else
            echo -e "${GREEN}  ✓ Vorhandene Passwort-Datei wird verwendet${NC}"
        fi
        chmod 600 "$pf" 2>/dev/null
    elif wizard_yes_no "Datei existiert nicht. Jetzt Passwort festlegen?" "j"; then
        while true; do
            IFS= read -e -r -p "$(wizard_prompt "Passwort, 6-64 Zeichen (wird beim Tippen angezeigt): ")" pw1 </dev/tty
            if (( ${#pw1} < 6 || ${#pw1} > 64 )); then
                echo -e "${YELLOW}  Das Passwort muss 6 bis 64 Zeichen lang sein.${NC}"
            else
                break
            fi
        done
        mkdir -p -m 700 "$(dirname "$pf")"
        ( umask 077; printf '%s' "$pw1" > "$pf" )
        unset pw1
        echo -e "${GREEN}  ✓ Passwort-Datei erstellt: $pf${NC}"
        echo -e "${YELLOW}  WICHTIG: Bewahren Sie das Passwort zusätzlich sicher auf (z.B. Passwort-Manager).${NC}"
        echo -e "${YELLOW}  Ohne Passwort ist keine Wiederherstellung möglich!${NC}"
    else
        echo -e "${YELLOW}  Die Datei muss vor dem ersten Backup erstellt werden.${NC}"
    fi
    WZ_PASSWORD_FILE="$pf"
}

# --- Schritt 5: E-Mail ---
wizard_select_mail() {
    echo ""
    echo -e "${GREEN}=== Schritt 5/6: E-Mail-Benachrichtigungen ===${NC}"
    local default="n"
    [[ "${MAIL_ENABLED:-false}" == true ]] && default="j"
    WZ_MAIL_ENABLED=false
    WZ_MAIL_FROM="${MAIL_FROM:-}"
    WZ_MAIL_TO="${MAIL_TO:-}"

    if ! wizard_yes_no "E-Mail-Benachrichtigungen aktivieren?" "$default"; then
        return 0
    fi

    WZ_MAIL_ENABLED=true
    while true; do
        WZ_MAIL_TO=$(wizard_ask "Empfänger-Adresse" "$WZ_MAIL_TO")
        [[ "$WZ_MAIL_TO" == ?*@?*.?* ]] && break
        echo -e "${YELLOW}  Bitte eine gültige E-Mail-Adresse eingeben.${NC}"
    done
    WZ_MAIL_FROM=$(wizard_ask "Absender (Name <adresse>)" "${WZ_MAIL_FROM:-fsarchiver-backup <root@$(hostname -f 2>/dev/null || hostname)>}")

    local mail_rc=0
    run_mail_setup "$WZ_MAIL_TO" "$WZ_MAIL_FROM" || mail_rc=$?
    [[ -n "$MAIL_SETUP_FROM" ]] && WZ_MAIL_FROM="$MAIL_SETUP_FROM"
    if (( mail_rc != 0 )); then
        if ! msmtp_is_configured && command -v ssmtp &>/dev/null && ssmtp_is_configured; then
            echo -e "${YELLOW}  Nicht migriert - E-Mails gehen weiter über ssmtp, bis: sudo $SCRIPT_PATH --mail-setup${NC}"
            return 0
        fi
        if msmtp_is_configured; then
            echo -e "${YELLOW}  Die bestehende msmtp-Konfiguration bleibt in Gebrauch. Prüfen mit: sudo $SCRIPT_PATH --mail-setup${NC}"
            return 0
        fi
        echo -e "${YELLOW}  Der E-Mail-Versand ist noch nicht bereit. Solange er fehlt, bricht das Backup mit einem Hinweis ab.${NC}"
        echo -e "${YELLOW}  Später abschliessen mit: sudo $SCRIPT_PATH --mail-setup${NC}"
        wizard_yes_no "E-Mail-Benachrichtigungen trotzdem aktivieren?" "n" || WZ_MAIL_ENABLED=false
    fi
}

# Schreibt die vollständige, kommentierte Konfiguration aus den aktuellen Werten (root, 0600)
write_config_file() {
    local file="$1"
    local dir tmp k t
    dir=$(dirname "$file")
    mkdir -p "$dir" || return 1
    tmp=$(mktemp "${dir}/.fsarchiver-backup.conf.XXXXXX") || return 1
    {
    local head
    head=$(cat <<'CONF_TXT'
# Konfiguration für das fsarchiver-Vollbackup-Script
# Ändern mit: sudo SCRIPT --setup   (Assistent)
#             sudo SCRIPT --update-config   (ergänzt fehlende Optionen, behält Werte)
#
# Diese Datei wird als Bash-Code eingelesen und darf nur für root schreibbar sein.
# Alle Einstellungen des Backups stehen hier; das Script enthält keine eigenen Werte.
CONF_TXT
)
    printf '%s\n' "${head//SCRIPT/$SCRIPT_PATH}"
        echo "# Geschrieben am $(date "+%d.%m.%Y %H:%M:%S") auf $(hostname)"
        echo ""
    cat <<'CONF_TXT'
# Zu sichernde Dateisysteme
# Format: [Name]='Basis-Dateiname:Mount-Point oder Gerätepfad' innerhalb der Klammern unten
# Das Script hängt automatisch einen Zeitstempel an (z.B. backup-efi-20250625-123456.fsa)
CONF_TXT
    echo "declare -gA BACKUP_PARAMETERS=("
    while IFS= read -r k; do
        [[ -n "$k" ]] && echo "    [$(wizard_quote "$k")]=$(wizard_quote "${BACKUP_PARAMETERS[$k]}")"
    done < <(printf '%s\n' "${!BACKUP_PARAMETERS[@]}" | sort)
    echo ")"
    echo ""
    cat <<'CONF_TXT'
# Backup-Ziele. Mögliche Einträge:
# - UUID eines lokalen Laufwerks        z.B. "12345678-1234-1234-1234-123456789abc"
# - SMB/CIFS-Freigabe (gemountet)       z.B. "//server/share"
# - NFS-Export (gemountet)              z.B. "server:/pfad"
# - Mount-Point                         z.B. "/media/backup"
# Bei mehreren verfügbaren Zielen wird das Ziel verwendet, dessen neuestes
# Backup am ältesten ist (automatische Rotation zwischen den Laufwerken).
CONF_TXT
    echo "BACKUP_DRIVE_UUIDS=("
    for t in "${BACKUP_DRIVE_UUIDS[@]}"; do
        echo "    $(wizard_quote "$t")"
    done
    echo ")"
    echo ""
    cat <<'CONF_TXT'
# Anzahl der zu behaltenden Backup-Versionen pro Backup-Typ
CONF_TXT
    echo "VERSIONS_TO_KEEP=$(wizard_quote "$VERSIONS_TO_KEEP")"
    echo ""
    cat <<'CONF_TXT'
# Backup-Log-Datei Speicherort
CONF_TXT
    echo "BACKUP_LOG=$(wizard_quote "$BACKUP_LOG")"
    echo ""
    cat <<'CONF_TXT'
# Passwort-Datei für verschlüsselte Archive (leer = keine Verschlüsselung)
CONF_TXT
    echo "PASSWORD_FILE=$(wizard_quote "$PASSWORD_FILE")"
    echo ""
    cat <<'CONF_TXT'
# E-Mail-Benachrichtigungen (Versand über msmtp, siehe /etc/msmtprc; einrichten mit --mail-setup)
# Platzhalter {HOSTNAME} = Name dieses Computers
CONF_TXT
    [[ "$MAIL_ENABLED" == true ]] && echo "MAIL_ENABLED=true" || echo "MAIL_ENABLED=false"
    echo "MAIL_FROM=$(wizard_quote "$MAIL_FROM")"
    echo "MAIL_TO=$(wizard_quote "$MAIL_TO")"
    echo "MAIL_SUBJECT_ERROR=$(wizard_quote "$MAIL_SUBJECT_ERROR")"
    echo "MAIL_SUBJECT_SUCCESS=$(wizard_quote "$MAIL_SUBJECT_SUCCESS")"
    echo "MAIL_SUBJECT_INTERRUPTED=$(wizard_quote "$MAIL_SUBJECT_INTERRUPTED")"
    echo ""
    cat <<'CONF_TXT'
# E-Mail-Inhalt
# Verfügbare Platzhalter: {HOSTNAME}, {BACKUP_DATE}, {RUNTIME_MIN}, {RUNTIME_SEC}, {ERROR_DETAILS}
CONF_TXT
    echo "MAIL_BODY_SUCCESS=$(wizard_quote "$MAIL_BODY_SUCCESS")"
    echo "MAIL_BODY_ERROR=$(wizard_quote "$MAIL_BODY_ERROR")"
    echo "MAIL_BODY_INTERRUPTED=$(wizard_quote "$MAIL_BODY_INTERRUPTED")"
    echo ""
    cat <<'CONF_TXT'
# ZSTD-Komprimierungslevel (1-22)
# 1 = schnellste/schwächste Komprimierung, 22 = langsamste/beste Komprimierung.
# Standard von zstd ist 3. Levels über 20 benötigen sehr viel Arbeitsspeicher.
CONF_TXT
    echo "ZSTD_COMPRESSION_VALUE=$(wizard_quote "$ZSTD_COMPRESSION_VALUE")"
    echo ""
        config_print_excludes
    } > "$tmp" || { rm -f -- "$tmp"; return 1; }
    chown root:root "$tmp" 2>/dev/null
    chmod 600 "$tmp"
    mv -f "$tmp" "$file"
}

# Exclusions: the commented default list, then own additions or an own list
config_print_excludes() {
    local -a defaults=()
    local i same=true prefix=true
    printf '%s\n' "$DEFAULT_EXCLUDES"
    eval "${DEFAULT_EXCLUDES/EXCLUDE_PATHS=(/defaults=(}"
    (( ${#EXCLUDE_PATHS[@]} == ${#defaults[@]} )) || same=false
    (( ${#EXCLUDE_PATHS[@]} >= ${#defaults[@]} )) || prefix=false
    for i in "${!defaults[@]}"; do
        if [[ "${EXCLUDE_PATHS[$i]-}" != "${defaults[$i]}" ]]; then
            same=false
            prefix=false
            break
        fi
    done
    if [[ "$same" == true ]]; then
        echo ""
        echo "# Eigene Muster: unterhalb dieser Liste als EXCLUDE_PATHS+=( ... ) ergänzen"
        return 0
    fi
    echo ""
    if [[ "$prefix" == true ]]; then
        echo "# Eigene Ergänzungen zur Standardliste"
        echo "EXCLUDE_PATHS+=("
        for (( i = ${#defaults[@]}; i < ${#EXCLUDE_PATHS[@]}; i++ )); do
            echo "    $(wizard_quote "${EXCLUDE_PATHS[$i]}")"
        done
    else
        echo "# Eigene Liste: ersetzt die Standardliste oben"
        echo "EXCLUDE_PATHS=("
        for i in "${!EXCLUDE_PATHS[@]}"; do
            echo "    $(wizard_quote "${EXCLUDE_PATHS[$i]}")"
        done
    fi
    echo ")"
}

# Optionen, die die Konfigurationsdatei nicht setzt (sie nutzen die Startwerte des Scripts)
config_missing_keys() {
    local key missing=()
    for key in BACKUP_PARAMETERS BACKUP_DRIVE_UUIDS VERSIONS_TO_KEEP BACKUP_LOG PASSWORD_FILE MAIL_ENABLED MAIL_FROM MAIL_TO MAIL_SUBJECT_ERROR MAIL_SUBJECT_SUCCESS MAIL_SUBJECT_INTERRUPTED MAIL_BODY_SUCCESS MAIL_BODY_ERROR MAIL_BODY_INTERRUPTED ZSTD_COMPRESSION_VALUE EXCLUDE_PATHS; do
        grep -qE "^[[:space:]]*((export|declare|typeset|local)([[:space:]]+-[A-Za-z]+)*[[:space:]]+)?${key}(=|\[)" "$CONFIG_FILE" || missing+=("$key")
    done
    printf '%s' "${missing[*]}"
}

# Kopie der aktuellen Konfigurationsdatei mit Zeitstempel; gibt ihren Pfad aus
config_backup() {
    local bak
    bak="$1.bak-$(date +%Y%m%d-%H%M%S)"
    cp -p "$1" "$bak" || return 1
    printf '%s' "$bak"
}

# Schreibt die Konfiguration mit allen Optionen neu: behält jeden Wert, ergänzt fehlende (alte Datei als .bak)
update_config_file() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}Keine Konfigurationsdatei gefunden: $CONFIG_FILE - erstellen mit: sudo $SCRIPT_PATH --setup${NC}" >&2
        return 1
    fi
    local bak
    bak=$(config_backup "$CONFIG_FILE") || return 1
    if ! write_config_file "$CONFIG_FILE"; then
        echo -e "${RED}✗ $CONFIG_FILE konnte nicht geschrieben werden${NC}" >&2
        return 1
    fi
    echo "  Bisherige Konfiguration gesichert als $bak"
    echo -e "${YELLOW}  Hinweis: Eigener Bash-Code in der Datei (ausser den Optionen) wird nicht übernommen - er bleibt in der .bak-Datei.${NC}"
    echo -e "${GREEN}✓ Konfiguration vervollständigt: $CONFIG_FILE${NC}"
}

# --- Schritt 6: Zusammenfassung und Speichern ---
wizard_write_config() {
    local k
    BACKUP_PARAMETERS=()
    for k in "${!WZ_PARAMS[@]}"; do
        BACKUP_PARAMETERS["$k"]="${WZ_PARAMS[$k]}"
    done
    BACKUP_DRIVE_UUIDS=("${WZ_TARGETS[@]}")
    VERSIONS_TO_KEEP="$WZ_VERSIONS"
    ZSTD_COMPRESSION_VALUE="$WZ_ZSTD"
    BACKUP_LOG="$WZ_LOG"
    PASSWORD_FILE="$WZ_PASSWORD_FILE"
    MAIL_ENABLED="$WZ_MAIL_ENABLED"
    MAIL_FROM="$WZ_MAIL_FROM"
    MAIL_TO="$WZ_MAIL_TO"
    if [[ -f "$1" ]]; then
        local bak
        bak=$(config_backup "$1") || return 1
        echo "  Bisherige Konfiguration gesichert als $bak"
    fi
    write_config_file "$1"
}

run_setup_wizard() {
    if [[ ! -t 0 ]] && ! { : </dev/tty; } 2>/dev/null; then
        echo -e "${RED}Der Assistent benötigt ein Terminal. Bitte interaktiv ausführen: sudo $SCRIPT_PATH --setup${NC}" >&2
        return 1
    fi

    declare -gA WZ_PARAMS=()
    WZ_TARGETS=()
    WZ_SOURCE_DEVS=()

    echo -e "${GREEN}========================================${NC}"
    echo -e "${GREEN}KONFIGURATIONS-ASSISTENT${NC}"
    echo -e "${GREEN}========================================${NC}"
    echo "Konfigurationsdatei: $CONFIG_FILE"
    [[ "$CONFIG_LOADED" == true ]] && echo "Die bestehenden Werte werden als Vorschlag angezeigt."
    echo "Vorschläge in [Klammern] mit Enter übernehmen. Abbrechen mit CTRL+C."

    wizard_select_sources || { echo -e "${RED}Keine Backup-Quelle gewählt. Abbruch.${NC}"; return 1; }
    # Geräte bestehender Quellen ermitteln (damit sie nicht als Ziel angeboten werden)
    if (( ${#WZ_SOURCE_DEVS[@]} == 0 )); then
        local k b s
        for k in "${!WZ_PARAMS[@]}"; do
            IFS=':' read -r b s <<< "${WZ_PARAMS[$k]}"
            if [[ "$s" == /dev/* ]]; then
                WZ_SOURCE_DEVS+=("$s")
            else
                s=$(findmnt -n -f -o SOURCE --target "$s" 2>/dev/null)
                WZ_SOURCE_DEVS+=("${s%%\[*}")
            fi
        done
    fi
    wizard_select_targets
    wizard_select_options
    wizard_select_encryption
    wizard_select_mail

    echo ""
    echo -e "${GREEN}=== Schritt 6/6: Zusammenfassung ===${NC}"
    local k t
    echo "Backup-Quellen:"
    for k in $(printf '%s\n' "${!WZ_PARAMS[@]}" | sort); do
        echo "  - $k: ${WZ_PARAMS[$k]}"
    done
    echo "Backup-Ziele:"
    for t in "${WZ_TARGETS[@]}"; do echo "  - $t"; done
    echo "Versionen:       $WZ_VERSIONS"
    echo "Komprimierung:   zstd Level $WZ_ZSTD"
    echo "Log-Datei:       $WZ_LOG"
    echo "Verschlüsselung: ${WZ_PASSWORD_FILE:-nein}"
    if [[ "$WZ_MAIL_ENABLED" == true ]]; then
        echo "E-Mail:          $WZ_MAIL_FROM -> $WZ_MAIL_TO"
    else
        echo "E-Mail:          deaktiviert"
    fi
    echo ""

    if ! wizard_yes_no "Konfiguration in $CONFIG_FILE speichern?" "j"; then
        echo -e "${YELLOW}Nicht gespeichert.${NC}"
        return 1
    fi

    if ! wizard_write_config "$CONFIG_FILE"; then
        echo -e "${RED}Fehler beim Schreiben von $CONFIG_FILE${NC}"
        return 1
    fi
    echo -e "${GREEN}✓ Konfiguration gespeichert: $CONFIG_FILE${NC}"
    echo ""
    echo -e "${BLUE}Tipp für automatische Backups (Beispiel: täglich um 02:30 Uhr):${NC}"
    local cron_cmd="$SCRIPT_PATH"
    [[ "$CONFIG_FILE" != "/etc/fsarchiver-backup.conf" ]] && cron_cmd+=" --config $CONFIG_FILE"
    echo "  echo '30 2 * * * root $cron_cmd >/dev/null 2>&1' | sudo tee /etc/cron.d/fsarchiver-backup"
    echo ""
    return 0
}

# Konfigurationsdatei vor dem Einlesen prüfen (wird als root ausgeführt!)
check_config_file_permissions() {
    local file="$1"
    local owner perms
    owner=$(stat -c %u "$file" 2>/dev/null)
    perms=$(stat -c %a "$file" 2>/dev/null)
    if [[ "$owner" != "0" ]]; then
        echo -e "${RED}FEHLER: $file gehört nicht root. Aus Sicherheitsgründen wird sie nicht eingelesen.${NC}" >&2
        echo -e "${YELLOW}Lösung: sudo chown root:root $file${NC}" >&2
        return 1
    fi
    if (( 8#$perms & 8#022 )); then
        echo -e "${RED}FEHLER: $file ist für Gruppe oder andere beschreibbar. Aus Sicherheitsgründen wird sie nicht eingelesen.${NC}" >&2
        echo -e "${YELLOW}Lösung: sudo chmod 600 $file${NC}" >&2
        return 1
    fi
    return 0
}

# Geladene Konfiguration auf Vollständigkeit prüfen
validate_config() {
    local errors=()
    local k

    if (( ${#BACKUP_PARAMETERS[@]} == 0 )); then
        errors+=("Keine Backup-Quellen konfiguriert (BACKUP_PARAMETERS)")
    fi
    for k in "${!BACKUP_PARAMETERS[@]}"; do
        if ! [[ "${BACKUP_PARAMETERS[$k]}" =~ ^[A-Za-z0-9._-]+:/ ]]; then
            errors+=("Ungültiger Eintrag BACKUP_PARAMETERS[$k]='${BACKUP_PARAMETERS[$k]}' (erwartet: basis-name:/pfad)")
        fi
    done
    if (( ${#BACKUP_DRIVE_UUIDS[@]} == 0 )); then
        errors+=("Keine Backup-Ziele konfiguriert (BACKUP_DRIVE_UUIDS)")
    fi
    if ! [[ "$VERSIONS_TO_KEEP" =~ ^[1-9][0-9]*$ ]]; then
        errors+=("VERSIONS_TO_KEEP muss eine Zahl ab 1 sein (aktuell: '$VERSIONS_TO_KEEP')")
    fi
    if ! [[ "$ZSTD_COMPRESSION_VALUE" =~ ^[0-9]+$ ]] || (( ZSTD_COMPRESSION_VALUE < 1 || ZSTD_COMPRESSION_VALUE > 22 )); then
        errors+=("ZSTD_COMPRESSION_VALUE muss zwischen 1 und 22 liegen (aktuell: '$ZSTD_COMPRESSION_VALUE')")
    fi
    if [[ -z "$BACKUP_LOG" ]]; then
        errors+=("BACKUP_LOG ist leer")
    fi
    if [[ "$MAIL_ENABLED" == true && -z "$MAIL_TO" ]]; then
        errors+=("MAIL_ENABLED=true, aber MAIL_TO ist leer")
    fi

    if (( ${#errors[@]} > 0 )); then
        echo -e "${RED}Die Konfiguration ist unvollständig oder fehlerhaft ($CONFIG_FILE):${NC}" >&2
        printf '  - %s\n' "${errors[@]}" >&2
        echo -e "${YELLOW}Korrigieren mit: sudo $SCRIPT_PATH --setup${NC}" >&2
        return 1
    fi
    return 0
}

#####################################################################
# KONFIGURATION LADEN ODER ASSISTENT STARTEN
#####################################################################

CONFIG_LOADED=false
if [[ -f "$CONFIG_FILE" ]]; then
    check_config_file_permissions "$CONFIG_FILE" || exit 1
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
    CONFIG_LOADED=true
fi

if [[ "$RUN_UPDATE_CONFIG" == true ]]; then
    update_config_file
    exit $?
fi

if [[ "$CONFIG_LOADED" == true && "$RUN_SETUP" != true ]]; then
    cfg_missing=$(config_missing_keys)
    if [[ -n "$cfg_missing" ]]; then
        if [[ -t 0 && -t 1 ]]; then
            echo -e "${YELLOW}In der Konfiguration fehlen Optionen, die jetzt dorthin gehören:${NC}"
            printf '  - %s\n' $cfg_missing
            echo "Bis dahin gelten die Startwerte des Scripts."
            if wizard_yes_no "Alle Optionen jetzt in $CONFIG_FILE schreiben (Werte bleiben erhalten)?" "j"; then
                update_config_file || exit 1
            fi
        else
            echo -e "${YELLOW}⚠ Konfiguration unvollständig (fehlt: $cfg_missing) - Startwerte verwendet. Vervollständigen mit: sudo $SCRIPT_PATH --update-config${NC}"
        fi
    fi
fi

if [[ "$RUN_MAIL_SETUP" == true ]]; then
    if [[ ! -t 0 ]] && ! { : </dev/tty; } 2>/dev/null; then
        echo -e "${RED}Die Mail-Einrichtung benötigt ein Terminal.${NC}" >&2
        exit 1
    fi
    mail_to="${MAIL_TO:-}"
    while [[ "$mail_to" != ?*@?*.?* ]]; do
        mail_to=$(wizard_ask "Empfänger-Adresse für die Test-E-Mail" "$mail_to")
    done
    [[ "$CONFIG_LOADED" == true && "${MAIL_ENABLED:-false}" != true ]] && echo -e "${YELLOW}ℹ E-Mail-Benachrichtigungen sind in der Konfiguration deaktiviert - aktivieren mit: sudo $SCRIPT_PATH --setup${NC}"
    mail_rc=0
    run_mail_setup "$mail_to" "${MAIL_FROM:-fsarchiver-backup <root@$(hostname -f 2>/dev/null || hostname)>}" || mail_rc=$?
    if (( mail_rc == 0 )) && [[ -n "$MAIL_SETUP_FROM" && "$CONFIG_LOADED" == true ]]; then
        if config_set_mail_from "$CONFIG_FILE" "$MAIL_SETUP_FROM"; then
            echo -e "${GREEN}✓ MAIL_FROM in $CONFIG_FILE gesetzt auf: $MAIL_SETUP_FROM${NC}"
        else
            echo -e "${YELLOW}MAIL_FROM in $CONFIG_FILE konnte nicht angepasst werden - setzen mit: sudo $SCRIPT_PATH --setup${NC}"
        fi
    fi
    exit "$mail_rc"
fi

if [[ "$RUN_SETUP" == true ]]; then
    run_setup_wizard || exit 1
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
    wizard_yes_no "Backup jetzt starten?" "n" || exit 0
elif [[ "$CONFIG_LOADED" == false ]]; then
    echo -e "${YELLOW}Keine Konfiguration gefunden: $CONFIG_FILE${NC}"
    if [[ -t 0 && -t 1 ]]; then
        if wizard_yes_no "Konfigurations-Assistent jetzt starten?" "j"; then
            run_setup_wizard || exit 1
            # shellcheck source=/dev/null
            source "$CONFIG_FILE"
            wizard_yes_no "Backup jetzt starten?" "n" || exit 0
        else
            echo "Den Assistenten später starten mit: sudo $SCRIPT_PATH --setup"
            exit 1
        fi
    else
        echo -e "${RED}Nicht-interaktiver Aufruf (z.B. cron). Bitte zuerst einmalig ausführen:${NC}"
        echo "  sudo $SCRIPT_PATH --setup"
        exit 1
    fi
fi

validate_config || exit 1

# E-Mail-Versand prüfen (nur wenn E-Mail-Benachrichtigungen aktiviert sind)
if [[ "$MAIL_ENABLED" == true ]]; then
    # Interaktiver Aufruf mit verbliebener ssmtp-Einrichtung: Migration gleich anbieten
    if ! msmtp_is_configured && ssmtp_is_configured && [[ -t 0 && -t 1 ]]; then
        echo -e "${YELLOW}E-Mails werden noch über ssmtp versendet, das nicht mehr gepflegt wird.${NC}"
        if wizard_yes_no "Jetzt auf msmtp umstellen?" "j"; then
            mail_rc=0
            run_mail_setup "$MAIL_TO" "$MAIL_FROM" || mail_rc=$?
            (( mail_rc == 0 )) || msmtp_is_configured ||
                echo -e "${YELLOW}Migration nicht abgeschlossen - für diesen Lauf bleibt ssmtp in Gebrauch.${NC}"
            if (( mail_rc == 0 )) && [[ -n "$MAIL_SETUP_FROM" ]]; then
                MAIL_FROM="$MAIL_SETUP_FROM"
                config_set_mail_from "$CONFIG_FILE" "$MAIL_FROM"
            fi
        fi
    fi
    if ! check_mail_configuration; then
        echo -e "${RED}Kritischer Fehler: E-Mail ist aktiviert, aber der E-Mail-Versand ist nicht ordnungsgemäss eingerichtet.${NC}"
        echo -e "${RED}Einrichten mit: sudo $SCRIPT_PATH --mail-setup (oder E-Mail deaktivieren: --setup)${NC}"
        exit 1
    fi
else
    echo -e "${YELLOW}ℹ E-Mail-Benachrichtigungen deaktiviert${NC}"
fi

# Signal Handler erst jetzt einrichten (Assistent und Mail-Einrichtung sollen mit
# CTRL+C ohne Abbruch-E-Mail beendet werden können)
# Behandelt SIGINT (Ctrl+C), SIGTERM (Beendigung) und SIGHUP (Terminal geschlossen)
trap 'cleanup_on_interrupt; send_interrupted_mail_and_exit' SIGINT SIGTERM SIGHUP

#####################################################################
# FSARCHIVER MOUNT-POINT CLEANUP FUNKTIONEN
#####################################################################

# Funktion zum Finden aller fsarchiver Mount-Points
find_fsarchiver_mounts() {
    # Finde alle Mount-Points unter /tmp/fsa/ (mit -r für raw output ohne tree formatting)
    findmnt -n -r -o TARGET | grep "^/tmp/fsa/" 2>/dev/null | sort -r || true
}

# Funktion zum sauberen Unmounten von fsarchiver Mount-Points
cleanup_fsarchiver_mounts() {
    local force_cleanup="${1:-false}"
    
    echo -e "${BLUE}Suche nach fsarchiver Mount-Points...${NC}"
    
    local temp_mounts
    temp_mounts=$(find_fsarchiver_mounts)
    
    if [[ -z "$temp_mounts" ]]; then
        echo -e "${GREEN}✓ Keine fsarchiver Mount-Points gefunden${NC}"
        return 0
    fi
    
    echo -e "${YELLOW}Gefundene fsarchiver Mount-Points:${NC}"
    echo "$temp_mounts" | while read -r mount; do
        if [[ -n "$mount" ]]; then
            echo -e "${YELLOW}  - $mount${NC}"
        fi
    done
    
    if [[ "$force_cleanup" == "true" ]]; then
        echo -e "${BLUE}Automatisches Aufräumen der Mount-Points...${NC}"
        local cleanup_success=true
        
        # Mount-Points in umgekehrter Reihenfolge unmounten (tiefste zuerst)
        while IFS= read -r mount; do
            if [[ -n "$mount" ]]; then
                echo -e "${YELLOW}Unmounte: $mount${NC}"
                
                # Versuche normales umount
                if umount "$mount" 2>/dev/null; then
                    echo -e "${GREEN}  ✓ Erfolgreich unmountet${NC}"
                else
                    # Bei Fehlschlag: lazy umount versuchen
                    echo -e "${YELLOW}  - Normales umount fehlgeschlagen, versuche lazy umount...${NC}"
                    if umount -l "$mount" 2>/dev/null; then
                        echo -e "${GREEN}  ✓ Lazy umount erfolgreich${NC}"
                    else
                        # Bei weiterem Fehlschlag: force umount
                        echo -e "${YELLOW}  - Lazy umount fehlgeschlagen, versuche force umount...${NC}"
                        if umount -f "$mount" 2>/dev/null; then
                            echo -e "${GREEN}  ✓ Force umount erfolgreich${NC}"
                        else
                            echo -e "${RED}  ✗ Alle umount-Versuche fehlgeschlagen für: $mount${NC}"
                            cleanup_success=false
                        fi
                    fi
                fi
            fi
        done <<< "$temp_mounts"
        
        # Prüfe ob alle Mount-Points entfernt wurden
        sleep 1
        local remaining_mounts
        remaining_mounts=$(find_fsarchiver_mounts)
        
        if [[ -z "$remaining_mounts" ]]; then
            echo -e "${GREEN}✓ Alle fsarchiver Mount-Points erfolgreich entfernt${NC}"
            
            # Versuche auch leere /tmp/fsa Verzeichnisse zu entfernen
            if [[ -d "/tmp/fsa" ]]; then
                echo -e "${BLUE}Räume leere /tmp/fsa Verzeichnisse auf...${NC}"
                find /tmp/fsa -type d -empty -delete 2>/dev/null || true
                if [[ ! -d "/tmp/fsa" || -z "$(ls -A /tmp/fsa 2>/dev/null)" ]]; then
                    rmdir /tmp/fsa 2>/dev/null || true
                    echo -e "${GREEN}✓ /tmp/fsa Verzeichnis aufgeräumt${NC}"
                fi
            fi
            
            return 0
        else
            echo -e "${RED}✗ Einige Mount-Points konnten nicht entfernt werden:${NC}"
            echo "$remaining_mounts" | while read -r mount; do
                if [[ -n "$mount" ]]; then
                    echo -e "${RED}  - $mount${NC}"
                fi
            done
            return 1
        fi
    else
        echo -e "${YELLOW}Automatisches Aufräumen nicht aktiviert.${NC}"
        echo -e "${YELLOW}Zum manuellen Aufräumen führen Sie aus:${NC}"
        echo -e "${YELLOW}sudo umount /tmp/fsa/*/media/* 2>/dev/null || true${NC}"
        echo -e "${YELLOW}sudo umount /tmp/fsa/* 2>/dev/null || true${NC}"
        return 1
    fi
}

# Prüfung auf temporäre fsarchiver Mount-Points und automatisches Aufräumen
echo -e "${BLUE}Überprüfe temporäre fsarchiver Mount-Points...${NC}"
if ! cleanup_fsarchiver_mounts true; then
    echo -e "${YELLOW}Warnung: Einige fsarchiver Mount-Points konnten nicht automatisch entfernt werden.${NC}"
    echo -e "${YELLOW}Das kann zu Problemen führen. Bitte prüfen Sie manuell mit:${NC}"
    echo -e "${YELLOW}findmnt | grep /tmp/fsa${NC}"
    echo ""
    
    # Optional: Frage den Benutzer ob er trotzdem fortfahren möchte
    # echo -e "${YELLOW}Möchten Sie trotzdem fortfahren? (y/N): ${NC}"
    # read -r response
    # if [[ ! "$response" =~ ^[Yy]$ ]]; then
    #     echo -e "${RED}Backup abgebrochen.${NC}"
    #     exit 1
    # fi
fi

# Funktion zur Erstellung von zeitgestempelten Backup-Dateinamen
create_timestamped_filename() {
    local base_name="$1"
    local timestamp=$(date +"%Y%m%d-%H%M%S")
    echo "${base_name}-${timestamp}.fsa"
}

# Funktion zum Finden aller Versionen einer Backup-Datei
find_backup_versions() {
    local backup_drive="$1"
    local base_name="$2"
    
    # Suche nach Dateien mit dem Muster: base_name-YYYYMMDD-HHMMSS.fsa
    find "$backup_drive" -maxdepth 1 -name "${base_name}-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].fsa" -type f 2>/dev/null | sort -r
}

# Funktion zum Finden der neuesten Version einer Backup-Datei
find_latest_backup_version() {
    local backup_drive="$1"
    local base_name="$2"
    
    find_backup_versions "$backup_drive" "$base_name" | head -n1
}

# Funktion zum Bereinigen alter Backup-Versionen
cleanup_old_backups() {
    local backup_drive="$1"
    local base_name="$2"
    local keep_versions="$3"
    
    echo -e "${BLUE}Bereinige alte Backup-Versionen für $base_name (behalte $keep_versions Versionen)...${NC}"
    
    local versions
    versions=$(find_backup_versions "$backup_drive" "$base_name")
    
    if [[ -z "$versions" ]]; then
        echo -e "${YELLOW}Keine existierenden Backup-Versionen gefunden für $base_name${NC}"
        return 0
    fi
    
    local version_count
    version_count=$(echo "$versions" | wc -l)
    
    if [[ $version_count -le $keep_versions ]]; then
        echo -e "${GREEN}✓ Alle $version_count Versionen werden behalten${NC}"
        return 0
    fi
    
    local versions_to_delete
    versions_to_delete=$(echo "$versions" | tail -n +$((keep_versions + 1)))
    
    echo -e "${YELLOW}Lösche $(echo "$versions_to_delete" | wc -l) alte Versionen:${NC}"
    
    while IFS= read -r old_version; do
        if [[ -n "$old_version" ]]; then
            echo -e "${YELLOW}  - Lösche: $(basename "$old_version")${NC}"
            rm -f "$old_version"
            if [[ $? -eq 0 ]]; then
                echo -e "${GREEN}    ✓ Erfolgreich gelöscht${NC}"
            else
                echo -e "${RED}    ✗ Fehler beim Löschen${NC}"
                ERROR=1
                ERROR_MSG+="Fehler beim Löschen alter Backup-Version: $old_version\n"
            fi
        fi
    done <<< "$versions_to_delete"
}

show_available_drives() {
    echo -e "${YELLOW}Verfügbare Laufwerke zur Backup-Konfiguration:${NC}"
    echo -e "${BLUE}Lokale Laufwerke (Befehl: lsblk -o NAME,UUID,LABEL,SIZE,VENDOR,MODEL,MOUNTPOINT):${NC}"
    echo ""

    printf "%-36s | %-12s | %-10s | %-8s | %-25s | %s\n" "UUID" "LABEL" "NAME" "SIZE" "MODELL" "MOUNTPOINT"
    printf '=%.0s' {1..120}; echo

    # lsblk -P liefert KEY="wert" Paare. Damit funktionieren auch leere Felder
    # und Werte mit Leerzeichen (z.B. "SSD 980 PRO 1TB") korrekt.
    local line NAME UUID LABEL SIZE VENDOR MODEL MOUNTPOINT
    while IFS= read -r line; do
        NAME="" UUID="" LABEL="" SIZE="" VENDOR="" MODEL="" MOUNTPOINT=""
        while [[ $line =~ ^[[:space:]]*([A-Z]+)=\"([^\"]*)\"(.*)$ ]]; do
            case "${BASH_REMATCH[1]}" in
                NAME) NAME="${BASH_REMATCH[2]}" ;;
                UUID) UUID="${BASH_REMATCH[2]}" ;;
                LABEL) LABEL="${BASH_REMATCH[2]}" ;;
                SIZE) SIZE="${BASH_REMATCH[2]}" ;;
                VENDOR) VENDOR="${BASH_REMATCH[2]}" ;;
                MODEL) MODEL="${BASH_REMATCH[2]}" ;;
                MOUNTPOINT) MOUNTPOINT="${BASH_REMATCH[2]}" ;;
            esac
            line="${BASH_REMATCH[3]}"
        done
        # Nur Zeilen mit UUID anzeigen (echte Partitionen/Dateisysteme)
        [[ -z "$UUID" ]] && continue
        local model_info
        model_info="$(echo "$VENDOR $MODEL" | xargs 2>/dev/null)"
        printf "%-36s | %-12s | %-10s | %-8s | %-25s | %s\n" \
            "$UUID" "${LABEL:--}" "$NAME" "$SIZE" "${model_info:--}" "${MOUNTPOINT:--}"
    done < <(lsblk -P -o NAME,UUID,LABEL,SIZE,VENDOR,MODEL,MOUNTPOINT 2>/dev/null)

    echo ""
    echo -e "${BLUE}Netzwerk-Laufwerke (Befehl: findmnt -t nfs,nfs4,cifs,smb3 -o TARGET,SOURCE,FSTYPE):${NC}"
    local net_found=false source target fstype
    while read -r source target fstype; do
        net_found=true
        source=$(printf '%b' "$source")
        target=$(printf '%b' "$target")
        printf "  %-35s -> %-25s (%s)\n" "$source" "$target" "$fstype"
    done < <(findmnt -rn -t nfs,nfs4,cifs,smb3 -o SOURCE,TARGET,FSTYPE 2>/dev/null)

    if [[ "$net_found" == false ]]; then
        echo "  Keine Netzwerk-Laufwerke gemountet"
    else
        echo ""
        echo -e "${YELLOW}Zum Verwenden 'sudo $SCRIPT_PATH --setup' ausführen oder diese Zeile(n)${NC}"
        echo -e "${YELLOW}in BACKUP_DRIVE_UUIDS in $CONFIG_FILE eintragen:${NC}"
        while read -r source target fstype; do
            printf '    "%s"   # %s\n' "$(printf '%b' "$source")" "$(printf '%b' "$target")"
        done < <(findmnt -rn -t nfs,nfs4,cifs,smb3 -o SOURCE,TARGET,FSTYPE 2>/dev/null)
    fi
}

# Funktion um Gerätepfad für einen Mount-Point zu ermitteln
get_device_path() {
    local mount_point="$1"
    
    # Prüfen ob findmnt Befehl verfügbar ist
    if ! command -v findmnt &> /dev/null; then
        echo "Fehler: findmnt Befehl nicht gefunden. Dieses Script benötigt findmnt um ordnungsgemäss zu funktionieren." >&2
        echo "Sie können es installieren mit: 'sudo apt update && sudo apt install util-linux'" >&2
        return 1
    fi
    
    # -f: nur das Dateisystem, das genau diesen Pfad enthält (keine Unter-Mounts)
    # Bei btrfs liefert findmnt z.B. "/dev/sda2[/@]" - das Subvolume-Suffix wird entfernt
    local source
    source=$(findmnt -n -f -o SOURCE --target "$mount_point" 2>/dev/null)
    echo "${source%%\[*}"
}

# Hilfsfunktion: Netzwerk-Pfad normalisieren für robusten Vergleich
# - abschliessende Schrägstriche entfernen ("server:/share/" == "server:/share")
# - Servername in Kleinbuchstaben (Hostnamen sind nicht case-sensitive)
normalize_network_path() {
    local path="$1"
    while [[ "$path" == */ && "$path" != "/" && "$path" != *":/" ]]; do
        path="${path%/}"
    done
    if [[ "$path" == //* ]]; then
        # SMB/CIFS: //server/share
        local rest="${path#//}"
        local server="${rest%%/*}"
        local share="${rest#*/}"
        [[ "$share" == "$rest" ]] && share=""
        path="//${server,,}/${share}"
        path="${path%/}"
    elif [[ "$path" == *:* ]]; then
        # NFS: server:/pfad
        local server="${path%%:*}"
        path="${server,,}:${path#*:}"
    fi
    printf "%s" "$path"
}

# Funktion um Backup-Laufwerk anhand der UUID, Netzwerk-Pfad oder Mount-Point zu finden
find_backup_drive_by_uuid() {
    local identifier="$1"

    # 1) Mount-Point direkt angegeben (beginnt mit genau einem "/")
    if [[ "$identifier" == /* && "$identifier" != //* ]]; then
        local mp="${identifier%/}"
        [[ -z "$mp" ]] && mp="/"
        if [[ "$mp" == "/" ]]; then
            echo -e "${RED}FEHLER: '/' ist als Backup-Ziel nicht erlaubt${NC}" >&2
            return 1
        fi
        # Muss ein echter Mount-Point sein - sonst würde ins Root-Dateisystem geschrieben
        if mountpoint -q "$mp" 2>/dev/null; then
            echo "$mp"
            return 0
        fi
        echo -e "${YELLOW}  - Mount-Point $mp ist nicht gemountet${NC}" >&2
        return 1
    fi

    # 2) Netzwerk-Pfad (SMB "//server/share" oder NFS "server:/pfad")
    if [[ "$identifier" == //* || "$identifier" == *:/* ]]; then
        local wanted
        wanted=$(normalize_network_path "$identifier")

        local source target fstype
        while read -r source target fstype; do
            # findmnt -r kodiert Sonderzeichen (z.B. Leerzeichen als \x20)
            source=$(printf '%b' "$source")
            target=$(printf '%b' "$target")
            if [[ "$(normalize_network_path "$source")" == "$wanted" ]]; then
                if [[ -d "$target" ]]; then
                    echo "$target"
                    return 0
                fi
            fi
        done < <(findmnt -rn -t nfs,nfs4,cifs,smb3 -o SOURCE,TARGET,FSTYPE 2>/dev/null)

        echo -e "${YELLOW}  - Netzwerk-Pfad $identifier ist nicht gemountet${NC}" >&2
        return 1
    fi

    # 3) Lokales Laufwerk: UUID-basierte Suche
    local device_path=""
    local best_mount_point=""

    device_path=$(blkid -U "$identifier" 2>/dev/null)
    if [[ -z "$device_path" ]]; then
        echo -e "${YELLOW}  - UUID $identifier nicht gefunden (Laufwerk nicht angeschlossen?)${NC}" >&2
        return 1
    fi

    # Alle Mount-Points für das Gerät finden (zeilenweise, damit Leerzeichen in Pfaden funktionieren)
    local mount_point
    while IFS= read -r mount_point; do
        [[ -z "$mount_point" ]] && continue
        # Überspringe fsarchiver temporäre Mount-Points
        [[ "$mount_point" =~ ^/tmp/fsa/ ]] && continue
        # Bevorzuge Mount-Points unter /media/, /mnt/, oder /run/media/
        if [[ "$mount_point" =~ ^(/media/|/mnt/|/run/media/) ]]; then
            best_mount_point="$mount_point"
            break
        fi
        [[ -z "$best_mount_point" ]] && best_mount_point="$mount_point"
    done < <(findmnt -n -o TARGET --source "$device_path" 2>/dev/null)

    if [[ -n "$best_mount_point" ]]; then
        echo "$best_mount_point"
        return 0
    fi
    echo -e "${YELLOW}  - UUID $identifier gefunden ($device_path), aber nicht gemountet${NC}" >&2
    return 1
}

# Funktion um das beste verfügbare Backup-Laufwerk zu finden
find_best_backup_drive() {
    local available_drives=()
    local best_drive=""
    local oldest_newest_backup=999999999999
    
    echo -e "${BLUE}Suche nach konfigurierten Backup-Laufwerken (lokal und Netzwerk)...${NC}" >&2
    
    # Prüfen ob UUID-Array konfiguriert ist
    if [[ ${#BACKUP_DRIVE_UUIDS[@]} -eq 0 ]]; then
        echo -e "${RED}FEHLER: Keine Backup-Laufwerk UUIDs/Netzwerk-Pfade konfiguriert!${NC}" >&2
        echo -e "${YELLOW}Bitte Backup-Ziele konfigurieren: sudo $SCRIPT_PATH --setup${NC}" >&2
        echo "" >&2
        show_available_drives >&2
        return 1
    fi
    
    # Durchsuche alle konfigurierten Identifikatoren (UUIDs und Netzwerk-Pfade)
    for identifier in "${BACKUP_DRIVE_UUIDS[@]}"; do
        if [[ -n "$identifier" && "$identifier" != "#"* ]]; then  # Ignoriere leere und auskommentierte Zeilen
            local mount_path
            mount_path=$(find_backup_drive_by_uuid "$identifier")
            if [[ $? -eq 0 && -n "$mount_path" ]]; then
                available_drives+=("$mount_path")
                if [[ "$identifier" == *"/"* ]]; then
                    echo -e "${GREEN}✓ Netzwerk-Backup-Laufwerk gefunden: $mount_path (Netzwerk-Pfad: $identifier)${NC}" >&2
                else
                    echo -e "${GREEN}✓ Lokales Backup-Laufwerk gefunden: $mount_path (UUID: $identifier)${NC}" >&2
                fi
            fi
        fi
    done
    
    # Prüfen ob Laufwerke gefunden wurden
    if [[ ${#available_drives[@]} -eq 0 ]]; then
        echo -e "${RED}FEHLER: Keine der konfigurierten Backup-Laufwerke sind verfügbar!${NC}" >&2
        echo -e "${YELLOW}Konfigurierte Identifikatoren:${NC}" >&2
        for identifier in "${BACKUP_DRIVE_UUIDS[@]}"; do
            if [[ -n "$identifier" && "$identifier" != "#"* ]]; then
                if [[ "$identifier" == *"/"* ]]; then
                    echo "  - $identifier (Netzwerk-Pfad)" >&2
                else
                    echo "  - $identifier (UUID)" >&2
                fi
            fi
        done
        echo "" >&2
        show_available_drives >&2
        return 1
    fi
    
    # Wenn nur ein Laufwerk verfügbar ist, verwende es
    if [[ ${#available_drives[@]} -eq 1 ]]; then
        printf "%s" "${available_drives[0]}"
        return 0
    fi
    
    # Wenn mehrere Laufwerke verfügbar sind, finde das mit dem ältesten "neuesten" Backup
    echo -e "${YELLOW}Mehrere Backup-Laufwerke verfügbar. Analysiere Backup-Versionen...${NC}" >&2
    
    for drive in "${available_drives[@]}"; do
        local newest_backup_on_drive=0
        
        echo -e "${BLUE}Analysiere Laufwerk: $drive${NC}" >&2
        
        # Prüfe alle konfigurierten Backup-Typen auf diesem Laufwerk
        for backup_name in "${!BACKUP_PARAMETERS[@]}"; do
            IFS=':' read -r backup_base_name source <<< "${BACKUP_PARAMETERS[$backup_name]}"
            
            local latest_version
            latest_version=$(find_latest_backup_version "$drive" "$backup_base_name")
            
            if [[ -n "$latest_version" && -f "$latest_version" ]]; then
                local file_time
                file_time=$(stat -c %Y "$latest_version" 2>/dev/null)
                if [[ $? -eq 0 && $file_time -gt $newest_backup_on_drive ]]; then
                    newest_backup_on_drive=$file_time
                fi
                echo -e "${GREEN}  ✓ $backup_name: $(basename "$latest_version") ($(date -d @$file_time '+%d.%m.%Y %H:%M:%S' 2>/dev/null))${NC}" >&2
            else
                echo -e "${YELLOW}  - $backup_name: Keine Backups gefunden${NC}" >&2
            fi
        done
        
        # Prüfe ob dieses Laufwerk das älteste "neueste" Backup hat
        if [[ $newest_backup_on_drive -lt $oldest_newest_backup ]]; then
            oldest_newest_backup=$newest_backup_on_drive
            best_drive="$drive"
        fi
        
        if [[ $newest_backup_on_drive -eq 0 ]]; then
            echo -e "${YELLOW}  → Laufwerk hat keine Backups (wird bevorzugt gewählt)${NC}" >&2
        else
            echo -e "${BLUE}  → Neustes Backup vom: $(date -d @$newest_backup_on_drive '+%d.%m.%Y %H:%M:%S' 2>/dev/null)${NC}" >&2
        fi
    done
    
    if [[ -n "$best_drive" ]]; then
        if [[ $oldest_newest_backup -eq 0 ]]; then
            echo -e "${GREEN}Verwende Backup-Laufwerk: $best_drive (keine vorherigen Backups)${NC}" >&2
        else
            echo -e "${GREEN}Verwende Backup-Laufwerk: $best_drive (ältestes neuestes Backup vom $(date -d @$oldest_newest_backup '+%d.%m.%Y %H:%M:%S' 2>/dev/null))${NC}" >&2
        fi
        printf "%s" "$best_drive"
        return 0
    else
        echo -e "${RED}Fehler bei der Auswahl des Backup-Laufwerks${NC}" >&2
        return 1
    fi
}

# Funktion um zu prüfen ob Backup-Laufwerk nicht das gleiche wie die Quell-Laufwerke ist
validate_backup_drive() {
    local backup_drive_path="$1"
    
    echo -e "${BLUE}Validiere Backup-Laufwerk...${NC}"
    
    # Prüfen ob der Pfad existiert und gemountet ist
    if [[ ! -d "$backup_drive_path" ]]; then
        echo -e "${RED}FEHLER: Backup-Laufwerk-Pfad existiert nicht: $backup_drive_path${NC}"
        return 1
    fi
    
    local fstype mount_options
    fstype=$(findmnt -n -f -o FSTYPE --target "$backup_drive_path" 2>/dev/null)
    mount_options=$(findmnt -n -f -o OPTIONS --target "$backup_drive_path" 2>/dev/null)
    
    case "$fstype" in
        nfs|nfs4|cifs|smb3)
            local net_label="NFS"
            [[ "$fstype" == "cifs" || "$fstype" == "smb3" ]] && net_label="CIFS/SMB"
            echo -e "${GREEN}✓ $net_label-Netzwerk-Laufwerk erkannt ($fstype)${NC}"
            
            # Teste Zugriff (timeout verhindert Hänger bei nicht erreichbarem Server)
            if ! timeout 15 ls "$backup_drive_path" >/dev/null 2>&1; then
                echo -e "${RED}FEHLER: $net_label-Laufwerk nicht zugänglich oder Timeout${NC}"
                return 1
            fi
            
            # Teste Schreibberechtigung als root
            local test_file="$backup_drive_path/.backup-test-$$"
            if timeout 15 touch "$test_file" 2>/dev/null; then
                rm -f "$test_file" 2>/dev/null
                echo -e "${GREEN}✓ $net_label-Laufwerk ist beschreibbar${NC}"
            else
                echo -e "${RED}FEHLER: Keine Schreibberechtigung auf $net_label-Laufwerk ($backup_drive_path)${NC}"
                if [[ "$net_label" == "NFS" ]]; then
                    echo -e "${YELLOW}Hinweis: Das Script läuft als root. Bei NFS wird root meist auf 'nobody' umgemappt (root_squash).${NC}"
                    echo -e "${YELLOW}Lösung: Auf dem NAS für diesen Client 'no_root_squash' setzen oder dem Ziel-Ordner${NC}"
                    echo -e "${YELLOW}Schreibrechte für den gemappten Benutzer geben.${NC}"
                else
                    echo -e "${YELLOW}Hinweis: Prüfen Sie die Mount-Optionen uid=/gid=/file_mode=/dir_mode= und die Freigabe-Rechte.${NC}"
                fi
                return 1
            fi
            
            # Warnung bei soft-Mount (kann bei grossen Schreibvorgängen zu stillen Datenfehlern führen)
            if [[ "$net_label" == "NFS" && ",$mount_options," == *",soft,"* ]]; then
                echo -e "${YELLOW}⚠ Warnung: NFS ist mit 'soft' gemountet. Für Backups wird 'hard' empfohlen,${NC}"
                echo -e "${YELLOW}  da 'soft' bei Netzwerk-Timeouts zu beschädigten Archiven führen kann.${NC}"
            fi
            ;;
        "")
            echo -e "${RED}FEHLER: Dateisystem-Typ für $backup_drive_path konnte nicht ermittelt werden${NC}"
            return 1
            ;;
        *)
            echo -e "${GREEN}✓ Lokales Backup-Laufwerk erkannt ($fstype)${NC}"
            
            # UUID des Backup-Laufwerks ermitteln
            local backup_drive_uuid device_path
            backup_drive_uuid=$(findmnt -n -f -o UUID --target "$backup_drive_path" 2>/dev/null)
            
            if [[ -z "$backup_drive_uuid" ]]; then
                # Alternative: UUID über das gemountete Gerät ermitteln
                device_path=$(get_device_path "$backup_drive_path")
                if [[ -n "$device_path" ]]; then
                    backup_drive_uuid=$(blkid -s UUID -o value "$device_path" 2>/dev/null)
                fi
                
                if [[ -z "$backup_drive_uuid" ]]; then
                    echo -e "${RED}FEHLER: UUID des Backup-Laufwerks konnte nicht ermittelt werden${NC}"
                    echo -e "${YELLOW}Backup-Laufwerk-Pfad: $backup_drive_path${NC}"
                    echo -e "${YELLOW}Gerätepfad: ${device_path:-nicht gefunden}${NC}"
                    return 1
                fi
            fi
            
            echo -e "${GREEN}✓ Backup-Laufwerk UUID: $backup_drive_uuid${NC}"
            
            # Prüfen ob eine der Quellen auf dem gleichen Laufwerk liegt
            local name backup_file source source_uuid
            for name in "${!BACKUP_PARAMETERS[@]}"; do
                IFS=':' read -r backup_file source <<< "${BACKUP_PARAMETERS[$name]}"
                
                if [[ $source == /dev/* ]]; then
                    source_uuid=$(blkid -s UUID -o value "$source" 2>/dev/null)
                else
                    source_uuid=$(findmnt -n -f -o UUID --target "$source" 2>/dev/null)
                fi
                
                if [[ -n "$source_uuid" && "$source_uuid" == "$backup_drive_uuid" ]]; then
                    echo -e "${RED}FEHLER: Backup-Laufwerk ist das gleiche wie Quell-Laufwerk!${NC}"
                    echo -e "${RED}Quelle '$source' (UUID: $source_uuid) ist auf dem gleichen Laufwerk wie das Backup-Ziel '$backup_drive_path'${NC}"
                    echo -e "${YELLOW}Sie können nicht auf das gleiche Laufwerk sichern, von dem Sie sichern!${NC}"
                    echo ""
                    show_available_drives
                    return 1
                fi
            done
            ;;
    esac
    
    # Freien Speicherplatz prüfen (Warnung, da die komprimierte Grösse vorab unbekannt ist)
    local free_kb used_kb=0 src_used name backup_file source
    free_kb=$(df -Pk "$backup_drive_path" 2>/dev/null | awk 'NR==2 {print $4}')
    for name in "${!BACKUP_PARAMETERS[@]}"; do
        IFS=':' read -r backup_file source <<< "${BACKUP_PARAMETERS[$name]}"
        if [[ $source != /dev/* && -d "$source" ]]; then
            src_used=$(df -Pk "$source" 2>/dev/null | awk 'NR==2 {print $3}')
            used_kb=$(( used_kb + ${src_used:-0} ))
        fi
    done
    if [[ -n "$free_kb" ]]; then
        echo -e "${GREEN}✓ Freier Speicher auf Backup-Laufwerk: $(( free_kb / 1024 / 1024 )) GB (belegt auf Quellen: $(( used_kb / 1024 / 1024 )) GB unkomprimiert)${NC}"
        if (( free_kb < used_kb / 2 )); then
            echo -e "${YELLOW}⚠ Warnung: Freier Speicher könnte knapp werden. Alte Versionen werden erst nach${NC}"
            echo -e "${YELLOW}  einem erfolgreichen neuen Backup gelöscht.${NC}"
        fi
    fi
    
    echo -e "${GREEN}✓ Backup-Laufwerk Validierung erfolgreich${NC}"
    return 0
}

# Funktion zum Senden einer Fehler-E-Mail bei kritischen Fehlern
send_critical_error_mail() {
    local error_message="$1"
    local runtime_min="${2:-0}"
    local runtime_sec="${3:-0}"
    
    error_body="${MAIL_BODY_ERROR}"
    error_body="${error_body//\{BACKUP_DATE\}/${BACKUP_START_DATE:-$(date +%d.%B.%Y,%T)}}"
    error_body="${error_body//\{RUNTIME_MIN\}/$runtime_min}"
    error_body="${error_body//\{RUNTIME_SEC\}/$runtime_sec}"
    error_body="${error_body//\{ERROR_DETAILS\}/$error_message}"
    
    send_mail "$MAIL_SUBJECT_ERROR" "$error_body"
}

# Backup-Laufwerk finden und setzen
BACKUP_DRIVE_PATH=$(find_best_backup_drive)
if [[ $? -ne 0 || -z "$BACKUP_DRIVE_PATH" ]]; then
    ERROR=1
    ERROR_MSG+="Kein geeignetes Backup-Laufwerk (lokal oder Netzwerk) gefunden.\n"
    echo -e "${RED}Kritischer Fehler: Kein Backup-Laufwerk verfügbar. Script wird beendet.${NC}"
    
    # Fehler-E-Mail senden
    send_critical_error_mail "$ERROR_MSG" 0 0
    exit 1
fi

echo -e "${GREEN}Backup-Laufwerk erfolgreich gefunden: $BACKUP_DRIVE_PATH${NC}"

# Backup-Laufwerk validieren (nicht das gleiche wie Quell-Laufwerke bei lokalen Laufwerken)
if ! validate_backup_drive "$BACKUP_DRIVE_PATH"; then
    ERROR=1
    ERROR_MSG+="Backup-Laufwerk Validierung fehlgeschlagen.\n"
    echo -e "${RED}Kritischer Fehler: Backup-Laufwerk Validierung fehlgeschlagen. Script wird beendet.${NC}"
    
    # Fehler-E-Mail senden
    send_critical_error_mail "$ERROR_MSG" 0 0
    exit 1
fi

#####################################################################
# BACKUP-PARAMETER VERARBEITUNG
#####################################################################

# Backup-Parameter verarbeiten und Pfade aktualisieren
echo -e "${BLUE}Konfiguriere Backup-Parameter...${NC}"
for name in "${!BACKUP_PARAMETERS[@]}"; do
    IFS=':' read -r backup_base_name source <<< "${BACKUP_PARAMETERS[$name]}"
    
    # Zeitgestempelten Backup-Dateinamen erstellen
    timestamped_filename=$(create_timestamped_filename "$backup_base_name")
    full_backup_path="$BACKUP_DRIVE_PATH/$timestamped_filename"
    
    if [[ $source == /dev/* ]]; then
        device=$source
    else
        if [ ! -d "$source" ]; then
            ERROR=1
            ERROR_MSG+="Mount-Point $source existiert nicht oder ist nicht zugänglich\n"
            echo -e "${RED}Fehler: Mount-Point $source existiert nicht oder ist nicht zugänglich${NC}" >&2
            continue
        fi
        
        device=$(get_device_path "$source")
        if [ -z "$device" ]; then
            ERROR=1
            ERROR_MSG+="Konnte Gerätepfad für $source nicht ermitteln\n"
            echo -e "${RED}Fehler: Konnte Gerätepfad für $source nicht ermitteln${NC}" >&2
            continue
        fi
    fi
    
    # Format für Backup-Parameter: "vollständiger_pfad:gerät:basis_name"
    BACKUP_PARAMETERS[$name]="$full_backup_path:$device:$backup_base_name"
    echo -e "${GREEN}Konfiguriertes Backup: $name${NC}"
    echo -e "${GREEN}  - Datei: $timestamped_filename${NC}"
    echo -e "${GREEN}  - Gerät: $device${NC}"
    echo -e "${GREEN}  - Basis-Name: $backup_base_name${NC}"
done

# Prüfen ob Konfigurationsfehler aufgetreten sind
if [ "$ERROR" -eq 1 ]; then
    echo -e "${RED}Fehler bei der Konfiguration aufgetreten:${NC}" >&2
    echo -e "$ERROR_MSG" >&2
    send_critical_error_mail "$ERROR_MSG" 0 0
    exit 1
fi

#####################################################################
# PASSWORT-KONFIGURATION (OPTIONAL)
#####################################################################

# Archive-Passwort aus externer Datei laden (falls konfiguriert)
FSPASS=""
USE_ENCRYPTION=false

if [[ -n "${PASSWORD_FILE:-}" ]]; then
    echo -e "${BLUE}Prüfe Verschlüsselungskonfiguration...${NC}"
    
    if [ ! -f "$PASSWORD_FILE" ]; then
        echo -e "${RED}Fehler: Passwort-Datei $PASSWORD_FILE nicht gefunden.${NC}" >&2
        ERROR=1
        ERROR_MSG+="Passwort-Datei $PASSWORD_FILE nicht gefunden.\n"
        send_critical_error_mail "$ERROR_MSG" 0 0
        exit 1
    fi

    if [ ! -r "$PASSWORD_FILE" ]; then
        echo -e "${RED}Fehler: Passwort-Datei $PASSWORD_FILE ist nicht lesbar.${NC}" >&2
        ERROR=1
        ERROR_MSG+="Passwort-Datei $PASSWORD_FILE ist nicht lesbar.\n"
        send_critical_error_mail "$ERROR_MSG" 0 0
        exit 1
    fi

    FSPASS=$(cat "$PASSWORD_FILE" | tr -d '\n')

    if [ -z "$FSPASS" ]; then
        echo -e "${RED}Fehler: Passwort-Datei $PASSWORD_FILE ist leer.${NC}" >&2
        ERROR=1
        ERROR_MSG+="Passwort-Datei $PASSWORD_FILE ist leer.\n"
        send_critical_error_mail "$ERROR_MSG" 0 0
        exit 1
    fi

    export FSPASS
    USE_ENCRYPTION=true
    echo -e "${GREEN}✓ Verschlüsselung aktiviert${NC}"
else
    echo -e "${YELLOW}ℹ Verschlüsselung deaktiviert (PASSWORD_FILE nicht konfiguriert)${NC}"
fi

#####################################################################
# BACKUP-FUNKTIONEN
#####################################################################

# Hauptfunktion für die Durchführung eines Backups
do_backup() {
    local backup_file="$1"
    local device="$2"
    
    # Setze aktuelle Backup-Datei für Signal-Handler
    CURRENT_BACKUP_FILE="$backup_file"
    
    echo -e "${BLUE}Sichere Gerät: $device${NC}" | tee -a "$BACKUP_LOG"
    ls -l "$device" >> "$BACKUP_LOG" 2>&1
    lsblk "$device" >> "$BACKUP_LOG" 2>&1

    # fsarchiver-Optionen zusammenstellen
    local fsa_opts=("${EXCLUDE_STATEMENTS[@]}" -o -v -A "-j$(nproc)" "-Z$ZSTD_COMPRESSION_VALUE")
    if [[ "$USE_ENCRYPTION" == true ]]; then
        fsa_opts+=(-c "${FSPASS}")
    fi

    # WICHTIG: Ausgabe per Process-Substitution an tee statt über eine Pipe.
    # Bei "fsarchiver ... | tee &" wäre $! die PID von tee - der Exit-Code von
    # fsarchiver ginge verloren und der Signal-Handler würde den falschen Prozess beenden.
    fsarchiver "${fsa_opts[@]}" savefs "$backup_file" "$device" > >(tee -a "$BACKUP_LOG") 2>&1 &

    # PID des fsarchiver-Prozesses für Signal-Handler speichern
    CURRENT_FSARCHIVER_PID=$!
    
    # Warten auf fsarchiver-Prozess
    wait $CURRENT_FSARCHIVER_PID
    local fsarchiver_exit_code=$?
    
    # fsarchiver-PID zurücksetzen (fertig)
    CURRENT_FSARCHIVER_PID=""

    # Kurz warten, damit tee die letzten Zeilen ins Log geschrieben hat
    # (wichtig für die anschliessende Fehlerauswertung des Logs)
    sleep 1
    
    # Prüfen ob das Script unterbrochen wurde
    if [[ "$SCRIPT_INTERRUPTED" == true ]]; then
        echo -e "${YELLOW}Backup wurde unterbrochen während der Verarbeitung von $device${NC}"
        return 1
    fi
    
    # Prüfen auf fsarchiver Exit-Code
    if [[ $fsarchiver_exit_code -ne 0 ]]; then
        echo -e "${RED}fsarchiver beendet mit Exit-Code: $fsarchiver_exit_code${NC}"
        ERROR=1
        ERROR_MSG+="fsarchiver Exit-Code $fsarchiver_exit_code für Gerät $device\n"
    fi
    
    check_backup_errors "$device" "$backup_file"
    
    # Nach dem Backup: Prüfe auf neue fsarchiver Mount-Points und räume sie auf
    echo -e "${BLUE}Prüfe auf fsarchiver Mount-Points nach Backup...${NC}"
    local post_backup_mounts
    post_backup_mounts=$(find_fsarchiver_mounts)
    
    if [[ -n "$post_backup_mounts" ]]; then
        echo -e "${YELLOW}Neue fsarchiver Mount-Points nach Backup erkannt - räume auf...${NC}"
        if ! cleanup_fsarchiver_mounts true; then
            echo -e "${YELLOW}Warnung: Einige Mount-Points konnten nicht automatisch entfernt werden${NC}"
            ERROR_MSG+="Warnung: fsarchiver Mount-Points nach Backup von $device konnten nicht vollständig entfernt werden\n"
        fi
    else
        echo -e "${GREEN}✓ Keine fsarchiver Mount-Points nach Backup vorhanden${NC}"
    fi
    
    # Backup-Datei zurücksetzen (fertig)
    CURRENT_BACKUP_FILE=""
    
    return $fsarchiver_exit_code
}

# Funktion zur Überprüfung von Backup-Fehlern
check_backup_errors() {
    local BKP_SOURCE="$1"
    local BKP_FILE="$2"

    # Sicherstellen dass die BACKUP_LOG Variable verfügbar ist
    if [ -z "$BACKUP_LOG" ]; then
        ERROR_MSG+="[ $BACKUP_LOG ] ist leer nach Backup von [ $BKP_SOURCE ]. Etwas stimmt nicht. Bitte prüfen Sie die Logs und den gesamten Backup-Prozess."
        return 1
    fi

    local LOG_OUTPUT
    LOG_OUTPUT=$(tail -n 5 "$BACKUP_LOG" | grep -E -i "(files with errors)|\b(cannot|warning|error|errno|Errors detected)\b")

    # Prüfe auf Fehler in der Log-Ausgabe
    local has_errors=false
    if  [[ ${LOG_OUTPUT,,} =~ (^|[[:space:]])("cannot"|"warning"|"error"|"errno"|"errors detected")([[:space:]]|$) ]]; then
        has_errors=true
        ERROR=1
        ERROR_MSG+="Fehler beim Backup von [ $BKP_SOURCE ] erkannt:\n$LOG_OUTPUT\n"
    elif [[ $LOG_OUTPUT =~ regfiles=([0-9]+),\ directories=([0-9]+),\ symlinks=([0-9]+),\ hardlinks=([0-9]+),\ specials=([0-9]+) ]]; then
        for val in "${BASH_REMATCH[@]:1}"; do
            if [ "$val" -ne 0 ]; then
                has_errors=true
                ERROR=1
                ERROR_MSG+="Fehler beim Backup von [ $BKP_SOURCE ] erkannt:\n$LOG_OUTPUT\n"
                break
            fi
        done
    fi
    
    # Prüfe ob die Backup-Datei tatsächlich erstellt wurde
    if [[ ! -f "$BKP_FILE" ]]; then
        has_errors=true
        ERROR=1
        ERROR_MSG+="Backup-Datei wurde nicht erstellt: $BKP_FILE\n"
        echo -e "${RED}✗ Backup-Datei nicht gefunden: $BKP_FILE${NC}"
    else
        # Prüfe die Grösse der Backup-Datei (mindestens 1 MB)
        local file_size
        file_size=$(stat -c%s "$BKP_FILE" 2>/dev/null)
        if [[ $? -eq 0 ]]; then
            if [[ $file_size -lt 1048576 ]]; then  # 1 MB = 1048576 Bytes
                has_errors=true
                ERROR=1
                ERROR_MSG+="Backup-Datei ist zu klein ($(( file_size / 1024 )) KB): $BKP_FILE\n"
                echo -e "${RED}✗ Backup-Datei zu klein: $BKP_FILE ($(( file_size / 1024 )) KB)${NC}"
            else
                echo -e "${GREEN}✓ Backup-Datei erstellt: $(basename "$BKP_FILE") ($(( file_size / 1024 / 1024 )) MB)${NC}"
            fi
        else
            has_errors=true
            ERROR=1
            ERROR_MSG+="Konnte Grösse der Backup-Datei nicht ermitteln: $BKP_FILE\n"
            echo -e "${RED}✗ Konnte Backup-Datei-Grösse nicht ermitteln: $BKP_FILE${NC}"
        fi
    fi
    
    # Gesamtergebnis ausgeben
    if [[ "$has_errors" == true ]]; then
        echo -e "${RED}✗ Backup von $BKP_SOURCE fehlgeschlagen${NC}"
    else
        echo -e "${GREEN}✓ Backup von $BKP_SOURCE erfolgreich${NC}"
    fi
}

#####################################################################
# HAUPTPROGRAMM - BACKUP DURCHFÜHRUNG
#####################################################################

# Ausschluss-Anweisungen für fsarchiver als Array generieren
EXCLUDE_STATEMENTS=()
for path in "${EXCLUDE_PATHS[@]}"; do
  EXCLUDE_STATEMENTS+=("--exclude=$path")
done

# Backup-Startzeit erfassen
TIME_START=$(date +"%s")
BACKUP_START_DATE=$(date +%d.%B.%Y,%T)

echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN}BACKUP-PROZESS GESTARTET${NC}"
echo -e "${GREEN}Start: $BACKUP_START_DATE${NC}"
echo -e "${GREEN}========================================${NC}"

# Log-Datei initialisieren
if [[ -e "$BACKUP_LOG" ]]; then
    rm -f "$BACKUP_LOG"
fi
touch "$BACKUP_LOG"

echo "Backup gestartet: $BACKUP_START_DATE" >> "$BACKUP_LOG"

# Backup-Jobs durch Iteration über das assoziative Array ausführen
mapfile -t SORTED_BACKUP_KEYS < <(printf '%s\n' "${!BACKUP_PARAMETERS[@]}" | sort)
for KEY in "${SORTED_BACKUP_KEYS[@]}"; do
    # Prüfen ob Script unterbrochen wurde
    if [[ "$SCRIPT_INTERRUPTED" == true ]]; then
        echo -e "${YELLOW}Script-Unterbrechung erkannt. Stoppe weitere Backups.${NC}"
        break
    fi
    
    IFS=':' read -r BKP_IMAGE_FILE SOURCE_DEVICE BKP_BASE_NAME <<< "${BACKUP_PARAMETERS[$KEY]}"
    echo -e "${BLUE}Starte Backup: $KEY${NC}"
    
    if do_backup "$BKP_IMAGE_FILE" "$SOURCE_DEVICE"; then
        # Nach erfolgreichem Backup: Alte Versionen bereinigen (nur wenn nicht unterbrochen)
        if [[ "$SCRIPT_INTERRUPTED" == false && $ERROR -eq 0 ]]; then
            cleanup_old_backups "$BACKUP_DRIVE_PATH" "$BKP_BASE_NAME" "$VERSIONS_TO_KEEP"
        fi
    else
        echo -e "${RED}Backup von $KEY fehlgeschlagen oder wurde unterbrochen${NC}"
        if [[ "$SCRIPT_INTERRUPTED" == true ]]; then
            break
        fi
    fi
done

#####################################################################
# ABSCHLUSS UND E-MAIL-BENACHRICHTIGUNG
#####################################################################

# Laufzeit berechnen
TIME_DIFF=$(($(date +"%s")-${TIME_START}))
RUNTIME_MINUTES=$((${TIME_DIFF} / 60))
RUNTIME_SECONDS=$((${TIME_DIFF} % 60))

echo -e "${GREEN}========================================${NC}"

# Prüfen ob Script unterbrochen wurde
if [[ "$SCRIPT_INTERRUPTED" == true ]]; then
    echo -e "${RED}BACKUP WURDE UNTERBROCHEN${NC}"
    echo -e "${RED}Laufzeit: $RUNTIME_MINUTES Minuten und $RUNTIME_SECONDS Sekunden${NC}"
    echo -e "${RED}========================================${NC}"
    
    # Abbruch-E-Mail
    mail_body="${MAIL_BODY_INTERRUPTED}"
    mail_body="${mail_body//\{BACKUP_DATE\}/$BACKUP_START_DATE}"
    mail_body="${mail_body//\{RUNTIME_MIN\}/$RUNTIME_MINUTES}"
    mail_body="${mail_body//\{RUNTIME_SEC\}/$RUNTIME_SECONDS}"
    
    send_mail "$MAIL_SUBJECT_INTERRUPTED" "$mail_body"
    
    exit 130  # Standard Exit-Code für SIGINT
elif [ "$ERROR" -eq 1 ]; then
    echo -e "${RED}BACKUP ABGESCHLOSSEN MIT FEHLERN${NC}"
    echo -e "${GREEN}Ende: $(date +%d.%B.%Y,%T)${NC}"
    echo -e "${GREEN}Laufzeit: $RUNTIME_MINUTES Minuten und $RUNTIME_SECONDS Sekunden${NC}"
    echo -e "${GREEN}========================================${NC}"
    
    # Fehler-E-Mail
    mail_body="${MAIL_BODY_ERROR}"
    mail_body="${mail_body//\{BACKUP_DATE\}/$BACKUP_START_DATE}"
    mail_body="${mail_body//\{RUNTIME_MIN\}/$RUNTIME_MINUTES}"
    mail_body="${mail_body//\{RUNTIME_SEC\}/$RUNTIME_SECONDS}"
    mail_body="${mail_body//\{ERROR_DETAILS\}/$ERROR_MSG}"
    
    send_mail "$MAIL_SUBJECT_ERROR" "$mail_body"
else
    echo -e "${GREEN}BACKUP ERFOLGREICH ABGESCHLOSSEN${NC}"
    echo -e "${GREEN}Ende: $(date +%d.%B.%Y,%T)${NC}"
    echo -e "${GREEN}Laufzeit: $RUNTIME_MINUTES Minuten und $RUNTIME_SECONDS Sekunden${NC}"
    echo -e "${GREEN}========================================${NC}"
    
    # Erfolgs-E-Mail
    mail_body="${MAIL_BODY_SUCCESS}"
    mail_body="${mail_body//\{BACKUP_DATE\}/$BACKUP_START_DATE}"
    mail_body="${mail_body//\{RUNTIME_MIN\}/$RUNTIME_MINUTES}"   
    mail_body="${mail_body//\{RUNTIME_SEC\}/$RUNTIME_SECONDS}"
    
    send_mail "$MAIL_SUBJECT_SUCCESS" "$mail_body"
fi

# Script mit entsprechendem Exit-Code beenden
if [[ "$SCRIPT_INTERRUPTED" == true ]]; then
    exit 130  # Standard Exit-Code für SIGINT
elif [ "$ERROR" -eq 1 ]; then
    exit 1
else
    exit 0
fi
