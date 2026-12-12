#!/bin/bash

#####################################################################
# AUTOMATED BACKUP SCRIPT WITH FSARCHIVER AND VERSIONING
#####################################################################
# This script creates automated backups of filesystems using
# fsarchiver and supports:
# - Setup wizard (detects drives and asks for all settings)
# - UUID-based detection of local backup drives
# - Network drives (SMB/CIFS, NFS) via network path detection
# - Smart selection of the best backup drive
# - Automatic versioning with a configurable number of versions to keep
# - Encrypted archives (optional)
# - Email notifications via msmtp (optional, migrates an existing ssmtp setup)
# - Exclusion of specific paths from the backup
# - ZSTD compression with configurable level
# - Backup validation (file size and existence)
# - Protection against backing up to the same drive as the source
# - Handling of temporary fsarchiver mount points
# - Proper handling of interruptions (CTRL+C, SIGTERM, etc.)
#
# USAGE:
#   sudo ./fsarchiver-full-backup-en.sh              Run backup
#   sudo ./fsarchiver-full-backup-en.sh --setup      Start setup wizard
#   sudo ./fsarchiver-full-backup-en.sh --mail-setup Set up or migrate mail delivery (msmtp)
#   sudo ./fsarchiver-full-backup-en.sh --config F   Use a different configuration file
#   sudo ./fsarchiver-full-backup-en.sh --update-config Complete an older configuration file
#   ./fsarchiver-full-backup-en.sh --help            Show help
#
# CONFIGURATION:
# Every setting lives in the configuration file (default:
# /etc/fsarchiver-backup.conf): sources, targets, retention, compression,
# encryption, email texts and the exclusion list. The wizard (--setup)
# writes it complete and commented; --update-config adds options missing
# from an older file. The script itself carries only the built-in defaults
# for a new file and can be committed to a Git repository unchanged.
#####################################################################

#####################################################################
# BUILT-IN DEFAULTS (seed a new configuration file and fill options an older one lacks)
#####################################################################

# Path of the configuration file (can be changed with --config or the
# environment variable FSARCHIVER_BACKUP_CONFIG)
CONFIG_FILE="${FSARCHIVER_BACKUP_CONFIG:-/etc/fsarchiver-backup.conf}"

# Defaults for a new configuration file and for options an older file lacks.
# The documentation of every option is written into the configuration file.
declare -A BACKUP_PARAMETERS=()
BACKUP_DRIVE_UUIDS=()
VERSIONS_TO_KEEP=1
BACKUP_LOG="/var/log/fsarchiver-bkp.log"
PASSWORD_FILE=""
MAIL_ENABLED=false
MAIL_FROM=""
MAIL_TO=""
MAIL_SUBJECT_ERROR='[ERROR] Backup of {HOSTNAME} failed'
MAIL_SUBJECT_SUCCESS='[SUCCESS] Backup of {HOSTNAME} completed successfully'
MAIL_SUBJECT_INTERRUPTED='[ABORTED] Backup of {HOSTNAME} was interrupted'
MAIL_BODY_SUCCESS="Backup completed successfully on: {BACKUP_DATE}\nRuntime: {RUNTIME_MIN} minutes and {RUNTIME_SEC} seconds."
MAIL_BODY_ERROR="Backup failed!\n\nBackup start: {BACKUP_DATE}\nRuntime: {RUNTIME_MIN} minutes and {RUNTIME_SEC} seconds.\n\nERROR REPORT:\n{ERROR_DETAILS}"
MAIL_BODY_INTERRUPTED="Backup was interrupted!\n\nBackup start: {BACKUP_DATE}\nInterrupted after: {RUNTIME_MIN} minutes and {RUNTIME_SEC} seconds.\n\nThe backup was terminated by user action (CTRL+C) or a system signal.\nIncomplete backup files have been removed."
ZSTD_COMPRESSION_VALUE=3

# Default exclusion list, written verbatim (with its comments) into the configuration file
read -r -d '' DEFAULT_EXCLUDES <<'EXCLUDES_EOF' || true
# Paths to exclude from the backup
#
# IMPORTANT: HOW FSARCHIVER EXCLUSIONS WORK:
# ==========================================
#
# fsarchiver uses shell wildcards (glob patterns) for exclusions.
# The patterns are matched against the FULL PATH from the ROOT of the filesystem being backed up.
#
# CASE SENSITIVITY:
# =================
# The patterns are CASE-SENSITIVE!
# - "*/cache/*" does NOT match "*/Cache/*" or "*/CACHE/*"
# - For both variants: use "*/[Cc]ache/*" or separate patterns
# - Common variants: cache/Cache, temp/Temp, tmp/Tmp, log/Log
#
# EXAMPLES:
# ---------
# For a path like: /home/user/.var/app/com.adobe.Reader/cache/fontconfig/file.txt
#
# ✗ WRONG: "/cache/*"            - Does NOT match, because /cache is not at the root
# ✗ WRONG: "cache/*"             - Does NOT match, because it does not cover the full path
# ✓ RIGHT: "*/cache/*"           - Matches ANY cache directory at any level
# ✓ RIGHT: "/home/*/cache/*"     - Matches cache directories in every user directory
# ✓ RIGHT: "*/.var/*/cache/*"    - Matches special .var application caches
# ✓ RIGHT: "*[Cc]ache*"          - Matches both "cache" and "Cache"
#
# MORE PATTERN EXAMPLES:
# ----------------------
# "*.tmp"              - All .tmp files
# "/tmp/*"             - Everything in the /tmp directory
# "*/logs/*"           - All logs directories at any level
# "/var/log/*"         - Everything in /var/log
# "*/.cache/*"         - All .cache directories (common in user directories)
# "*/Trash/*"          - Trash directories
# "*~"                 - Backup files (ending with ~)
# "*/tmp/*"            - All tmp directories
# "*/.thumbnails/*"    - Thumbnail caches
#
# PERFORMANCE TIP:
# ----------------
# Specific patterns are more efficient than very generic patterns.
# Use "*/cache/*" instead of "*cache*" where possible.
# Put generic patterns before specific patterns.
#
# CONSOLIDATED LINUX EXCLUSION LIST:
# ==================================
EXCLUDE_PATHS=(
    # ===========================================
    # CACHE DIRECTORIES (ALL VARIANTS)
    # ===========================================

    # General cache directories (covers most browsers and apps)
    "*/cache/*"                     # All cache directories (lowercase)
    "*/Cache/*"                     # All Cache directories (capitalized)
    "*/.cache/*"                    # Hidden cache directories (Linux standard)
    "*/.Cache/*"                    # Hidden Cache directories (capitalized)
    "*/caches/*"                    # Plural form cache directories
    "*/Caches/*"                    # Plural form Cache directories (capitalized)
    "*/cache2/*"                    # Browser cache2 directories (Firefox, etc.)

    # Specific cache directories (more robust patterns)
    "/root/.cache/*"                # Root user cache (specific)
    "/home/*/.cache/*"              # All user cache directories (specific)
    "*/mesa_shader_cache/*"         # Mesa GPU shader cache

    # Special cache types
    "*/.thumbnails/*"               # Thumbnail caches
    "*/thumbnails/*"                # Thumbnail caches (without dot)
    "*/GrShaderCache/*"             # Graphics shader cache (browsers/games)
    "*/GPUCache/*"                  # GPU cache (browsers)
    "*/ShaderCache/*"               # Shader cache (games/graphics)
    "*/Code\ Cache/*"               # Code cache (Chrome/Chromium/Electron apps)

    # ===========================================
    # TEMPORARY DIRECTORIES AND FILES
    # ===========================================

    # Standard temporary directories
    "/tmp/*"                        # Temporary files
    "/var/tmp/*"                    # Variable temporary files
    "*/tmp/*"                       # All tmp directories
    "*/Tmp/*"                       # All Tmp directories (capitalized)
    "*/temp/*"                      # All temp directories
    "*/Temp/*"                      # All Temp directories (capitalized)
    "*/TEMP/*"                      # All TEMP directories (uppercase)
    "*/.temp/*"                     # Hidden temp directories
    "*/.Temp/*"                     # Hidden Temp directories (capitalized)

    # Browser-specific temporary directories
    "*/Greaselion/Temp/*"           # Brave browser Greaselion temp directories
    "*/BraveSoftware/*/Cache/*"     # Brave browser Cache
    "*/BraveSoftware/*/cache/*"     # Brave browser cache (lowercase)

    # Temporary files
    "*.tmp"                         # Temporary files
    "*.temp"                        # Temporary files
    "*.TMP"                         # Temporary files (uppercase)
    "*.TEMP"                        # Temporary files (uppercase)

    # ===========================================
    # LOG DIRECTORIES AND FILES
    # ===========================================

    # System logs
    "/var/log/*"                    # System log files (general)
    "/var/log/journal/*"            # systemd journal logs (can get very large)
    "*/logs/*"                      # All logs directories
    "*/Logs/*"                      # All Logs directories (capitalized)

    # Log files
    "*.log"                         # Log files
    "*.log.*"                       # Rotated log files
    "*.LOG"                         # Log files (uppercase)
    "*/.xsession-errors*"           # X session logs
    "*/.wayland-errors*"            # Wayland session logs

    # ===========================================
    # SYSTEM CACHE AND SPOOL
    # ===========================================

    # NOTE: All /var/cache/* patterns are covered by */cache/*
    "/var/spool/*"                  # Spool directories (print jobs, etc.)

    # ===========================================
    # MOUNT POINTS AND VIRTUAL FILESYSTEMS
    # ===========================================

    # External drives and mount points
    "/media/*"                      # External drives
    "/mnt/*"                        # Mount points
    "/run/media/*"                  # Modern mount points

    # Virtual filesystems (should not be in backups)
    "/proc/*"                       # Process information
    "/sys/*"                        # System information
    "/dev/*"                        # Device files
    "/run/*"                        # Runtime information
    "/var/run/*"                    # Runtime variable files (usually a symlink to /run)
    "/var/lock/*"                   # Lock files (usually a symlink to /run/lock)

    # ===========================================
    # DEVELOPMENT AND BUILD DIRECTORIES
    # ===========================================

    # Node.js and JavaScript
    "*/node_modules/*"              # Node.js packages
    "*/.npm/*"                      # NPM cache
    "*/.yarn/*"                     # Yarn cache

    # Rust
    "*/target/debug/*"              # Rust debug builds
    "*/target/release/*"            # Rust release builds
    "*/.cargo/registry/*"           # Rust Cargo registry cache

    # Go
    "*/.go/pkg/*"                   # Go package cache

    # Build directories (general)
    "*/target/*"                    # Rust/Java build directories (general)
    "*/build/*"                     # Build directories
    "*/Build/*"                     # Build directories (capitalized)
    "*/.gradle/*"                   # Gradle cache
    "*/.m2/repository/*"            # Maven repository

    # Python
    "*/__pycache__/*"               # Python cache
    "*/.pytest_cache/*"             # Pytest cache
    "*.pyc"                         # Python compiled files

    # ===========================================
    # CONTAINERS AND VIRTUALIZATION
    # ===========================================

    "/var/lib/docker/*"             # Docker data
    "/var/lib/containers/*"         # Podman/container data

    # ===========================================
    # FLATPAK AND SNAP CACHE DIRECTORIES
    # ===========================================

    # Flatpak repository and cache (safe to exclude - can be downloaded again)
    "/var/lib/flatpak/repo/*"       # OSTree repository objects (like Git objects)
    "/var/lib/flatpak/.refs/*"      # OSTree references
    "/var/lib/flatpak/system-cache/*" # System cache
    "/var/lib/flatpak/user-cache/*" # User cache

    # Flatpak app-specific caches (user directories)
    "/home/*/.var/app/*/cache/*"    # App-specific caches
    "/home/*/.var/app/*/Cache/*"    # App-specific caches (capitalized)
    "/home/*/.var/app/*/.cache/*"   # Hidden caches in apps
    "*/.var/app/*/cache/*"          # All Flatpak app caches
    "*/.var/app/*/Cache/*"          # All Flatpak app caches (capitalized)

    # Snap cache directories
    "/var/lib/snapd/cache/*"        # Snap cache
    "/home/*/snap/*/common/.cache/*" # Snap app caches

    # OPTIONAL - If you do not mind reinstalling Flatpak apps,
    # uncomment these lines:
    # "/var/lib/flatpak/runtime/*"  # Runtime environments (can be reinstalled)
    # "/var/lib/flatpak/app/*"      # Installed apps (can be reinstalled)

    # ===========================================
    # BACKUP AND OLD FILES
    # ===========================================

    # Backup files
    "*~"                            # Backup files (editor backups - always exclude)

    # Backup files (OPTIONAL - uncomment to exclude these backup files)
    # "*.bak"                       # Backup files
    # "*.BAK"                       # Backup files (uppercase)
    # "*.backup"                    # Backup files
    # "*.BACKUP"                    # Backup files (uppercase)
    # "*.old"                       # Old files
    # "*.OLD"                       # Old files (uppercase)

    # ===========================================
    # TRASH (OPTIONAL - commented out, since trash should be backed up by default)
    # ===========================================

    # NOTE: Trash directories are NOT excluded by default, because they may
    # contain important deleted files that need to be restored.
    # Only uncomment these lines if you are sure that the trash
    # should not be backed up:

    # "*/.Trash/*"                  # Trash
    # "*/Trash/*"                   # Trash (without dot)
    # "*/.local/share/Trash/*"      # Trash (modern Linux location)
    # "*/RecycleBin/*"              # Windows-style recycle bin (if present)

    # ===========================================
    # SWAP FILES
    # ===========================================

    "/swapfile"                     # Default swap file
    "/swap.img"                     # Alternative swap file
    "*.swap"                        # Swap files
    "*.SWAP"                        # Swap files (uppercase)

    # ===========================================
    # OTHER COMMON EXCLUSIONS
    # ===========================================

    # Other common exclusions
    # NOTE: Specific Flatpak/Snap cache patterns are redundant, since they are
    # already covered by */cache/* and */.cache/*

    # Lock and socket files
    "*/.X11-unix/*"                 # X11 sockets
    "*/lost+found/*"                # lost+found directories
    "*/.gvfs/*"                     # GVFS mount points

    # Multimedia caches
    "*/.dvdcss/*"                   # DVD CSS cache
    "*/.mplayer/*"                  # MPlayer cache
    "*/.adobe/Flash_Player/*"       # Flash Player cache

    # Encrypted directories when unmounted
    "*/.ecryptfs/*"                 # eCryptFS

    # ===========================================
    # LARGE IMAGE FILES (OPTIONAL - commented out, since they can be very large)
    # ===========================================

    # NOTE: These patterns are commented out because image files often
    # contain important data. Only uncomment them if you are sure
    # that these files should not be backed up:

    # "*.iso"                       # ISO image files
    # "*.img"                       # Disk image files
    # "*.vdi"                       # VirtualBox images (can be very large)
    # "*.vmdk"                      # VMware images (can be very large)

    # Games and Steam (specific caches/logs not covered by */cache/*)
    "*/.steam/steam/logs/*"         # Steam logs
    "*/.steam/steam/dumps/*"        # Steam crash dumps
    "*/.local/share/Steam/logs/*"   # Steam logs (alternative location)
)
EXCLUDES_EOF
eval "$DEFAULT_EXCLUDES"

#####################################################################
# SYSTEM FUNCTIONS AND HELPERS
#####################################################################

# Color codes for formatted output
RED='\033[1;31;43m'     # Bold red text on yellow background for maximum visibility of errors
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Date format for output, logs and emails
DATE_FORMAT='%Y-%m-%d %H:%M:%S'

# Global variables for error handling and signal handling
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

# Send an email (only if MAIL_ENABLED=true)
# Parameters: $1 = subject, $2 = body (\n is interpreted as a line break)
send_mail() {
    local subject="${1//\{HOSTNAME\}/$(hostname)}"
    local body="${2//\{HOSTNAME\}/$(hostname)}"

    if [[ "${MAIL_ENABLED:-false}" != true ]]; then
        return 0
    fi

    # ssmtp only as a transitional fallback until --mail-setup migrated it
    local sender=(msmtp -t)
    [[ "${MAIL_BACKEND:-msmtp}" == ssmtp ]] && sender=(ssmtp -t)

    if printf 'From: %s\nSubject: %s\nTo: %s\nContent-Type: text/plain; charset=UTF-8\n\n%b\n' "$MAIL_FROM" "$subject" "$MAIL_TO" "$body" | timeout 120 "${sender[@]}" 2>/dev/null; then
        echo -e "${GREEN}✓ Email sent to $MAIL_TO${NC}"
        return 0
    else
        echo -e "${RED}✗ Email could not be sent (check: sudo $SCRIPT_PATH --mail-setup)${NC}"
        return 1
    fi
}

show_usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Creates versioned fsarchiver backups of the configured filesystems.

Options:
  -s, --setup          Start the setup wizard (creates or changes the configuration)
  -m, --mail-setup     Set up mail delivery via msmtp (migrates an existing ssmtp setup)
  -u, --update-config  Write all options into the configuration file (keeps values, adds missing ones)
  -c, --config FILE    Use this configuration file (default: /etc/fsarchiver-backup.conf)
  -h, --help           Show this help

Without a configuration file, the wizard starts automatically when run interactively.
When run non-interactively (e.g. cron), the script exits with a hint.
EOF
}

# Process command line arguments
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
                echo -e "${RED}Error: --config requires a file path${NC}" >&2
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
            echo -e "${RED}Unknown option: $1${NC}" >&2
            show_usage >&2
            exit 1
            ;;
    esac
    shift
done

# Check whether the script is running as root
if [[ $EUID -ne 0 ]]; then
   echo -e "${RED}This script must be run as root. Exiting...${NC}"
   exit 1
fi

#####################################################################
# SIGNAL HANDLING AND CLEANUP FUNCTIONS
#####################################################################

# Cleanup on interruption
cleanup_on_interrupt() {
    echo -e "\n${YELLOW}Backup interruption detected...${NC}"
    SCRIPT_INTERRUPTED=true
    ERROR=1
    ERROR_MSG+="Backup was interrupted by user action or a system signal.\n"

    # Try to terminate the fsarchiver process if it is still running
    if [[ -n "$CURRENT_FSARCHIVER_PID" ]]; then
        echo -e "${YELLOW}Terminating fsarchiver process (PID: $CURRENT_FSARCHIVER_PID)...${NC}"
        kill -TERM "$CURRENT_FSARCHIVER_PID" 2>/dev/null
        sleep 2
        # If the process is still running, force kill
        if kill -0 "$CURRENT_FSARCHIVER_PID" 2>/dev/null; then
            echo -e "${YELLOW}Forcing termination of fsarchiver process...${NC}"
            kill -KILL "$CURRENT_FSARCHIVER_PID" 2>/dev/null
        fi
        CURRENT_FSARCHIVER_PID=""
    fi

    # Remove incomplete backup file
    if [[ -n "$CURRENT_BACKUP_FILE" && -f "$CURRENT_BACKUP_FILE" ]]; then
        echo -e "${YELLOW}Removing incomplete backup file: $(basename "$CURRENT_BACKUP_FILE")${NC}"
        rm -f "$CURRENT_BACKUP_FILE"
        if [[ $? -eq 0 ]]; then
            echo -e "${GREEN}✓ Incomplete backup file removed${NC}"
        else
            echo -e "${RED}✗ Error removing the incomplete backup file${NC}"
            ERROR_MSG+="Error removing the incomplete backup file: $CURRENT_BACKUP_FILE\n"
        fi
        CURRENT_BACKUP_FILE=""
    fi

    # Clean up fsarchiver mount points after interruption
    echo -e "${YELLOW}Cleaning up fsarchiver mount points after interruption...${NC}"
    cleanup_fsarchiver_mounts true

    # Log entry for the interruption
    if [[ -n "$BACKUP_LOG" ]]; then
        echo "Backup interrupted: $(date +"$DATE_FORMAT")" >> "$BACKUP_LOG"
    fi

    echo -e "${YELLOW}Cleanup finished. Exiting script.${NC}"
}

# Send the interruption email and exit
send_interrupted_mail_and_exit() {
    # Calculate runtime
    if [[ -n "$TIME_START" ]]; then
        TIME_DIFF=$(($(date +"%s")-${TIME_START}))
        RUNTIME_MINUTES=$((${TIME_DIFF} / 60))
        RUNTIME_SECONDS=$((${TIME_DIFF} % 60))
    else
        RUNTIME_MINUTES=0
        RUNTIME_SECONDS=0
    fi

    # Send interruption email
    local mail_body="${MAIL_BODY_INTERRUPTED}"
    mail_body="${mail_body//\{BACKUP_DATE\}/${BACKUP_START_DATE:-$(date +"$DATE_FORMAT")}}"
    mail_body="${mail_body//\{RUNTIME_MIN\}/$RUNTIME_MINUTES}"
    mail_body="${mail_body//\{RUNTIME_SEC\}/$RUNTIME_SECONDS}"

    send_mail "$MAIL_SUBJECT_INTERRUPTED" "$mail_body"

    echo -e "${RED}========================================${NC}"
    echo -e "${RED}BACKUP WAS INTERRUPTED${NC}"
    echo -e "${RED}Runtime: $RUNTIME_MINUTES minutes and $RUNTIME_SECONDS seconds${NC}"
    echo -e "${RED}========================================${NC}"

    exit 130  # Standard exit code for SIGINT
}

#####################################################################
# EMAIL DELIVERY (msmtp, with migration from the unmaintained ssmtp)
#####################################################################

MSMTP_CONFIG="/etc/msmtprc"
SSMTP_CONFIG="/etc/ssmtp/ssmtp.conf"
# NixOS: /etc/msmtprc is generated into the world-readable Nix store, so the
# password lives in this root-only file and is read via passwordeval.
NIXOS_MSMTP_PASSWORD_FILE="/etc/msmtp-password"

# Prints nixos | debian | fedora | arch | suse | unknown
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

# Return 0 when an ssmtp configuration with a mail server exists
ssmtp_is_configured() {
    [[ -r "$SSMTP_CONFIG" ]] && grep -qi '^[[:space:]]*mailhub[[:space:]]*=' "$SSMTP_CONFIG"
}

# Return 0 when msmtp is installed and has a system configuration
msmtp_is_configured() {
    command -v msmtp &>/dev/null && [[ -r "$MSMTP_CONFIG" ]] &&
        grep -qE '^[[:space:]]*host[[:space:]]+' "$MSMTP_CONFIG"
}

# Value of one ssmtp key (keys are case-insensitive in ssmtp). Last one wins.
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

# Fill MS_* from /etc/ssmtp/ssmtp.conf
load_ssmtp_settings() {
    local hub starttls tls ca
    hub=$(ssmtp_value mailhub)
    MS_HOST="${hub%%:*}"
    if [[ "$hub" == *:* ]]; then MS_PORT="${hub##*:}"; else MS_PORT=25; fi
    [[ "$MS_PORT" =~ ^[0-9]{1,5}$ ]] || MS_PORT=25
    MS_AUTH_USER=$(ssmtp_value AuthUser)
    MS_PASSWORD=$(ssmtp_value AuthPass)
    # NixOS' services.ssmtp keeps the password in a separate file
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

# Bare address from "Name <addr>" or "addr"
mail_address_of() {
    local s="$1"
    if [[ "$s" == *"<"*">"* ]]; then
        s="${s##*<}"; s="${s%%>*}"
    fi
    printf '%s' "$s"
}

# Quote a value for msmtprc. msmtp 1.8.24 only strips the outer quotes and
# has no escapes (measured: "a\\b" is read as a\\b).
msmtp_quote() {
    printf '"%s"' "$1"
}

# Mask a password for display
mask_secret() {
    local s="$1"
    (( ${#s} == 0 )) && { printf '%s' "(none)"; return; }
    printf '%s' "${s:0:1}$(printf '%*s' $(( ${#s} - 1 )) '' | tr ' ' '*')"
}

# Write an msmtp configuration from MS_* to stdout (password inline; NixOS uses print_nixos_msmtp_block)
generate_msmtprc() {
    echo "# msmtp configuration for $(basename "$SCRIPT_PATH")"
    echo "# Written by the mail setup on $(date +"$DATE_FORMAT")"
    echo "defaults"
    if [[ "$MS_TLS" == none ]]; then
        echo "tls            off"
    else
        echo "tls            on"
        # Without tls_trust_file msmtp uses the system trust store (path differs per distribution)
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

# Nix string literal: escapes \, " and ${
nix_string() {
    local s="${1//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//\$\{/\\\$\{}"
    printf '"%s"' "$s"
}

# NixOS: configuration.nix block equivalent to generate_msmtprc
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

# Install msmtp (asks first). NixOS: show the declaration and wait for the rebuild.
ensure_msmtp_installed() {
    local platform="$1"
    command -v msmtp &>/dev/null && { echo -e "${GREEN}✓ msmtp is installed${NC}"; return 0; }
    echo -e "${YELLOW}msmtp is not installed yet.${NC}"
    local cmd=""
    case "$platform" in
        debian) cmd="apt-get update && apt-get install -y msmtp ca-certificates" ;;
        fedora) cmd="dnf install -y msmtp ca-certificates" ;;
        arch)   cmd="pacman -S --noconfirm msmtp ca-certificates" ;;
        suse)   cmd="zypper --non-interactive install msmtp ca-certificates" ;;
        nixos)
            echo "NixOS installs packages declaratively. The complete block for"
            echo "/etc/nixos/configuration.nix is shown at the end of the mail setup;"
            echo "it also installs msmtp (programs.msmtp.enable)."
            return 2
            ;;
        *)
            echo -e "${RED}Unknown package manager. Please install msmtp manually and run the mail setup again.${NC}"
            return 1
            ;;
    esac
    if ! wizard_yes_no "Install now: $cmd ?" "y"; then
        echo -e "${YELLOW}msmtp was not installed.${NC}"
        return 1
    fi
    if bash -c "$cmd" && command -v msmtp &>/dev/null; then
        echo -e "${GREEN}✓ msmtp installed ($(msmtp --version | head -n1))${NC}"
        return 0
    fi
    echo -e "${RED}✗ Installation failed. Please install msmtp manually.${NC}"
    return 1
}

# Ask for the server settings, with MS_* as suggestions
mail_ask_server_settings() {
    local choice default_choice pw
    while true; do
        MS_HOST=$(wizard_ask "SMTP server (e.g. mail.example.com)" "$MS_HOST")
        [[ "$MS_HOST" =~ ^[A-Za-z0-9.-]+$ ]] && break
        echo -e "${YELLOW}  Please enter a host name without protocol or port.${NC}"
    done
    case "$MS_TLS" in tls) default_choice=2 ;; none) default_choice=3 ;; *) default_choice=1 ;; esac
    echo "  Encryption:"
    echo "    1) STARTTLS (usually port 587) - recommended"
    echo "    2) SSL/TLS  (usually port 465)"
    echo "    3) none     (port 25, only inside a trusted network)"
    choice=$(wizard_number "Choice" "$default_choice" 1 3)
    case "$choice" in
        1) MS_TLS="starttls"; [[ -z "$MS_PORT" || "$MS_PORT" == 465 ]] && MS_PORT=587 ;;
        2) MS_TLS="tls";      [[ -z "$MS_PORT" || "$MS_PORT" == 587 || "$MS_PORT" == 25 ]] && MS_PORT=465 ;;
        3) MS_TLS="none";     [[ -z "$MS_PORT" ]] && MS_PORT=25 ;;
    esac
    MS_PORT=$(wizard_number "Port" "$MS_PORT" 1 65535)
    MS_AUTH_USER=$(wizard_ask "SMTP user name (empty = no login)" "$MS_AUTH_USER")
    if [[ "$MS_TLS" == none && -n "$MS_AUTH_USER" ]]; then
        echo -e "${YELLOW}  Warning: without encryption msmtp refuses to send the password in clear text.${NC}"
        echo -e "${YELLOW}  Choose STARTTLS or SSL/TLS if the server requires a login.${NC}"
    fi
    if [[ -n "$MS_AUTH_USER" ]]; then
        while true; do
            IFS= read -e -r -i "$MS_PASSWORD" -p "$(wizard_prompt "SMTP password (shown while typing): ")" pw </dev/tty
            [[ -n "$pw" ]] && { MS_PASSWORD="$pw"; break; }
            echo -e "${YELLOW}  The password must not be empty.${NC}"
        done
    else
        MS_PASSWORD=""
    fi
    if [[ -z "$MS_FROM" ]]; then
        if [[ "$MS_AUTH_USER" == *@* ]]; then MS_FROM="$MS_AUTH_USER"; else MS_FROM="$MS_FALLBACK_FROM"; fi
    fi
    while true; do
        MS_FROM=$(wizard_ask "Envelope sender address (most providers require the login address)" "$MS_FROM")
        [[ "$MS_FROM" == ?*@?*.?* ]] && break
        echo -e "${YELLOW}  Please enter a valid email address.${NC}"
    done
}

# Show MS_* (password masked)
mail_show_settings() {
    local tls_label
    case "$MS_TLS" in starttls) tls_label="STARTTLS" ;; tls) tls_label="SSL/TLS" ;; *) tls_label="none" ;; esac
    echo "  Server:      $MS_HOST:$MS_PORT"
    echo "  Encryption:  $tls_label"
    echo "  User:        ${MS_AUTH_USER:-(no login)}"
    [[ -n "$MS_AUTH_USER" ]] && echo "  Password:    $(mask_secret "$MS_PASSWORD")"
    echo "  Sender:      $MS_FROM"
    [[ -n "$MS_DOMAIN" ]] && echo "  EHLO name:   $MS_DOMAIN"
    return 0
}

# Connection test against a configuration file. $1 = file
# Checks DNS, TCP, TLS and certificate (msmtp --serverinfo, no login).
mail_test_connection() {
    local cfg="$1" out
    echo -e "${BLUE}Testing connection to $MS_HOST:$MS_PORT...${NC}"
    if out=$(timeout 40 msmtp -C "$cfg" --serverinfo 2>&1); then
        echo -e "${GREEN}✓ Server reachable, encryption and certificate OK${NC}"
        return 0
    fi
    echo -e "${RED}✗ Connection test failed:${NC}"
    printf '%s\n' "$out" | sed 's/^/    /' | head -n 15
    if [[ "$out" == *"STARTTLS"* && "$MS_TLS" == starttls ]]; then
        echo -e "${YELLOW}  Hint: the server does not offer STARTTLS on this port - try SSL/TLS on port 465.${NC}"
    elif [[ "$out" == *"TLS"* && "$MS_TLS" == tls ]]; then
        echo -e "${YELLOW}  Hint: the port may expect STARTTLS - try STARTTLS on port 587.${NC}"
    fi
    return 1
}

# Send a test mail through a configuration file (verifies login and delivery).
# $1 = file, $2 = recipient, $3 = From header
mail_send_test() {
    local cfg="$1" to="$2" from="$3" out
    echo -e "${BLUE}Sending test email to $to...${NC}"
    if out=$(printf 'From: %s\nTo: %s\nSubject: %s\nContent-Type: text/plain; charset=UTF-8\n\n%s\n' \
            "$from" "$to" "[TEST] fsarchiver backup on $(hostname)" \
            "This is a test email from the fsarchiver backup mail setup. Delivery via msmtp works." |
            timeout 60 msmtp -C "$cfg" -t 2>&1); then
        echo -e "${GREEN}✓ Test email accepted by the server. Please check the inbox of $to.${NC}"
        return 0
    fi
    echo -e "${RED}✗ Test email failed:${NC}"
    printf '%s\n' "$out" | sed 's/^/    /' | head -n 15
    # Sender rejected (Microsoft 365: SendAsDenied / 5.7.60, Postfix: Sender address rejected): return 2
    if [[ "$out" == *SendAsDenied* || "$out" == *"5.7.60"* || "$out" == *"Sender address rejected"* ||
          "$out" == *"not allowed to send"* || "$out" == *"not owned by user"* ]]; then
        echo -e "${YELLOW}  Hint: the server refuses the sender address. Most providers only accept the login address as sender.${NC}"
        return 2
    fi
    [[ "$out" == *"authentication"* || "$out" == *"535"* ]] &&
        echo -e "${YELLOW}  Hint: user name or password were rejected.${NC}"
    return 1
}

# Write the final msmtp configuration (non-NixOS): root, 0600, old file as .bak
mail_write_msmtprc() {
    local tmp
    tmp=$(mktemp "/etc/.msmtprc.XXXXXX") || return 1
    chmod 600 "$tmp"
    generate_msmtprc > "$tmp" || { rm -f "$tmp"; return 1; }
    chown root:root "$tmp" 2>/dev/null
    if [[ -e "$MSMTP_CONFIG" ]]; then
        cp -p "$MSMTP_CONFIG" "$MSMTP_CONFIG.bak" &&
            echo "  Previous configuration saved as $MSMTP_CONFIG.bak"
    fi
    mv -f "$tmp" "$MSMTP_CONFIG"
}

# Sender built from the display name of $1 and the login address (only when the login is an address)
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

# Value of a key in the active msmtp configuration (quotes removed)
msmtp_value() {
    awk -v k="$1" '$1 == k { $1 = ""; sub(/^[ \t]+/, ""); gsub(/^"|"$/, ""); v = $0 } END { print v }' "$MSMTP_CONFIG"
}

# Replace MAIL_FROM in the configuration file (after the sender was changed in the mail setup)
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

# NixOS: password file plus the configuration.nix block, then wait for the rebuild
mail_finish_nixos() {
    local tmp=""
    if [[ -n "$MS_AUTH_USER" ]]; then
        # Staged until the rebuild is confirmed, so the running configuration keeps its password
        tmp=$(mktemp "/etc/.msmtp-password.XXXXXX") || return 1
        MAIL_TMPCFG="$tmp"
        printf '%s' "$MS_PASSWORD" > "$tmp" || { rm -f -- "$tmp"; return 1; }
        chown root:root "$tmp" 2>/dev/null
    fi
    echo ""
    echo -e "${GREEN}Add this block to /etc/nixos/configuration.nix:${NC}"
    echo ""
    print_nixos_msmtp_block
    echo ""
    if ssmtp_is_configured; then
        echo -e "${YELLOW}In the same change remove services.ssmtp - ssmtp and msmtp both provide sendmail and the rebuild fails otherwise.${NC}"
    fi
    echo "Then run:  sudo nixos-rebuild switch"
    while true; do
        wizard_yes_no "Rebuild done - check the configuration now?" "y" || return 1
        # Only the new configuration counts: server, port and user must match the entered values
        if msmtp_is_configured &&
            [[ "$(msmtp_value host)" == "$MS_HOST" && "$(msmtp_value port)" == "$MS_PORT" &&
               "$(msmtp_value user)" == "$MS_AUTH_USER" ]]; then
            if [[ -n "$tmp" ]]; then
                mv -f "$tmp" "$NIXOS_MSMTP_PASSWORD_FILE" || return 1
                MAIL_TMPCFG=""
                echo -e "${GREEN}✓ Password stored in $NIXOS_MSMTP_PASSWORD_FILE (root only, never in the Nix store)${NC}"
            fi
            return 0
        fi
        echo -e "${YELLOW}  msmtp or the new $MSMTP_CONFIG ($MS_HOST:$MS_PORT, user ${MS_AUTH_USER:-none}) is not there yet. Was the block added and the rebuild successful?${NC}"
    done
}

# Offer to replace or remove ssmtp after a successful migration (default: keep ssmtp)
mail_offer_ssmtp_removal() {
    local platform="$1" cmd="" removals
    command -v ssmtp &>/dev/null || return 0
    echo "  ssmtp is no longer needed by this script."
    case "$platform" in
        debian)
            # Debian/Ubuntu/Mint: never "apt-get remove ssmtp" - ssmtp is the mail-transport-agent that meta
            # packages (mint-meta-core ...) depend on, so apt pulls in postfix and removes them (measured on
            # Linux Mint). msmtp-mta provides sendmail as well and replaces ssmtp in one step.
            echo -e "${YELLOW}  Note: the root= forwarding of ssmtp is not taken over - mail to root from other programs would then be rejected.${NC}"
            wizard_yes_no "Replace ssmtp with msmtp-mta (sendmail stays available, nothing else is removed)?" "n" || return 0
            # Dry run first: abort when apt would remove anything besides ssmtp
            local dry
            if ! dry=$(LC_ALL=C apt-get -s install msmtp-mta 2>&1); then
                echo -e "${YELLOW}  The apt dry run failed - ssmtp stays installed.${NC}"
                return 0
            fi
            removals=$(awk '/^(Remv|Purg) / && $2 != "ssmtp" {print $2}' <<< "$dry")
            if [[ -n "$removals" ]]; then
                echo -e "${YELLOW}  apt would also remove other packages - ssmtp stays installed:${NC}"
                printf '    %s\n' $removals
                echo "  Leave ssmtp installed; it does no harm. Check manually with: apt-get -s install msmtp-mta"
                return 0
            fi
            DEBIAN_FRONTEND=noninteractive apt-get install -y msmtp-mta &&
                echo -e "${GREEN}✓ ssmtp replaced by msmtp-mta${NC}"
            return 0
            ;;
        # No -y: the package manager lists dependent packages and asks
        fedora) cmd="dnf remove ssmtp" ;;
        arch)   cmd="pacman -R ssmtp" ;;
        suse)   cmd="zypper remove ssmtp" ;;
        nixos)
            echo "  ssmtp can be removed from configuration.nix (services.ssmtp / environment.systemPackages)."
            return 0
            ;;
        *) return 0 ;;
    esac
    echo "  Note: other programs may still send mail via ssmtp's sendmail."
    if wizard_yes_no "Uninstall ssmtp now ($cmd)?" "n"; then
        bash -c "$cmd" && echo -e "${GREEN}✓ ssmtp removed${NC}"
    fi
    return 0
}

# Interactive mail delivery setup: migrates ssmtp or sets up msmtp from scratch.
# $1 = test recipient, $2 = From header. Return 0 when msmtp works.
run_mail_setup() {
    local test_to="$1" test_from="$2"
    local platform action migrating=false test_sent=false retest=false
    MAIL_SETUP_FROM=""
    platform=$(detect_platform)
    MS_HOST="" MS_PORT="" MS_TLS="starttls" MS_AUTH_USER="" MS_PASSWORD="" MS_FROM="" MS_DOMAIN=""
    MS_TRUST=""
    MS_FALLBACK_FROM=$(mail_address_of "$test_from")
    # The test configuration holds the password in clear text: remove it on any exit
    trap 'rm -f -- "${MAIL_TMPCFG:-}"' EXIT

    echo ""
    echo -e "${GREEN}--- Mail delivery (msmtp) ---${NC}"
    if msmtp_is_configured; then
        echo -e "${GREEN}✓ msmtp is already configured ($MSMTP_CONFIG).${NC}"
        if ! wizard_yes_no "Set up msmtp again?" "n"; then
            MS_HOST=$(msmtp_value host)
            MS_PORT=$(msmtp_value port)
            mail_final_check "$test_to" "$test_from" false "$platform"
            return $?
        fi
    elif ssmtp_is_configured; then
        echo -e "${YELLOW}An ssmtp configuration was found ($SSMTP_CONFIG).${NC}"
        echo "ssmtp is no longer maintained. This script now sends via msmtp."
        if wizard_yes_no "Take over the ssmtp settings into msmtp?" "y"; then
            load_ssmtp_settings
            migrating=true
            echo "Settings found in ssmtp:"
            mail_show_settings
        fi
    fi

    ensure_msmtp_installed "$platform"
    local install_rc=$?
    if (( install_rc == 1 )); then
        echo -e "${YELLOW}Install msmtp and run again: sudo $SCRIPT_PATH --mail-setup${NC}"
        return 1
    fi

    while true; do
        if [[ "$retest" == true ]]; then
            retest=false
        elif [[ "$migrating" == true && ( -z "$MS_AUTH_USER" || -n "$MS_PASSWORD" ) ]] &&
            wizard_yes_no "Use these settings unchanged?" "y"; then
            :
        else
            mail_ask_server_settings
        fi
        migrating=false
        echo ""
        echo "Settings:"
        mail_show_settings

        if ! command -v msmtp &>/dev/null; then
            # NixOS before the rebuild: msmtp cannot be tested yet
            echo -e "${YELLOW}msmtp is not available yet - the test runs after the rebuild.${NC}"
            break
        fi

        # A staged file left by an earlier attempt in this run
        rm -f -- "${MAIL_TMPCFG:-}"
        MAIL_TMPCFG=$(mktemp) || return 1
        chmod 600 "$MAIL_TMPCFG"
        generate_msmtprc > "$MAIL_TMPCFG"
        local ok=true
        mail_test_connection "$MAIL_TMPCFG" || ok=false
        if [[ "$ok" == true ]] && wizard_yes_no "Send a test email to $test_to?" "y"; then
            local rc=0
            mail_send_test "$MAIL_TMPCFG" "$test_to" "$test_from" || rc=$?
            if (( rc == 0 )); then
                test_sent=true
            else
                ok=false
                if (( rc == 2 )); then
                    local new_from
                    new_from=$(mail_login_sender "$test_from")
                    if [[ "$new_from" != "$test_from" ]] && wizard_yes_no "Use $new_from as sender from now on?" "y"; then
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

        echo "  1) Change the settings and test again"
        echo "  2) Save anyway"
        echo "  3) Cancel the mail setup"
        action=$(wizard_number "Choice" 1 1 3)
        case "$action" in
            1) continue ;;
            2) break ;;
            3) return 1 ;;
        esac
    done

    if [[ "$platform" == nixos ]]; then
        mail_finish_nixos || { echo -e "${YELLOW}Finish later again: sudo $SCRIPT_PATH --mail-setup${NC}"; return 1; }
    else
        mail_write_msmtprc || { echo -e "${RED}✗ Could not write $MSMTP_CONFIG${NC}"; return 1; }
        echo -e "${GREEN}✓ $MSMTP_CONFIG written (root only, 0600)${NC}"
    fi
    mail_final_check "$test_to" "$test_from" "$test_sent" "$platform"
}

# Final check of the active /etc/msmtprc, optional test mail, ssmtp removal offer.
# $1 = test recipient, $2 = From header, $3 = test mail already sent (true/false), $4 = platform
mail_final_check() {
    local test_to="$1" test_from="$2" test_sent="$3" platform="$4"
    # msmtp -C refuses a password-holding file with group bits (measured: 0640 fails)
    if [[ -f "$MSMTP_CONFIG" && ! -L "$MSMTP_CONFIG" ]] && grep -qE '^[[:space:]]*password[[:space:]]' "$MSMTP_CONFIG" &&
        (( 8#$(stat -c %a "$MSMTP_CONFIG") & 8#077 )); then
        wizard_yes_no "msmtp only reads a configuration with a password when it is 0600. Fix permissions now (chmod 600 $MSMTP_CONFIG)?" "y" && chmod 600 "$MSMTP_CONFIG"
    fi
    echo ""
    echo -e "${BLUE}Final check of the active configuration:${NC}"
    if check_mail_configuration && [[ "$MAIL_BACKEND" == msmtp ]] && mail_test_connection "$MSMTP_CONFIG"; then
        if [[ "$test_sent" != true ]] && wizard_yes_no "Send a test email to $test_to?" "y"; then
            local rc=0 new_from
            mail_send_test "$MSMTP_CONFIG" "$test_to" "$test_from" || rc=$?
            if (( rc == 2 )); then
                new_from=$(mail_login_sender "$test_from")
                if [[ "$new_from" != "$test_from" ]] && wizard_yes_no "Use $new_from as sender from now on?" "y"; then
                    MAIL_SETUP_FROM="$new_from"
                    test_from="$new_from"
                    mail_send_test "$MSMTP_CONFIG" "$test_to" "$test_from" && rc=0
                fi
            fi
            (( rc == 0 )) || { echo -e "${RED}✗ The active configuration does not work yet - run again: sudo $SCRIPT_PATH --mail-setup${NC}"; return 1; }
        fi
        echo -e "${GREEN}✓ Mail delivery via msmtp is ready${NC}"
    else
        echo -e "${RED}✗ The active configuration does not work yet - run again: sudo $SCRIPT_PATH --mail-setup${NC}"
        return 1
    fi
    ssmtp_is_configured && mail_offer_ssmtp_removal "$platform"
    return 0
}

# Check the mail delivery before a backup. Sets MAIL_BACKEND (msmtp | ssmtp).
# ssmtp is only a transitional fallback so existing cron jobs keep reporting.
check_mail_configuration() {
    local perms owner
    MAIL_BACKEND=""
    if msmtp_is_configured; then
        if [[ ! -L "$MSMTP_CONFIG" ]] && grep -qE '^[[:space:]]*password[[:space:]]' "$MSMTP_CONFIG"; then
            perms=$(stat -c %a "$MSMTP_CONFIG" 2>/dev/null)
            owner=$(stat -c %u "$MSMTP_CONFIG" 2>/dev/null)
            if [[ "$owner" != 0 ]] || (( 8#$perms & 8#007 )); then
                echo -e "${RED}ERROR: $MSMTP_CONFIG contains a password but is readable by everyone.${NC}"
                echo -e "${YELLOW}Fix: sudo chown root:root $MSMTP_CONFIG && sudo chmod 600 $MSMTP_CONFIG${NC}"
                return 1
            fi
            (( 8#$perms & 8#070 )) &&
                echo -e "${YELLOW}⚠ $MSMTP_CONFIG is readable by its group - recommended: sudo chmod 600 $MSMTP_CONFIG${NC}"
        fi
        MAIL_BACKEND="msmtp"
        echo -e "${GREEN}✓ msmtp is installed and configured${NC}"
        return 0
    fi
    if command -v ssmtp &>/dev/null && ssmtp_is_configured; then
        MAIL_BACKEND="ssmtp"
        echo -e "${YELLOW}⚠ Mail is still sent via ssmtp, which is no longer maintained.${NC}"
        echo -e "${YELLOW}  Migrate to msmtp with: sudo $SCRIPT_PATH --mail-setup${NC}"
        return 0
    fi
    if ! command -v msmtp &>/dev/null; then
        echo -e "${RED}ERROR: msmtp is not installed.${NC}"
    else
        echo -e "${RED}ERROR: no usable msmtp configuration ($MSMTP_CONFIG).${NC}"
    fi
    echo -e "${YELLOW}Set up mail delivery with: sudo $SCRIPT_PATH --mail-setup${NC}"
    return 1
}

#####################################################################
# SETUP WIZARD
#####################################################################

# Filesystems supported by fsarchiver (candidates for backup sources)
WIZARD_SOURCE_FSTYPES="ext2,ext3,ext4,btrfs,xfs,vfat,reiserfs,reiser4,jfs,ntfs,ntfs3"
WIZARD_NETWORK_FSTYPES="nfs,nfs4,cifs,smb3"

# --- Input helpers (always read directly from the terminal) ---

# Prompt for read -e: colour codes wrapped in \001/\002 so readline counts the width right
wizard_prompt() {
    printf '\001%b\002?\001%b\002 %s' "$BLUE" "$NC" "$1"
}

# Ask for free text. Output: answer or default value
wizard_ask() {
    local prompt="$1"
    local default="${2:-}"
    local answer
    if [[ -n "$default" ]]; then
        # read -e enables line editing (cursor keys, pasting) instead of raw escape sequences
        read -e -r -p "$(wizard_prompt "${prompt} [${default}]: ")" answer </dev/tty
    else
        read -e -r -p "$(wizard_prompt "${prompt}: ")" answer </dev/tty
    fi
    printf '%s' "${answer:-$default}"
}

# Ask yes/no. Return: 0 = yes, 1 = no. Default: "y" or "n"
wizard_yes_no() {
    local prompt="$1"
    local default="${2:-n}"
    local hint answer
    [[ "$default" == "y" ]] && hint="Y/n" || hint="y/N"
    while true; do
        read -e -r -p "$(wizard_prompt "${prompt} [${hint}]: ")" answer </dev/tty
        answer="${answer:-$default}"
        case "${answer,,}" in
            y|yes) return 0 ;;
            n|no) return 1 ;;
            *) echo -e "${YELLOW}  Please enter 'y' or 'n'.${NC}" >&2 ;;
        esac
    done
}

# Ask for an integer within a range
wizard_number() {
    local prompt="$1" default="$2" min="$3" max="$4"
    local answer
    while true; do
        answer=$(wizard_ask "$prompt ($min-$max)" "$default")
        if [[ "$answer" =~ ^[0-9]+$ ]] && (( answer >= min && answer <= max )); then
            printf '%s' "$answer"
            return 0
        fi
        echo -e "${YELLOW}  Please enter a number between $min and $max.${NC}" >&2
    done
}

# Validate a selection like "1 3" or "1,3". Output: unique numbers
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

# Wrap text in single quotes (for the configuration file)
wizard_quote() {
    local s="${1//\'/\'\\\'\'}"
    printf "'%s'" "$s"
}

# Suggest names for a backup source. Output: "Name base-file-name"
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

# --- Step 1: Backup sources ---
wizard_select_sources() {
    echo ""
    echo -e "${GREEN}=== Step 1/6: What should be backed up? ===${NC}"

    if (( ${#BACKUP_PARAMETERS[@]} > 0 )); then
        echo -e "${BLUE}Currently configured:${NC}"
        local k
        for k in $(printf '%s\n' "${!BACKUP_PARAMETERS[@]}" | sort); do
            echo "  - $k: ${BACKUP_PARAMETERS[$k]}"
        done
        if wizard_yes_no "Keep this selection?" "y"; then
            for k in "${!BACKUP_PARAMETERS[@]}"; do
                WZ_PARAMS["$k"]="${BACKUP_PARAMETERS[$k]}"
            done
            return 0
        fi
    fi

    # Collect mounted filesystems (only once per device, e.g. for btrfs subvolumes)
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
        echo -e "${RED}No supported mounted filesystems found.${NC}"
        return 1
    fi

    echo "Detected filesystems:"
    printf "  %-3s %-28s %-18s %-7s %-8s %s\n" "No" "MOUNT POINT" "DEVICE" "TYPE" "SIZE" "USED"
    local i size used defaults=()
    for i in "${!mps[@]}"; do
        read -r size used < <(df -h --output=size,used "${mps[$i]}" 2>/dev/null | tail -n1)
        printf "  %-3s %-28s %-18s %-7s %-8s %s\n" "$((i + 1))" "${mps[$i]}" "${devs[$i]}" "${fstypes[$i]}" "${size:--}" "${used:--}"
        [[ "${mps[$i]}" == "/" || "${mps[$i]}" == "/boot/efi" || "${mps[$i]}" == "/efi" || "${mps[$i]}" == "/boot" ]] && defaults+=("$((i + 1))")
    done
    echo -e "${YELLOW}Note: Do NOT select external backup drives here.${NC}"

    local selection
    while true; do
        selection=$(wizard_ask "Numbers of the filesystems to back up (e.g. 1 2)" "${defaults[*]}")
        selection=$(wizard_parse_selection "$selection" "${#mps[@]}") && break
        echo -e "${YELLOW}  Invalid selection. Please enter numbers from the list.${NC}"
    done

    local n mp name base suggested used_bases=" "
    for n in $selection; do
        mp="${mps[$((n - 1))]}"
        if [[ "$mp" == *:* ]]; then
            echo -e "${RED}  Mount points containing ':' are not supported: $mp${NC}"
            continue
        fi
        read -r name base <<< "$(wizard_suggest_names "$mp")"
        echo -e "${BLUE}Source: $mp${NC}"
        while true; do
            suggested=$(wizard_ask "  Name for this backup" "$name")
            if [[ "$suggested" =~ ^[A-Za-z0-9_.-]+$ ]] && [[ -z "${WZ_PARAMS[$suggested]:-}" ]]; then
                name="$suggested"; break
            fi
            echo -e "${YELLOW}  Only letters, digits, '.', '_' and '-' are allowed, and the name must be unique.${NC}"
        done
        while true; do
            suggested=$(wizard_ask "  Base file name" "$base")
            if [[ "$suggested" =~ ^[A-Za-z0-9_.-]+$ ]] && [[ "$used_bases" != *" $suggested "* ]]; then
                base="$suggested"; break
            fi
            echo -e "${YELLOW}  Only letters, digits, '.', '_' and '-' are allowed, and the file name must be unique.${NC}"
        done
        used_bases+="$base "
        WZ_PARAMS["$name"]="$base:$mp"
        WZ_SOURCE_DEVS+=("${devs[$((n - 1))]}")
    done

    (( ${#WZ_PARAMS[@]} > 0 ))
}

# --- Step 2: Backup targets ---
wizard_select_targets() {
    echo ""
    echo -e "${GREEN}=== Step 2/6: Where should the backups go? ===${NC}"
    echo "You can select several targets. The script then rotates automatically and"
    echo "always uses the available target with the oldest backup."

    if (( ${#BACKUP_DRIVE_UUIDS[@]} > 0 )); then
        echo -e "${BLUE}Currently configured:${NC}"
        printf '  - %s\n' "${BACKUP_DRIVE_UUIDS[@]}"
        if wizard_yes_no "Keep these targets?" "y"; then
            WZ_TARGETS=("${BACKUP_DRIVE_UUIDS[@]}")
            return 0
        fi
    fi

    local -a ids=() descs=()
    local source target fstype

    # Network drives
    while read -r source target fstype; do
        source=$(printf '%b' "$source")
        target=$(printf '%b' "$target")
        ids+=("$source")
        descs+=("Network ($fstype) mounted at $target")
    done < <(findmnt -rn -t "$WIZARD_NETWORK_FSTYPES" -o SOURCE,TARGET,FSTYPE 2>/dev/null)

    # Local partitions (excluding the selected sources)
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
            descs+=("Local $NAME, $SIZE, $FSTYPE${LABEL:+, label '$LABEL'}${disk_info[$PKNAME]:+, ${disk_info[$PKNAME]}}, ${MOUNTPOINT:-not mounted}")
        done
    done

    if (( ${#ids[@]} > 0 )); then
        echo "Possible targets found:"
        local i
        for i in "${!ids[@]}"; do
            printf "  %-3s %s\n" "$((i + 1))" "${ids[$i]}"
            printf "      %s\n" "${descs[$i]}"
        done
    else
        echo -e "${YELLOW}No possible targets found (connect a drive or mount a network drive).${NC}"
    fi
    echo -e "${YELLOW}Note: Network drives must already be mounted when the backup runs.${NC}"

    local input selection n
    while true; do
        input=$(wizard_ask "Numbers of the targets (e.g. 1 2), 'm' for manual entry")
        if [[ "${input,,}" == m* ]]; then
            input="${input#[mM]}"
            local manual
            while true; do
                manual=$(wizard_ask "  UUID, //server/share, server:/path or /mount/point (empty = done)")
                [[ -z "$manual" ]] && break
                if [[ "$manual" =~ ^[A-Za-z0-9-]+$ || "$manual" == //?*/?* || "$manual" == ?*:/* || "$manual" == /?* ]]; then
                    WZ_TARGETS+=("$manual")
                else
                    echo -e "${YELLOW}  Format not recognized.${NC}"
                fi
            done
        fi
        if [[ -n "${input// /}" ]]; then
            if selection=$(wizard_parse_selection "$input" "${#ids[@]}"); then
                for n in $selection; do WZ_TARGETS+=("${ids[$((n - 1))]}"); done
            else
                echo -e "${YELLOW}  Invalid selection.${NC}"
                continue
            fi
        fi
        (( ${#WZ_TARGETS[@]} > 0 )) && break
        echo -e "${YELLOW}  At least one target is required.${NC}"
    done
}

# --- Step 3: Versioning, compression and log ---
wizard_select_options() {
    echo ""
    echo -e "${GREEN}=== Step 3/6: Versions, compression and log ===${NC}"
    echo "Old versions are only deleted after a new backup has completed successfully."
    echo "The target therefore needs space for one additional version."
    WZ_VERSIONS=$(wizard_number "Number of versions to keep per backup" "${VERSIONS_TO_KEEP:-1}" 1 99)
    WZ_ZSTD=$(wizard_number "ZSTD compression level (3 = default, higher = smaller but slower)" "${ZSTD_COMPRESSION_VALUE:-3}" 1 22)
    WZ_LOG=$(wizard_ask "Log file" "${BACKUP_LOG:-/var/log/fsarchiver-bkp.log}")
}

# --- Step 4: Encryption ---
wizard_select_encryption() {
    echo ""
    echo -e "${GREEN}=== Step 4/6: Encryption ===${NC}"
    local default="n"
    [[ -n "${PASSWORD_FILE:-}" ]] && default="y"
    WZ_PASSWORD_FILE=""

    if ! wizard_yes_no "Encrypt backups?" "$default"; then
        return 0
    fi

    local pf pw1
    pf=$(wizard_ask "Path of the password file (readable by root only)" "${PASSWORD_FILE:-/root/.fsarchiver-backup.pass}")

    if [[ -f "$pf" ]]; then
        local len
        len=$(tr -d '\n' < "$pf" | wc -c)
        if (( len < 6 || len > 64 )); then
            echo -e "${RED}  The password in $pf must be 6 to 64 characters long (currently: $len).${NC}"
        else
            echo -e "${GREEN}  ✓ Using existing password file${NC}"
        fi
        chmod 600 "$pf" 2>/dev/null
    elif wizard_yes_no "The file does not exist. Set a password now?" "y"; then
        while true; do
            IFS= read -e -r -p "$(wizard_prompt "Password, 6-64 characters (shown while typing): ")" pw1 </dev/tty
            if (( ${#pw1} < 6 || ${#pw1} > 64 )); then
                echo -e "${YELLOW}  The password must be 6 to 64 characters long.${NC}"
            else
                break
            fi
        done
        mkdir -p -m 700 "$(dirname "$pf")"
        ( umask 077; printf '%s' "$pw1" > "$pf" )
        unset pw1
        echo -e "${GREEN}  ✓ Password file created: $pf${NC}"
        echo -e "${YELLOW}  IMPORTANT: Also keep the password in a safe place (e.g. a password manager).${NC}"
        echo -e "${YELLOW}  Without the password, restoring is impossible!${NC}"
    else
        echo -e "${YELLOW}  The file must be created before the first backup.${NC}"
    fi
    WZ_PASSWORD_FILE="$pf"
}

# --- Step 5: Email ---
wizard_select_mail() {
    echo ""
    echo -e "${GREEN}=== Step 5/6: Email notifications ===${NC}"
    local default="n"
    [[ "${MAIL_ENABLED:-false}" == true ]] && default="y"
    WZ_MAIL_ENABLED=false
    WZ_MAIL_FROM="${MAIL_FROM:-}"
    WZ_MAIL_TO="${MAIL_TO:-}"

    if ! wizard_yes_no "Enable email notifications?" "$default"; then
        return 0
    fi

    WZ_MAIL_ENABLED=true
    while true; do
        WZ_MAIL_TO=$(wizard_ask "Recipient address" "$WZ_MAIL_TO")
        [[ "$WZ_MAIL_TO" == ?*@?*.?* ]] && break
        echo -e "${YELLOW}  Please enter a valid email address.${NC}"
    done
    WZ_MAIL_FROM=$(wizard_ask "Sender (Name <address>)" "${WZ_MAIL_FROM:-fsarchiver-backup <root@$(hostname -f 2>/dev/null || hostname)>}")

    local mail_rc=0
    run_mail_setup "$WZ_MAIL_TO" "$WZ_MAIL_FROM" || mail_rc=$?
    [[ -n "$MAIL_SETUP_FROM" ]] && WZ_MAIL_FROM="$MAIL_SETUP_FROM"
    if (( mail_rc != 0 )); then
        if ! msmtp_is_configured && command -v ssmtp &>/dev/null && ssmtp_is_configured; then
            echo -e "${YELLOW}  Not migrated - mail keeps going out via ssmtp until: sudo $SCRIPT_PATH --mail-setup${NC}"
            return 0
        fi
        if msmtp_is_configured; then
            echo -e "${YELLOW}  The existing msmtp configuration stays in use. Check it with: sudo $SCRIPT_PATH --mail-setup${NC}"
            return 0
        fi
        echo -e "${YELLOW}  Mail delivery is not ready yet. As long as it is missing, the backup aborts with a hint.${NC}"
        echo -e "${YELLOW}  Finish it later with: sudo $SCRIPT_PATH --mail-setup${NC}"
        wizard_yes_no "Enable email notifications anyway?" "n" || WZ_MAIL_ENABLED=false
    fi
}

# Writes the complete, commented configuration from the current values (root, 0600)
write_config_file() {
    local file="$1"
    local dir tmp k t
    dir=$(dirname "$file")
    mkdir -p "$dir" || return 1
    tmp=$(mktemp "${dir}/.fsarchiver-backup.conf.XXXXXX") || return 1
    {
    local head
    head=$(cat <<'CONF_TXT'
# Configuration for the fsarchiver full backup script
# Change with: sudo SCRIPT --setup   (wizard)
#              sudo SCRIPT --update-config   (adds missing options, keeps values)
#
# This file is sourced as Bash code and must only be writable by root.
# Every setting of the backup lives here; the script holds no own values.
CONF_TXT
)
    printf '%s\n' "${head//SCRIPT/$SCRIPT_PATH}"
        echo "# Written on $(date "+%Y-%m-%d %H:%M:%S") on $(hostname)"
        echo ""
    cat <<'CONF_TXT'
# Filesystems to back up
# Format: [Name]='base-file-name:mount point or device path' inside the parentheses below
# The script automatically appends a timestamp (e.g. backup-efi-20250625-123456.fsa)
CONF_TXT
    echo "declare -gA BACKUP_PARAMETERS=("
    while IFS= read -r k; do
        [[ -n "$k" ]] && echo "    [$(wizard_quote "$k")]=$(wizard_quote "${BACKUP_PARAMETERS[$k]}")"
    done < <(printf '%s\n' "${!BACKUP_PARAMETERS[@]}" | sort)
    echo ")"
    echo ""
    cat <<'CONF_TXT'
# Backup targets. Possible entries:
# - UUID of a local drive               e.g. "12345678-1234-1234-1234-123456789abc"
# - SMB/CIFS share (mounted)            e.g. "//server/share"
# - NFS export (mounted)                e.g. "server:/path"
# - Mount point                         e.g. "/media/backup"
# If several targets are available, the target whose newest backup is the
# oldest is used (automatic rotation between drives).
CONF_TXT
    echo "BACKUP_DRIVE_UUIDS=("
    for t in "${BACKUP_DRIVE_UUIDS[@]}"; do
        echo "    $(wizard_quote "$t")"
    done
    echo ")"
    echo ""
    cat <<'CONF_TXT'
# Number of backup versions to keep per backup type
CONF_TXT
    echo "VERSIONS_TO_KEEP=$(wizard_quote "$VERSIONS_TO_KEEP")"
    echo ""
    cat <<'CONF_TXT'
# Backup log file location
CONF_TXT
    echo "BACKUP_LOG=$(wizard_quote "$BACKUP_LOG")"
    echo ""
    cat <<'CONF_TXT'
# Password file for encrypted archives (empty = no encryption)
CONF_TXT
    echo "PASSWORD_FILE=$(wizard_quote "$PASSWORD_FILE")"
    echo ""
    cat <<'CONF_TXT'
# Email notifications (sent via msmtp, see /etc/msmtprc; set up with --mail-setup)
# Placeholder {HOSTNAME} = name of this computer
CONF_TXT
    [[ "$MAIL_ENABLED" == true ]] && echo "MAIL_ENABLED=true" || echo "MAIL_ENABLED=false"
    echo "MAIL_FROM=$(wizard_quote "$MAIL_FROM")"
    echo "MAIL_TO=$(wizard_quote "$MAIL_TO")"
    echo "MAIL_SUBJECT_ERROR=$(wizard_quote "$MAIL_SUBJECT_ERROR")"
    echo "MAIL_SUBJECT_SUCCESS=$(wizard_quote "$MAIL_SUBJECT_SUCCESS")"
    echo "MAIL_SUBJECT_INTERRUPTED=$(wizard_quote "$MAIL_SUBJECT_INTERRUPTED")"
    echo ""
    cat <<'CONF_TXT'
# Email content
# Available placeholders: {HOSTNAME}, {BACKUP_DATE}, {RUNTIME_MIN}, {RUNTIME_SEC}, {ERROR_DETAILS}
CONF_TXT
    echo "MAIL_BODY_SUCCESS=$(wizard_quote "$MAIL_BODY_SUCCESS")"
    echo "MAIL_BODY_ERROR=$(wizard_quote "$MAIL_BODY_ERROR")"
    echo "MAIL_BODY_INTERRUPTED=$(wizard_quote "$MAIL_BODY_INTERRUPTED")"
    echo ""
    cat <<'CONF_TXT'
# ZSTD compression level (1-22)
# 1 = fastest/weakest compression, 22 = slowest/best compression.
# The zstd default is 3. Levels above 20 require a lot of memory.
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
        echo "# Own patterns: add them below this list as EXCLUDE_PATHS+=( ... )"
        return 0
    fi
    echo ""
    if [[ "$prefix" == true ]]; then
        echo "# Own additions to the default list"
        echo "EXCLUDE_PATHS+=("
        for (( i = ${#defaults[@]}; i < ${#EXCLUDE_PATHS[@]}; i++ )); do
            echo "    $(wizard_quote "${EXCLUDE_PATHS[$i]}")"
        done
    else
        echo "# Own list: replaces the default list above"
        echo "EXCLUDE_PATHS=("
        for i in "${!EXCLUDE_PATHS[@]}"; do
            echo "    $(wizard_quote "${EXCLUDE_PATHS[$i]}")"
        done
    fi
    echo ")"
}

# Options the configuration file does not set (they fall back to the built-in defaults)
config_missing_keys() {
    local key missing=()
    for key in BACKUP_PARAMETERS BACKUP_DRIVE_UUIDS VERSIONS_TO_KEEP BACKUP_LOG PASSWORD_FILE MAIL_ENABLED MAIL_FROM MAIL_TO MAIL_SUBJECT_ERROR MAIL_SUBJECT_SUCCESS MAIL_SUBJECT_INTERRUPTED MAIL_BODY_SUCCESS MAIL_BODY_ERROR MAIL_BODY_INTERRUPTED ZSTD_COMPRESSION_VALUE EXCLUDE_PATHS; do
        grep -qE "^[[:space:]]*((export|declare|typeset|local)([[:space:]]+-[A-Za-z]+)*[[:space:]]+)?${key}(=|\[)" "$CONFIG_FILE" || missing+=("$key")
    done
    printf '%s' "${missing[*]}"
}

# Timestamped copy of the current configuration file; prints its path
config_backup() {
    local bak
    bak="$1.bak-$(date +%Y%m%d-%H%M%S)"
    cp -p "$1" "$bak" || return 1
    printf '%s' "$bak"
}

# Rewrites the configuration with all options: keeps every value, adds missing ones (old file as .bak)
update_config_file() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}No configuration file found: $CONFIG_FILE - create one with: sudo $SCRIPT_PATH --setup${NC}" >&2
        return 1
    fi
    local bak
    bak=$(config_backup "$CONFIG_FILE") || return 1
    if ! write_config_file "$CONFIG_FILE"; then
        echo -e "${RED}✗ Could not write $CONFIG_FILE${NC}" >&2
        return 1
    fi
    echo "  Previous configuration saved as $bak"
    echo -e "${YELLOW}  Note: own Bash code in the file (beyond the options) is not carried over - it stays in the .bak file.${NC}"
    echo -e "${GREEN}✓ Configuration completed: $CONFIG_FILE${NC}"
}

# --- Step 6: Summary and save ---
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
        echo "  Previous configuration saved as $bak"
    fi
    write_config_file "$1"
}

run_setup_wizard() {
    if [[ ! -t 0 ]] && ! { : </dev/tty; } 2>/dev/null; then
        echo -e "${RED}The wizard requires a terminal. Please run interactively: sudo $SCRIPT_PATH --setup${NC}" >&2
        return 1
    fi

    declare -gA WZ_PARAMS=()
    WZ_TARGETS=()
    WZ_SOURCE_DEVS=()

    echo -e "${GREEN}========================================${NC}"
    echo -e "${GREEN}SETUP WIZARD${NC}"
    echo -e "${GREEN}========================================${NC}"
    echo "Configuration file: $CONFIG_FILE"
    [[ "$CONFIG_LOADED" == true ]] && echo "The existing values are shown as suggestions."
    echo "Press Enter to accept suggestions in [brackets]. Cancel with CTRL+C."

    wizard_select_sources || { echo -e "${RED}No backup source selected. Aborting.${NC}"; return 1; }
    # Determine devices of existing sources (so they are not offered as targets)
    if (( ${#WZ_SOURCE_DEVS[@]} == 0 )); then
        local k s
        for k in "${!WZ_PARAMS[@]}"; do
            s="${WZ_PARAMS[$k]#*:}"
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
    echo -e "${GREEN}=== Step 6/6: Summary ===${NC}"
    local k t
    echo "Backup sources:"
    for k in $(printf '%s\n' "${!WZ_PARAMS[@]}" | sort); do
        echo "  - $k: ${WZ_PARAMS[$k]}"
    done
    echo "Backup targets:"
    for t in "${WZ_TARGETS[@]}"; do echo "  - $t"; done
    echo "Versions:      $WZ_VERSIONS"
    echo "Compression:   zstd level $WZ_ZSTD"
    echo "Log file:      $WZ_LOG"
    echo "Encryption:    ${WZ_PASSWORD_FILE:-no}"
    if [[ "$WZ_MAIL_ENABLED" == true ]]; then
        echo "Email:         $WZ_MAIL_FROM -> $WZ_MAIL_TO"
    else
        echo "Email:         disabled"
    fi
    echo ""

    if ! wizard_yes_no "Save configuration to $CONFIG_FILE?" "y"; then
        echo -e "${YELLOW}Not saved.${NC}"
        return 1
    fi

    if ! wizard_write_config "$CONFIG_FILE"; then
        echo -e "${RED}Error writing $CONFIG_FILE${NC}"
        return 1
    fi
    echo -e "${GREEN}✓ Configuration saved: $CONFIG_FILE${NC}"
    echo ""
    echo -e "${BLUE}Tip for automatic backups (example: daily at 02:30):${NC}"
    local cron_cmd="$SCRIPT_PATH"
    [[ "$CONFIG_FILE" != "/etc/fsarchiver-backup.conf" ]] && cron_cmd+=" --config $CONFIG_FILE"
    echo "  echo '30 2 * * * root $cron_cmd >/dev/null 2>&1' | sudo tee /etc/cron.d/fsarchiver-backup"
    echo ""
    return 0
}

# Check the configuration file before sourcing it (runs as root!)
check_config_file_permissions() {
    local file="$1"
    local owner perms
    owner=$(stat -c %u "$file" 2>/dev/null)
    perms=$(stat -c %a "$file" 2>/dev/null)
    if [[ "$owner" != "0" ]]; then
        echo -e "${RED}ERROR: $file is not owned by root. For security reasons it will not be loaded.${NC}" >&2
        echo -e "${YELLOW}Fix: sudo chown root:root $file${NC}" >&2
        return 1
    fi
    if (( 8#$perms & 8#022 )); then
        echo -e "${RED}ERROR: $file is writable by group or others. For security reasons it will not be loaded.${NC}" >&2
        echo -e "${YELLOW}Fix: sudo chmod 600 $file${NC}" >&2
        return 1
    fi
    return 0
}

# Check the loaded configuration for completeness
validate_config() {
    local errors=()
    local k

    if (( ${#BACKUP_PARAMETERS[@]} == 0 )); then
        errors+=("No backup sources configured (BACKUP_PARAMETERS)")
    fi
    for k in "${!BACKUP_PARAMETERS[@]}"; do
        if ! [[ "${BACKUP_PARAMETERS[$k]}" =~ ^[A-Za-z0-9._-]+:/ ]]; then
            errors+=("Invalid entry BACKUP_PARAMETERS[$k]='${BACKUP_PARAMETERS[$k]}' (expected: base-name:/path)")
        fi
    done
    if (( ${#BACKUP_DRIVE_UUIDS[@]} == 0 )); then
        errors+=("No backup targets configured (BACKUP_DRIVE_UUIDS)")
    fi
    if ! [[ "$VERSIONS_TO_KEEP" =~ ^[1-9][0-9]*$ ]]; then
        errors+=("VERSIONS_TO_KEEP must be a number of at least 1 (currently: '$VERSIONS_TO_KEEP')")
    fi
    if ! [[ "$ZSTD_COMPRESSION_VALUE" =~ ^[0-9]+$ ]] || (( ZSTD_COMPRESSION_VALUE < 1 || ZSTD_COMPRESSION_VALUE > 22 )); then
        errors+=("ZSTD_COMPRESSION_VALUE must be between 1 and 22 (currently: '$ZSTD_COMPRESSION_VALUE')")
    fi
    if [[ -z "$BACKUP_LOG" ]]; then
        errors+=("BACKUP_LOG is empty")
    fi
    if [[ "$MAIL_ENABLED" == true && -z "$MAIL_TO" ]]; then
        errors+=("MAIL_ENABLED=true, but MAIL_TO is empty")
    fi

    if (( ${#errors[@]} > 0 )); then
        echo -e "${RED}The configuration is incomplete or invalid ($CONFIG_FILE):${NC}" >&2
        printf '  - %s\n' "${errors[@]}" >&2
        echo -e "${YELLOW}Fix with: sudo $SCRIPT_PATH --setup${NC}" >&2
        return 1
    fi
    return 0
}

#####################################################################
# LOAD CONFIGURATION OR START WIZARD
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
            echo -e "${YELLOW}The configuration lacks options that now belong in it:${NC}"
            printf '  - %s\n' $cfg_missing
            echo "They use the built-in defaults for now."
            if wizard_yes_no "Write all options into $CONFIG_FILE now (values are kept)?" "y"; then
                update_config_file || exit 1
            fi
        else
            echo -e "${YELLOW}⚠ Configuration incomplete (missing: $cfg_missing) - built-in defaults used. Complete it with: sudo $SCRIPT_PATH --update-config${NC}"
        fi
    fi
fi

if [[ "$RUN_MAIL_SETUP" == true ]]; then
    if [[ ! -t 0 ]] && ! { : </dev/tty; } 2>/dev/null; then
        echo -e "${RED}The mail setup requires a terminal.${NC}" >&2
        exit 1
    fi
    mail_to="${MAIL_TO:-}"
    while [[ "$mail_to" != ?*@?*.?* ]]; do
        mail_to=$(wizard_ask "Recipient address for the test email" "$mail_to")
    done
    [[ "$CONFIG_LOADED" == true && "${MAIL_ENABLED:-false}" != true ]] && echo -e "${YELLOW}ℹ Email notifications are disabled in the configuration - enable them with: sudo $SCRIPT_PATH --setup${NC}"
    mail_rc=0
    run_mail_setup "$mail_to" "${MAIL_FROM:-fsarchiver-backup <root@$(hostname -f 2>/dev/null || hostname)>}" || mail_rc=$?
    if (( mail_rc == 0 )) && [[ -n "$MAIL_SETUP_FROM" && "$CONFIG_LOADED" == true ]]; then
        if config_set_mail_from "$CONFIG_FILE" "$MAIL_SETUP_FROM"; then
            echo -e "${GREEN}✓ MAIL_FROM in $CONFIG_FILE set to: $MAIL_SETUP_FROM${NC}"
        else
            echo -e "${YELLOW}Could not update MAIL_FROM in $CONFIG_FILE - set it with: sudo $SCRIPT_PATH --setup${NC}"
        fi
    fi
    exit "$mail_rc"
fi

if [[ "$RUN_SETUP" == true ]]; then
    run_setup_wizard || exit 1
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
    wizard_yes_no "Start backup now?" "n" || exit 0
elif [[ "$CONFIG_LOADED" == false ]]; then
    echo -e "${YELLOW}No configuration found: $CONFIG_FILE${NC}"
    if [[ -t 0 && -t 1 ]]; then
        if wizard_yes_no "Start the setup wizard now?" "y"; then
            run_setup_wizard || exit 1
            # shellcheck source=/dev/null
            source "$CONFIG_FILE"
            wizard_yes_no "Start backup now?" "n" || exit 0
        else
            echo "Start the wizard later with: sudo $SCRIPT_PATH --setup"
            exit 1
        fi
    else
        echo -e "${RED}Non-interactive run (e.g. cron). Please run once first:${NC}"
        echo "  sudo $SCRIPT_PATH --setup"
        exit 1
    fi
fi

validate_config || exit 1

# Check the mail delivery (only if email notifications are enabled)
if [[ "$MAIL_ENABLED" == true ]]; then
    # Interactive run with a leftover ssmtp setup: offer the migration right away
    if ! msmtp_is_configured && ssmtp_is_configured && [[ -t 0 && -t 1 ]]; then
        echo -e "${YELLOW}Mail is still sent via ssmtp, which is no longer maintained.${NC}"
        if wizard_yes_no "Migrate to msmtp now?" "y"; then
            mail_rc=0
            run_mail_setup "$MAIL_TO" "$MAIL_FROM" || mail_rc=$?
            (( mail_rc == 0 )) || msmtp_is_configured ||
                echo -e "${YELLOW}Migration not finished - ssmtp stays in use for this run.${NC}"
            if (( mail_rc == 0 )) && [[ -n "$MAIL_SETUP_FROM" ]]; then
                MAIL_FROM="$MAIL_SETUP_FROM"
                config_set_mail_from "$CONFIG_FILE" "$MAIL_FROM"
            fi
        fi
    fi
    if ! check_mail_configuration; then
        echo -e "${RED}Critical error: Email is enabled, but mail delivery is not set up properly.${NC}"
        echo -e "${RED}Set it up with: sudo $SCRIPT_PATH --mail-setup (or disable email: --setup)${NC}"
        exit 1
    fi
else
    echo -e "${YELLOW}ℹ Email notifications disabled${NC}"
fi

# Set up the signal handler only now (the wizard and the mail setup should be
# cancellable with CTRL+C without sending an interruption email)
# Handles SIGINT (Ctrl+C), SIGTERM (termination) and SIGHUP (terminal closed)
trap 'cleanup_on_interrupt; send_interrupted_mail_and_exit' SIGINT SIGTERM SIGHUP

#####################################################################
# FSARCHIVER MOUNT POINT CLEANUP FUNCTIONS
#####################################################################

# Find all fsarchiver mount points
find_fsarchiver_mounts() {
    # Find all mount points below /tmp/fsa/ (-r for raw output without tree formatting)
    findmnt -n -r -o TARGET | grep "^/tmp/fsa/" 2>/dev/null | sort -r || true
}

# Cleanly unmount fsarchiver mount points
cleanup_fsarchiver_mounts() {
    local force_cleanup="${1:-false}"

    echo -e "${BLUE}Searching for fsarchiver mount points...${NC}"

    local temp_mounts
    temp_mounts=$(find_fsarchiver_mounts)

    if [[ -z "$temp_mounts" ]]; then
        echo -e "${GREEN}✓ No fsarchiver mount points found${NC}"
        return 0
    fi

    echo -e "${YELLOW}fsarchiver mount points found:${NC}"
    echo "$temp_mounts" | while read -r mount; do
        if [[ -n "$mount" ]]; then
            echo -e "${YELLOW}  - $mount${NC}"
        fi
    done

    if [[ "$force_cleanup" == "true" ]]; then
        echo -e "${BLUE}Automatically cleaning up mount points...${NC}"

        # Unmount in reverse order (deepest first)
        while IFS= read -r mount; do
            if [[ -n "$mount" ]]; then
                echo -e "${YELLOW}Unmounting: $mount${NC}"

                # Try a normal umount
                if umount "$mount" 2>/dev/null; then
                    echo -e "${GREEN}  ✓ Unmounted successfully${NC}"
                else
                    # On failure: try a lazy umount
                    echo -e "${YELLOW}  - Normal umount failed, trying lazy umount...${NC}"
                    if umount -l "$mount" 2>/dev/null; then
                        echo -e "${GREEN}  ✓ Lazy umount successful${NC}"
                    else
                        # On further failure: force umount
                        echo -e "${YELLOW}  - Lazy umount failed, trying force umount...${NC}"
                        if umount -f "$mount" 2>/dev/null; then
                            echo -e "${GREEN}  ✓ Force umount successful${NC}"
                        else
                            echo -e "${RED}  ✗ All umount attempts failed for: $mount${NC}"
                        fi
                    fi
                fi
            fi
        done <<< "$temp_mounts"

        # Check whether all mount points have been removed
        sleep 1
        local remaining_mounts
        remaining_mounts=$(find_fsarchiver_mounts)

        if [[ -z "$remaining_mounts" ]]; then
            echo -e "${GREEN}✓ All fsarchiver mount points removed successfully${NC}"

            # Also try to remove empty /tmp/fsa directories
            if [[ -d "/tmp/fsa" ]]; then
                echo -e "${BLUE}Cleaning up empty /tmp/fsa directories...${NC}"
                find /tmp/fsa -type d -empty -delete 2>/dev/null || true
                if [[ ! -d "/tmp/fsa" || -z "$(ls -A /tmp/fsa 2>/dev/null)" ]]; then
                    rmdir /tmp/fsa 2>/dev/null || true
                    echo -e "${GREEN}✓ /tmp/fsa directory cleaned up${NC}"
                fi
            fi

            return 0
        else
            echo -e "${RED}✗ Some mount points could not be removed:${NC}"
            echo "$remaining_mounts" | while read -r mount; do
                if [[ -n "$mount" ]]; then
                    echo -e "${RED}  - $mount${NC}"
                fi
            done
            return 1
        fi
    else
        echo -e "${YELLOW}Automatic cleanup not enabled.${NC}"
        echo -e "${YELLOW}To clean up manually, run:${NC}"
        echo -e "${YELLOW}sudo umount /tmp/fsa/*/media/* 2>/dev/null || true${NC}"
        echo -e "${YELLOW}sudo umount /tmp/fsa/* 2>/dev/null || true${NC}"
        return 1
    fi
}

# Check for temporary fsarchiver mount points and clean them up automatically
echo -e "${BLUE}Checking temporary fsarchiver mount points...${NC}"
if ! cleanup_fsarchiver_mounts true; then
    echo -e "${YELLOW}Warning: Some fsarchiver mount points could not be removed automatically.${NC}"
    echo -e "${YELLOW}This may cause problems. Please check manually with:${NC}"
    echo -e "${YELLOW}findmnt | grep /tmp/fsa${NC}"
    echo ""

    # Optional: ask the user whether to continue anyway
    # echo -e "${YELLOW}Do you want to continue anyway? (y/N): ${NC}"
    # read -r response
    # if [[ ! "$response" =~ ^[Yy]$ ]]; then
    #     echo -e "${RED}Backup aborted.${NC}"
    #     exit 1
    # fi
fi

# Create a timestamped backup file name
create_timestamped_filename() {
    local base_name="$1"
    local timestamp
    timestamp=$(date +"%Y%m%d-%H%M%S")
    echo "${base_name}-${timestamp}.fsa"
}

# Find all versions of a backup file
find_backup_versions() {
    local backup_drive="$1"
    local base_name="$2"

    # Search for files matching the pattern: base_name-YYYYMMDD-HHMMSS.fsa
    find "$backup_drive" -maxdepth 1 -name "${base_name}-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].fsa" -type f 2>/dev/null | sort -r
}

# Find the newest version of a backup file
find_latest_backup_version() {
    local backup_drive="$1"
    local base_name="$2"

    find_backup_versions "$backup_drive" "$base_name" | head -n1
}

# Remove old backup versions
cleanup_old_backups() {
    local backup_drive="$1"
    local base_name="$2"
    local keep_versions="$3"

    echo -e "${BLUE}Cleaning up old backup versions for $base_name (keeping $keep_versions versions)...${NC}"

    local versions
    versions=$(find_backup_versions "$backup_drive" "$base_name")

    if [[ -z "$versions" ]]; then
        echo -e "${YELLOW}No existing backup versions found for $base_name${NC}"
        return 0
    fi

    local version_count
    version_count=$(echo "$versions" | wc -l)

    if [[ $version_count -le $keep_versions ]]; then
        echo -e "${GREEN}✓ All $version_count versions are kept${NC}"
        return 0
    fi

    local versions_to_delete
    versions_to_delete=$(echo "$versions" | tail -n +$((keep_versions + 1)))

    echo -e "${YELLOW}Deleting $(echo "$versions_to_delete" | wc -l) old versions:${NC}"

    while IFS= read -r old_version; do
        if [[ -n "$old_version" ]]; then
            echo -e "${YELLOW}  - Deleting: $(basename "$old_version")${NC}"
            rm -f "$old_version"
            if [[ $? -eq 0 ]]; then
                echo -e "${GREEN}    ✓ Deleted successfully${NC}"
            else
                echo -e "${RED}    ✗ Error while deleting${NC}"
                ERROR=1
                ERROR_MSG+="Error deleting old backup version: $old_version\n"
            fi
        fi
    done <<< "$versions_to_delete"
}

show_available_drives() {
    echo -e "${YELLOW}Available drives for the backup configuration:${NC}"
    echo -e "${BLUE}Local drives (command: lsblk -o NAME,UUID,LABEL,SIZE,VENDOR,MODEL,MOUNTPOINT):${NC}"
    echo ""

    printf "%-36s | %-12s | %-10s | %-8s | %-25s | %s\n" "UUID" "LABEL" "NAME" "SIZE" "MODEL" "MOUNTPOINT"
    printf '=%.0s' {1..120}; echo

    # lsblk -P outputs KEY="value" pairs. This way empty fields and values
    # containing spaces (e.g. "SSD 980 PRO 1TB") are handled correctly.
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
        # Only show lines with a UUID (actual partitions/filesystems)
        [[ -z "$UUID" ]] && continue
        local model_info
        model_info="$(echo "$VENDOR $MODEL" | xargs 2>/dev/null)"
        printf "%-36s | %-12s | %-10s | %-8s | %-25s | %s\n" \
            "$UUID" "${LABEL:--}" "$NAME" "$SIZE" "${model_info:--}" "${MOUNTPOINT:--}"
    done < <(lsblk -P -o NAME,UUID,LABEL,SIZE,VENDOR,MODEL,MOUNTPOINT 2>/dev/null)

    echo ""
    echo -e "${BLUE}Network drives (command: findmnt -t nfs,nfs4,cifs,smb3 -o TARGET,SOURCE,FSTYPE):${NC}"
    local net_found=false source target fstype
    while read -r source target fstype; do
        net_found=true
        source=$(printf '%b' "$source")
        target=$(printf '%b' "$target")
        printf "  %-35s -> %-25s (%s)\n" "$source" "$target" "$fstype"
    done < <(findmnt -rn -t nfs,nfs4,cifs,smb3 -o SOURCE,TARGET,FSTYPE 2>/dev/null)

    if [[ "$net_found" == false ]]; then
        echo "  No network drives mounted"
    else
        echo ""
        echo -e "${YELLOW}To use one, run 'sudo $SCRIPT_PATH --setup' or add these line(s)${NC}"
        echo -e "${YELLOW}to BACKUP_DRIVE_UUIDS in $CONFIG_FILE:${NC}"
        while read -r source target fstype; do
            printf '    "%s"   # %s\n' "$(printf '%b' "$source")" "$(printf '%b' "$target")"
        done < <(findmnt -rn -t nfs,nfs4,cifs,smb3 -o SOURCE,TARGET,FSTYPE 2>/dev/null)
    fi
}

# Determine the device path for a mount point
get_device_path() {
    local mount_point="$1"

    # Check whether the findmnt command is available
    if ! command -v findmnt &> /dev/null; then
        echo "Error: findmnt command not found. This script requires findmnt to work properly." >&2
        echo "You can install it with: 'sudo apt update && sudo apt install util-linux'" >&2
        return 1
    fi

    # -f: only the filesystem that contains exactly this path (no sub-mounts)
    # For btrfs, findmnt returns e.g. "/dev/sda2[/@]" - the subvolume suffix is removed
    local source
    source=$(findmnt -n -f -o SOURCE --target "$mount_point" 2>/dev/null)
    echo "${source%%\[*}"
}

# Helper: normalize a network path for robust comparison
# - remove trailing slashes ("server:/share/" == "server:/share")
# - lowercase the server name (host names are not case-sensitive)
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
        # NFS: server:/path
        local server="${path%%:*}"
        path="${server,,}:${path#*:}"
    fi
    printf "%s" "$path"
}

# Find a backup drive by UUID, network path or mount point
find_backup_drive_by_uuid() {
    local identifier="$1"

    # 1) Mount point given directly (starts with exactly one "/")
    if [[ "$identifier" == /* && "$identifier" != //* ]]; then
        local mp="${identifier%/}"
        [[ -z "$mp" ]] && mp="/"
        if [[ "$mp" == "/" ]]; then
            echo -e "${RED}ERROR: '/' is not allowed as a backup target${NC}" >&2
            return 1
        fi
        # Must be an actual mount point - otherwise data would be written to the root filesystem
        if mountpoint -q "$mp" 2>/dev/null; then
            echo "$mp"
            return 0
        fi
        echo -e "${YELLOW}  - Mount point $mp is not mounted${NC}" >&2
        return 1
    fi

    # 2) Network path (SMB "//server/share" or NFS "server:/path")
    if [[ "$identifier" == //* || "$identifier" == *:/* ]]; then
        local wanted
        wanted=$(normalize_network_path "$identifier")

        local source target fstype
        while read -r source target fstype; do
            # findmnt -r encodes special characters (e.g. spaces as \x20)
            source=$(printf '%b' "$source")
            target=$(printf '%b' "$target")
            if [[ "$(normalize_network_path "$source")" == "$wanted" ]]; then
                if [[ -d "$target" ]]; then
                    echo "$target"
                    return 0
                fi
            fi
        done < <(findmnt -rn -t nfs,nfs4,cifs,smb3 -o SOURCE,TARGET,FSTYPE 2>/dev/null)

        echo -e "${YELLOW}  - Network path $identifier is not mounted${NC}" >&2
        return 1
    fi

    # 3) Local drive: UUID-based search
    local device_path=""
    local best_mount_point=""

    device_path=$(blkid -U "$identifier" 2>/dev/null)
    if [[ -z "$device_path" ]]; then
        echo -e "${YELLOW}  - UUID $identifier not found (drive not connected?)${NC}" >&2
        return 1
    fi

    # Find all mount points of the device (line by line, so spaces in paths work)
    local mount_point
    while IFS= read -r mount_point; do
        [[ -z "$mount_point" ]] && continue
        # Skip temporary fsarchiver mount points
        [[ "$mount_point" =~ ^/tmp/fsa/ ]] && continue
        # Prefer mount points below /media/, /mnt/ or /run/media/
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
    echo -e "${YELLOW}  - UUID $identifier found ($device_path), but not mounted${NC}" >&2
    return 1
}

# Find the best available backup drive
find_best_backup_drive() {
    local available_drives=()
    local best_drive=""
    local oldest_newest_backup=999999999999

    echo -e "${BLUE}Searching for configured backup drives (local and network)...${NC}" >&2

    # Check whether the target array is configured
    if [[ ${#BACKUP_DRIVE_UUIDS[@]} -eq 0 ]]; then
        echo -e "${RED}ERROR: No backup drive UUIDs/network paths configured!${NC}" >&2
        echo -e "${YELLOW}Please configure backup targets: sudo $SCRIPT_PATH --setup${NC}" >&2
        echo "" >&2
        show_available_drives >&2
        return 1
    fi

    # Go through all configured identifiers (UUIDs, network paths, mount points)
    for identifier in "${BACKUP_DRIVE_UUIDS[@]}"; do
        if [[ -n "$identifier" && "$identifier" != "#"* ]]; then  # Ignore empty and commented-out entries
            local mount_path
            mount_path=$(find_backup_drive_by_uuid "$identifier")
            if [[ $? -eq 0 && -n "$mount_path" ]]; then
                available_drives+=("$mount_path")
                if [[ "$identifier" == *"/"* ]]; then
                    echo -e "${GREEN}✓ Network backup drive found: $mount_path (network path: $identifier)${NC}" >&2
                else
                    echo -e "${GREEN}✓ Local backup drive found: $mount_path (UUID: $identifier)${NC}" >&2
                fi
            fi
        fi
    done

    # Check whether any drives were found
    if [[ ${#available_drives[@]} -eq 0 ]]; then
        echo -e "${RED}ERROR: None of the configured backup drives are available!${NC}" >&2
        echo -e "${YELLOW}Configured identifiers:${NC}" >&2
        for identifier in "${BACKUP_DRIVE_UUIDS[@]}"; do
            if [[ -n "$identifier" && "$identifier" != "#"* ]]; then
                if [[ "$identifier" == *"/"* ]]; then
                    echo "  - $identifier (network path)" >&2
                else
                    echo "  - $identifier (UUID)" >&2
                fi
            fi
        done
        echo "" >&2
        show_available_drives >&2
        return 1
    fi

    # If only one drive is available, use it
    if [[ ${#available_drives[@]} -eq 1 ]]; then
        printf "%s" "${available_drives[0]}"
        return 0
    fi

    # If several drives are available, find the one with the oldest "newest" backup
    echo -e "${YELLOW}Several backup drives available. Analyzing backup versions...${NC}" >&2

    for drive in "${available_drives[@]}"; do
        local newest_backup_on_drive=0

        echo -e "${BLUE}Analyzing drive: $drive${NC}" >&2

        # Check all configured backup types on this drive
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
                echo -e "${GREEN}  ✓ $backup_name: $(basename "$latest_version") ($(date -d @$file_time +"$DATE_FORMAT" 2>/dev/null))${NC}" >&2
            else
                echo -e "${YELLOW}  - $backup_name: No backups found${NC}" >&2
            fi
        done

        # Check whether this drive has the oldest "newest" backup
        if [[ $newest_backup_on_drive -lt $oldest_newest_backup ]]; then
            oldest_newest_backup=$newest_backup_on_drive
            best_drive="$drive"
        fi

        if [[ $newest_backup_on_drive -eq 0 ]]; then
            echo -e "${YELLOW}  → Drive has no backups (will be preferred)${NC}" >&2
        else
            echo -e "${BLUE}  → Newest backup from: $(date -d @$newest_backup_on_drive +"$DATE_FORMAT" 2>/dev/null)${NC}" >&2
        fi
    done

    if [[ -n "$best_drive" ]]; then
        if [[ $oldest_newest_backup -eq 0 ]]; then
            echo -e "${GREEN}Using backup drive: $best_drive (no previous backups)${NC}" >&2
        else
            echo -e "${GREEN}Using backup drive: $best_drive (oldest newest backup from $(date -d @$oldest_newest_backup +"$DATE_FORMAT" 2>/dev/null))${NC}" >&2
        fi
        printf "%s" "$best_drive"
        return 0
    else
        echo -e "${RED}Error selecting the backup drive${NC}" >&2
        return 1
    fi
}

# Check that the backup drive is not the same as the source drives
validate_backup_drive() {
    local backup_drive_path="$1"

    echo -e "${BLUE}Validating backup drive...${NC}"

    # Check whether the path exists and is mounted
    if [[ ! -d "$backup_drive_path" ]]; then
        echo -e "${RED}ERROR: Backup drive path does not exist: $backup_drive_path${NC}"
        return 1
    fi

    local fstype mount_options
    fstype=$(findmnt -n -f -o FSTYPE --target "$backup_drive_path" 2>/dev/null)
    mount_options=$(findmnt -n -f -o OPTIONS --target "$backup_drive_path" 2>/dev/null)

    case "$fstype" in
        nfs|nfs4|cifs|smb3)
            local net_label="NFS"
            [[ "$fstype" == "cifs" || "$fstype" == "smb3" ]] && net_label="CIFS/SMB"
            echo -e "${GREEN}✓ $net_label network drive detected ($fstype)${NC}"

            # Test access (timeout prevents hangs if the server is unreachable)
            if ! timeout 15 ls "$backup_drive_path" >/dev/null 2>&1; then
                echo -e "${RED}ERROR: $net_label drive not accessible or timed out${NC}"
                return 1
            fi

            # Test write permission as root
            local test_file="$backup_drive_path/.backup-test-$$"
            if timeout 15 touch "$test_file" 2>/dev/null; then
                rm -f "$test_file" 2>/dev/null
                echo -e "${GREEN}✓ $net_label drive is writable${NC}"
            else
                echo -e "${RED}ERROR: No write permission on $net_label drive ($backup_drive_path)${NC}"
                if [[ "$net_label" == "NFS" ]]; then
                    echo -e "${YELLOW}Note: The script runs as root. With NFS, root is usually mapped to 'nobody' (root_squash).${NC}"
                    echo -e "${YELLOW}Fix: Set 'no_root_squash' for this client on the NAS, or give the mapped user${NC}"
                    echo -e "${YELLOW}write permissions on the target folder.${NC}"
                else
                    echo -e "${YELLOW}Note: Check the mount options uid=/gid=/file_mode=/dir_mode= and the share permissions.${NC}"
                fi
                return 1
            fi

            # Warn about soft mounts (can cause silent data corruption during large writes)
            if [[ "$net_label" == "NFS" && ",$mount_options," == *",soft,"* ]]; then
                echo -e "${YELLOW}⚠ Warning: NFS is mounted with 'soft'. 'hard' is recommended for backups,${NC}"
                echo -e "${YELLOW}  because 'soft' can lead to corrupted archives on network timeouts.${NC}"
            fi
            ;;
        "")
            echo -e "${RED}ERROR: Could not determine the filesystem type of $backup_drive_path${NC}"
            return 1
            ;;
        *)
            echo -e "${GREEN}✓ Local backup drive detected ($fstype)${NC}"

            # Determine the UUID of the backup drive
            local backup_drive_uuid device_path
            backup_drive_uuid=$(findmnt -n -f -o UUID --target "$backup_drive_path" 2>/dev/null)

            if [[ -z "$backup_drive_uuid" ]]; then
                # Alternative: determine the UUID via the mounted device
                device_path=$(get_device_path "$backup_drive_path")
                if [[ -n "$device_path" ]]; then
                    backup_drive_uuid=$(blkid -s UUID -o value "$device_path" 2>/dev/null)
                fi

                if [[ -z "$backup_drive_uuid" ]]; then
                    echo -e "${RED}ERROR: Could not determine the UUID of the backup drive${NC}"
                    echo -e "${YELLOW}Backup drive path: $backup_drive_path${NC}"
                    echo -e "${YELLOW}Device path: ${device_path:-not found}${NC}"
                    return 1
                fi
            fi

            echo -e "${GREEN}✓ Backup drive UUID: $backup_drive_uuid${NC}"

            # Check whether one of the sources is on the same drive
            local name backup_file source source_uuid
            for name in "${!BACKUP_PARAMETERS[@]}"; do
                IFS=':' read -r backup_file source <<< "${BACKUP_PARAMETERS[$name]}"

                if [[ $source == /dev/* ]]; then
                    source_uuid=$(blkid -s UUID -o value "$source" 2>/dev/null)
                else
                    source_uuid=$(findmnt -n -f -o UUID --target "$source" 2>/dev/null)
                fi

                if [[ -n "$source_uuid" && "$source_uuid" == "$backup_drive_uuid" ]]; then
                    echo -e "${RED}ERROR: The backup drive is the same as a source drive!${NC}"
                    echo -e "${RED}Source '$source' (UUID: $source_uuid) is on the same drive as the backup target '$backup_drive_path'${NC}"
                    echo -e "${YELLOW}You cannot back up to the same drive you are backing up from!${NC}"
                    echo ""
                    show_available_drives
                    return 1
                fi
            done
            ;;
    esac

    # Check free space (warning only, since the compressed size is unknown in advance)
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
        echo -e "${GREEN}✓ Free space on backup drive: $(( free_kb / 1024 / 1024 )) GB (used on sources: $(( used_kb / 1024 / 1024 )) GB uncompressed)${NC}"
        if (( free_kb < used_kb / 2 )); then
            echo -e "${YELLOW}⚠ Warning: Free space may run low. Old versions are only deleted after${NC}"
            echo -e "${YELLOW}  a new backup has completed successfully.${NC}"
        fi
    fi

    echo -e "${GREEN}✓ Backup drive validation successful${NC}"
    return 0
}

# Send an error email for critical errors
send_critical_error_mail() {
    local error_message="$1"
    local runtime_min="${2:-0}"
    local runtime_sec="${3:-0}"

    error_body="${MAIL_BODY_ERROR}"
    error_body="${error_body//\{BACKUP_DATE\}/${BACKUP_START_DATE:-$(date +"$DATE_FORMAT")}}"
    error_body="${error_body//\{RUNTIME_MIN\}/$runtime_min}"
    error_body="${error_body//\{RUNTIME_SEC\}/$runtime_sec}"
    error_body="${error_body//\{ERROR_DETAILS\}/$error_message}"

    send_mail "$MAIL_SUBJECT_ERROR" "$error_body"
}

# Find and set the backup drive
BACKUP_DRIVE_PATH=$(find_best_backup_drive)
if [[ $? -ne 0 || -z "$BACKUP_DRIVE_PATH" ]]; then
    ERROR=1
    ERROR_MSG+="No suitable backup drive (local or network) found.\n"
    echo -e "${RED}Critical error: No backup drive available. Exiting script.${NC}"

    # Send error email
    send_critical_error_mail "$ERROR_MSG" 0 0
    exit 1
fi

echo -e "${GREEN}Backup drive found: $BACKUP_DRIVE_PATH${NC}"

# Validate backup drive (not the same as a source drive for local drives)
if ! validate_backup_drive "$BACKUP_DRIVE_PATH"; then
    ERROR=1
    ERROR_MSG+="Backup drive validation failed.\n"
    echo -e "${RED}Critical error: Backup drive validation failed. Exiting script.${NC}"

    # Send error email
    send_critical_error_mail "$ERROR_MSG" 0 0
    exit 1
fi

#####################################################################
# BACKUP PARAMETER PROCESSING
#####################################################################

# Process backup parameters and update paths
echo -e "${BLUE}Configuring backup parameters...${NC}"
for name in "${!BACKUP_PARAMETERS[@]}"; do
    IFS=':' read -r backup_base_name source <<< "${BACKUP_PARAMETERS[$name]}"

    # Create timestamped backup file name
    timestamped_filename=$(create_timestamped_filename "$backup_base_name")
    full_backup_path="$BACKUP_DRIVE_PATH/$timestamped_filename"

    if [[ $source == /dev/* ]]; then
        device=$source
    else
        if [ ! -d "$source" ]; then
            ERROR=1
            ERROR_MSG+="Mount point $source does not exist or is not accessible\n"
            echo -e "${RED}Error: Mount point $source does not exist or is not accessible${NC}" >&2
            continue
        fi

        device=$(get_device_path "$source")
        if [ -z "$device" ]; then
            ERROR=1
            ERROR_MSG+="Could not determine the device path for $source\n"
            echo -e "${RED}Error: Could not determine the device path for $source${NC}" >&2
            continue
        fi
    fi

    # Format of the backup parameters: "full_path:device:base_name"
    BACKUP_PARAMETERS[$name]="$full_backup_path:$device:$backup_base_name"
    echo -e "${GREEN}Configured backup: $name${NC}"
    echo -e "${GREEN}  - File: $timestamped_filename${NC}"
    echo -e "${GREEN}  - Device: $device${NC}"
    echo -e "${GREEN}  - Base name: $backup_base_name${NC}"
done

# Check whether configuration errors occurred
if [ "$ERROR" -eq 1 ]; then
    echo -e "${RED}Configuration errors occurred:${NC}" >&2
    echo -e "$ERROR_MSG" >&2
    send_critical_error_mail "$ERROR_MSG" 0 0
    exit 1
fi

#####################################################################
# PASSWORD CONFIGURATION (OPTIONAL)
#####################################################################

# Load the archive password from an external file (if configured)
FSPASS=""
USE_ENCRYPTION=false

if [[ -n "${PASSWORD_FILE:-}" ]]; then
    echo -e "${BLUE}Checking encryption configuration...${NC}"

    if [ ! -f "$PASSWORD_FILE" ]; then
        echo -e "${RED}Error: Password file $PASSWORD_FILE not found.${NC}" >&2
        ERROR=1
        ERROR_MSG+="Password file $PASSWORD_FILE not found.\n"
        send_critical_error_mail "$ERROR_MSG" 0 0
        exit 1
    fi

    if [ ! -r "$PASSWORD_FILE" ]; then
        echo -e "${RED}Error: Password file $PASSWORD_FILE is not readable.${NC}" >&2
        ERROR=1
        ERROR_MSG+="Password file $PASSWORD_FILE is not readable.\n"
        send_critical_error_mail "$ERROR_MSG" 0 0
        exit 1
    fi

    FSPASS=$(tr -d '\n' < "$PASSWORD_FILE")

    if [ -z "$FSPASS" ]; then
        echo -e "${RED}Error: Password file $PASSWORD_FILE is empty.${NC}" >&2
        ERROR=1
        ERROR_MSG+="Password file $PASSWORD_FILE is empty.\n"
        send_critical_error_mail "$ERROR_MSG" 0 0
        exit 1
    fi

    export FSPASS
    USE_ENCRYPTION=true
    echo -e "${GREEN}✓ Encryption enabled${NC}"
else
    echo -e "${YELLOW}ℹ Encryption disabled (PASSWORD_FILE not configured)${NC}"
fi

#####################################################################
# BACKUP FUNCTIONS
#####################################################################

# Main function that performs a backup
do_backup() {
    local backup_file="$1"
    local device="$2"

    # Set the current backup file for the signal handler
    CURRENT_BACKUP_FILE="$backup_file"

    echo -e "${BLUE}Backing up device: $device${NC}" | tee -a "$BACKUP_LOG"
    ls -l "$device" >> "$BACKUP_LOG" 2>&1
    lsblk "$device" >> "$BACKUP_LOG" 2>&1

    # Assemble fsarchiver options
    local fsa_opts=("${EXCLUDE_STATEMENTS[@]}" -o -v -A "-j$(nproc)" "-Z$ZSTD_COMPRESSION_VALUE")
    if [[ "$USE_ENCRYPTION" == true ]]; then
        fsa_opts+=(-c "${FSPASS}")
    fi

    # IMPORTANT: Send output to tee via process substitution instead of a pipe.
    # With "fsarchiver ... | tee &", $! would be the PID of tee - the exit code of
    # fsarchiver would be lost and the signal handler would kill the wrong process.
    fsarchiver "${fsa_opts[@]}" savefs "$backup_file" "$device" > >(tee -a "$BACKUP_LOG") 2>&1 &

    # Store the PID of the fsarchiver process for the signal handler
    CURRENT_FSARCHIVER_PID=$!

    # Wait for the fsarchiver process
    wait $CURRENT_FSARCHIVER_PID
    local fsarchiver_exit_code=$?

    # Reset the fsarchiver PID (done)
    CURRENT_FSARCHIVER_PID=""

    # Wait briefly so tee has written the last lines to the log
    # (important for the subsequent log error analysis)
    sleep 1

    # Check whether the script was interrupted
    if [[ "$SCRIPT_INTERRUPTED" == true ]]; then
        echo -e "${YELLOW}Backup was interrupted while processing $device${NC}"
        return 1
    fi

    # Check the fsarchiver exit code
    if [[ $fsarchiver_exit_code -ne 0 ]]; then
        echo -e "${RED}fsarchiver exited with exit code: $fsarchiver_exit_code${NC}"
        ERROR=1
        ERROR_MSG+="fsarchiver exit code $fsarchiver_exit_code for device $device\n"
    fi

    check_backup_errors "$device" "$backup_file"

    # After the backup: check for new fsarchiver mount points and clean them up
    echo -e "${BLUE}Checking for fsarchiver mount points after backup...${NC}"
    local post_backup_mounts
    post_backup_mounts=$(find_fsarchiver_mounts)

    if [[ -n "$post_backup_mounts" ]]; then
        echo -e "${YELLOW}New fsarchiver mount points detected after backup - cleaning up...${NC}"
        if ! cleanup_fsarchiver_mounts true; then
            echo -e "${YELLOW}Warning: Some mount points could not be removed automatically${NC}"
            ERROR_MSG+="Warning: fsarchiver mount points could not be fully removed after backing up $device\n"
        fi
    else
        echo -e "${GREEN}✓ No fsarchiver mount points present after backup${NC}"
    fi

    # Reset the backup file (done)
    CURRENT_BACKUP_FILE=""

    return $fsarchiver_exit_code
}

# Check for backup errors
check_backup_errors() {
    local BKP_SOURCE="$1"
    local BKP_FILE="$2"

    # Make sure the BACKUP_LOG variable is available
    if [ -z "$BACKUP_LOG" ]; then
        ERROR_MSG+="[ $BACKUP_LOG ] is empty after backing up [ $BKP_SOURCE ]. Something is wrong. Please check the logs and the entire backup process."
        return 1
    fi

    local LOG_OUTPUT
    LOG_OUTPUT=$(tail -n 5 "$BACKUP_LOG" | grep -E -i "(files with errors)|\b(cannot|warning|error|errno|Errors detected)\b")

    # Check the log output for errors
    local has_errors=false
    if  [[ ${LOG_OUTPUT,,} =~ (^|[[:space:]])("cannot"|"warning"|"error"|"errno"|"errors detected")([[:space:]]|$) ]]; then
        has_errors=true
        ERROR=1
        ERROR_MSG+="Errors detected while backing up [ $BKP_SOURCE ]:\n$LOG_OUTPUT\n"
    elif [[ $LOG_OUTPUT =~ regfiles=([0-9]+),\ directories=([0-9]+),\ symlinks=([0-9]+),\ hardlinks=([0-9]+),\ specials=([0-9]+) ]]; then
        for val in "${BASH_REMATCH[@]:1}"; do
            if [ "$val" -ne 0 ]; then
                has_errors=true
                ERROR=1
                ERROR_MSG+="Errors detected while backing up [ $BKP_SOURCE ]:\n$LOG_OUTPUT\n"
                break
            fi
        done
    fi

    # Check whether the backup file was actually created
    if [[ ! -f "$BKP_FILE" ]]; then
        has_errors=true
        ERROR=1
        ERROR_MSG+="Backup file was not created: $BKP_FILE\n"
        echo -e "${RED}✗ Backup file not found: $BKP_FILE${NC}"
    else
        # Check the size of the backup file (at least 1 MB)
        local file_size
        file_size=$(stat -c%s "$BKP_FILE" 2>/dev/null)
        if [[ $? -eq 0 ]]; then
            if [[ $file_size -lt 1048576 ]]; then  # 1 MB = 1048576 bytes
                has_errors=true
                ERROR=1
                ERROR_MSG+="Backup file is too small ($(( file_size / 1024 )) KB): $BKP_FILE\n"
                echo -e "${RED}✗ Backup file too small: $BKP_FILE ($(( file_size / 1024 )) KB)${NC}"
            else
                echo -e "${GREEN}✓ Backup file created: $(basename "$BKP_FILE") ($(( file_size / 1024 / 1024 )) MB)${NC}"
            fi
        else
            has_errors=true
            ERROR=1
            ERROR_MSG+="Could not determine the size of the backup file: $BKP_FILE\n"
            echo -e "${RED}✗ Could not determine backup file size: $BKP_FILE${NC}"
        fi
    fi

    # Print overall result
    if [[ "$has_errors" == true ]]; then
        echo -e "${RED}✗ Backup of $BKP_SOURCE failed${NC}"
    else
        echo -e "${GREEN}✓ Backup of $BKP_SOURCE successful${NC}"
    fi
}

#####################################################################
# MAIN PROGRAM - RUN BACKUP
#####################################################################

# Generate exclude statements for fsarchiver as an array
EXCLUDE_STATEMENTS=()
for path in "${EXCLUDE_PATHS[@]}"; do
  EXCLUDE_STATEMENTS+=("--exclude=$path")
done

# Record backup start time
TIME_START=$(date +"%s")
BACKUP_START_DATE=$(date +"$DATE_FORMAT")

echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN}BACKUP PROCESS STARTED${NC}"
echo -e "${GREEN}Start: $BACKUP_START_DATE${NC}"
echo -e "${GREEN}========================================${NC}"

# Initialize log file
if [[ -e "$BACKUP_LOG" ]]; then
    rm -f "$BACKUP_LOG"
fi
touch "$BACKUP_LOG"

echo "Backup started: $BACKUP_START_DATE" >> "$BACKUP_LOG"

# Run backup jobs by iterating over the associative array
mapfile -t SORTED_BACKUP_KEYS < <(printf '%s\n' "${!BACKUP_PARAMETERS[@]}" | sort)
for KEY in "${SORTED_BACKUP_KEYS[@]}"; do
    # Check whether the script was interrupted
    if [[ "$SCRIPT_INTERRUPTED" == true ]]; then
        echo -e "${YELLOW}Script interruption detected. Stopping further backups.${NC}"
        break
    fi

    IFS=':' read -r BKP_IMAGE_FILE SOURCE_DEVICE BKP_BASE_NAME <<< "${BACKUP_PARAMETERS[$KEY]}"
    echo -e "${BLUE}Starting backup: $KEY${NC}"

    if do_backup "$BKP_IMAGE_FILE" "$SOURCE_DEVICE"; then
        # After a successful backup: remove old versions (only if not interrupted)
        if [[ "$SCRIPT_INTERRUPTED" == false && $ERROR -eq 0 ]]; then
            cleanup_old_backups "$BACKUP_DRIVE_PATH" "$BKP_BASE_NAME" "$VERSIONS_TO_KEEP"
        fi
    else
        echo -e "${RED}Backup of $KEY failed or was interrupted${NC}"
        if [[ "$SCRIPT_INTERRUPTED" == true ]]; then
            break
        fi
    fi
done

#####################################################################
# COMPLETION AND EMAIL NOTIFICATION
#####################################################################

# Calculate runtime
TIME_DIFF=$(($(date +"%s")-${TIME_START}))
RUNTIME_MINUTES=$((${TIME_DIFF} / 60))
RUNTIME_SECONDS=$((${TIME_DIFF} % 60))

echo -e "${GREEN}========================================${NC}"

# Check whether the script was interrupted
if [[ "$SCRIPT_INTERRUPTED" == true ]]; then
    echo -e "${RED}BACKUP WAS INTERRUPTED${NC}"
    echo -e "${RED}Runtime: $RUNTIME_MINUTES minutes and $RUNTIME_SECONDS seconds${NC}"
    echo -e "${RED}========================================${NC}"

    # Interruption email
    mail_body="${MAIL_BODY_INTERRUPTED}"
    mail_body="${mail_body//\{BACKUP_DATE\}/$BACKUP_START_DATE}"
    mail_body="${mail_body//\{RUNTIME_MIN\}/$RUNTIME_MINUTES}"
    mail_body="${mail_body//\{RUNTIME_SEC\}/$RUNTIME_SECONDS}"

    send_mail "$MAIL_SUBJECT_INTERRUPTED" "$mail_body"

    exit 130  # Standard exit code for SIGINT
elif [ "$ERROR" -eq 1 ]; then
    echo -e "${RED}BACKUP COMPLETED WITH ERRORS${NC}"
    echo -e "${GREEN}End: $(date +"$DATE_FORMAT")${NC}"
    echo -e "${GREEN}Runtime: $RUNTIME_MINUTES minutes and $RUNTIME_SECONDS seconds${NC}"
    echo -e "${GREEN}========================================${NC}"

    # Error email
    mail_body="${MAIL_BODY_ERROR}"
    mail_body="${mail_body//\{BACKUP_DATE\}/$BACKUP_START_DATE}"
    mail_body="${mail_body//\{RUNTIME_MIN\}/$RUNTIME_MINUTES}"
    mail_body="${mail_body//\{RUNTIME_SEC\}/$RUNTIME_SECONDS}"
    mail_body="${mail_body//\{ERROR_DETAILS\}/$ERROR_MSG}"

    send_mail "$MAIL_SUBJECT_ERROR" "$mail_body"
else
    echo -e "${GREEN}BACKUP COMPLETED SUCCESSFULLY${NC}"
    echo -e "${GREEN}End: $(date +"$DATE_FORMAT")${NC}"
    echo -e "${GREEN}Runtime: $RUNTIME_MINUTES minutes and $RUNTIME_SECONDS seconds${NC}"
    echo -e "${GREEN}========================================${NC}"

    # Success email
    mail_body="${MAIL_BODY_SUCCESS}"
    mail_body="${mail_body//\{BACKUP_DATE\}/$BACKUP_START_DATE}"
    mail_body="${mail_body//\{RUNTIME_MIN\}/$RUNTIME_MINUTES}"
    mail_body="${mail_body//\{RUNTIME_SEC\}/$RUNTIME_SECONDS}"

    send_mail "$MAIL_SUBJECT_SUCCESS" "$mail_body"
fi

# Exit the script with the appropriate exit code
if [[ "$SCRIPT_INTERRUPTED" == true ]]; then
    exit 130  # Standard exit code for SIGINT
elif [ "$ERROR" -eq 1 ]; then
    exit 1
else
    exit 0
fi
