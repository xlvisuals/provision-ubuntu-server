#!/bin/bash
#
# UBUNTU 24.04 and 26.04 SERVER PROVISIONING SCRIPT
# by Axel Busch + Claude
# 3 January 2027
# -----------------------------------------------------------------------------------------
#
# Usage: sudo bash ubuntu_provision.sh [ubuntu_provision.conf]
# See README.md for full documentation.
#
# PREREQUISITES:
#   - Ubuntu 24.04 or 26.04 Server (minimized or standard)
#   - Internet connection
#   - 8 GB disk space for minimized, 12 GB for standard (+swap)
#
# INSTALLS (all optional):
#   - Web stack:    Nginx, MySQL, MariaDB, PostgreSQL, Valkey, Mosquitto
#   - Mail:         Postfix (relay-only; Monit, Grafana, Forgejo can route through it)
#   - Management:   Monit, Grafana, Forgejo, Webmin (not recommended; see README)
#   - Video:        LiveKit media server (WebRTC SFU + TURN, behind nginx with Let's Encrypt)
#   - Runtimes:     Python (one of PYTHON_VERSIONS), PyPy (Python version taken from PYPY_FALLBACK_VERSION), Weasyprint, ImageMagick
#   - Security:     UFW, Fail2Ban, Suricata, auditd, Wazuh Agent, IP blocklist, modprobe blocklist,
#					Wazuh Server (manager+indexer+dashboard), Coraza
#   - Tools:        vim, nano, micro, ne, tmux, btop, ncdu, rsync, dnsutils, vnstat, nload
#                   ethtool, nmap, lynis, git, git-lfs, jq, sqlite3, smartmontools (bare metal only)
#
# MODIFIES (all optional):
#   - System:   LVM resize, swap file, file limits, kernel tuning (sysctl)
#   - Security: SSH hardening (key-only), UFW rules, sudo timeout/NOPASSWD,
#               CIS Level 1 hardening (passwords, PAM, cron, umask, modules,
#               AIDE/Wazuh FIM, core dumps, sysctl, session timeout)
#   - Time:     chrony (compares several time servers) instead of systemd-timesyncd
#   - Timers:   Unattended-upgrades scheduled at prompted UTC hours
#   - User:     Creates or configures a sudo user, sets up SSH key access


## Set package versions and other defaults (or in .conf file)
## --------------------------------------------

PG_VERSION=18
# Python versions offered (one is installed). Add a new release here; the system Python of each Ubuntu release is
# completed by Ubuntu, the others come from the Ubuntu archive when it has them, otherwise from the deadsnakes PPA.
PYTHON_VERSIONS="3.13 3.14 3.15"
PYPY_FALLBACK_VERSION=pypy3.12-v8.1.1
FORGEJO_FALLBACK_VERSION=17.0.5
MODULEJAIL_FALLBACK_VERSION=1.6.4
FORGEJO_FALLBACK_PORT=3030
LIVEKIT_FALLBACK_VERSION=1.14.1


## Checks and Utilities
## --------------------------------------------

# Ensure the script is run as root
if [ "$EUID" -ne 0 ]; then
  echo "  [!] Please run as root (sudo)"
  exit 1
fi

# Verify Ubuntu 24.04 or 26.04
source /etc/os-release
if [[ "$ID" != "ubuntu" || !("$VERSION_ID" == "24.04" || "$VERSION_ID" == "26.04" ) ]]; then
    echo "  [!] Error: This script is intended for Ubuntu 24.04 and 26.04"
    exit 1
fi

# Read config file if provided
if [[ -n "$1" ]]; then
    if [[ -f "$1" ]]; then
        echo "  Loading configuration from $1"
        source "$1"
    else
        echo "  [!] Error: config file '$1' not found."
        exit 1
    fi
fi

# Older .conf files use INSTALL_CPYTHON314 (now INSTALL_CPYTHON + CPYTHON_VERSION) and INSTALL_PYPY311 (now INSTALL_PYPY)
if [[ -z "${INSTALL_CPYTHON:-}" && -n "${INSTALL_CPYTHON314:-}" ]]; then
    INSTALL_CPYTHON="$INSTALL_CPYTHON314"
    [[ "$INSTALL_CPYTHON314" =~ ^[Yy]$ && -z "${CPYTHON_VERSION:-}" ]] && CPYTHON_VERSION=3.14
fi
[[ -z "${INSTALL_PYPY:-}" && -n "${INSTALL_PYPY311:-}" ]] && INSTALL_PYPY="$INSTALL_PYPY311"

# ubuntu_provision.conf used to say INSTALL_WAZUH, which nothing read (now INSTALL_WAZUHAGENT)
[[ -z "${INSTALL_WAZUHAGENT:-}" && -n "${INSTALL_WAZUH:-}" ]] && INSTALL_WAZUHAGENT="$INSTALL_WAZUH"

# PyPy: the Python version (e.g. 3.12) comes from PYPY_FALLBACK_VERSION, so a new PyPy line only needs that value changed
PYPY_PYVER=""
[[ "${PYPY_FALLBACK_VERSION:-}" =~ ^pypy(3\.[0-9]+)-v[0-9]+(\.[0-9]+)+$ ]] && PYPY_PYVER="${BASH_REMATCH[1]}"

# Time synchronisation (chrony, step 9c) is standard: not a question, done unless the conf file says n. A targeted run
# (INSTALL_DEFAULT=n) leaves it alone like everything else, except with CIS hardening, which includes it.
[[ -z "${CONFIGURE_TIME_SYNC:-}" && ( -z "${INSTALL_DEFAULT:-}" || "${CONFIGURE_CIS_HARDENING:-}" =~ ^[Yy]$ ) ]] && CONFIGURE_TIME_SYNC=y

# If INSTALL_DEFAULT is set, apply INSTALL_DEFAULT to any INSTALL_ and CONFIGURE_ variable not explicitly set in conf
if [[ -n "${INSTALL_DEFAULT:-}" ]]; then
    for var in \
        INSTALL_UFW INSTALL_SSH INSTALL_FONTS INSTALL_WEASYPRINT INSTALL_IMAGEMAGICK \
        INSTALL_CPYTHON INSTALL_PYPY INSTALL_NGINX INSTALL_VALKEY INSTALL_MYSQL \
        INSTALL_MARIADB INSTALL_POSTGRESQL INSTALL_MOSQUITTO INSTALL_POSTFIX INSTALL_MONIT INSTALL_WEBMIN \
        INSTALL_GRAFANA INSTALL_FORGEJO INSTALL_FAIL2BAN INSTALL_AUDITD INSTALL_IPBLOCK \
        INSTALL_SURICATA INSTALL_WAZUHAGENT INSTALL_WAZUHMANAGER INSTALL_LIVEKIT \
        INSTALL_MS_FONTS INSTALL_LIBERATION_FONTS INSTALL_FREEFONT_FONTS CREATE_HEALTHSCRIPT; do
        [[ -z "${!var:-}" ]] && printf -v "$var" "$INSTALL_DEFAULT"
    done
    for var in CONFIGURE_LVM CONFIGURE_SWAP CONFIGURE_APPARMOR TUNE_SYSTEM \
               UNINSTALL_PACKAGES UPDATE_PACKAGES INSTALL_PACKAGES \
               DISABLE_TX_OFFLOAD CONFIGURE_MODULEJAIL CONFIGURE_CIS_HARDENING CONFIGURE_EGRESS \
               CONFIGURE_UBUNTU_PRO CONFIGURE_TIME_SYNC; do
        [[ -z "${!var:-}" ]] && printf -v "$var" "$INSTALL_DEFAULT"
    done
fi

# Targeted run (INSTALL_DEFAULT=n): whatever the conf file does not name stays as it is, without a question.
# Not for INSTALL_DEFAULT=y: these need further input (a name, a domain), so they are still asked.
TARGETED_RUN=n
TARGETED_USERS_NEEDED=""   # selected steps that write the user names into their config
if [[ "${INSTALL_DEFAULT:-}" =~ ^[Nn] ]]; then
    TARGETED_RUN=y
    # "question:value" - a question is only answered 'n' here when its value is not in the conf file either
    TARGETED_SKIP=(USER_CREATE_SUDO_USER:USER_SUDO_USER_USERNAME CHANGE_HOSTNAME:NEW_HOSTNAME
                   INSTALL_LETSENCRYPT:LETSENCRYPT_DOMAIN INSTALL_CORAZA:INSTALL_CORAZA)
    # SSH (AllowUsers), nginx (www-data's group), CIS (cron.allow, password ageing) and egress-limits build their config
    # from the user names. Assuming "no such user" there could lock out the backup user or the emergency admin, so the
    # user questions are still asked when one of these is selected and the conf file does not answer them.
    [[ "${INSTALL_SSH:-}"             =~ ^[Yy]$ ]] && TARGETED_USERS_NEEDED+=" SSH"
    [[ "${INSTALL_NGINX:-}"           =~ ^[Yy]$ ]] && TARGETED_USERS_NEEDED+=" nginx"
    [[ "${CONFIGURE_CIS_HARDENING:-}" =~ ^[Yy]$ ]] && TARGETED_USERS_NEEDED+=" CIS-hardening"
    [[ "${CONFIGURE_EGRESS:-}"        =~ ^[Yy]$ ]] && TARGETED_USERS_NEEDED+=" egress-limits"
    if [[ -z "$TARGETED_USERS_NEEDED" ]]; then
        TARGETED_SKIP+=(USER_CREATE_APP_USER:USER_APP_USERNAME USER_CREATE_BACKUP_USER:USER_BACKUP_USERNAME
                        USER_CREATE_EMERGENCY_USER:USER_EMERGENCY_USERNAME)
    fi
    for pair in "${TARGETED_SKIP[@]}"; do
        var="${pair%%:*}"; val="${pair#*:}"
        [[ -z "${!var:-}" && -z "${!val:-}" ]] && printf -v "$var" 'n'
    done
fi

# Unconditional fallbacks for variables that are only prompted conditionally
# and may never be set if their parent option is skipped.
# These must be set before set -Eeuo pipefail to avoid unbound variable errors.
: "${WZ_INSTALLED_SERVER_VERSION:=}"
: "${MONIT_PASSWORD_EXPIRY_PENDING:=n}"
: "${GRAFANA_USE_POSTFIX:=n}"
: "${GRAFANA_SMTP_ENABLED:=false}"
: "${GRAFANA_SMTP_HOST:=}"
: "${GRAFANA_SMTP_PORT:=}"
: "${GRAFANA_SMTP_USER:=}"
: "${GRAFANA_SMTP_PASSWORD:=}"
: "${GRAFANA_SMTP_FROM_ADDRESS:=}"
: "${GRAFANA_SMTP_FROM_NAME:=}"
: "${GRAFANA_SMTP_EHLO_IDENTITY:=}"
: "${GRAFANA_SMTP_STARTTLS_POLICY:=NoConfig}"
: "${FORGEJO_SMTP_ADDR:=}"
: "${FORGEJO_SMTP_PORT:=}"
: "${FORGEJO_SMTP_PROTOCOL:=}"
: "${FORGEJO_SMTP_FROM:=}"
: "${FORGEJO_SMTP_USER:=}"
: "${FORGEJO_SMTP_PASSWORD:=}"
: "${FORGEJO_DB_TYPE:=sqlite3}"
: "${FORGEJO_DB_HOST:=}"
: "${FORGEJO_DB_NAME:=}"
: "${FORGEJO_DB_USER:=}"
: "${FORGEJO_DB_PASSWORD:=}"
: "${MONIT_MAILSERVER_HOST:=}"
: "${MONIT_MAILSERVER_PORT:=}"
: "${MONIT_MAILSERVER_USERNAME:=}"
: "${MONIT_MAILSERVER_PASSWORD:=}"
: "${INSTALL_LIVEKIT:=}"
: "${LIVEKIT_DOMAIN:=}"
: "${LIVEKIT_TURN_TLS:=}"
: "${LIVEKIT_TURN_DOMAIN:=}"

# change into current directory
cd "$(dirname "$(readlink -f "$0")")" || exit

# Config files are expected in the etc subdirectory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$SCRIPT_DIR"

# Set system related variables
PROCESSOR_COUNT=$(nproc)
# Detect CPU architecture for architecture-specific downloads
MACHINE_ARCH=$(uname -m)   # e.g. x86_64, aarch64
LOCAL_HOSTNAME=$(hostname -f)
LOCAL_IP=$(ip route get 1.1.1.1 | grep -oP 'src \K\S+')
REAL_USER=${SUDO_USER:-$(logname 2>/dev/null)}
# Keep the value from the config file (also used when resuming from provision_debug.conf); empty = ask
USER_SUDO_USER_USERNAME=${USER_SUDO_USER_USERNAME:-}
# Web app user and backup user, both without sudo (see "## users" below)
USER_CREATE_APP_USER=${USER_CREATE_APP_USER:-}
USER_APP_USERNAME=${USER_APP_USERNAME:-}
USER_APP_ALLOW_SSH=${USER_APP_ALLOW_SSH:-}
USER_CREATE_BACKUP_USER=${USER_CREATE_BACKUP_USER:-}
USER_BACKUP_USERNAME=${USER_BACKUP_USERNAME:-}
# Optional emergency admin for someone else (e.g. a client's fallback if you are unavailable)
USER_CREATE_EMERGENCY_USER=${USER_CREATE_EMERGENCY_USER:-}
USER_EMERGENCY_USERNAME=${USER_EMERGENCY_USERNAME:-}
APP_USER_TRANSITION=n   # y = this run was started by the web app user: it keeps sudo and SSH until the next run
RRSYNC_BIN=""
CURRENT_TIMEZONE=$(timedatectl | awk '/Time zone:/ {print $3}')
NEW_TIMEZONE=${NEW_TIMEZONE:-}
NEW_HOSTNAME=${NEW_HOSTNAME:-}
ORIGINAL_HOSTNAME="$LOCAL_HOSTNAME"
ZONEINFO_DIR="/usr/share/zoneinfo"

# Exit when any command fails silently
set -Eeuo pipefail

# Set colors
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
GREY='\033[0;37m'

# reset color after using one of the colors above
NC='\033[0m'

# Prevents any apt prompts from breaking the script.
export DEBIAN_FRONTEND=noninteractive

# auto-confirm and faster installs
APT_FLAGS="-y -o Dpkg::Use-Pty=0"
APT_PACKAGES_NOT_INSTALLED=()

# Initialize arrays to track stop/start of autoupdate services
APT_SERVICES_AUTOUPDATE=("apt-daily.service" "apt-daily.timer" "apt-daily-upgrade.service" "apt-daily-upgrade.timer")
APT_SERVICES_AUTOUPDATE_STOPPED=()

# helper functions

save_config() {
    if [[ "${1:-}" ]]; then
        config_output_file=$1
    else
        config_output_file="provision_$(date +%F_%H%M%S).conf"
    fi
    set | grep -E "^(INSTALL_|CONFIGURE_|CREATE_|MYSQL_|PG_|POSTFIX_|MONIT_|GRAFANA_|FORGEJO_|WAZUH_|NGINX_|APPARMOR_|AUTO_|DISABLE_|LVM_RESIZE_|SWAP_|TUNE_|UNINSTALL_|UPDATE_|USER_|HOLD_|HELD_|EXCLUDE_|PIN_|CURRENT_TIMEZONE|NEW_TIMEZONE|CHANGE_HOSTNAME|NEW_HOSTNAME|DB_EXTRA_|LETSENCRYPT_|LIVEKIT_|CPYTHON_|EGRESS_|VALKEY_)" \
        | grep -vE "PASSWORD|PASS|SECRET|TOKEN|MACHINE_ARCH|LIVEKIT_ROTATE_KEYS" \
        > $config_output_file
    echo "  Configuration parameters written to '$config_output_file'. "
}

stop_autoupdate() {
    for UNIT in "${APT_SERVICES_AUTOUPDATE[@]}"; do
        if systemctl is-active --quiet "$UNIT"; then
            echo "  Stopping $UNIT ..."
            systemctl stop --no-block "$UNIT" > /dev/null 2>&1
            # Add to tracking list
            APT_SERVICES_AUTOUPDATE_STOPPED+=("$UNIT")
        fi
    done
}

restart_autoupdate() {
    # Only loop through the ones we actually stopped
    for UNIT in "${APT_SERVICES_AUTOUPDATE_STOPPED[@]}"; do
        echo "  Restarting $UNIT ..."
        systemctl start --no-block "$UNIT" > /dev/null 2>&1
    done

    # Clear the list after restarting
    APT_SERVICES_AUTOUPDATE_STOPPED=()
}

on_error() {
    local exit_code=$?
    local line="$1"
    set +e
    trap - ERR EXIT

    # restart autoupdate services if stopped
    restart_autoupdate

    if [[ $exit_code -ne 0 ]]; then
        config_debug_file="provision_debug.conf"
        echo ""
        echo "  [!] Error: Script failed at line $line (exit code $exit_code)."
        save_config "$config_debug_file"
        echo "  Run 'sudo bash ubuntu_provision.sh $config_debug_file' if you want to continue with these settings."
        echo ""
    fi
    exit $exit_code
}

on_ctrl_c() {
    echo ""

    # restart autoupdate services if stopped
    restart_autoupdate

    if [[ "${USER_SUDO_USER_USERNAME:-}" ]]; then
        config_debug_file="provision_aborted.conf"
        echo "  [!] Aborted by user."
        save_config "$config_debug_file"
        echo "  Configuration saved to: $(pwd)/$config_debug_file"
        echo "  To resume with these settings:"
        echo "    sudo bash ubuntu_provision.sh $config_debug_file"
        echo ""
    else
        echo "  [!] Aborted by user (no configuration saved — script was interrupted before any settings were entered)."
        echo ""
    fi
    exit 0
}

# Deliberate abort: like on_error, but for failures the script detects itself (exit 1 would not fire the ERR trap).
# Saves the settings entered so far so the run can be resumed.
die() {
    set +e
    trap - ERR EXIT
    restart_autoupdate
    config_debug_file="provision_debug.conf"
    echo ""
    save_config "$config_debug_file"
    echo "  Fix the problem above, then run 'sudo bash ubuntu_provision.sh $config_debug_file' to continue with these settings."
    echo ""
    exit 1
}

check_service_installed() {
    local service="$1"
    local var="$2"
    local installed_var="${3:-}"
    local units

    # capturing to a variable with || true then grepping the variable is the safe approach whenever you need to check
    # output from a command that might legitimately return non-zero while using 'set -e'
    units=$(systemctl list-unit-files "${service}.service" 2>/dev/null) || true
    if echo "$units" | grep -q "${service}.service"; then
        echo "- $service is installed"
        printf -v "$var" "reinstall"
        [[ -n "$installed_var" ]] && printf -v "$installed_var" "y"
    else
        echo "- $service is NOT installed"
        printf -v "$var" "install"
        [[ -n "$installed_var" ]] && printf -v "$installed_var" "n"
    fi
}

check_file() {
    local filepath="$1"
    local filename=$(basename ${filepath})
    local var="$2"

    if [[ -f "$filepath" ]] ; then
        echo "- $filename is installed"
        printf -v "$var" "reinstall"
    else
        echo "- $filename is NOT installed"
        printf -v "$var" "install"
    fi
}

wait_for_apt() {
  while lsof /var/lib/dpkg/lock-frontend >/dev/null 2>&1 \
     || lsof /var/lib/dpkg/lock >/dev/null 2>&1 \
     || lsof /var/lib/apt/lists/lock >/dev/null 2>&1 \
     || lsof /var/cache/apt/archives/lock >/dev/null 2>&1; do
    sleep 2
  done
}

apt_install() {
    local max_attempts=3
    local attempt=1
    local wait_between_attempts=10
    while (( attempt <= max_attempts )); do
        if apt-get install $APT_FLAGS "$@" 2>&1; then
            return 0
        fi
        echo "  [!] Install attempt $attempt of $max_attempts failed for: $*"
        (( attempt++ ))
        if (( attempt <= max_attempts )); then
            echo "  Retrying in 10 seconds..."
            sleep $wait_between_attempts
        fi
    done
    echo "  [!] Warning: failed to install package(s) after $max_attempts attempts: $*"
    echo "  [!] Continuing — some functionality may be missing"
    APT_PACKAGES_NOT_INSTALLED+=("$@")
    return 1
}


prompt_if_unset() {
    local varname="$1"
    local prompt="$2"
    local silent="${3:-n}"
    local default="${4:-}"

    # echo "  prompt_if_unset(): varname='$varname', value='${!varname-}', prompt='$prompt', silent='$silent', default='$default'"
    if [[ -z "${!varname-}" ]]; then
        if [[ "$silent" == "secret" ]]; then
            while true; do
                read -rsp "$prompt : " "$varname"; echo ""
                [[ -n "${!varname}" ]] && break
                echo "  Value cannot be empty."
            done
        else
            if [[ -n "$default" ]]; then
                read -rp "$prompt [$default]: " "$varname"
                if [[ -z "${!varname}" ]]; then
                    printf -v "$varname" '%s' "$default"
                fi
            else
                while true; do
                    read -rp "$prompt : " "$varname"
                    [[ -n "${!varname}" ]] && break
                    echo "  Value cannot be empty."
                done
            fi
        fi
    else
        if [[ "$silent" == "secret" ]]; then
            echo "$prompt : ********"
        else
            echo "$prompt : ${!varname}"
        fi
    fi
}

# Installs the Monit password-expiry check for the sudo user (script + monit config + enabled link).
# Needs Monit's /etc/monit/conf-available and conf-enabled, i.e. Monit must already be installed.
setup_monit_password_expiry() {
    local script_src="$CONFIG_DIR/usr/local/bin/check-password-expiry.sh"
    local conf_src="$CONFIG_DIR/etc/monit/conf-available/password-expiry"
    [[ -n "${USER_SUDO_USER_USERNAME:-}" ]] || { echo "  No sudo user set — skipping Monit password expiry check"; return 0; }
    if [[ ! -d /etc/monit/conf-available || ! -d /etc/monit/conf-enabled ]]; then
        echo "  [!] Monit directories not found under /etc/monit — password expiry check NOT configured"
        return 1
    fi
    if [[ ! -f "$script_src" || ! -f "$conf_src" ]]; then
        echo "  [!] $script_src or $conf_src missing — password expiry check NOT configured"
        return 1
    fi

    # Copy and configure the companion check script
    cp "$script_src" /usr/local/bin/check-password-expiry.sh
    sed -i "s|%%USER_SUDO_USER_USERNAME%%|$USER_SUDO_USER_USERNAME|g" /usr/local/bin/check-password-expiry.sh
    chmod 750 /usr/local/bin/check-password-expiry.sh
    chown root:root /usr/local/bin/check-password-expiry.sh

    # Copy the Monit check config and enable it
    cp "$conf_src" /etc/monit/conf-available/password-expiry
    ln -sf /etc/monit/conf-available/password-expiry /etc/monit/conf-enabled/password-expiry
    echo "  [V] Monit password expiry check configured for user: $USER_SUDO_USER_USERNAME"
}

# Creates or updates a user that must NOT have sudo (web app user, backup user):
#   - no password: '*' (not '!'), so SSH key logins still pass PAM where sshd allows the user
#   - not in the sudo/admin/adm groups; the sudoers files this script wrote when the user was the admin are removed
#   - no password ageing: there is no password, and an "expired" account would block cron and SSH key logins
# A user that started this run keeps its sudo rights and password until the next run (no lockout mid-run).
setup_nosudo_user() {   # setup_nosudo_user NAME HOME_MODE
    local u="$1" mode="$2" g f rules
    if ! id "$u" &>/dev/null; then
        adduser --gecos "" --disabled-password "$u"
        echo "  Created user $u"
    else
        echo "  User $u exists."
    fi
    if [[ "$u" == "$REAL_USER" ]]; then
        echo "  [!] This run was started by '$u': its sudo rights and password are kept for now."
        echo "      Afterwards log in as '$USER_SUDO_USER_USERNAME' in a NEW window, test 'sudo -v', then run this"
        echo "      script again as '$USER_SUDO_USER_USERNAME' to take sudo and SSH away from '$u'."
    else
        for g in sudo admin adm; do
            if id -nG "$u" | tr ' ' '\n' | grep -qx "$g"; then
                gpasswd -d "$u" "$g" >/dev/null
                echo "  Removed $u from group $g"
            fi
        done
        for f in "/etc/sudoers.d/$u-timeout" "/etc/sudoers.d/$u-commands"; do
            if [[ -e "$f" ]]; then
                rm -f -- "$f"
                echo "  Removed $f (written when $u was the admin user)"
            fi
        done
        usermod -p '*' "$u"
        rules=$( { sudo -l -U "$u" 2>/dev/null || true; } | sed -n '/may run the following/,$p' | tail -n +2)
        if [[ -n "$rules" ]]; then
            echo "  [!] $u still has sudo rules that this script did not write - check that they are intended:"
            echo "$rules" | sed 's/^/      /'
        fi
    fi
    chage --mindays 0 --maxdays -1 --inactive -1 --expiredate -1 "$u"
    chmod "$mode" "/home/$u"
}

# Alias 'app' for the admin: a shell as the web app user, also when that user has no login shell ('sudo -i' needs one).
# An 'app' alias that is already there is left alone. Keep in sync with utils/migrate_users.sh.
setup_app_alias() {   # setup_app_alias ADMIN APP_USER
    local admin="$1" app="$2" home f line
    home=$(getent passwd "$admin" | cut -d: -f6)
    f="$home/.bash_aliases"
    line="alias app='sudo -Hu $app bash -c \"cd; exec bash -l\"'"
    [[ -n "$home" && -d "$home" ]] || { echo "  [!] $admin has no home folder - no 'app' alias"; return 0; }
    if grep -qsxF -- "$line" "$f" "$home/.bashrc"; then return 0; fi
    if grep -qsE '^[[:space:]]*alias[[:space:]]+app=' "$f" "$home/.bashrc"; then
        echo "  $admin already has another 'app' alias: left as it is"
        return 0
    fi
    # Written as the admin, not as root: it is a file in the admin's own home
    if runuser -u "$admin" -- sh -c 'printf "%s\n" "$2" >> "$1"' sh "$f" "$line"; then
        echo "  Alias for $admin: 'app' opens a shell as $app (from the next login)"
        grep -qs 'bash_aliases' "$home/.bashrc" || echo "  [!] $home/.bashrc does not read .bash_aliases: the alias does not work yet"
    else
        echo "  [!] Could not write $f - no 'app' alias"
    fi
}

# The web app user needs no login shell without SSH login. One that has a shell keeps it: only the command is shown,
# because older deploy scripts may use 'sudo -i' or 'su -', which stop working without it.
report_app_shell() {   # report_app_shell APP_USER ALLOW_SSH(y/n)
    local app="$1" ssh="$2" shell
    shell=$(getent passwd "$app" | cut -d: -f7)
    case "$shell" in
        */nologin|*/false)
            if [[ "$ssh" =~ ^[Yy]$ ]]; then
                echo "  [!] $app may log in over SSH but has no login shell. To give it one: sudo usermod -s /bin/bash $app"
            fi ;;
        *)
            if [[ ! "$ssh" =~ ^[Yy]$ ]]; then
                echo "  $app has a login shell (${shell:-unknown}) it does not need. When no script uses 'sudo -iu $app' or 'su - $app':"
                echo "      sudo usermod -s /usr/sbin/nologin $app"
            fi ;;
    esac
}

# The account git clients use for Forgejo over SSH: Forgejo's RUN_USER (the installer here creates 'git').
# Forgejo uses the system OpenSSH, so this account must be in AllowUsers for git over SSH to work.
forgejo_ssh_user() {
    local u
    u=$(sed -n 's/^[[:space:]]*RUN_USER[[:space:]]*=[[:space:]]*\([a-z_][a-z0-9_-]*\)[[:space:]]*$/\1/p' \
          /etc/forgejo/app.ini 2>/dev/null | head -n 1)
    echo "${u:-git}"
}

# Login alert: root gets an email when one of the accounts in /etc/notify-login.conf logs in over SSH.
# Keep in sync with utils/migrate_users.sh.
setup_login_alert() {   # setup_login_alert USER
    local u="$1" src="$CONFIG_DIR/usr/local/sbin/notify-login" line="session optional pam_exec.so quiet /usr/local/sbin/notify-login"
    if [[ ! -f "$src" || ! -f /etc/pam.d/sshd ]]; then
        echo "  [!] notify-login or /etc/pam.d/sshd missing - no login alert for $u"
        return 0
    fi
    install -o root -g root -m 755 "$src" /usr/local/sbin/notify-login
    touch /etc/notify-login.conf && chmod 644 /etc/notify-login.conf
    grep -qxF -- "$u" /etc/notify-login.conf || echo "$u" >> /etc/notify-login.conf
    grep -qF "pam_exec.so quiet /usr/local/sbin/notify-login" /etc/pam.d/sshd || echo "$line" >> /etc/pam.d/sshd
    echo "  Login alert: root gets an email whenever $u logs in over SSH"
}

# Emergency admin for someone else: sudo with its own password, its own SSH key, never locked by password
# ageing (it may stay unused for years and must work when it is needed), and a login alert.
# Never stripped by this script. Keep in sync with utils/migrate_users.sh.
setup_emergency_user() {   # setup_emergency_user NAME
    local u="$1"
    if ! id "$u" &>/dev/null; then
        adduser --gecos "" --disabled-password "$u"
        echo "  Created emergency admin $u. Set its password (they need it for sudo; send it to them securely):"
        passwd "$u"
    else
        echo "  Emergency admin $u exists."
    fi
    if [[ "$(passwd -S "$u" 2>/dev/null | awk '{print $2}')" != "P" ]]; then
        echo "  [!] $u has no usable password, so it cannot use sudo. Set one: sudo passwd $u"
    fi
    id -nG "$u" | tr ' ' '\n' | grep -qx sudo || usermod -aG sudo "$u"
    chage --mindays 0 --maxdays -1 --inactive -1 --expiredate -1 "$u"
    chmod 750 "/home/$u"
    install -d -o "$u" -g "$u" -m 700 "/home/$u/.ssh"
    if [[ ! -s "/home/$u/.ssh/authorized_keys" ]]; then
        echo "  [!] $u has no SSH key yet: put theirs in /home/$u/.ssh/authorized_keys (owner $u, mode 600)"
    fi
    setup_login_alert "$u"
}

# Finds rrsync (restricted rsync for SSH keys), installing it from the rsync docs when only those have it.
# Prints its path, or nothing when it is not available.
find_rrsync() {
    local f
    if command -v rrsync >/dev/null 2>&1; then command -v rrsync; return 0; fi
    for f in /usr/share/doc/rsync/scripts/rrsync /usr/share/doc/rsync/scripts/rrsync.gz; do
        [[ -f "$f" ]] || continue
        if [[ "$f" == *.gz ]]; then gzip -dc -- "$f" > /usr/local/bin/rrsync; else cp -- "$f" /usr/local/bin/rrsync; fi
        chown root:root /usr/local/bin/rrsync
        chmod 755 /usr/local/bin/rrsync
        echo /usr/local/bin/rrsync
        return 0
    done
}

mysql_root() {
    local defaults_file=$(mktemp)
    chmod 600 "$defaults_file"
    echo -e "[client]\npassword=$MYSQL_PASSWORD" > "$defaults_file"
    if mysql -u root "$@" 2>/dev/null; then
        rm -f "$defaults_file"
        return 0
    else
        mysql --defaults-extra-file="$defaults_file" -u root "$@"
        local exit_code=$?
        rm -f "$defaults_file"
        return $exit_code
    fi
}

## --- Extra MySQL/MariaDB schemas and users, mysql_native_password -------------------------------------------------

# Validators: print a message and return 1 when the value is not acceptable. Anything not matching is denied.
valid_db_schema() {
    local v="${1:-}"
    if [[ ! "$v" =~ ^[A-Za-z0-9_]{1,64}$ ]]; then
        echo "  Schema name must be 1-64 characters of letters, digits or '_'."; return 1
    fi
    case "${v,,}" in
        mysql|sys|information_schema|performance_schema|test)
            echo "  '$v' is a reserved system schema and cannot be used."; return 1 ;;
    esac
    return 0
}
valid_db_user() {
    local v="${1:-}"
    if [[ ! "$v" =~ ^[A-Za-z0-9_.-]{1,32}$ ]]; then
        echo "  User name must be 1-32 characters of letters, digits, '_', '.' or '-'."; return 1
    fi
    case "${v,,}" in
        root|healthcheck|debian-sys-maint|mysql.sys|mysql.session|mysql.infoschema|mariadb.sys|mysql)
            echo "  '$v' is a reserved account name and cannot be used."; return 1 ;;
    esac
    return 0
}
valid_db_host() {
    if [[ ! "${1:-}" =~ ^[A-Za-z0-9_.%:-]{1,60}$ ]]; then
        echo "  Host must be 1-60 characters of letters, digits, '_', '.', '%', ':' or '-'."; return 1
    fi
    return 0
}
valid_db_charset() {
    if [[ ! "${1:-}" =~ ^[a-z0-9_]{2,32}$ ]]; then
        echo "  Character set must be lowercase letters, digits or '_' (e.g. utf8mb4)."; return 1
    fi
    return 0
}

valid_le_domain() {
    local v="${1:-}"
    if (( ${#v} > 253 )) || [[ ! "$v" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z][A-Za-z0-9-]{1,62}$ ]]; then
        echo "  Enter a fully qualified domain name such as www.example.com (no wildcard, no IP address)."; return 1
    fi
    return 0
}
valid_le_email() {
    if [[ ! "${1:-}" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
        echo "  Not a valid email address."; return 1
    fi
    return 0
}
# Does the domain resolve to an address of this server? (prints what it found)
le_dns_matches() {
    local d="$1" resolved ips a
    resolved="$(getent ahosts "$d" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ' || true)"
    ips=" $(hostname -I 2>/dev/null || true) "
    echo "  $d resolves to: ${resolved:-nothing}"
    echo "  This server's addresses: ${ips# }"
    for a in $resolved; do
        if [[ "$ips" == *" $a "* ]]; then return 0; fi
    done
    return 1
}

## --- nginx https listeners behind the LiveKit stream (SNI) router ---------------------------------------------------
# With LiveKit TURN/TLS on 443, nginx's stream block owns port 443 and routes by SNI: the TURN domain goes to the TURN
# TLS terminator, everything else to the http block on 127.0.0.1:8443 with a PROXY protocol header (client address).
# Every https server of the http block must then listen there instead of on 443, or nginx cannot start.
LIVEKIT_STREAM_CONF=/etc/nginx/main.d/livekit-stream.conf
nginx_has_ipv6() {
    [[ -d /proc/sys/net/ipv6 && "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" == "0" ]]
}
# Rewrites 'listen 443 ...;' to 'listen 127.0.0.1:8443 ... proxy_protocol;' and drops '[::]:443' listeners.
# No-op unless the stream router is configured.
nginx_https_behind_stream() {
    local f="$1"
    [[ -f "$LIVEKIT_STREAM_CONF" && -f "$f" ]] || return 0
    sed -i -E -e '/^[[:space:]]*listen[[:space:]]+\[::\]:443([[:space:];])/d' \
              -e 's/^([[:space:]]*)listen[[:space:]]+(0\.0\.0\.0:)?443([[:space:]][^;]*)?;/\1listen 127.0.0.1:8443\3 proxy_protocol;/' "$f"
}
# Reverse of nginx_https_behind_stream, used when TURN/TLS on 443 is switched off again.
nginx_https_restore() {
    local f="$1" v6=""
    [[ -f "$f" ]] || return 0
    nginx_has_ipv6 && v6=y
    if [[ -n "$v6" ]]; then
        sed -i -E 's/^([[:space:]]*)listen[[:space:]]+127\.0\.0\.1:8443([^;]*)[[:space:]]+proxy_protocol;/\1listen 443\2;\n\1listen [::]:443\2;/' "$f"
    else
        sed -i -E 's/^([[:space:]]*)listen[[:space:]]+127\.0\.0\.1:8443([^;]*)[[:space:]]+proxy_protocol;/\1listen 443\2;/' "$f"
    fi
}

## --- LiveKit validators ---------------------------------------------------------------------------------------------
# Each prints a message and returns 1 when the value is not acceptable. Anything not matching is denied.
valid_ipv4() {
    local v="${1:-}" o
    [[ "$v" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || { echo "  Not an IPv4 address."; return 1; }
    for o in "${BASH_REMATCH[@]:1}"; do
        [[ "$o" =~ ^(0|[1-9][0-9]{0,2})$ ]] && (( o <= 255 )) || { echo "  Not an IPv4 address."; return 1; }
    done
    return 0
}
# A private, loopback, link-local, CGNAT or unspecified address cannot be reached by remote participants
ipv4_is_public() {
    local v="$1"
    [[ "$v" =~ ^(10\.|127\.|0\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]] && return 1
    return 0
}
valid_lk_node_ip() {
    valid_ipv4 "${1:-}" || return 1
    if ! ipv4_is_public "$1" && [[ ! "${LIVEKIT_ALLOW_PRIVATE_NODE_IP:-n}" =~ ^[Yy]$ ]]; then
        echo "  $1 is not a public address; remote participants could not reach it."
        echo "  Enter the server's public IPv4 (or set LIVEKIT_ALLOW_PRIVATE_NODE_IP=y in the .conf for a test network)."
        return 1
    fi
    return 0
}
valid_lk_port() {
    local v="${1:-}"
    [[ "$v" =~ ^[1-9][0-9]{3,4}$ ]] && (( v >= 1024 && v <= 65535 )) || { echo "  Enter a port number from 1024 to 65535."; return 1; }
    return 0
}
valid_lk_participants() {
    local v="${1:-}"
    [[ "$v" =~ ^[1-9][0-9]{0,3}$ ]] && (( v <= 1000 )) || { echo "  Enter a whole number from 1 to 1000."; return 1; }
    return 0
}
valid_python_version() {
    local v
    for v in $PYTHON_VERSIONS; do [[ "${1:-}" == "$v" ]] && return 0; done
    echo "  Choose one of: ${PYTHON_VERSIONS// /, }"; return 1
}
valid_yn() {
    [[ "${1:-}" =~ ^[YyNn]$ ]] || { echo "  Answer y or n."; return 1; }
    return 0
}
# 'none' = no webhook. Otherwise an https URL without quotes, spaces or other characters that would need escaping in YAML.
valid_lk_webhook() {
    local v="${1:-}"
    [[ "$v" == "none" ]] && return 0
    if (( ${#v} > 500 )) || [[ ! "$v" =~ ^https://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z][A-Za-z0-9-]{1,62}(:[1-9][0-9]{0,4})?(/[A-Za-z0-9._~%/?=\&+-]*)?$ ]]; then
        echo "  Enter an https:// URL on a domain name (e.g. https://cpd.example.org/api/v1/livekit/webhook), or 'none'."; return 1
    fi
    return 0
}
# 'none' = nobody may call the server API (/twirp/) from outside. Otherwise space-separated IPv4 addresses or CIDRs.
valid_lk_allow_list() {
    local v="${1:-}" a ip len
    [[ "$v" == "none" ]] && return 0
    [[ -n "${v// /}" ]] || { echo "  Enter one or more IPv4 addresses or CIDRs separated by spaces, or 'none'."; return 1; }
    for a in $v; do
        ip="${a%/*}"; len=""
        [[ "$a" == */* ]] && len="${a#*/}"
        if ! valid_ipv4 "$ip" >/dev/null; then
            echo "  '$a' is not an IPv4 address or CIDR (prefix /8 to /32)."; return 1
        fi
        if [[ "$a" == */* ]] && ! { [[ "$len" =~ ^[0-9]{1,2}$ ]] && (( len >= 8 && len <= 32 )); }; then
            echo "  '$a' is not an IPv4 address or CIDR (prefix /8 to /32)."; return 1
        fi
    done
    return 0
}

# prompt_validated VAR "prompt" VALIDATOR [default]
# Uses the value already in VAR (e.g. from the .conf file) if it passes VALIDATOR, otherwise asks until it does.
prompt_validated() {
    local varname="$1" prompt="$2" validator="$3" default="${4:-}"
    while true; do
        prompt_if_unset "$varname" "$prompt" n "$default"
        if "$validator" "${!varname}"; then
            return 0
        fi
        printf -v "$varname" '%s' ''
    done
}

# Escape a value for use inside a single-quoted SQL string (MySQL/MariaDB default sql_mode: backslash is an escape character)
sql_escape() {
    local s="${1-}"
    s="${s//\\/\\\\}"
    s="${s//\'/\\\'}"
    printf '%s' "$s"
}

# Run SQL (stdin or -e) as root over the socket with the root password. The password goes through a 0600 defaults
# file, never the command line. Returns the mysql exit code and, unlike mysql_root(), never retries without a password.
mysql_root_sql() {
    [[ -n "${MYSQL_PASSWORD:-}" ]] || { echo "  [!] No root password available — refusing to run SQL"; return 1; }
    local f rc=0 p
    f=$(mktemp) || return 1
    chmod 600 "$f"
    p="${MYSQL_PASSWORD//\\/\\\\}"
    p="${p//\"/\\\"}"
    printf '[client]\npassword="%s"\n' "$p" > "$f"
    mysql --defaults-extra-file="$f" -u root "$@" || rc=$?
    rm -f "$f"
    return "$rc"
}

# Wait until the server accepts root logins again (after a restart)
wait_for_mysql_login() {
    local i
    for i in {1..30}; do
        if echo "SELECT 1" | mysql_root_sql -N >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    return 1
}

# Re-enable the mysql_native_password plugin, which is disabled by default since MySQL 8.4 (removed in 9.0).
# Only applied to MySQL 8.4.x: on 8.0 the unknown option would stop the server from starting.
MYSQL_NATIVE_AUTH_ACTIVE=n
enable_mysql_native_password() {
    local ver cnf=/etc/mysql/mysql.conf.d/zz-mysql-native-password.cnf
    ver=$(mysqld --version 2>/dev/null | sed -n 's/.*Ver \([0-9]*\.[0-9]*\).*/\1/p' | head -n1)
    if [[ ! "$ver" =~ ^([0-9]+)\.([0-9]+)$ ]]; then
        echo "  [!] Could not determine the MySQL version — mysql_native_password NOT enabled"
        return 1
    fi
    if (( BASH_REMATCH[1] != 8 || BASH_REMATCH[2] != 4 )); then
        echo "  [!] MySQL $ver: mysql_native_password=ON is only valid for 8.4 — NOT enabled"
        return 1
    fi

    printf '# Written by ubuntu_provision.sh\n[mysqld]\nmysql_native_password=ON\n' > "$cnf"
    chmod 644 "$cnf"
    systemctl restart mysql.service || true
    if wait_for_mysql_login \
       && [[ "$(echo "SHOW VARIABLES LIKE 'mysql_native_password'" | mysql_root_sql -N | awk '{print toupper($2)}')" == "ON" ]]; then
        MYSQL_NATIVE_AUTH_ACTIVE=y
        echo "  [V] mysql_native_password=ON enabled ($cnf)"
        return 0
    fi

    echo "  [!] MySQL did not come back with mysql_native_password=ON — reverting"
    rm -f "$cnf"
    systemctl restart mysql.service || true
    wait_for_mysql_login || echo "  [!] MySQL is not accepting logins after the revert — check 'journalctl -u mysql'"
    return 1
}

# Create the extra schemas and users collected by the prompts (DB_EXTRA_*_n). $1 = mysql | mariadb
# Existing schemas and users are only dropped when DB_DROP_EXISTING=y; otherwise they are kept untouched.
create_extra_db_users() {
    local flavour="$1" i failed=0
    local schema user host charset pw eu eh epw auth grant_db sql v
    local schema_exists user_exists charset_ok

    for (( i = 1; i <= ${DB_EXTRA_COUNT:-0}; i++ )); do
        v="DB_EXTRA_SCHEMA_$i";   schema="${!v:-}"
        v="DB_EXTRA_USER_$i";     user="${!v:-}"
        v="DB_EXTRA_HOST_$i";     host="${!v:-}"
        v="DB_EXTRA_CHARSET_$i";  charset="${!v:-}"
        v="DB_EXTRA_PASSWORD_$i"; pw="${!v:-}"

        # Fail closed: a missing or invalid value skips this entry; nothing is guessed or defaulted here.
        if ! valid_db_schema "$schema" >/dev/null || ! valid_db_user "$user" >/dev/null \
           || ! valid_db_host "$host" >/dev/null || ! valid_db_charset "$charset" >/dev/null \
           || [[ ${#pw} -lt 8 ]]; then
            echo "  [!] Extra database entry $i has a missing or invalid value — skipped"
            failed=1; continue
        fi

        charset_ok=$(printf "SELECT COUNT(*) FROM information_schema.CHARACTER_SETS WHERE CHARACTER_SET_NAME='%s'" "$charset" | mysql_root_sql -N) || charset_ok=0
        if [[ "$charset_ok" != "1" ]]; then
            echo "  [!] Character set '$charset' is unknown to this server — schema '$schema' skipped"
            failed=1; continue
        fi

        eu=$(sql_escape "$user"); eh=$(sql_escape "$host"); epw=$(sql_escape "$pw")
        # GRANT ... ON db.* treats '_' as a wildcard unless escaped
        grant_db="${schema//_/\\_}"

        schema_exists=$(printf "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='%s'" "$schema" | mysql_root_sql -N) || { failed=1; continue; }
        user_exists=$(printf "SELECT COUNT(*) FROM mysql.user WHERE User='%s' AND Host='%s'" "$eu" "$eh" | mysql_root_sql -N) || { failed=1; continue; }

        sql=""
        if [[ "${DB_DROP_EXISTING:-n}" =~ ^[Yy]$ ]]; then
            [[ "$schema_exists" != "0" ]] && echo "  [!] Dropping existing schema '$schema' (DB_DROP_EXISTING=y)"
            [[ "$user_exists" != "0" ]]   && echo "  [!] Dropping existing user '$user'@'$host' (DB_DROP_EXISTING=y)"
            sql+="DROP DATABASE IF EXISTS \`${schema}\`;"$'\n'
            sql+="DROP USER IF EXISTS '${eu}'@'${eh}';"$'\n'
        else
            [[ "$schema_exists" != "0" ]] && echo "  Schema '$schema' already exists — kept, data untouched"
            [[ "$user_exists" != "0" ]]   && echo "  User '$user'@'$host' already exists — kept, password NOT changed"
        fi

        if [[ "$flavour" == "mysql" && "$MYSQL_NATIVE_AUTH_ACTIVE" == "y" ]]; then
            auth="IDENTIFIED WITH mysql_native_password BY '${epw}'"
        else
            auth="IDENTIFIED BY '${epw}'"
        fi

        sql+="CREATE USER IF NOT EXISTS '${eu}'@'${eh}' ${auth};"$'\n'
        sql+="CREATE DATABASE IF NOT EXISTS \`${schema}\` DEFAULT CHARACTER SET ${charset};"$'\n'
        sql+="GRANT CREATE, ALTER, DROP, INSERT, UPDATE, INDEX, DELETE, SELECT, LOCK TABLES, REFERENCES, CREATE VIEW, CREATE TEMPORARY TABLES ON \`${grant_db}\`.* TO '${eu}'@'${eh}';"$'\n'
        sql+="GRANT CREATE VIEW, ALTER ROUTINE, CREATE ROUTINE, EXECUTE ON \`${grant_db}\`.* TO '${eu}'@'${eh}';"$'\n'
        sql+="GRANT RELOAD ON *.* TO '${eu}'@'${eh}';"$'\n'
        sql+="GRANT ALL PRIVILEGES ON \`${grant_db}\`.* TO 'root'@'localhost' WITH GRANT OPTION;"$'\n'
        sql+="FLUSH PRIVILEGES;"$'\n'

        if printf '%s' "$sql" | mysql_root_sql; then
            echo "  [V] Schema '$schema' (${charset}) and user '$user'@'$host' ready"
        else
            echo "  [!] Creating schema '$schema' / user '$user'@'$host' FAILED"
            failed=1
        fi
    done
    return "$failed"
}

# Write config on error and abort
trap 'on_error $LINENO' ERR
trap on_ctrl_c SIGINT

# LOGGING SETUP
LOG_FILE="/var/log/ubuntu_provision_${LOCAL_HOSTNAME}_$(date +%F_%H%M%S).log"
# Use 'exec' to redirect STDOUT and STDERR through 'tee'
# This captures EVERYTHING that follows into the log file.
exec > >(tee -a "$LOG_FILE") 2>&1


## Main
## --------------------------------------------

echo "Xlvisuals Ubuntu LTS server provisioning"
echo "Provisioning started: $(date)"
echo "Logging to: $LOG_FILE"

# Detect network IP, just for logging
echo "--- 1. Detecting network parameters  ---"

# Detect network interface
# PRIMARY_INTERFACE=$(ip route | grep default | awk '{print $5}' | head -n1)
# PRIMARY_INTERFACE=$(ip route | awk '/default/ {print $5; exit}')
PRIMARY_INTERFACE=$(ip -o -4 route show to default | awk '{print $5}')
if [ -z "$PRIMARY_INTERFACE" ]; then
    echo "  [!] Error: Could not detect network interface"
    die
fi
echo "  Detected network interface: $PRIMARY_INTERFACE"


PRIMARY_IP=$(ip route get 1.1.1.1 | grep -oP 'src \K\S+')
echo "  Detected network address: $PRIMARY_IP"

# Verify we have internet. Fails on Ubuntu minimized as no iputils-ping package, fall back to python
NETWORK_OK=''
if command -v ping &>/dev/null; then
    ping -c1 -W2 1.1.1.1 &>/dev/null && NETWORK_OK=y || NETWORK_OK=n
else
    python3 -c "import socket,sys; s=socket.socket(); s.settimeout(2); s.connect(('1.1.1.1',53)); s.close(); sys.exit(0)" \
        2>/dev/null && NETWORK_OK=y || NETWORK_OK=n
fi
if [[ "$NETWORK_OK" == "n" ]]; then
    echo "  [!] Error: No internet connection"
    die
fi

echo ""
echo "--- 2. Configure new installation ---"

echo "  Determining installed python:"
case "$VERSION_ID" in 24.04) SYSTEM_PYTHON=3.12 ;; 26.04) SYSTEM_PYTHON=3.14 ;; *) SYSTEM_PYTHON="" ;; esac
PYTHON_INSTALLED=()   # offered versions that are already on this server
for PY_V in $PYTHON_VERSIONS; do
    check_file "/usr/bin/python$PY_V" PY_STATE
    [[ "$PY_STATE" == "reinstall" ]] && PYTHON_INSTALLED+=("$PY_V")
done
PROMPT_PYPY=install
[[ -n "$PYPY_PYVER" ]] && check_file "/usr/local/bin/pypy${PYPY_PYVER}" PROMPT_PYPY
echo "  Determining installed programs:"
check_file /usr/bin/weasyprint PROMPT_WEASYPRINT
check_file /usr/bin/convert PROMPT_IMAGEMAGICK

echo "  Determining installed services:"
check_service_installed nginx PROMPT_NGINX ISINSTALLED_NGINX
check_service_installed valkey-server PROMPT_VALKEY ISINSTALLED_VALKEY
check_service_installed mysql PROMPT_MYSQL ISINSTALLED_MYSQL
check_service_installed mariadb PROMPT_MARIADB ISINSTALLED_MARIADB
check_service_installed postgresql PROMPT_POSTGRESQL ISINSTALLED_POSTGRESQL
check_service_installed mosquitto PROMPT_MOSQUITTO ISINSTALLED_MOSQUITTO
check_service_installed postfix PROMPT_POSTFIX ISINSTALLED_POSTFIX
check_service_installed monit PROMPT_MONIT ISINSTALLED_MONIT
check_service_installed webmin PROMPT_WEBMIN ISINSTALLED_WEBMIN
check_service_installed grafana-server PROMPT_GRAFANA ISINSTALLED_GRAFANA
check_service_installed forgejo PROMPT_FORGEJO ISINSTALLED_FORGEJO
check_service_installed fail2ban PROMPT_FAIL2BAN ISINSTALLED_FAIL2BAN
check_service_installed auditd PROMPT_AUDITD ISINSTALLED_AUDITD
check_service_installed suricata PROMPT_SURICATA ISINSTALLED_SURICATA
check_service_installed wazuh-agent PROMPT_WAZUHAGENT ISINSTALLED_WAZUHAGENT
check_service_installed wazuh-manager PROMPT_WAZUHMANAGER ISINSTALLED_WAZUHMANAGER
check_service_installed livekit PROMPT_LIVEKIT ISINSTALLED_LIVEKIT

# Detect AppArmor state
APPARMOR_INSTALLED=n
APPARMOR_ENABLED=n
APPARMOR_CURRENT_MODE="complain"
if command -v aa-status &>/dev/null; then
    APPARMOR_INSTALLED=y
    if aa-status --enabled 2>/dev/null; then
        APPARMOR_ENABLED=y
        if aa-status 2>/dev/null | grep -q "profiles are in enforce mode"; then
            APPARMOR_CURRENT_MODE="enforce"
        else
            APPARMOR_CURRENT_MODE="complain"
        fi
    fi
fi


if [[ -f /etc/cron.daily/ufw-blocklist-ipsum && -s /etc/cron.daily/ufw-blocklist-ipsum ]]; then
    echo "- IP blocklist is already installed"
    PROMPT_IPBLOCK="reinstall"
else
    PROMPT_IPBLOCK="install"
fi


## Prompt for configuration if not using .conf
## --------------------------------------------

echo ""
echo "Configure installation options:"
if [[ "$TARGETED_RUN" == "y" ]]; then
    echo "  Targeted run (INSTALL_DEFAULT=n): whatever the config file does not name is left as it is."
    if [[ -n "$TARGETED_USERS_NEEDED" && ( -z "$USER_CREATE_APP_USER" || -z "$USER_CREATE_BACKUP_USER" || -z "$USER_CREATE_EMERGENCY_USER" ) ]]; then
        echo "  [!] The config of these steps is built from the user names:$TARGETED_USERS_NEEDED"
        echo "      Name the EXISTING web app / backup / emergency users below: a user left out can lose its access."
        echo "      To skip these questions, set the USER_* variables in the config file."
    fi
fi

## hostname
prompt_if_unset CHANGE_HOSTNAME "Would you like to change the hostname? (y/n)" n "n"
if [[ "$CHANGE_HOSTNAME" =~ ^[Yy]$ ]]; then
    while true; do
        prompt_if_unset NEW_HOSTNAME "  Enter the new hostname (current: $ORIGINAL_HOSTNAME)" n "${ORIGINAL_HOSTNAME}"
        NEW_HOSTNAME="${NEW_HOSTNAME,,}"
        # RFC 1123: dot-separated labels of a-z 0-9 and '-', each 1-63 chars, not starting/ending with '-', max 253 chars
        if [[ ${#NEW_HOSTNAME} -le 253 && "$NEW_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]]; then
            break
        fi
        NEW_HOSTNAME=''
        echo "  Invalid hostname. Use letters, digits and hyphens (dots separate domain labels)."
    done
    if [[ "$NEW_HOSTNAME" == "$ORIGINAL_HOSTNAME" ]]; then
        echo "  Hostname unchanged."
    else
        # Later prompts and generated config (Postfix, Monit, ...) must use the new name
        LOCAL_HOSTNAME="$NEW_HOSTNAME"
    fi
fi

## user
prompt_if_unset USER_CREATE_SUDO_USER "Would you like to add a new sudo user? (y/n)" n "n"
if [[ "$USER_CREATE_SUDO_USER" =~ ^[Yy]$ ]]; then
    # Interactive username host prompt
    while true; do
        #read -p "                                Enter username : " USER_SUDO_USER_USERNAME
        prompt_if_unset USER_SUDO_USER_USERNAME "Enter username" n
        echo
        if [[ ${#USER_SUDO_USER_USERNAME} -ge 4 ]]; then
            break
        fi
    done
else
    # If run via sudo, offer the current user as the default
    if [[ -n "$REAL_USER" && "$REAL_USER" != "root" ]]; then
        #read -p "Use current user '$REAL_USER' for setup?    (y/n)" USER_USE_CURRENT_USERNAME
        prompt_if_unset USER_USE_CURRENT_USERNAME "Use current user '$REAL_USER'? (y/n)" n "y"
        if [[ "$USER_USE_CURRENT_USERNAME" =~ ^[Yy]$ || -z "$USER_USE_CURRENT_USERNAME" ]]; then
            USER_SUDO_USER_USERNAME=$REAL_USER
        fi
    fi

    # Ask manually if not using sudo or not wanting current user
    if [[ -z "$USER_SUDO_USER_USERNAME" ]]; then
        while true; do
            #read -p "                  Enter existing sudo username : " USER_SUDO_USER_USERNAME
            prompt_if_unset USER_SUDO_USER_USERNAME "Enter existing sudo username" n
            if [[ ${#USER_SUDO_USER_USERNAME} -ge 4 ]]; then
                break
            fi
            echo "Username must be at least 4 characters."
        done
    fi
fi
if [[ -z "$USER_SUDO_USER_USERNAME" ]]; then
    # Final Check
    echo "  [!] Error: We need a sudo user to complete the setup."
    die
fi

## web app user and backup user (both without sudo)
# Defaults from the admin name: admin 'name-root' -> 'name' and 'name-backup'; otherwise 'admin-app' and 'admin-backup'
valid_new_username() { [[ "$1" =~ ^[a-z_][a-z0-9_-]{3,31}$ && "$1" != "root" ]]; }
USER_NAME_BASE="${USER_SUDO_USER_USERNAME%-root}"
if [[ "$USER_NAME_BASE" == "$USER_SUDO_USER_USERNAME" ]]; then APP_USER_DEFAULT="$USER_NAME_BASE-app"; else APP_USER_DEFAULT="$USER_NAME_BASE"; fi
prompt_if_unset USER_CREATE_APP_USER "Create a separate user that runs the web apps and daemons, without sudo? (y/n)" n "y"
if [[ "$USER_CREATE_APP_USER" =~ ^[Yy]$ ]]; then
    while true; do
        prompt_if_unset USER_APP_USERNAME "  Web app user name" n "$APP_USER_DEFAULT"
        if valid_new_username "$USER_APP_USERNAME" && [[ "$USER_APP_USERNAME" != "$USER_SUDO_USER_USERNAME" ]]; then
            break
        fi
        echo "  User name must be 4-32 characters (a-z 0-9 _ -) and differ from the admin user."
        USER_APP_USERNAME=""
    done
    prompt_if_unset USER_APP_ALLOW_SSH "  Allow SSH login for '$USER_APP_USERNAME'? (n = no login shell; the admin uses the alias 'app') (y/n)" n "n"
else
    USER_APP_USERNAME=""
    USER_APP_ALLOW_SSH=n
fi
prompt_if_unset USER_CREATE_BACKUP_USER "Create a backup user without sudo (backup machines log in with read-only rsync)? (y/n)" n "y"
if [[ "$USER_CREATE_BACKUP_USER" =~ ^[Yy]$ ]]; then
    while true; do
        prompt_if_unset USER_BACKUP_USERNAME "  Backup user name" n "$USER_NAME_BASE-backup"
        if valid_new_username "$USER_BACKUP_USERNAME" && [[ "$USER_BACKUP_USERNAME" != "$USER_SUDO_USER_USERNAME" \
              && "$USER_BACKUP_USERNAME" != "$USER_APP_USERNAME" ]]; then
            break
        fi
        echo "  User name must be 4-32 characters (a-z 0-9 _ -) and differ from the admin and web app users."
        USER_BACKUP_USERNAME=""
    done
    if [[ "$USER_BACKUP_USERNAME" == "$REAL_USER" ]]; then
        echo "  [!] Error: run this script as the admin user '$USER_SUDO_USER_USERNAME', not as the backup user."
        die
    fi
else
    USER_BACKUP_USERNAME=""
fi
prompt_if_unset USER_CREATE_EMERGENCY_USER "Add an emergency admin for someone else (sudo, own key, login alert)? (y/n)" n "n"
if [[ "$USER_CREATE_EMERGENCY_USER" =~ ^[Yy]$ ]]; then
    while true; do
        prompt_if_unset USER_EMERGENCY_USERNAME "  Emergency admin user name" n
        if valid_new_username "$USER_EMERGENCY_USERNAME" && [[ "$USER_EMERGENCY_USERNAME" != "$USER_SUDO_USER_USERNAME" \
              && "$USER_EMERGENCY_USERNAME" != "$USER_APP_USERNAME" && "$USER_EMERGENCY_USERNAME" != "$USER_BACKUP_USERNAME" ]]; then
            break
        fi
        echo "  User name must be 4-32 characters (a-z 0-9 _ -) and differ from the other users."
        USER_EMERGENCY_USERNAME=""
    done
else
    USER_EMERGENCY_USERNAME=""
fi
# Started by the web app user (e.g. the former single admin account): it keeps sudo and SSH for this run
if [[ -n "$USER_APP_USERNAME" && "$USER_APP_USERNAME" == "$REAL_USER" ]]; then
    APP_USER_TRANSITION=y
fi

## LVM
LVM_RESIZE_VOLUME=${LVM_RESIZE_VOLUME:-}
LVM_RESIZE_TARGET_GB=${LVM_RESIZE_TARGET_GB:-}

prompt_if_unset CONFIGURE_LVM "Would you like to configure LVM disks? (y/n)" n "n"
if [[ "$CONFIGURE_LVM" =~ ^[Yy]$ ]]; then
    # 1. Check if the logical volume exists
    # 2. Check if the Volume Group has more than 0 free space
    VG_NAME="ubuntu-vg"
    LV_PATH="/dev/ubuntu-vg/ubuntu-lv"

    if lvs "$LV_PATH" &>/dev/null; then
        LVM_FREE_SPACE=$(vgs "$VG_NAME" --noheadings -o vg_free_count | xargs)
        # Convert extents to approximate GB (assuming 4MB extents)
        LVM_FREE_GB=$(vgs "$VG_NAME" --noheadings --units g -o vg_free | xargs | tr -d 'g')

        if [ "$LVM_FREE_SPACE" -gt 0 ]; then
            echo "  LVM detected. Free space in Volume Group: ${LVM_FREE_GB}GB"
            prompt_if_unset LVM_RESIZE_VOLUME "  Resize root LVM? (y/n)" n "n"
            if [[ "$LVM_RESIZE_VOLUME" =~ ^[Yy]$ ]]; then
                prompt_if_unset LVM_RESIZE_TARGET_GB "  Enter target size in GB (or type 'all')" n "all"
            fi
        else
            echo "  LVM detected, but no free space remains in Volume Group. Skipping."
        fi
    else
        echo "  Logical Volume $LV_PATH not found (System may not use LVM). Skipping."
    fi
fi

## SWAP
ACTIVE_SWAP=''
prompt_if_unset CONFIGURE_SWAP "Would you like to configure swap space? (y/n)" n "n"
if [[ "$CONFIGURE_SWAP" =~ ^[Yy]$ ]]; then
    CURRENT_SWAP_ACTIVE=$(tail -n +2 /proc/swaps)
    if [ -z "$CURRENT_SWAP_ACTIVE" ]; then
        ACTIVE_SWAP='No'
        echo "  No active swap detected."
        prompt_if_unset CONFIGURE_SWAP "  Would you like to create a swap file? (y/n)" n "n"
        if [[ "$CONFIGURE_SWAP" =~ ^[Yy]$ ]]; then
            prompt_if_unset SWAP_SIZE_GB "  Enter swap size in GB" n "2"
        fi
    else
        ACTIVE_SWAP='Yes'
        echo "  Active swap detected. No changes."
    fi
fi

prompt_if_unset TUNE_SYSTEM "Would you like to tune the system? (y/n)" n "n"
if [[ "$TUNE_SYSTEM" =~ ^[Yy]$ ]]; then
    while true; do
        prompt_if_unset NEW_TIMEZONE "  Please enter the system timezone" n "${CURRENT_TIMEZONE}"
        if [ -n "$NEW_TIMEZONE" ] && [ -f "$ZONEINFO_DIR/$NEW_TIMEZONE" ]; then
            break
        fi
        NEW_TIMEZONE=''
        echo "  Invalid timezone. Please try again."
    done

    while true; do
        prompt_if_unset AUTO_UPDATE_DAILY_HOUR "  Hour to run apt-get update (0-23)" n "10"
        if [[ "$AUTO_UPDATE_DAILY_HOUR" =~ ^([0-9]|1[0-9]|2[0-3])$ ]]; then
            break
        fi
        AUTO_UPDATE_DAILY_HOUR=''
        echo "  Invalid hour. Please enter a number between 0 and 23."
    done
    # apt-daily (fetch) runs twice daily, 12 hours apart
    AUTO_UPDATE_DAILY_HOUR_2=$(( (AUTO_UPDATE_DAILY_HOUR + 12) % 24 ))
    while true; do
        prompt_if_unset AUTO_UPGRADE_DAILY_HOUR "  Hour to run apt-get upgrade (0-23)" n "$(( (AUTO_UPDATE_DAILY_HOUR + 1) % 24 ))"
        if [[ "$AUTO_UPGRADE_DAILY_HOUR" =~ ^([0-9]|1[0-9]|2[0-3])$ ]]; then
            break
        fi
        AUTO_UPGRADE_DAILY_HOUR=''
        echo "  Invalid hour. Please enter a number between 0 and 23."
    done
fi

prompt_if_unset UNINSTALL_PACKAGES "Would you like to uninstall packages? (y/n)" n "n"

prompt_if_unset UPDATE_PACKAGES "Would you like to update packages? (y/n)" n "n"

prompt_if_unset INSTALL_PACKAGES "Would you like to install new packages? (y/n)" n "n"

prompt_if_unset INSTALL_UFW "Would you like to configure ufw? (y/n)" n "n"

prompt_if_unset INSTALL_SSH "Would you like to configure ssh? (y/n)" n "n"

prompt_if_unset INSTALL_FONTS "Would you like to install fonts? (y/n)" n "n"
if [[ "$INSTALL_FONTS" =~ ^[Yy]$ ]]; then
    prompt_if_unset INSTALL_LIBERATION_FONTS "   Install Liberation fonts? (y/n)" n "y"
    prompt_if_unset INSTALL_FREEFONT_FONTS   "   Install GNU Freefont fonts? (y/n)" n "y"
    prompt_if_unset INSTALL_MS_FONTS         "   Install Microsoft core fonts? (y/n)" n "n"
fi

[[ "$PROMPT_WEASYPRINT" == "install" ]] && default_val="y" || default_val="n"
prompt_if_unset INSTALL_WEASYPRINT "Would you like to $PROMPT_WEASYPRINT weasyprint? (y/n)" n $default_val

[[ "$PROMPT_IMAGEMAGICK" == "install" ]] && default_val="y" || default_val="n"
prompt_if_unset INSTALL_IMAGEMAGICK "Would you like to $PROMPT_IMAGEMAGICK imagemagick? (y/n)" n $default_val

# Python: one version from PYTHON_VERSIONS
default_val="n"
PY_PRESET="${INSTALL_CPYTHON:-}"   # answered by the config file (or INSTALL_DEFAULT): that answer is final
prompt_if_unset INSTALL_CPYTHON "Would you like to install or reinstall Python ($PYTHON_VERSIONS)? (y/n)" n $default_val
if [[ ! "$INSTALL_CPYTHON" =~ ^[Yy]$ ]]; then
    # Not (re)installing: offer it again when an installed version lacks venv or pipx
    for PY_V in "${PYTHON_INSTALLED[@]}"; do
        for PKG in "python$PY_V-venv" pipx; do
            if ! dpkg-query -W -f='${Status}' "$PKG" 2>/dev/null | grep -q "install ok installed"; then
                echo "  Package $PKG is missing."
                PY_MISSING_FOR="$PY_V"
            fi
        done
    done
    if [[ -n "${PY_MISSING_FOR:-}" && -n "$PY_PRESET" ]]; then
        echo "  Not (re)installing Python $PY_MISSING_FOR (INSTALL_CPYTHON=$INSTALL_CPYTHON). Set INSTALL_CPYTHON=y to add what is missing."
    elif [[ -n "${PY_MISSING_FOR:-}" ]]; then
        INSTALL_CPYTHON=""
        prompt_if_unset INSTALL_CPYTHON "  Would you like to reinstall Python $PY_MISSING_FOR? (y/n)" n $default_val
        [[ "$INSTALL_CPYTHON" =~ ^[Yy]$ && -z "${CPYTHON_VERSION:-}" ]] && CPYTHON_VERSION="$PY_MISSING_FOR"
    fi
fi
if [[ "$INSTALL_CPYTHON" =~ ^[Yy]$ ]]; then
    # Default: the newest offered version already installed, otherwise the newest offered version
    PY_DEFAULT="${PYTHON_VERSIONS##* }"
    (( ${#PYTHON_INSTALLED[@]} > 0 )) && PY_DEFAULT="${PYTHON_INSTALLED[${#PYTHON_INSTALLED[@]}-1]}"
    prompt_validated CPYTHON_VERSION "  Python version (${PYTHON_VERSIONS// /, })" valid_python_version "$PY_DEFAULT"
    check_file "/usr/bin/python$CPYTHON_VERSION" PROMPT_CPYTHON
else
    CPYTHON_VERSION=""
    PROMPT_CPYTHON=install
fi

default_val="n"
if [[ -n "$PYPY_PYVER" ]]; then
    prompt_if_unset INSTALL_PYPY "Would you like to $PROMPT_PYPY PyPy $PYPY_PYVER? (y/n)" n $default_val
else
    echo "  [!] PYPY_FALLBACK_VERSION '${PYPY_FALLBACK_VERSION:-}' is not like pypy3.12-v8.0.1 - PyPy will NOT be installed."
    INSTALL_PYPY=n
fi

#[[ "$PROMPT_NGINX" == "install" ]] && default_val="y" || default_val="n"
default_val="n"
prompt_if_unset INSTALL_NGINX "Would you like to $PROMPT_NGINX nginx? (y/n)" n $default_val
if [[ "$INSTALL_NGINX" =~ ^[Yy]$ ]]; then
  prompt_if_unset NGINX_WORKER_PROCESSES "  nginx worker processes? ('auto' = one per CPU core)" n "auto"
  prompt_if_unset INSTALL_CORAZA "  Build the Coraza WAF module for nginx? (compiles from source, takes several minutes; NOT activated, see README) (y/n)" n "n"
fi

# Let's Encrypt certificate + placeholder site with forced http -> https (needs nginx)
INSTALL_LETSENCRYPT="${INSTALL_LETSENCRYPT:-}"
if [[ "$INSTALL_NGINX" =~ ^[Yy]$ || "$ISINSTALLED_NGINX" == "y" ]]; then
    prompt_if_unset INSTALL_LETSENCRYPT "Would you like a Let's Encrypt certificate with a placeholder nginx site and forced http->https? (y/n)" n "n"
else
    INSTALL_LETSENCRYPT=n
fi
if [[ "$INSTALL_LETSENCRYPT" =~ ^[Yy]$ ]]; then
    prompt_validated LETSENCRYPT_DOMAIN "  Domain name (must already point to this server)" valid_le_domain
    LETSENCRYPT_DOMAIN="${LETSENCRYPT_DOMAIN,,}"
    prompt_validated LETSENCRYPT_EMAIL  "  Contact email for Let's Encrypt" valid_le_email
    prompt_if_unset LETSENCRYPT_STAGING "  Use the Let's Encrypt STAGING server (test run, browsers will not trust the certificate)? (y/n)" n "n"
    if ! le_dns_matches "$LETSENCRYPT_DOMAIN"; then
        echo "  [!] The domain does not resolve to an address on this server (fine behind NAT or a proxy, fatal otherwise)."
        prompt_if_unset LETSENCRYPT_DNS_OVERRIDE "  Request the certificate anyway? (y/n)" n "n"
        if [[ ! "$LETSENCRYPT_DNS_OVERRIDE" =~ ^[Yy]$ ]]; then
            echo "  Skipping the Let's Encrypt certificate. Point the DNS record here and re-run."
            INSTALL_LETSENCRYPT=n
        fi
    fi
    if [[ "$INSTALL_LETSENCRYPT" =~ ^[Yy]$ ]]; then
        echo "  Continuing means you accept the Let's Encrypt subscriber agreement (certbot --agree-tos)."
    fi
fi

# LiveKit media server (WebRTC SFU + TURN). Needs nginx for TLS; meant for a dedicated server (see README).
INSTALL_LIVEKIT="${INSTALL_LIVEKIT:-}"
if [[ "$INSTALL_NGINX" =~ ^[Yy]$ || "$ISINSTALLED_NGINX" == "y" ]]; then
    prompt_if_unset INSTALL_LIVEKIT "Would you like to $PROMPT_LIVEKIT LiveKit (video calls; best on a dedicated server)? (y/n)" n "n"
else
    [[ "$INSTALL_LIVEKIT" =~ ^[Yy]$ ]] && echo "  [!] LiveKit needs nginx (TLS for signalling and TURN) - LiveKit will NOT be installed."
    INSTALL_LIVEKIT=n
fi
if [[ "$INSTALL_LIVEKIT" =~ ^[Yy]$ ]]; then
    prompt_validated LIVEKIT_DOMAIN "  LiveKit signalling domain, e.g. livekit.example.org (must point to this server)" valid_le_domain
    LIVEKIT_DOMAIN="${LIVEKIT_DOMAIN,,}"
    prompt_validated LIVEKIT_TURN_TLS "  Serve TURN/TLS on port 443 for participants behind strict firewalls (shares 443 with nginx by SNI)? (y/n)" valid_yn "y"
    if [[ "$LIVEKIT_TURN_TLS" =~ ^[Yy]$ ]]; then
        while true; do
            prompt_validated LIVEKIT_TURN_DOMAIN "  TURN domain, e.g. turn.example.org (must point to this server)" valid_le_domain
            LIVEKIT_TURN_DOMAIN="${LIVEKIT_TURN_DOMAIN,,}"
            [[ "$LIVEKIT_TURN_DOMAIN" != "$LIVEKIT_DOMAIN" ]] && break
            echo "  The TURN domain must differ from the signalling domain (nginx routes 443 by name)."
            LIVEKIT_TURN_DOMAIN=""
        done
    else
        LIVEKIT_TURN_DOMAIN=""
    fi
    prompt_validated LIVEKIT_LE_EMAIL "  Contact email for the Let's Encrypt certificates" valid_le_email "${LETSENCRYPT_EMAIL:-}"
    echo "  Continuing means you accept the Let's Encrypt subscriber agreement (certbot --agree-tos)."
    prompt_validated LIVEKIT_LE_STAGING "  Use the Let's Encrypt STAGING server (test run, browsers will not trust the certificates)? (y/n)" valid_yn "n"
    LK_DNS_OK=y
    for LK_D in "$LIVEKIT_DOMAIN" ${LIVEKIT_TURN_DOMAIN:+"$LIVEKIT_TURN_DOMAIN"}; do
        le_dns_matches "$LK_D" || LK_DNS_OK=n
    done
    if [[ "$LK_DNS_OK" == "n" ]]; then
        echo "  [!] A LiveKit domain does not resolve to an address on this server (fine behind NAT or a proxy, fatal otherwise)."
        prompt_validated LIVEKIT_DNS_OVERRIDE "  Request the certificates anyway? (y/n)" valid_yn "n"
        if [[ ! "$LIVEKIT_DNS_OVERRIDE" =~ ^[Yy]$ ]]; then
            echo "  Skipping LiveKit. Point the DNS records here and re-run."
            INSTALL_LIVEKIT=n
        fi
    fi
    if [[ "$INSTALL_LETSENCRYPT" =~ ^[Yy]$ && ( "${LETSENCRYPT_DOMAIN:-}" == "$LIVEKIT_DOMAIN" || "${LETSENCRYPT_DOMAIN:-}" == "${LIVEKIT_TURN_DOMAIN:-}" ) ]]; then
        echo "  [!] $LETSENCRYPT_DOMAIN is both the Let's Encrypt placeholder site and a LiveKit domain - LiveKit will NOT be installed."
        echo "      Answer 'n' to the placeholder site (LiveKit gets its own certificates) or use another domain."
        INSTALL_LIVEKIT=n
    fi
fi
if [[ "$INSTALL_LIVEKIT" =~ ^[Yy]$ ]]; then
    while true; do
        prompt_validated LIVEKIT_NODE_IP "  Public IPv4 address that participants connect to" valid_ipv4 "$PRIMARY_IP"
        if ipv4_is_public "$LIVEKIT_NODE_IP" || [[ "${LIVEKIT_ALLOW_PRIVATE_NODE_IP:-}" =~ ^[Yy]$ ]]; then
            break
        fi
        echo "  $LIVEKIT_NODE_IP is a private address: only devices on the same network can join calls."
        LIVEKIT_ALLOW_PRIVATE_NODE_IP=""
        prompt_validated LIVEKIT_ALLOW_PRIVATE_NODE_IP "  Use it anyway (test network)? (y/n)" valid_yn "n"
        [[ "$LIVEKIT_ALLOW_PRIVATE_NODE_IP" =~ ^[Yy]$ ]] && break
        LIVEKIT_NODE_IP=""   # ask for the address again
    done
    prompt_validated LIVEKIT_RTC_PORT_START "  First UDP port for media" valid_lk_port "50000"
    while true; do
        prompt_validated LIVEKIT_RTC_PORT_END "  Last UDP port for media" valid_lk_port "60000"
        (( LIVEKIT_RTC_PORT_END > LIVEKIT_RTC_PORT_START )) && break
        echo "  The last port must be higher than the first port ($LIVEKIT_RTC_PORT_START)."
        LIVEKIT_RTC_PORT_END=""
    done
    prompt_validated LIVEKIT_ROOM_MAX_PARTICIPANTS "  Maximum participants per room" valid_lk_participants "10"
    prompt_validated LIVEKIT_WEBHOOK_URL "  Webhook URL for room events (https://..., or 'none')" valid_lk_webhook "none"
    prompt_validated LIVEKIT_API_ALLOW_FROM "  IPv4 addresses/CIDRs allowed to call the server API /twirp/ (space-separated, or 'none')" valid_lk_allow_list "none"
fi

#[[ "$PROMPT_VALKEY" == "install" ]] && default_val="y" || default_val="n"
default_val="n"
prompt_if_unset INSTALL_VALKEY "Would you like to $PROMPT_VALKEY valkey? (y/n)" n $default_val
if [[ "$INSTALL_VALKEY" =~ ^[Yy]$ ]]; then
    # Valkey holds web app sessions: without a password any local process (or an SSRF bug in any service) can read or
    # forge them. Written to /etc/valkey/valkey-auth.conf (root/valkey only), never to valkey.conf.
    # Allowed characters keep the value safe in the config file and in a redis:// URL; e.g. use: openssl rand -hex 24
    while true; do
        prompt_if_unset VALKEY_PASSWORD "  Valkey password (requirepass, 16+ characters: letters, digits, . _ - ~)" secret
        if [[ "${#VALKEY_PASSWORD}" -ge 16 && "$VALKEY_PASSWORD" =~ ^[A-Za-z0-9._~-]+$ ]]; then
            break
        fi
        VALKEY_PASSWORD=''
        echo "  Password must be at least 16 characters of letters, digits, '.', '_', '-' or '~'."
    done
    # Not asked; set them in the .conf file when a server needs other values. An invalid value stops the script.
    VALKEY_SAVE="${VALKEY_SAVE:-none}"             # none = never written to disk, or save points: "3600 1 300 100 60 10000"
    VALKEY_MAXMEMORY="${VALKEY_MAXMEMORY:-100mb}"
    VALKEY_POLICY="${VALKEY_POLICY:-allkeys-lru}"  # what to drop when the memory is full
    if [[ ! "$VALKEY_SAVE" =~ ^(none|[1-9][0-9]*\ [1-9][0-9]*(\ [1-9][0-9]*\ [1-9][0-9]*)*)$ ]]; then
        echo "  [!] VALKEY_SAVE='$VALKEY_SAVE' is not 'none' or pairs of <seconds> <changes> - aborting"; die
    fi
    if [[ ! "$VALKEY_MAXMEMORY" =~ ^[1-9][0-9]*(kb|mb|gb)$ ]]; then
        echo "  [!] VALKEY_MAXMEMORY='$VALKEY_MAXMEMORY' is not a size such as 100mb - aborting"; die
    fi
    if [[ ! "$VALKEY_POLICY" =~ ^(noeviction|(allkeys|volatile)-(lru|lfu|random)|volatile-ttl)$ ]]; then
        echo "  [!] VALKEY_POLICY='$VALKEY_POLICY' is not a Valkey eviction policy - aborting"; die
    fi
fi

#if [[ "$ISINSTALLED_MYSQL" == "y" || "$ISINSTALLED_MARIADB" == "y" || "$ISINSTALLED_POSTGRESQL" == "y" ]]; then
#    default_val='n'
#else
#    default_val='y'
#fi
default_val="n"
prompt_if_unset INSTALL_MYSQL "Would you like to $PROMPT_MYSQL MySQL? (y/n)" n $default_val
if [[ "$INSTALL_MYSQL" =~ ^[Yy]$ ]]; then
    # Installing both MySQL and MariaDB is not supported. Disabling MariaDB
    INSTALL_MARIADB=n

    # Interactive Password Prompt
    while true; do
        prompt_if_unset MYSQL_PASSWORD         "  MySQL root password" secret
        if [ "${#MYSQL_PASSWORD}" -ge 4 ]; then
            break
        fi
        MYSQL_PASSWORD=''
        echo "  Password is too short. Must be at least 4 characters."

#        prompt_if_unset MYSQL_PASSWORD_CONFIRM "  MySQL root password (confirm)" secret
#        if [ "$MYSQL_PASSWORD" == "$MYSQL_PASSWORD_CONFIRM" ] && [ "${#MYSQL_PASSWORD}" -ge 4 ]; then
#            break
#        elif [ "${#MYSQL_PASSWORD}" -lt 4 ]; then
#            MYSQL_PASSWORD=''
#            MYSQL_PASSWORD_CONFIRM=''
#            echo "  Password is too short. Must be at least 4 characters."
#        else
#            MYSQL_PASSWORD=''
#            MYSQL_PASSWORD_CONFIRM=''
#            echo "  Passwords do not match. Please try again."
#        fi
    done
    # Escape for SQL, including ' " \ $
    MYSQL_PASSWORD_ESCAPED=$(printf "%s" "$MYSQL_PASSWORD" | sed "s/'/''/g")

    # Get chunk size first - pool size must be a multiple of it
    prompt_if_unset MYSQL_BUFFER_POOL_CHUNK_MB "  InnoDB buffer pool chunk size (MB)" n "128"
    MYSQL_BUFFER_POOL_MB="${MYSQL_BUFFER_POOL_MB:-}"

    # Only auto-calculate pool size if not set in conf file
    if [[ -z "$MYSQL_BUFFER_POOL_MB" ]]; then
        TOTAL_MEM_MB=$(free -m | awk '/^Mem:/ {print $2}')
        BUFFER_POOL_MB=$(( TOTAL_MEM_MB * 30 / 100 ))
        # Round down to nearest multiple of chunk size
        BUFFER_POOL_MB=$(( (BUFFER_POOL_MB / MYSQL_BUFFER_POOL_CHUNK_MB) * MYSQL_BUFFER_POOL_CHUNK_MB ))
        # Need at least one chunk
        if (( BUFFER_POOL_MB < MYSQL_BUFFER_POOL_CHUNK_MB )); then
            BUFFER_POOL_MB=$MYSQL_BUFFER_POOL_CHUNK_MB
        fi
        echo "  Available memory: ${TOTAL_MEM_MB}MB — suggested buffer pool: ${BUFFER_POOL_MB}MB"
        prompt_if_unset MYSQL_BUFFER_POOL_MB "  InnoDB buffer pool size (MB)" n "$BUFFER_POOL_MB"
    fi

    # Validate pool size is a multiple of chunk size — whether from conf or user input
    REMAINDER=$(( MYSQL_BUFFER_POOL_MB % MYSQL_BUFFER_POOL_CHUNK_MB ))
    if (( REMAINDER != 0 )); then
        CORRECTED=$(( (MYSQL_BUFFER_POOL_MB / MYSQL_BUFFER_POOL_CHUNK_MB) * MYSQL_BUFFER_POOL_CHUNK_MB ))
        echo "  Warning: buffer pool ${MYSQL_BUFFER_POOL_MB}MB is not a multiple of chunk size ${MYSQL_BUFFER_POOL_CHUNK_MB}MB — adjusting to ${CORRECTED}MB"
        MYSQL_BUFFER_POOL_MB=$CORRECTED
    fi

    prompt_if_unset MYSQL_BUFFER_POOL_INSTANCES "  InnoDB buffer pool instances (1-64)" n "1"
    prompt_if_unset MYSQL_MAX_CONNECTIONS       "  Max connections"                    n "100"
    prompt_if_unset MYSQL_LOG_BUFFER_MB         "  InnoDB log buffer size (MB)"        n "64"
    prompt_if_unset MYSQL_BINLOG_CACHE_MB       "  Binlog cache size (MB)"             n "16"
    prompt_if_unset MYSQL_JOIN_BUFFER_KB        "  Join buffer size (KB)"              n "512"
    prompt_if_unset MYSQL_SORT_BUFFER_KB        "  Sort buffer size (KB)"              n "512"
    prompt_if_unset MYSQL_READ_BUFFER_KB        "  Read buffer size (KB)"              n "128"
    prompt_if_unset MYSQL_READ_RND_BUFFER_KB    "  Read rnd buffer size (KB)"          n "1024"
fi

#if [[ "$ISINSTALLED_MYSQL" == "y" || "$ISINSTALLED_MARIADB" == "y" || "$ISINSTALLED_POSTGRESQL" == "y" ]]; then
#    default_val='n'
#else
#    default_val='y'
#fi
default_val="n"
prompt_if_unset INSTALL_MARIADB "Would you like to $PROMPT_MARIADB MariaDB? (y/n)" n  $default_val
if [[ "$INSTALL_MARIADB" =~ ^[Yy]$ ]]; then
    if [[ "$INSTALL_MYSQL" =~ ^[Yy]$ ]]; then
        echo "  Warning: Installing both MySQL and MariaDB is not supported. Skipping MariaDB."
        INSTALL_MARIADB=n
    else
        # Reuse MYSQL_ variables — MariaDB uses identical tuning parameters
        while true; do
            prompt_if_unset MYSQL_PASSWORD "  MariaDB root password" secret
            if [ "${#MYSQL_PASSWORD}" -ge 4 ]; then
                break
            fi
            MYSQL_PASSWORD=''
            echo "  Password is too short. Must be at least 4 characters."
        done
        MYSQL_PASSWORD_ESCAPED=$(printf "%s" "$MYSQL_PASSWORD" | sed "s/'/''/g")

        prompt_if_unset MYSQL_BUFFER_POOL_CHUNK_MB "  InnoDB buffer pool chunk size (MB)" n "128"
        MYSQL_BUFFER_POOL_MB="${MYSQL_BUFFER_POOL_MB:-}"
        if [[ -z "$MYSQL_BUFFER_POOL_MB" ]]; then
            TOTAL_MEM_MB=$(free -m | awk '/^Mem:/ {print $2}')
            BUFFER_POOL_MB=$(( TOTAL_MEM_MB * 30 / 100 ))
            BUFFER_POOL_MB=$(( (BUFFER_POOL_MB / MYSQL_BUFFER_POOL_CHUNK_MB) * MYSQL_BUFFER_POOL_CHUNK_MB ))
            if (( BUFFER_POOL_MB < MYSQL_BUFFER_POOL_CHUNK_MB )); then
                BUFFER_POOL_MB=$MYSQL_BUFFER_POOL_CHUNK_MB
            fi
            echo "  Available memory: ${TOTAL_MEM_MB}MB — suggested buffer pool: ${BUFFER_POOL_MB}MB"
            prompt_if_unset MYSQL_BUFFER_POOL_MB "  InnoDB buffer pool size (MB)" n "$BUFFER_POOL_MB"
        fi
        REMAINDER=$(( MYSQL_BUFFER_POOL_MB % MYSQL_BUFFER_POOL_CHUNK_MB ))
        if (( REMAINDER != 0 )); then
            CORRECTED=$(( (MYSQL_BUFFER_POOL_MB / MYSQL_BUFFER_POOL_CHUNK_MB) * MYSQL_BUFFER_POOL_CHUNK_MB ))
            echo "  Warning: buffer pool ${MYSQL_BUFFER_POOL_MB}MB is not a multiple of chunk size ${MYSQL_BUFFER_POOL_CHUNK_MB}MB — adjusting to ${CORRECTED}MB"
            MYSQL_BUFFER_POOL_MB=$CORRECTED
        fi
        prompt_if_unset MYSQL_BUFFER_POOL_INSTANCES "  InnoDB buffer pool instances (1-64)" n "1"
        prompt_if_unset MYSQL_MAX_CONNECTIONS       "  Max connections"                    n "100"
        prompt_if_unset MYSQL_LOG_BUFFER_MB         "  InnoDB log buffer size (MB)"        n "64"
        prompt_if_unset MYSQL_BINLOG_CACHE_MB       "  Binlog cache size (MB)"             n "16"
        prompt_if_unset MYSQL_JOIN_BUFFER_KB        "  Join buffer size (KB)"              n "512"
        prompt_if_unset MYSQL_SORT_BUFFER_KB        "  Sort buffer size (KB)"              n "512"
        prompt_if_unset MYSQL_READ_BUFFER_KB        "  Read buffer size (KB)"              n "128"
        prompt_if_unset MYSQL_READ_RND_BUFFER_KB    "  Read rnd buffer size (KB)"          n "1024"
    fi
fi

# mysql_native_password is disabled by default since MySQL 8.4 (the version Ubuntu 26.04 ships). Only offered there.
if [[ "$INSTALL_MYSQL" =~ ^[Yy]$ && "$VERSION_ID" == "26.04" ]]; then
    prompt_if_unset MYSQL_NATIVE_AUTH "  Add mysql_native_password=ON to the MySQL config (needed by clients that cannot use caching_sha2_password)? (y/n)" n "n"
else
    MYSQL_NATIVE_AUTH=n
fi

# Additional schemas and users (MySQL or MariaDB)
CREATE_DB_USERS="${CREATE_DB_USERS:-}"
if [[ "$INSTALL_MYSQL" =~ ^[Yy]$ || "$INSTALL_MARIADB" =~ ^[Yy]$ ]]; then
    prompt_if_unset CREATE_DB_USERS "Would you like to create additional database users and schemas? (y/n)" n "n"
else
    CREATE_DB_USERS=n
fi
DB_EXTRA_COUNT="${DB_EXTRA_COUNT:-0}"
if [[ ! "$DB_EXTRA_COUNT" =~ ^[0-9]{1,2}$ ]]; then
    echo "  [!] DB_EXTRA_COUNT='$DB_EXTRA_COUNT' is not a number (0-99) — aborting"; die
fi
if [[ "$CREATE_DB_USERS" =~ ^[Yy]$ ]]; then
    if (( DB_EXTRA_COUNT == 0 )); then
        # Nothing in the .conf file: ask for the entries
        while true; do
            if (( DB_EXTRA_COUNT > 0 )); then
                read -rp "  Create another schema and user? (y/n) [n]: " DB_MORE
                [[ "$DB_MORE" =~ ^[Yy]$ ]] || break
            fi
            DB_EXTRA_COUNT=$(( DB_EXTRA_COUNT + 1 ))
            prompt_validated "DB_EXTRA_SCHEMA_$DB_EXTRA_COUNT"  "  Schema name"                                     valid_db_schema
            prompt_validated "DB_EXTRA_USER_$DB_EXTRA_COUNT"    "  User name"                                       valid_db_user
            prompt_validated "DB_EXTRA_HOST_$DB_EXTRA_COUNT"    "  Host the user may connect from ('%' = any host)" valid_db_host "%"
            prompt_validated "DB_EXTRA_CHARSET_$DB_EXTRA_COUNT" "  Schema character set"                            valid_db_charset "utf8mb4"
        done
    fi

    for (( dbi = 1; dbi <= DB_EXTRA_COUNT; dbi++ )); do
        # Entries that came from a .conf file are validated like typed ones; invalid values are asked again
        for dbf in SCHEMA USER HOST CHARSET; do
            dbv="DB_EXTRA_${dbf}_$dbi"
            if ! "valid_db_${dbf,,}" "${!dbv:-}" >/dev/null 2>&1; then
                printf -v "$dbv" '%s' ''
                prompt_validated "$dbv" "  ${dbf,,} of extra entry $dbi" "valid_db_${dbf,,}"
            fi
        done
        # Passwords are never written to the .conf file, so they are always asked for
        dbv="DB_EXTRA_USER_$dbi"; dbu="${!dbv}"
        dbv="DB_EXTRA_PASSWORD_$dbi"
        while true; do
            prompt_if_unset "$dbv" "  Password for database user '$dbu' (min. 8 characters)" secret
            dbpw="${!dbv}"
            (( ${#dbpw} >= 8 )) && break
            printf -v "$dbv" '%s' ''
            echo "  Password is too short. Must be at least 8 characters."
        done
    done
    unset dbpw

    # Reject duplicate schemas or duplicate user@host: with DROP they would wipe an earlier entry
    for (( dbi = 1; dbi <= DB_EXTRA_COUNT; dbi++ )); do
        for (( dbj = dbi + 1; dbj <= DB_EXTRA_COUNT; dbj++ )); do
            dba="DB_EXTRA_SCHEMA_$dbi"; dbb="DB_EXTRA_SCHEMA_$dbj"
            if [[ "${!dba,,}" == "${!dbb,,}" ]]; then
                echo "  [!] Schema '${!dba}' is listed twice (entries $dbi and $dbj) — aborting"; die
            fi
            dba="DB_EXTRA_USER_$dbi"; dbb="DB_EXTRA_USER_$dbj"; dbc="DB_EXTRA_HOST_$dbi"; dbd="DB_EXTRA_HOST_$dbj"
            if [[ "${!dba}" == "${!dbb}" && "${!dbc,,}" == "${!dbd,,}" ]]; then
                echo "  [!] User '${!dba}'@'${!dbc}' is listed twice (entries $dbi and $dbj) — aborting"; die
            fi
        done
    done

    # Never drop anything unless explicitly confirmed (not stored in the .conf file)
    echo "  Existing schemas/users with these names are kept unless you allow dropping them."
    prompt_if_unset DB_DROP_EXISTING "  DROP existing schemas and users with the same names first? THIS DELETES THEIR DATA (y/n)" n "n"
else
    CREATE_DB_USERS=n
    DB_EXTRA_COUNT=0
fi

#if [[ "$ISINSTALLED_MYSQL" == "y" || "$ISINSTALLED_MARIADB" == "y" || "$ISINSTALLED_POSTGRESQL" == "y" ]]; then
#    default_val='n'
#else
#    default_val='y'
#fi
default_val="n"
prompt_if_unset INSTALL_POSTGRESQL "Would you like to $PROMPT_POSTGRESQL PostgreSQL $PG_VERSION? (y/n)" n  $default_val
if [[ "$INSTALL_POSTGRESQL" =~ ^[Yy]$ ]]; then
    # Interactive password prompt with 4-character minimum
    while true; do
        prompt_if_unset PG_PASSWORD "  PostgreSQL superuser (postgres) password" secret
        if [ "${#PG_PASSWORD}" -ge 4 ]; then
            break
        fi
        PG_PASSWORD=''
        echo "  Password is too short. Must be at least 4 characters."
    done

    prompt_if_unset PG_MAX_CONNECTIONS         "  Max connections"                        n "100"

    TOTAL_MEM_MB=$(free -m | awk '/^Mem:/ {print $2}')
    TEMP_SHARED_BUFFERS_MB=$(( TOTAL_MEM_MB * 25 / 100 ))
    TEMP_EFFECTIVE_CACHE_MB=$(( TOTAL_MEM_MB * 60 / 100 ))
    TEMP_WORK_MEM_MB=$(( (TOTAL_MEM_MB * 25 / 100) / PG_MAX_CONNECTIONS ))
    # floor of 4MB, cap at 16MB for a general web server
    if (( TEMP_WORK_MEM_MB < 4 ));  then TEMP_WORK_MEM_MB=4;  fi
    if (( TEMP_WORK_MEM_MB > 16 )); then TEMP_WORK_MEM_MB=16; fi
    TEMP_MAX_PARALLEL_WORKERS_P=$(( PROCESSOR_COUNT / 2 ))
    if (( TEMP_MAX_PARALLEL_WORKERS_P < 1 )); then TEMP_MAX_PARALLEL_WORKERS_P=1; fi

    echo "  Available memory: ${TOTAL_MEM_MB}MB, CPU cores: ${PROCESSOR_COUNT}"
    echo "  Suggested: shared_buffers=${TEMP_SHARED_BUFFERS_MB}MB, work_mem=${TEMP_WORK_MEM_MB}MB, effective_cache_size=${TEMP_EFFECTIVE_CACHE_MB}MB"

    prompt_if_unset PG_SHARED_BUFFERS_MB       "  Shared buffers (MB)"                    n "$TEMP_SHARED_BUFFERS_MB"
    prompt_if_unset PG_WORK_MEM_MB             "  Work mem (MB)"                          n "$TEMP_WORK_MEM_MB"
    prompt_if_unset PG_EFFECTIVE_CACHE_MB      "  Effective cache size (MB)"              n "$TEMP_EFFECTIVE_CACHE_MB"
    prompt_if_unset PG_MAX_WORKER_PROCESSES    "  Max worker processes (= cores)"     n "$PROCESSOR_COUNT"
    prompt_if_unset PG_MAX_PARALLEL_WORKERS    "  Max parallel workers (= cores)"     n "$PROCESSOR_COUNT"
    prompt_if_unset PG_MAX_PARALLEL_WORKERS_PG "  Max parallel workers per gather (= cores/2)" n "$TEMP_MAX_PARALLEL_WORKERS_P"
    prompt_if_unset PG_EFFECTIVE_IO_CONCURRENCY "  Effective IO concurrency (SSD=100+, HDD=1)" n "100"
else
    PG_PASSWORD=''
    PG_PASSWORD_ESCAPED=''
fi

#[[ "$PROMPT_MOSQUITTO" == "install" ]] && default_val="y" || default_val="n"
default_val="n"
prompt_if_unset INSTALL_MOSQUITTO "Would you like to $PROMPT_MOSQUITTO Mosquitto? (y/n)" n  $default_val

# POSTFIX
if [[ "$ISINSTALLED_POSTFIX" == "y" && -f /etc/postfix/main.cf ]]; then
    # Read existing Postfix config as defaults and so downstream prompts (Monit, Grafana, Forgejo)
    # can use POSTFIX_DOMAIN and POSTFIX_FROM_ADDRESS for their default From addresses
    TEMP_POSTFIX_DOMAIN="${POSTFIX_DOMAIN:-$(cat /etc/mailname 2>/dev/null || true)}"
    TEMP_POSTFIX_FROM_ADDRESS="${POSTFIX_FROM_ADDRESS:-$(awk '{print $2}' /etc/postfix/sender_canonical_maps 2>/dev/null | head -1 || true)}"
    TEMP_POSTFIX_ROOT_ALIAS="${POSTFIX_ROOT_ALIAS:-$(grep -oP '^root:\s*\K.*' /etc/aliases 2>/dev/null | head -1 | xargs || true)}"
    TEMP_POSTFIX_RELAY_HOST="${POSTFIX_RELAY_HOST:-$(postconf -h relayhost 2>/dev/null | grep -oP '(?<=\[)[^\]]+' || true)}"
    TEMP_POSTFIX_RELAY_PORT="${POSTFIX_RELAY_PORT:-$(postconf -h relayhost 2>/dev/null | grep -oP '(?<=:)\d+' || true)}"
    TEMP_POSTFIX_RELAY_USERNAME=""
    echo "Existing postfix configuration loaded"
else
    TEMP_POSTFIX_RELAY_HOST=''
    TEMP_POSTFIX_RELAY_PORT='587'
    TEMP_POSTFIX_RELAY_USERNAME=''
    TEMP_POSTFIX_RELAY_PASSWORD=''
    TEMP_POSTFIX_DOMAIN=''
    TEMP_POSTFIX_FROM_ADDRESS=''
    TEMP_POSTFIX_ROOT_ALIAS=''
fi

#[[ "$PROMPT_POSTFIX" == "install" ]] && default_val="y" || default_val="n"
default_val="n"
prompt_if_unset INSTALL_POSTFIX "Would you like to $PROMPT_POSTFIX Postfix (relay-only SMTP)? (y/n)" n  $default_val
if [[ "$INSTALL_POSTFIX" =~ ^[Yy]$ ]]; then
    prompt_if_unset POSTFIX_RELAY_HOST      "  SMTP relay host (mailserver address)"     n $TEMP_POSTFIX_RELAY_HOST
    prompt_if_unset POSTFIX_RELAY_PORT      "  SMTP relay port"                          n $TEMP_POSTFIX_RELAY_PORT
    prompt_if_unset POSTFIX_RELAY_USERNAME  "  SMTP relay username"                      n $TEMP_POSTFIX_RELAY_USERNAME
    while true; do
        prompt_if_unset POSTFIX_RELAY_PASSWORD "  SMTP relay password"                   secret
        if [ "${#POSTFIX_RELAY_PASSWORD}" -ge 4 ]; then
            break
        fi
        POSTFIX_RELAY_PASSWORD=''
        echo "  Password is too short. Must be at least 4 characters."
    done

    if [[ -n "$TEMP_POSTFIX_DOMAIN" ]]; then
        TEMP_POSTFIX_DOMAIN="${POSTFIX_RELAY_USERNAME#*@}"
    fi
    prompt_if_unset POSTFIX_DOMAIN          "  Mail domain (used in From address)"       n $TEMP_POSTFIX_DOMAIN

    if [[ -n "$TEMP_POSTFIX_FROM_ADDRESS" ]] then
        if [[ -n "$TEMP_POSTFIX_DOMAIN" ]]; then
            TEMP_POSTFIX_FROM_ADDRESS="$POSTFIX_RELAY_USERNAME"
        else
            TEMP_POSTFIX_FROM_ADDRESS="root@${POSTFIX_DOMAIN}"
        fi
    fi
    prompt_if_unset POSTFIX_FROM_ADDRESS    "  From address (e.g. root@domain.com)"      n $TEMP_POSTFIX_FROM_ADDRESS
    prompt_if_unset POSTFIX_ROOT_ALIAS      "  Forward local root mail to (root alias)"  n $POSTFIX_FROM_ADDRESS
else
    POSTFIX_RELAY_HOST="$TEMP_POSTFIX_RELAY_HOST"
    POSTFIX_RELAY_PORT="$TEMP_POSTFIX_RELAY_PORT"
    POSTFIX_RELAY_USERNAME="$TEMP_POSTFIX_RELAY_USERNAME"
    POSTFIX_RELAY_PASSWORD=''
    POSTFIX_DOMAIN="$TEMP_POSTFIX_DOMAIN"
    POSTFIX_FROM_ADDRESS="$TEMP_POSTFIX_FROM_ADDRESS"
    POSTFIX_ROOT_ALIAS="$TEMP_POSTFIX_FROM_ADDRESS"
fi

#[[ "$PROMPT_MONIT" == "install" ]] && default_val="y" || default_val="n"
default_val="n"
prompt_if_unset INSTALL_MONIT "Would you like to $PROMPT_MONIT Monit? (y/n)" n  $default_val
if [[ "$INSTALL_MONIT" =~ ^[Yy]$ ]]; then
    # allow conf file to override, fall back to hostname, never prompt
    MONIT_HOST_NAME="${MONIT_HOST_NAME:-$LOCAL_HOSTNAME}"

    if [[ "$INSTALL_POSTFIX" =~ ^[Yy]$ || "$ISINSTALLED_POSTFIX" == "y" ]]; then
        prompt_if_unset MONIT_USE_POSTFIX "  Send Monit alerts via Postfix? (y/n)" n "n"
    else
        MONIT_USE_POSTFIX="n"
    fi

    if [[ ! "$MONIT_USE_POSTFIX" =~ ^[Yy]$ ]]; then
        prompt_if_unset MONIT_MAILSERVER_HOST     "  Mail server host"       n
        prompt_if_unset MONIT_MAILSERVER_PORT     "  Mail server port"       n    "587"
        prompt_if_unset MONIT_MAILSERVER_USERNAME "  Mail server username"   n
        while true; do
            prompt_if_unset MONIT_MAILSERVER_PASSWORD "  Mail server password"   secret
            if [ "${#MONIT_MAILSERVER_PASSWORD}" -ge 4 ]; then
                break
            fi
            MONIT_MAILSERVER_PASSWORD=''
            echo "  Password is too short. Must be at least 4 characters."
        done
        prompt_if_unset MONIT_ALERT_SENDER        "  Alert sender address"   n    "$MONIT_MAILSERVER_USERNAME"
    else
        MONIT_MAILSERVER_HOST="127.0.0.1"
        MONIT_MAILSERVER_PORT="25"
        MONIT_MAILSERVER_USERNAME=""
        MONIT_MAILSERVER_PASSWORD=""
        prompt_if_unset MONIT_ALERT_SENDER        "  Alert sender address"   n    "monit@${POSTFIX_DOMAIN}"
    fi
    # No admin login any more: the web interface is a Unix socket that only root and group sudo can open (monitrc)
    POSTFIX_ROOT_ALIAS="${POSTFIX_ROOT_ALIAS:-}"
    prompt_if_unset MONIT_ALERT_RECIPIENT     "  Alert recipient address" n $POSTFIX_ROOT_ALIAS
fi

prompt_if_unset INSTALL_WEBMIN "Would you like to $PROMPT_WEBMIN Webmin? (y/n)" n "n"

#[[ "$PROMPT_GRAFANA" == "install" ]] && default_val="y" || default_val="n"
default_val="n"
prompt_if_unset INSTALL_GRAFANA "Would you like to $PROMPT_GRAFANA Grafana? (y/n)" n  $default_val
if [[ "$INSTALL_GRAFANA" =~ ^[Yy]$ ]]; then
    if [[ "$INSTALL_POSTFIX" =~ ^[Yy]$ || "$ISINSTALLED_POSTFIX" == "y" ]]; then
        prompt_if_unset GRAFANA_USE_POSTFIX "  Send Grafana alerts via Postfix? (y/n)" n "n"
    else
        GRAFANA_USE_POSTFIX="n"
    fi

    if [[ "$GRAFANA_USE_POSTFIX" =~ ^[Yy]$ ]]; then
        GRAFANA_SMTP_ENABLED="true"
        GRAFANA_SMTP_HOST="localhost"
        GRAFANA_SMTP_PORT="25"
        GRAFANA_SMTP_USER=""
        GRAFANA_SMTP_PASSWORD=""
        prompt_if_unset GRAFANA_SMTP_FROM_ADDRESS "  From address"                        n "grafana@${POSTFIX_DOMAIN}"
        prompt_if_unset GRAFANA_SMTP_FROM_NAME    "  From name"                           n "Grafana"
        GRAFANA_SMTP_EHLO_IDENTITY=""
        GRAFANA_SMTP_STARTTLS_POLICY="NoConfig"
    else
        prompt_if_unset GRAFANA_SMTP_ENABLED        "  Enable SMTP? (true/false)"           n "true"
        if [[ "$GRAFANA_SMTP_ENABLED" == "true" ]]; then
            prompt_if_unset GRAFANA_SMTP_HOST           "  SMTP host"                           n
            prompt_if_unset GRAFANA_SMTP_PORT           "  SMTP port"                           n "587"
            prompt_if_unset GRAFANA_SMTP_USER           "  SMTP username"                       n
            while true; do
                prompt_if_unset GRAFANA_SMTP_PASSWORD   "  SMTP password"                       secret
                if [ "${#GRAFANA_SMTP_PASSWORD}" -ge 4 ]; then
                    break
                fi
                GRAFANA_SMTP_PASSWORD=''
                echo "  Password is too short. Must be at least 4 characters."
            done
            prompt_if_unset GRAFANA_SMTP_FROM_ADDRESS   "  From address"                        n "$GRAFANA_SMTP_USER"
            prompt_if_unset GRAFANA_SMTP_FROM_NAME      "  From name"                           n "Grafana"
            prompt_if_unset GRAFANA_SMTP_EHLO_IDENTITY  "  EHLO identity (usually your domain)"  n "$GRAFANA_SMTP_HOST"
            prompt_if_unset GRAFANA_SMTP_STARTTLS_POLICY "  StartTLS policy (NoConfig/MandatoryStartTLS/OpportunisticStartTLS)" n "MandatoryStartTLS"
        fi
    fi
fi

#[[ "$PROMPT_FORGEJO" == "install" ]] && default_val="y" || default_val="n"
default_val="n"
prompt_if_unset INSTALL_FORGEJO "Would you like to $PROMPT_FORGEJO Forgejo? (y/n)" n  $default_val
if [[ "$INSTALL_FORGEJO" =~ ^[Yy]$ ]]; then
    if [[ "$INSTALL_GRAFANA" =~ ^[Yy]$ || "$ISINSTALLED_GRAFANA" == "y" ]]; then
        # If already set to 3000 (Grafana's port), clear it so the prompt fires
        FORGEJO_PORT="${FORGEJO_PORT:-}"
        if [[ "$FORGEJO_PORT" == "3000" ]]; then
            echo "  Warning: FORGEJO_PORT=3000 conflicts with Grafana. Resetting."
            FORGEJO_PORT=""
        fi
        prompt_if_unset FORGEJO_PORT "  Port 3000 is in use by Grafana. Enter Forgejo port" n "$FORGEJO_FALLBACK_PORT"
    else
        FORGEJO_PORT="${FORGEJO_PORT:-3000}"
    fi
    prompt_if_unset FORGEJO_DOMAIN "  Enter Forgejo domain or ip" n "$LOCAL_IP"
    # Listen address. 127.0.0.1 (default) = only through an SSH tunnel or a local reverse proxy;
    # 0.0.0.0 = every interface, then only UFW decides who can reach it. Anything not a plain IPv4 is refused.
    while true; do
        prompt_if_unset FORGEJO_HTTP_ADDR "  Forgejo listen address (127.0.0.1 = SSH tunnel / reverse proxy only, 0.0.0.0 = all interfaces)" n "127.0.0.1"
        # Octets without leading zeros (Forgejo rejects 010.0.0.1, and bash would read it as octal)
        if [[ "$FORGEJO_HTTP_ADDR" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] \
           && (( BASH_REMATCH[1] <= 255 && BASH_REMATCH[2] <= 255 && BASH_REMATCH[3] <= 255 && BASH_REMATCH[4] <= 255 )); then
            break
        fi
        echo "  '$FORGEJO_HTTP_ADDR' is not an IPv4 address."
        FORGEJO_HTTP_ADDR=""
    done

    if [[ "$INSTALL_POSTFIX" =~ ^[Yy]$ || "$ISINSTALLED_POSTFIX" == "y" ]]; then
        prompt_if_unset FORGEJO_USE_POSTFIX "  Send Forgejo mail via Postfix? (y/n)" n "n"
    else
        FORGEJO_USE_POSTFIX="n"
    fi

    if [[ "$FORGEJO_USE_POSTFIX" =~ ^[Yy]$ ]]; then
        FORGEJO_MAILER_ENABLED="true"
        FORGEJO_SMTP_PROTOCOL="smtp"
        FORGEJO_SMTP_ADDR="localhost"
        FORGEJO_SMTP_PORT="25"
        FORGEJO_SMTP_USER=""
        FORGEJO_SMTP_PASSWORD=""
        prompt_if_unset FORGEJO_SMTP_FROM "  From address"  n "forgejo@${POSTFIX_DOMAIN}"
    else
        prompt_if_unset FORGEJO_MAILER_ENABLED  "  Enable mailer? (true/false)"  n "true"
        if [[ "$FORGEJO_MAILER_ENABLED" == "true" ]]; then
            prompt_if_unset FORGEJO_SMTP_ADDR   "  SMTP host"                   n
            prompt_if_unset FORGEJO_SMTP_PORT   "  SMTP port"                   n "587"
            prompt_if_unset FORGEJO_SMTP_PROTOCOL   "  SMTP protocol"           n "smtps"
            prompt_if_unset FORGEJO_SMTP_FROM   "  From address"                n
            prompt_if_unset FORGEJO_SMTP_USER   "  SMTP username"               n
            while true; do
                prompt_if_unset FORGEJO_SMTP_PASSWORD "  SMTP password"         secret
                if [ "${#FORGEJO_SMTP_PASSWORD}" -ge 4 ]; then
                    break
                fi
                FORGEJO_SMTP_PASSWORD=''
                echo "  Password is too short. Must be at least 4 characters."
            done
        fi
    fi

    # Database configuration
    prompt_if_unset FORGEJO_DB_TYPE "  Forgejo database type (sqlite3/mysql/postgres)" n "sqlite3"
    if [[ "$FORGEJO_DB_TYPE" != "sqlite3" ]]; then
        prompt_if_unset FORGEJO_DB_NAME "  Forgejo database name" n "forgejo"
        prompt_if_unset FORGEJO_DB_USER "  Forgejo database user" n "forgejo"
        while true; do
            prompt_if_unset FORGEJO_DB_PASSWORD "  Forgejo database password" secret
            if [ "${#FORGEJO_DB_PASSWORD}" -ge 4 ]; then
                break
            fi
            FORGEJO_DB_PASSWORD=''
            echo "  Password is too short. Must be at least 4 characters."
        done
        if [[ "$FORGEJO_DB_TYPE" == "mysql" ]]; then
            FORGEJO_DB_HOST="127.0.0.1:3306"
        elif [[ "$FORGEJO_DB_TYPE" == "postgres" ]]; then
            FORGEJO_DB_HOST="127.0.0.1:5432"
        fi
    else
        FORGEJO_DB_NAME=""
        FORGEJO_DB_USER=""
        FORGEJO_DB_PASSWORD=""
        FORGEJO_DB_HOST=""
    fi

    # Admin user configuration
    while true; do
        prompt_if_unset FORGEJO_ADMIN_USERNAME "  Forgejo admin username" n "${LOCAL_HOSTNAME%%.*}"
        if [[ "$FORGEJO_ADMIN_USERNAME" == "admin" ]]; then
            echo "  'admin' is reserved by Forgejo. Please choose a different username."
            FORGEJO_ADMIN_USERNAME=""
        else
            break
        fi
    done
    while true; do
        prompt_if_unset FORGEJO_ADMIN_PASSWORD "  Forgejo admin password" secret
        if [ "${#FORGEJO_ADMIN_PASSWORD}" -ge 4 ]; then
            break
        fi
        FORGEJO_ADMIN_PASSWORD=''
        echo "  Password is too short. Must be at least 4 characters."
    done
    FORGEJO_SMTP_FROM="${FORGEJO_SMTP_FROM:-forgejo@${POSTFIX_DOMAIN:-}}"
    prompt_if_unset FORGEJO_ADMIN_EMAIL "  Forgejo admin email" n $FORGEJO_SMTP_FROM
fi
prompt_if_unset DISABLE_TX_OFFLOAD "Would you like to disable TCP transmit offloading? (y/n)" n "n"

#[[ "$PROMPT_FAIL2BAN" == "install" ]] && default_val="y" || default_val="n"
default_val="n"
prompt_if_unset INSTALL_FAIL2BAN "Would you like to $PROMPT_FAIL2BAN Fail2Ban? (y/n)" n  $default_val

#[[ "$PROMPT_AUDITD" == "install" ]] && default_val="y" || default_val="n"
default_val="n"
prompt_if_unset INSTALL_AUDITD "Would you like to $PROMPT_AUDITD auditd? (y/n)" n  $default_val

#[[ "$PROMPT_IPBLOCK" == "install" ]] && default_val="y" || default_val="n"
default_val="n"
prompt_if_unset INSTALL_IPBLOCK "Would you like to $PROMPT_IPBLOCK IP blocklist? (y/n)" n  $default_val

#[[ "$PROMPT_SURICATA" == "install" ]] && default_val="y" || default_val="n"
default_val="n"
prompt_if_unset INSTALL_SURICATA "Would you like to $PROMPT_SURICATA Suricata IDS? (y/n)" n  $default_val

# --- Wazuh Server: manager + indexer + filebeat + dashboard on this host (all-in-one) ---
# Asked before the agent so the agent can default to this host as its manager.
WZ_RAM_MB=$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)
if [[ "$ISINSTALLED_WAZUHMANAGER" == "y" ]]; then
    WZ_SERVER_QUESTION="Wazuh Server is already installed. Apply the provisioning tuning to it (heap, shards, retention, health user)? (y/n)"
else
    WZ_SERVER_QUESTION="Would you like to install Wazuh Server (manager + indexer + dashboard on this host)? (y/n)"
fi
default_val='n'
prompt_if_unset INSTALL_WAZUHMANAGER "$WZ_SERVER_QUESTION" n  $default_val
if [[ "$INSTALL_WAZUHMANAGER" =~ ^[Yy]$ ]]; then
    # Guards: a wrong guess here costs a broken SIEM, so anything not explicitly allowed means "do not install".
    if [[ "$ISINSTALLED_WAZUHMANAGER" != "y" ]]; then
        if (( WZ_RAM_MB < 7000 )); then
            echo "  [!] This host has ${WZ_RAM_MB} MB RAM. Wazuh recommends 8 GB for an all-in-one server;"
            echo "      with less, the indexer runs out of heap (circuit_breaking_exception) and the dashboard fails."
            prompt_if_unset WAZUH_SERVER_ALLOW_LOW_RAM "  Install anyway? (y/n)" n n
            if ! [[ "$WAZUH_SERVER_ALLOW_LOW_RAM" =~ ^[Yy]$ ]]; then
                echo "  Skipping Wazuh Server."
                INSTALL_WAZUHMANAGER=n
            fi
        fi
    fi
    if [[ "$INSTALL_WAZUHMANAGER" =~ ^[Yy]$ && "$ISINSTALLED_WAZUHMANAGER" != "y" && "$VERSION_ID" == "26.04" ]]; then
        echo "  [!] Wazuh officially supports Ubuntu up to 24.04; this is Ubuntu $VERSION_ID (unsupported by Wazuh)."
        prompt_if_unset WAZUH_SERVER_ALLOW_UNSUPPORTED_OS "  Install anyway? (y/n)" n n
        if ! [[ "$WAZUH_SERVER_ALLOW_UNSUPPORTED_OS" =~ ^[Yy]$ ]]; then
            echo "  Skipping Wazuh Server."
            INSTALL_WAZUHMANAGER=n
        fi
    fi
fi
if [[ "$INSTALL_WAZUHMANAGER" =~ ^[Yy]$ ]]; then
    if [[ "$ISINSTALLED_WAZUHMANAGER" != "y" ]]; then
        # Latest release as a suggestion only; if the lookup fails the user has to type a version (no silent guess).
        WZ_SERVER_LATEST=$(curl -sSL --max-time 10 \
            "https://api.github.com/repos/wazuh/wazuh/releases/latest" 2>/dev/null \
            | grep '"tag_name"' | grep -oP '[\d.]+' | head -1) || true
        prompt_if_unset WAZUH_SERVER_VERSION \
            "  Wazuh version to install (4.x, e.g. 4.14 or 4.14.9; the installer for that release stream is used)" \
            n "${WZ_SERVER_LATEST:-}"
        # Port: 443 is taken by nginx if it is (going to be) on this host
        if [[ "$INSTALL_NGINX" =~ ^[Yy]$ || "$ISINSTALLED_NGINX" == "y" ]]; then
            WZ_DASHBOARD_PORT_DEFAULT=5601
            echo "  nginx is (going to be) on this host and uses 443, so the dashboard needs another port."
        else
            WZ_DASHBOARD_PORT_DEFAULT=443
        fi
        prompt_if_unset WAZUH_DASHBOARD_PORT "  Wazuh dashboard HTTPS port" n "$WZ_DASHBOARD_PORT_DEFAULT"
        prompt_if_unset WAZUH_SERVER_HOLD_PACKAGES \
            "  Pin the Wazuh server packages with apt-mark hold so unattended upgrades cannot break them? (y/n)" n y
        prompt_if_unset WAZUH_OPEN_AGENT_PORTS "  Open UFW ports 1514/1515 (tcp) for remote Wazuh agents? (y/n)" n n
        if [[ "$WAZUH_OPEN_AGENT_PORTS" =~ ^[Yy]$ && -z "${WAZUH_AGENT_ALLOW_FROM+x}" ]]; then
            read -rp "  Restrict to this source IP/CIDR (Enter = from anywhere) : " WAZUH_AGENT_ALLOW_FROM
        fi
    fi
    prompt_if_unset WAZUH_INDEXER_HEAP_MB "  Indexer heap in MB ('auto' = half of RAM, max 31744; use a number to override)" n auto
    prompt_if_unset WAZUH_ALERTS_SHARDS "  Primary shards per new daily wazuh-alerts index (1 suits small servers)" n 1
    prompt_if_unset WAZUH_ALERTS_RETENTION_DAYS "  Delete wazuh-alerts indices after how many days? (7-3650, 0 = keep forever)" n 90
fi
: "${WAZUH_SERVER_VERSION:=}"
: "${WAZUH_DASHBOARD_PORT:=}"
: "${WAZUH_SERVER_HOLD_PACKAGES:=n}"
: "${WAZUH_OPEN_AGENT_PORTS:=n}"
: "${WAZUH_AGENT_ALLOW_FROM:=}"
: "${WAZUH_INDEXER_HEAP_MB:=}"
: "${WAZUH_ALERTS_SHARDS:=}"
: "${WAZUH_ALERTS_RETENTION_DAYS:=}"

#if [[ "$ISINSTALLED_WAZUHAGENT" == "y" ]]; then
#    default_val='n'
#else
#    default_val='y'
#fi
default_val='n'
prompt_if_unset INSTALL_WAZUHAGENT "Would you like to $PROMPT_WAZUHAGENT Wazuh Agent? (y/n)" n  $default_val
if [[ "$INSTALL_WAZUHAGENT" =~ ^[Yy]$ ]]; then
    # Interactive Manager host prompt (defaults to this host when a Wazuh Server is being set up here)
    WZ_MANAGER_DEFAULT=""
    [[ "$INSTALL_WAZUHMANAGER" =~ ^[Yy]$ ]] && WZ_MANAGER_DEFAULT="127.0.0.1"
    while true; do
        prompt_if_unset WAZUH_MANAGER "  Enter IP or Hostname of Wazuh Manager" n "$WZ_MANAGER_DEFAULT"
        if [[ ${#WAZUH_MANAGER} -ge 4 ]]; then
            break
        fi
    done

    # Fetch latest available version from Wazuh API to use as default
    WAZUH_LATEST=$(curl -sSL --max-time 10 \
        "https://api.github.com/repos/wazuh/wazuh/releases/latest" 2>/dev/null \
        | grep '"tag_name"' | grep -oP '[\d.]+' | head -1) || true
    WAZUH_LATEST="${WAZUH_LATEST:-4.12.0}"
    # Prompt for version — defaulting to latest so it can be pinned to match the manager
    prompt_if_unset WAZUH_AGENT_VERSION \
        "  Wazuh Agent version to install (must be <= manager version, latest: $WAZUH_LATEST)" \
        n "$WAZUH_LATEST"
else
    WAZUH_MANAGER=''
    WAZUH_AGENT_VERSION=''
fi

# --- Exclude services from upgrades ---
# Two separate levels, each asked per service the script manages:
#   1. Unattended only: the service goes on unattended-upgrades' Package-Blacklist ($UU_EXCLUDE_FILE).
#      The daily timer skips it; a manual 'sudo apt update && sudo apt upgrade' still upgrades it.
#   2. Pinned (apt-mark hold): skipped by unattended-upgrades AND by a plain manual 'apt upgrade'.
#      Upgrade it with 'sudo upgrade-held-packages' (lifts the hold, upgrades, holds again).
# Both levels also skip security fixes, so a mail (held-package-updates) reminds the admin when an update waits.
UU_EXCLUDE_FILE=/etc/apt/apt.conf.d/52unattended-upgrades-provision
UPG_KEYS=(NGINX VALKEY MYSQL MARIADB POSTGRESQL GRAFANA)
pkg_is_held() { apt-mark showhold 2>/dev/null | grep -qE "^$1"; }
uu_is_excluded() { [[ -f "$UU_EXCLUDE_FILE" ]] && grep -q "// $1\$" "$UU_EXCLUDE_FILE"; }   # entries carry a "// KEY" tag
upg_is_managed() { local i="INSTALL_$1" s="ISINSTALLED_$1"; [[ "${!i:-n}" =~ ^[Yy]$ || "${!s:-n}" == "y" ]]; }
upg_label() {
    case "$1" in
        NGINX) echo "Nginx" ;; VALKEY) echo "Valkey" ;; MYSQL) echo "MySQL" ;; MARIADB) echo "MariaDB" ;;
        POSTGRESQL) echo "PostgreSQL" ;; GRAFANA) echo "Grafana" ;;
    esac
}
upg_held_re() {   # regex for apt-mark showhold, used to read today's hold state
    case "$1" in
        NGINX) echo "nginx" ;; VALKEY) echo "valkey" ;; MYSQL) echo "mysql-(server|client)" ;;
        MARIADB) echo "mariadb-(server|client)" ;; POSTGRESQL) echo "postgresql-($PG_VERSION|client-$PG_VERSION)" ;;
        GRAFANA) echo "grafana" ;;
    esac
}
UPG_MANAGED=()
for UPG_KEY in "${UPG_KEYS[@]}"; do upg_is_managed "$UPG_KEY" && UPG_MANAGED+=("$UPG_KEY"); done

# Targeted run without any setting for a level: keep today's exclusions / holds, do not ask. This must not become 'n':
# 'n' clears the exclusion list and lifts the holds in step 49b.
UU_KEEP=n; HLD_KEEP=n
if [[ "$TARGETED_RUN" == "y" ]]; then
    UU_KEEP=y; HLD_KEEP=y
    [[ -n "${EXCLUDE_UNATTENDED:-}" ]] && UU_KEEP=n
    [[ -n "${PIN_PACKAGES:-}" ]] && HLD_KEEP=n
    for UPG_KEY in "${UPG_KEYS[@]}"; do
        UPG_VAR="EXCLUDE_UNATTENDED_$UPG_KEY"; [[ -n "${!UPG_VAR:-}" ]] && UU_KEEP=n
        UPG_VAR="HOLD_$UPG_KEY";               [[ -n "${!UPG_VAR:-}" ]] && HLD_KEEP=n
    done
fi

if [[ ${#UPG_MANAGED[@]} -gt 0 && "$UU_KEEP" == "n" ]]; then
    # Each question defaults to today's state (or what the config file presets), so pressing Enter changes nothing.
    default_val=n
    for UPG_KEY in "${UPG_MANAGED[@]}"; do
        UPG_VAR="EXCLUDE_UNATTENDED_$UPG_KEY"
        if uu_is_excluded "$UPG_KEY" || [[ "${!UPG_VAR:-n}" =~ ^[Yy]$ ]]; then default_val=y; fi
    done
    prompt_if_unset EXCLUDE_UNATTENDED "Do you want to exclude packages from automatic (unattended) upgrades? (y/n)" n $default_val
    if [[ "$EXCLUDE_UNATTENDED" =~ ^[Yy]$ ]]; then
        echo "  Excluded services are skipped by the daily unattended upgrade (security fixes too)."
        echo "  'sudo apt update && sudo apt upgrade' still upgrades them."
        for UPG_KEY in "${UPG_MANAGED[@]}"; do
            uu_is_excluded "$UPG_KEY" && default_val=y || default_val=n
            prompt_if_unset "EXCLUDE_UNATTENDED_$UPG_KEY" "  Exclude $(upg_label "$UPG_KEY") from unattended upgrades? (y/n)" n $default_val
        done
    fi
fi

if [[ ${#UPG_MANAGED[@]} -gt 0 && "$HLD_KEEP" == "n" ]]; then
    default_val=n
    for UPG_KEY in "${UPG_MANAGED[@]}"; do
        UPG_VAR="HOLD_$UPG_KEY"
        if pkg_is_held "$(upg_held_re "$UPG_KEY")" || [[ "${!UPG_VAR:-n}" =~ ^[Yy]$ ]]; then default_val=y; fi
    done
    prompt_if_unset PIN_PACKAGES "Do you want to exclude packages from manual upgrades (pin)? (y/n)" n $default_val
    if [[ "$PIN_PACKAGES" =~ ^[Yy]$ ]]; then
        echo "  Pinned services (apt-mark hold) are skipped by unattended upgrades AND by 'apt upgrade'."
        echo "  Upgrade them with: sudo upgrade-held-packages   (you get a mail when an update is available)"
        for UPG_KEY in "${UPG_MANAGED[@]}"; do
            pkg_is_held "$(upg_held_re "$UPG_KEY")" && default_val=y || default_val=n
            prompt_if_unset "HOLD_$UPG_KEY" "  Pin $(upg_label "$UPG_KEY")? (y/n)" n $default_val
        done
    fi
fi
# When kept, the variables stay empty, so a config file saved by this run does not turn "keep" into "clear".
if [[ "$UU_KEEP" == "y" ]];  then EXCLUDE_UNATTENDED=''; else : "${EXCLUDE_UNATTENDED:=n}"; fi
if [[ "$HLD_KEEP" == "y" ]]; then PIN_PACKAGES='';       else : "${PIN_PACKAGES:=n}"; fi
# Everything not asked about is 'n': not installed here, or the overall question was answered n.
# Step 49b then takes it off the exclusion list / lifts its hold, and says so.
HLD_ANY=n
for UPG_KEY in "${UPG_KEYS[@]}"; do
    for UPG_VAR in "EXCLUDE_UNATTENDED_$UPG_KEY" "HOLD_$UPG_KEY"; do
        if [[ ( "$UPG_VAR" == EXCLUDE_* && "$UU_KEEP" == "y" ) || ( "$UPG_VAR" == HOLD_* && "$HLD_KEEP" == "y" ) ]]; then
            printf -v "$UPG_VAR" ''
        elif ! upg_is_managed "$UPG_KEY"; then
            printf -v "$UPG_VAR" 'n'
        elif [[ "$UPG_VAR" == EXCLUDE_* && ! "$EXCLUDE_UNATTENDED" =~ ^[Yy]$ ]] || [[ "$UPG_VAR" == HOLD_* && ! "$PIN_PACKAGES" =~ ^[Yy]$ ]]; then
            [[ "${!UPG_VAR:-n}" =~ ^[Yy]$ ]] && echo "  [!] $UPG_VAR=y ignored: the overall question for it was answered n"
            printf -v "$UPG_VAR" 'n'
        elif [[ -z "${!UPG_VAR:-}" ]]; then
            printf -v "$UPG_VAR" 'n'
        fi
        [[ "${!UPG_VAR}" =~ ^[Yy]$ ]] && HLD_ANY=y
    done
done
# Wazuh packages are held as well (agent always, server if chosen), so the same mail covers them.
if [[ "$HLD_ANY" == "y" || "$INSTALL_WAZUHAGENT" =~ ^[Yy]$ || "$INSTALL_WAZUHMANAGER" =~ ^[Yy]$ ]]; then
    echo "  Excluded and pinned packages miss security fixes from unattended-upgrades - so an admin mail is important."
    if ! [[ "$INSTALL_POSTFIX" =~ ^[Yy]$ || "$ISINSTALLED_POSTFIX" == "y" ]]; then
        echo "  [!] Postfix is not installed/selected: without a working 'mail' command the notice only goes to the journal."
    fi
    prompt_if_unset HELD_UPDATE_MAIL_TO "  Mail address for update notices about excluded and pinned packages" n "${POSTFIX_ROOT_ALIAS:-${MONIT_ALERT_RECIPIENT:-root}}"
    prompt_if_unset HELD_UPDATE_REMINDER_DAYS "  Repeat the notice every N days while an update is pending (0 = only for new versions)" n 7
    if ! [[ "$HELD_UPDATE_MAIL_TO" =~ ^[A-Za-z0-9._%+-]+(@[A-Za-z0-9.-]+\.[A-Za-z]{2,})?$ ]]; then
        echo "  [!] '$HELD_UPDATE_MAIL_TO' is not a valid mail address - no held-package notices will be configured."
        HELD_UPDATE_MAIL_TO=''
    fi
    [[ "$HELD_UPDATE_REMINDER_DAYS" =~ ^[0-9]{1,3}$ ]] || HELD_UPDATE_REMINDER_DAYS=7
fi
: "${HELD_UPDATE_MAIL_TO:=}"
: "${HELD_UPDATE_REMINDER_DAYS:=7}"

prompt_if_unset CONFIGURE_APPARMOR "Would you like to configure AppArmor? (y/n)" n "n"
if [[ "$CONFIGURE_APPARMOR" =~ ^[Yy]$ ]]; then
    echo "  AppArmor status: installed=$APPARMOR_INSTALLED, enabled=$APPARMOR_ENABLED, mode=$APPARMOR_CURRENT_MODE"
    prompt_if_unset APPARMOR_ENABLE "  Enable AppArmor? (y/n)" n "n"
    prompt_if_unset APPARMOR_ENFORCE "  Set profiles to enforce mode? (y/n)" n "$( [[ "$APPARMOR_CURRENT_MODE" == "enforce" ]] && echo y || echo n )"
fi

prompt_if_unset CONFIGURE_MODULEJAIL "Blacklist unused kernel modules using modulejail? (y/n)" n "n"

# Detect current Ubuntu Pro attachment status for use in the prompt
echo "Detecting current Ubuntu Pro attachment status ..."
UBUNTU_PRO_ATTACHED="n"
if pro status --format json 2>/dev/null | grep -q '"attached": true'; then
    UBUNTU_PRO_ATTACHED="y"
fi

if [[ "$UBUNTU_PRO_ATTACHED" == "y" ]]; then
    echo "  Ubuntu Pro: already attached — no token needed"
    CONFIGURE_UBUNTU_PRO="y"
    UBUNTU_PRO_TOKEN=""
else
    prompt_if_unset CONFIGURE_UBUNTU_PRO "Would you like to attach Ubuntu Pro? (y/n)" n "n"
    if [[ "$CONFIGURE_UBUNTU_PRO" =~ ^[Yy]$ ]]; then
        prompt_if_unset UBUNTU_PRO_TOKEN "  Ubuntu Pro token" secret
    fi
fi

prompt_if_unset CONFIGURE_CIS_HARDENING "Would you like to apply CIS Level 1 hardening? (y/n)" n "n"

prompt_if_unset CONFIGURE_EGRESS "Would you like to limit outbound connections of the service users (egress-limits)? (y/n)" n "y"
if [[ "$CONFIGURE_EGRESS" =~ ^[Yy]$ ]]; then
    if [[ -f /etc/egress-limits.conf ]]; then
        echo "  /etc/egress-limits.conf exists: it is kept as it is (its 'mode' line decides)."
        : "${EGRESS_MODE:=keep}"
    fi
    while true; do
        prompt_if_unset EGRESS_MODE "  Start in 'log' mode (only log what would be blocked) or 'enforce'? (log/enforce)" n "log"
        [[ "$EGRESS_MODE" =~ ^(log|enforce|keep)$ ]] && break
        EGRESS_MODE=''; echo "  Please enter log or enforce."
    done
fi

prompt_if_unset CREATE_HEALTHSCRIPT "Would you like to create and run the Health Check script? (y/n)" n "y"

echo "Configuration complete."


SSH_HARDENED_CONF="/etc/ssh/sshd_config.d/01-$USER_SUDO_USER_USERNAME-hardened.conf"

## Print Configuration
## --------------------------------------------
echo ""
echo ""
echo "-- Configuration settings --"
echo "Add sudo user?               : $USER_CREATE_SUDO_USER"
if [[ "$USER_CREATE_SUDO_USER" =~ ^[Yy]$ ]]; then
  echo "  new username               : $USER_SUDO_USER_USERNAME"
else
  echo "  existing username          : $USER_SUDO_USER_USERNAME"
fi
echo "Web app user (no sudo)       : ${USER_APP_USERNAME:-none}${USER_APP_USERNAME:+  (SSH login: $USER_APP_ALLOW_SSH)}"
echo "Backup user (no sudo)        : ${USER_BACKUP_USERNAME:-none}${USER_BACKUP_USERNAME:+  (SSH: read-only rsync only)}"
echo "Emergency admin              : ${USER_EMERGENCY_USERNAME:-none}${USER_EMERGENCY_USERNAME:+  (sudo, never locked by password ageing, login alert)}"
if [[ "$APP_USER_TRANSITION" == "y" ]]; then
  echo "  [!] This run was started by '$USER_APP_USERNAME': it keeps sudo and SSH until you run this again as '$USER_SUDO_USER_USERNAME'."
fi
echo "Change hostname?             : $CHANGE_HOSTNAME"
if [[ "$CHANGE_HOSTNAME" =~ ^[Yy]$ ]]; then
  echo "  Current hostname           : $ORIGINAL_HOSTNAME"
  echo "  New hostname               : $NEW_HOSTNAME"
fi
echo "Configure LVM disks?         : $CONFIGURE_LVM"
if [[ "$CONFIGURE_LVM" =~ ^[Yy]$ ]]; then
  echo "  Resize LVM?                : ${LVM_RESIZE_VOLUME:-n}"
  if [[ "$LVM_RESIZE_VOLUME" =~ ^[Yy]$ ]]; then
    echo "  LVM target GB              : ${LVM_RESIZE_TARGET_GB:-all}"
  fi
fi
echo "Configure swap space?        : $CONFIGURE_SWAP"
if [[ "$CONFIGURE_SWAP" =~ ^[Yy]$ && "$ACTIVE_SWAP" == "No" ]]; then
  echo "  Swap size (GB)             : ${SWAP_SIZE_GB:-2}"
fi
echo "Tune system?                 : $TUNE_SYSTEM"
if [[ "$TUNE_SYSTEM" =~ ^[Yy]$ ]]; then
  echo "  Current timezone           : $CURRENT_TIMEZONE"
  if [[ -n "$NEW_TIMEZONE" && "$NEW_TIMEZONE" != "$CURRENT_TIMEZONE" ]]; then
      echo "  New timezone               : $NEW_TIMEZONE"
  fi
  echo "  apt update hour            : $AUTO_UPDATE_DAILY_HOUR and $AUTO_UPDATE_DAILY_HOUR_2 (twice daily)"
  echo "  apt upgrade hour           : $AUTO_UPGRADE_DAILY_HOUR"
fi
echo "Uninstall extra packages?    : $UNINSTALL_PACKAGES"
echo "Update installed packages?   : $UPDATE_PACKAGES"
echo "Install admin packages?      : $INSTALL_PACKAGES"
echo "Install ufw?                 : $INSTALL_UFW"
echo "Install ssh?                 : $INSTALL_SSH"
echo "  SSH overwrite file         : $SSH_HARDENED_CONF"
echo "Install fonts?               : $INSTALL_FONTS"
if [[ "$INSTALL_FONTS" =~ ^[Yy]$ ]]; then
  echo "  Install Liberation fonts?  : $INSTALL_LIBERATION_FONTS"
  echo "  Install Freefont fonts?    : $INSTALL_FREEFONT_FONTS"
  echo "  Install MS core fonts?     : $INSTALL_MS_FONTS"
fi
echo "Install weasyprint?          : $INSTALL_WEASYPRINT"
echo "Install imagemagick?         : $INSTALL_IMAGEMAGICK"
echo "Install Python?              : $INSTALL_CPYTHON${CPYTHON_VERSION:+ ($CPYTHON_VERSION)}"
echo "Install PyPy ${PYPY_PYVER:-?}?           : $INSTALL_PYPY"
echo "Install nginx?               : $INSTALL_NGINX"
if [[ "$INSTALL_NGINX" =~ ^[Yy]$ ]]; then
  echo "    nginx worker processes   : $NGINX_WORKER_PROCESSES"
  echo "    Build Coraza WAF module  : ${INSTALL_CORAZA:-n}"
fi
echo "Let's Encrypt certificate?   : ${INSTALL_LETSENCRYPT:-n}"
if [[ "${INSTALL_LETSENCRYPT:-n}" =~ ^[Yy]$ ]]; then
  echo "    Domain                   : $LETSENCRYPT_DOMAIN"
  echo "    Contact email            : $LETSENCRYPT_EMAIL"
  echo "    Staging server           : $LETSENCRYPT_STAGING"
fi
echo "Install LiveKit?             : ${INSTALL_LIVEKIT:-n}"
if [[ "${INSTALL_LIVEKIT:-n}" =~ ^[Yy]$ ]]; then
  echo "    Signalling domain        : $LIVEKIT_DOMAIN (wss://, port 443)"
  if [[ "$LIVEKIT_TURN_TLS" =~ ^[Yy]$ ]]; then
    echo "    TURN/TLS domain          : $LIVEKIT_TURN_DOMAIN (port 443, routed by nginx stream/SNI)"
  else
    echo "    TURN/TLS                 : off (TURN/UDP 3478 only)"
  fi
  echo "    Public IPv4              : $LIVEKIT_NODE_IP"
  echo "    Media ports              : $LIVEKIT_RTC_PORT_START-$LIVEKIT_RTC_PORT_END/udp, 7881/tcp, TURN 3478/udp"
  echo "    Max participants / room  : $LIVEKIT_ROOM_MAX_PARTICIPANTS"
  echo "    Webhook URL              : $LIVEKIT_WEBHOOK_URL"
  echo "    Server API (/twirp/) from: $LIVEKIT_API_ALLOW_FROM"
  echo "    Let's Encrypt email      : $LIVEKIT_LE_EMAIL (staging: $LIVEKIT_LE_STAGING)"
fi
echo "Install valkey?              : $INSTALL_VALKEY"
if [[ "$INSTALL_VALKEY" =~ ^[Yy]$ ]]; then
  echo "  Valkey password            : (set, ${#VALKEY_PASSWORD} characters)"
  echo "  Memory / when full         : $VALKEY_MAXMEMORY, $VALKEY_POLICY"
  echo "  Written to disk            : $VALKEY_SAVE"
fi
echo "Install MySQL?               : $INSTALL_MYSQL"
if [[ "$INSTALL_MYSQL" =~ ^[Yy]$ ]]; then
  echo "  Buffer pool chunk MB       : $MYSQL_BUFFER_POOL_CHUNK_MB"
  echo "  Buffer pool MB             : $MYSQL_BUFFER_POOL_MB"
  echo "  Buffer pool instances      : $MYSQL_BUFFER_POOL_INSTANCES"
  echo "  Max connections            : $MYSQL_MAX_CONNECTIONS"
  echo "  Log buffer MB              : $MYSQL_LOG_BUFFER_MB"
  echo "  Binlog cache MB            : $MYSQL_BINLOG_CACHE_MB"
  echo "  Join buffer KB             : $MYSQL_JOIN_BUFFER_KB"
  echo "  Sort buffer KB             : $MYSQL_SORT_BUFFER_KB"
  echo "  Read buffer KB             : $MYSQL_READ_BUFFER_KB"
  echo "  Read rnd buffer KB         : $MYSQL_READ_RND_BUFFER_KB"
fi
if [[ "$INSTALL_MYSQL" =~ ^[Yy]$ && "$VERSION_ID" == "26.04" ]]; then
  echo "  mysql_native_password=ON   : $MYSQL_NATIVE_AUTH"
fi
echo "Create extra DB users/schemas: $CREATE_DB_USERS"
if [[ "$CREATE_DB_USERS" =~ ^[Yy]$ ]]; then
  for (( dbi = 1; dbi <= DB_EXTRA_COUNT; dbi++ )); do
    dba="DB_EXTRA_SCHEMA_$dbi"; dbb="DB_EXTRA_USER_$dbi"; dbc="DB_EXTRA_HOST_$dbi"; dbd="DB_EXTRA_CHARSET_$dbi"
    echo "  Schema ${!dba} (${!dbd}), user '${!dbb}'@'${!dbc}'"
  done
  echo "  Drop existing first        : ${DB_DROP_EXISTING:-n}"
fi
echo "Install MariaDB?             : $INSTALL_MARIADB"
if [[ "$INSTALL_MARIADB" =~ ^[Yy]$ ]]; then
  echo "  Buffer pool chunk MB       : $MYSQL_BUFFER_POOL_CHUNK_MB"
  echo "  Buffer pool MB             : $MYSQL_BUFFER_POOL_MB"
  echo "  Buffer pool instances      : $MYSQL_BUFFER_POOL_INSTANCES"
  echo "  Max connections            : $MYSQL_MAX_CONNECTIONS"
  echo "  Log buffer MB              : $MYSQL_LOG_BUFFER_MB"
  echo "  Binlog cache MB            : $MYSQL_BINLOG_CACHE_MB"
  echo "  Join buffer KB             : $MYSQL_JOIN_BUFFER_KB"
  echo "  Sort buffer KB             : $MYSQL_SORT_BUFFER_KB"
  echo "  Read buffer KB             : $MYSQL_READ_BUFFER_KB"
  echo "  Read rnd buffer KB         : $MYSQL_READ_RND_BUFFER_KB"
fi
echo "Install PostgreSQL?          : $INSTALL_POSTGRESQL"
if [[ "$INSTALL_POSTGRESQL" =~ ^[Yy]$ ]]; then
  echo "  Max connections            : $PG_MAX_CONNECTIONS"
  echo "  Shared buffers MB          : $PG_SHARED_BUFFERS_MB"
  echo "  Work mem MB                : $PG_WORK_MEM_MB"
  echo "  Effective cache MB         : $PG_EFFECTIVE_CACHE_MB"
  echo "  Max worker processes       : $PG_MAX_WORKER_PROCESSES"
  echo "  Max parallel workers       : $PG_MAX_PARALLEL_WORKERS"
  echo "  Max parallel w/gather      : $PG_MAX_PARALLEL_WORKERS_PG"
  echo "  Effective IO concurr.      : $PG_EFFECTIVE_IO_CONCURRENCY"
  echo "  Superuser password         : ********"
fi
echo "Install Mosquitto?           : $INSTALL_MOSQUITTO"
echo "Install Postfix?             : $INSTALL_POSTFIX"
if [[ "$INSTALL_POSTFIX" =~ ^[Yy]$ ]]; then
  echo "  Relay host                 : $POSTFIX_RELAY_HOST:$POSTFIX_RELAY_PORT"
  echo "  Relay username             : $POSTFIX_RELAY_USERNAME"
  echo "  Relay password             : ********"
  echo "  Mail domain                : $POSTFIX_DOMAIN"
  echo "  From address               : $POSTFIX_FROM_ADDRESS"
  echo "  Root alias                 : $POSTFIX_ROOT_ALIAS"
fi
echo "Install Monit?               : $INSTALL_MONIT"
if [[ "$INSTALL_MONIT" =~ ^[Yy]$ ]]; then
  echo "  Monit host name            : $MONIT_HOST_NAME"
  if [[ "$MONIT_USE_POSTFIX" =~ ^[Yy]$ ]]; then
    echo "  Mail via               : Postfix (127.0.0.1:25)"
  else
    echo "  Mail server host         : $MONIT_MAILSERVER_HOST"
    echo "  Mail server port         : $MONIT_MAILSERVER_PORT"
    echo "  Mail server username     : $MONIT_MAILSERVER_USERNAME"
    echo "  Mail server password     : ********"
  fi
  echo "  Alert sender               : $MONIT_ALERT_SENDER"
  echo "  Alert recipient            : $MONIT_ALERT_RECIPIENT"
fi
echo "Install Webmin?              : $INSTALL_WEBMIN"
echo "Install Grafana?             : $INSTALL_GRAFANA"
if [[ "$INSTALL_GRAFANA" =~ ^[Yy]$ ]]; then
  echo "  Random secret              : ********"

  if [[ "$GRAFANA_USE_POSTFIX" =~ ^[Yy]$ ]]; then
    echo "  Mail via                 : Postfix (localhost:25)"
    echo "  From address               : $GRAFANA_SMTP_FROM_ADDRESS"
    echo "  From name                  : $GRAFANA_SMTP_FROM_NAME"
  else
    echo "  SMTP enabled             : $GRAFANA_SMTP_ENABLED"
    if [[ "$GRAFANA_SMTP_ENABLED" == "true" ]]; then
      echo "  SMTP host                : $GRAFANA_SMTP_HOST"
      echo "  SMTP port                : $GRAFANA_SMTP_PORT"
      echo "  SMTP user                : $GRAFANA_SMTP_USER"
      echo "  SMTP password            : ********"
      echo "  From address             : $GRAFANA_SMTP_FROM_ADDRESS"
      echo "  From name                : $GRAFANA_SMTP_FROM_NAME"
      echo "  EHLO identity            : $GRAFANA_SMTP_EHLO_IDENTITY"
      echo "  StartTLS policy          : $GRAFANA_SMTP_STARTTLS_POLICY"
    fi
  fi
fi
echo "Install Forgejo?             : $INSTALL_FORGEJO"
if [[ "$INSTALL_FORGEJO" =~ ^[Yy]$ ]]; then
  echo "  Forgejo domain/ip          : $FORGEJO_DOMAIN"
  echo "  Forgejo port               : $FORGEJO_PORT"
  echo "  Forgejo listen address     : $FORGEJO_HTTP_ADDR"
  echo "  Database type              : $FORGEJO_DB_TYPE"
  if [[ "$FORGEJO_DB_TYPE" != "sqlite3" ]]; then
    echo "  Database name              : $FORGEJO_DB_NAME"
    echo "  Database user              : $FORGEJO_DB_USER"
    echo "  Database host              : $FORGEJO_DB_HOST"
    echo "  Database password          : ********"
  fi
  echo "  Admin username             : $FORGEJO_ADMIN_USERNAME"
  echo "  Admin password             : ********"
  echo "  Admin email                : $FORGEJO_ADMIN_EMAIL"
  if [[ "$FORGEJO_USE_POSTFIX" =~ ^[Yy]$ ]]; then
    echo "  Mail via                 : Postfix (localhost:25)"
    echo "  From address               : $FORGEJO_SMTP_FROM"
  else
    echo "  Mailer enabled             : $FORGEJO_MAILER_ENABLED"
    if [[ "$FORGEJO_MAILER_ENABLED" == "true" ]]; then
      echo "  SMTP host                  : $FORGEJO_SMTP_ADDR"
      echo "  SMTP port                  : $FORGEJO_SMTP_PORT"
      echo "  SMTP protocol              : $FORGEJO_SMTP_PROTOCOL"
      echo "  From address               : $FORGEJO_SMTP_FROM"
      echo "  SMTP user                  : $FORGEJO_SMTP_USER"
      echo "  SMTP password              : ********"
    fi
  fi
fi
echo "Disable TX offloading?       : $DISABLE_TX_OFFLOAD"
if [[ "$DISABLE_TX_OFFLOAD" =~ ^[Yy]$ ]]; then
  echo "  Interface                  : $PRIMARY_INTERFACE"
fi
echo "Install Fail2Ban?            : $INSTALL_FAIL2BAN"
echo "Install auditd?              : $INSTALL_AUDITD"
echo "Install IP blocklist?        : $INSTALL_IPBLOCK"
echo "Install Suricata IDS?        : $INSTALL_SURICATA"
echo "Install Wazuh Server?        : $INSTALL_WAZUHMANAGER"
if [[ "$INSTALL_WAZUHMANAGER" =~ ^[Yy]$ ]]; then
  if [[ "$ISINSTALLED_WAZUHMANAGER" == "y" ]]; then
    echo "  Already installed          : tuning only, installer is not run"
  else
    echo "  Wazuh version              : $WAZUH_SERVER_VERSION"
    echo "  Dashboard HTTPS port       : $WAZUH_DASHBOARD_PORT"
    echo "  Pin packages (apt hold)    : $WAZUH_SERVER_HOLD_PACKAGES"
    echo "  Open agent ports 1514/1515 : $WAZUH_OPEN_AGENT_PORTS${WAZUH_AGENT_ALLOW_FROM:+ (from $WAZUH_AGENT_ALLOW_FROM)}"
  fi
  echo "  Indexer heap (MB)          : $WAZUH_INDEXER_HEAP_MB"
  echo "  Shards per new alert index : $WAZUH_ALERTS_SHARDS"
  echo "  Alert retention (days)     : $WAZUH_ALERTS_RETENTION_DAYS"
fi
echo "Install Wazuh Agent?         : $INSTALL_WAZUHAGENT"
if [[ "$INSTALL_WAZUHAGENT" =~ ^[Yy]$ ]]; then
  echo "  Wazuh Manager              : $WAZUH_MANAGER"
  echo "  Wazuh Agent version        : $WAZUH_AGENT_VERSION"
fi
if [[ "$UU_KEEP" == "y" ]]; then
  echo "Exclude from unattended?     : unchanged"
else
  echo "Exclude from unattended?     : nginx=$EXCLUDE_UNATTENDED_NGINX valkey=$EXCLUDE_UNATTENDED_VALKEY mysql=$EXCLUDE_UNATTENDED_MYSQL mariadb=$EXCLUDE_UNATTENDED_MARIADB postgresql=$EXCLUDE_UNATTENDED_POSTGRESQL grafana=$EXCLUDE_UNATTENDED_GRAFANA"
fi
if [[ "$HLD_KEEP" == "y" ]]; then
  echo "Pin (also no manual upgrade)?: unchanged"
else
  echo "Pin (also no manual upgrade)?: nginx=$HOLD_NGINX valkey=$HOLD_VALKEY mysql=$HOLD_MYSQL mariadb=$HOLD_MARIADB postgresql=$HOLD_POSTGRESQL grafana=$HOLD_GRAFANA"
fi
if [[ -n "$HELD_UPDATE_MAIL_TO" ]]; then
  echo "  Notify about updates       : $HELD_UPDATE_MAIL_TO (reminder every $HELD_UPDATE_REMINDER_DAYS days, 0 = new versions only)"
fi
echo "Configure AppArmor?          : $CONFIGURE_APPARMOR"
if [[ "$CONFIGURE_APPARMOR" =~ ^[Yy]$ ]]; then
  echo "  Enable AppArmor            : $APPARMOR_ENABLE"
  echo "  Enforce mode               : $APPARMOR_ENFORCE"
fi
echo "Configure modulejail?        : $CONFIGURE_MODULEJAIL"
echo "Attach Ubuntu Pro?           : $CONFIGURE_UBUNTU_PRO"
if [[ "$UBUNTU_PRO_ATTACHED" == "y" ]]; then
  echo "  (already attached)"
elif [[ "$CONFIGURE_UBUNTU_PRO" =~ ^[Yy]$ ]]; then
  echo "  Token                      : [provided]"
fi
echo "Time sync with chrony?       : $CONFIGURE_TIME_SYNC"
echo "Apply CIS Level 1 hardening? : $CONFIGURE_CIS_HARDENING"
echo "Limit outbound connections?  : $CONFIGURE_EGRESS${EGRESS_MODE:+ (mode: $EGRESS_MODE)}"
echo "Create and run Health Check? : $CREATE_HEALTHSCRIPT"
echo ""
save_config

echo ""

if [[ "${FORCE_APPLY:-}" =~ ^[Yy]$ ]]; then
    echo "Proceed with installation confirmed by FORCE_APPLY variable."
else
    while true; do
        read -rp "Configuration printed above. Proceed with installation? (y/n) " CONFIRM_APPLY

        case "$CONFIRM_APPLY" in
            [Yy]*)
                # If yes, break the loop and continue the script
                break
                ;;
            [Nn]*)
                echo "Aborted by user."
                exit 0
                ;;
            *)
                echo "Invalid input. Please enter 'y' for yes or 'n' for no."
                ;;
        esac
    done
fi

echo ""
echo "--- 3. Preparation ---"

# Is any variable whose name matches the regex answered y/Y? Not 'set | grep -q': grep stops at the first match, 'set' then
# dies of SIGPIPE, and with pipefail that reads as "nothing selected" - at random, and step 48 (config files) is skipped.
any_selected() {   # any_selected NAME_REGEX
    local v
    for v in $(compgen -v | grep -E "$1" || true); do
        [[ "${!v:-}" =~ ^[Yy]$ ]] && return 0
    done
    return 1
}
ANY_INSTALL_SET=
if any_selected '^INSTALL_'; then
    ANY_INSTALL_SET=y
fi
ANY_CONFIGURE_SET=
if any_selected '^CONFIGURE_'; then
    ANY_CONFIGURE_SET=y
fi
ANY_INSTALL_OR_CONFIGURE_SET=
if any_selected '^(INSTALL_|CONFIGURE_)'; then
    ANY_INSTALL_OR_CONFIGURE_SET=y
fi

if [[ "$ANY_INSTALL_SET" =~ ^[Yy]$ ]]; then
    echo ""
    echo "--- Stopping unattended upgrades ---"
    stop_autoupdate
fi

if [[ "$ANY_INSTALL_OR_CONFIGURE_SET" =~ ^[Yy]$ ]]; then
    echo "--- Backup current configuration ---"
    BACKUP_SCRIPT="$(dirname "$(readlink -f "$0")")/ubuntu_backup_config.sh"
    if [[ -f "$BACKUP_SCRIPT" ]]; then
        bash "$BACKUP_SCRIPT" "${ORIGINAL_HOSTNAME}_pre-apply"
        echo "  Pre-apply configuration backup complete."
    else
        echo "  Warning: ubuntu_backup_config.sh not found alongside this script, skipping backup."
    fi
fi

## Apply settings
## --------------------------------------------

echo ""
echo "--- 3b. Change hostname ---"
if [[ "$CHANGE_HOSTNAME" =~ ^[Yy]$ && -n "$NEW_HOSTNAME" && "$NEW_HOSTNAME" != "$ORIGINAL_HOSTNAME" ]]; then
    hostnamectl set-hostname "$NEW_HOSTNAME"
    # Keep the local 127.0.1.1 entry in /etc/hosts in step so sudo and local lookups still resolve
    if [[ "$NEW_HOSTNAME" == *.* ]]; then
        HOSTS_LINE="127.0.1.1 $NEW_HOSTNAME ${NEW_HOSTNAME%%.*}"
    else
        HOSTS_LINE="127.0.1.1 $NEW_HOSTNAME"
    fi
    if grep -qE '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
        sed -i -E "s/^127\.0\.1\.1[[:space:]].*/$HOSTS_LINE/" /etc/hosts
    else
        echo "$HOSTS_LINE" >> /etc/hosts
    fi
    LOCAL_HOSTNAME="$NEW_HOSTNAME"
    echo "  Hostname changed from $ORIGINAL_HOSTNAME to $NEW_HOSTNAME."
    echo "  /etc/hosts entry: $HOSTS_LINE"
else
    echo "  Skipping hostname change."
fi

echo ""
echo "--- 4. Create/update user ---"
if [[ "$USER_CREATE_SUDO_USER" =~ ^[Yy]$ ]]; then
    if ! id "$USER_SUDO_USER_USERNAME" &>/dev/null; then
        echo "  Creating user $USER_SUDO_USER_USERNAME."
        adduser --gecos "" --disabled-password "$USER_SUDO_USER_USERNAME"
        echo "  Created user $USER_SUDO_USER_USERNAME"
        echo ""
        echo "  Setting system password for user: $USER_SUDO_USER_USERNAME"
        passwd $USER_SUDO_USER_USERNAME
        usermod -aG sudo $USER_SUDO_USER_USERNAME
        usermod -a -G adm $USER_SUDO_USER_USERNAME
        chmod 750 /home/$USER_SUDO_USER_USERNAME
    else
        echo "  User $USER_SUDO_USER_USERNAME exists."
    fi
else
    echo "  Skipping new sudo user."
fi
if [[ -n "$USER_SUDO_USER_USERNAME" ]]; then
    if ! id -nG "$USER_SUDO_USER_USERNAME" | grep -qw "sudo"; then
        echo "  Adding user $USER_SUDO_USER_USERNAME to group sudo"
        usermod -a -G sudo "$USER_SUDO_USER_USERNAME"
    fi
    if ! id -nG "$USER_SUDO_USER_USERNAME" | grep -qw "adm"; then
        echo "  Adding user $USER_SUDO_USER_USERNAME to group adm"
        usermod -a -G adm "$USER_SUDO_USER_USERNAME"
    fi
    echo "  Setting home folder permissions for user $USER_SUDO_USER_USERNAME to 750"
    chmod 750 /home/$USER_SUDO_USER_USERNAME
fi
if [[ -n "$USER_APP_USERNAME" ]]; then
    echo "  Web app user (no sudo): $USER_APP_USERNAME"
    APP_USER_IS_NEW=n
    id "$USER_APP_USERNAME" &>/dev/null || APP_USER_IS_NEW=y
    setup_nosudo_user "$USER_APP_USERNAME" 750
    if [[ "$APP_USER_IS_NEW" == "y" && ! "$USER_APP_ALLOW_SSH" =~ ^[Yy]$ ]]; then
        usermod -s /usr/sbin/nologin "$USER_APP_USERNAME"
        echo "  $USER_APP_USERNAME has no login shell (no SSH login)"
    fi
    # Not while the web app user runs this itself: it still needs its shell
    [[ "$APP_USER_TRANSITION" == "y" ]] || report_app_shell "$USER_APP_USERNAME" "$USER_APP_ALLOW_SSH"
    setup_app_alias "$USER_SUDO_USER_USERNAME" "$USER_APP_USERNAME"
fi
if [[ -n "$USER_BACKUP_USERNAME" ]]; then
    echo "  Backup user (no sudo): $USER_BACKUP_USERNAME"
    setup_nosudo_user "$USER_BACKUP_USERNAME" 700
    install -d -o "$USER_BACKUP_USERNAME" -g "$USER_BACKUP_USERNAME" -m 700 "/home/$USER_BACKUP_USERNAME/.ssh"
fi
if [[ -n "$USER_EMERGENCY_USERNAME" ]]; then
    echo "  Emergency admin: $USER_EMERGENCY_USERNAME"
    setup_emergency_user "$USER_EMERGENCY_USERNAME"
fi
if [[ -n "$USER_APP_USERNAME" && -n "$USER_BACKUP_USERNAME" ]]; then
    # The backup user reads web app folders through ACLs (grant-backup-read), never through the web app group
    command -v setfacl >/dev/null 2>&1 || apt_install acl || true
    if command -v setfacl >/dev/null 2>&1 && [[ -f "$CONFIG_DIR/usr/local/sbin/grant-backup-read" ]]; then
        install -o root -g root -m 755 "$CONFIG_DIR/usr/local/sbin/grant-backup-read" /usr/local/sbin/grant-backup-read
        sed -i "s|%%USER_APP_USERNAME%%|$USER_APP_USERNAME|g; s|%%USER_BACKUP_USERNAME%%|$USER_BACKUP_USERNAME|g" \
            /usr/local/sbin/grant-backup-read
        setfacl -m "u:$USER_BACKUP_USERNAME:x" "/home/$USER_APP_USERNAME"   # pass through only, no listing
        echo "  Installed /usr/local/sbin/grant-backup-read (run it once per web app folder)"
        # Hourly re-apply, so files created later are readable too (no default ACLs: they would override umask)
        if [[ -f "$CONFIG_DIR/etc/systemd/system/grant-backup-read.timer" ]]; then
            install -o root -g root -m 644 "$CONFIG_DIR/etc/systemd/system/grant-backup-read.service" \
                "$CONFIG_DIR/etc/systemd/system/grant-backup-read.timer" /etc/systemd/system/
            systemctl daemon-reload || true
            systemctl enable --now grant-backup-read.timer || echo "  [!] Could not enable grant-backup-read.timer"
        fi
    else
        echo "  [!] setfacl or grant-backup-read missing: the backup user cannot read the web app folders yet"
    fi
fi

echo ""
echo "--- 5. Configure LVM disks ---"
if [[ "$CONFIGURE_LVM" =~ ^[Yy]$ ]]; then
    # 1. Check if the logical volume exists
    # 2. Check if the Volume Group has more than 0 free space
    VG_NAME="ubuntu-vg"
    LV_PATH="/dev/ubuntu-vg/ubuntu-lv"

    if lvs "$LV_PATH" &>/dev/null; then
        LVM_FREE_SPACE=$(vgs "$VG_NAME" --noheadings -o vg_free_count | xargs)
        # Convert extents to approximate GB (assuming 4MB extents)
        LVM_FREE_GB=$(vgs "$VG_NAME" --noheadings --units g -o vg_free | xargs | tr -d 'g')

        if [ "$LVM_FREE_SPACE" -gt 0 ]; then
            echo "  LVM detected. Free space in Volume Group: ${LVM_FREE_GB}GB"
            prompt_if_unset LVM_RESIZE_VOLUME "Resize root LVM? (y/n)" n "n"
            if [[ "$LVM_RESIZE_VOLUME" =~ ^[Yy]$ ]]; then
                prompt_if_unset LVM_RESIZE_TARGET_GB "Enter target size in GB (or type 'all')" n "all"

                if [ "$LVM_RESIZE_TARGET_GB" == "all" ]; then
                    lvextend -l +100%FREE "$LV_PATH"
                else
                    lvextend -L "${LVM_RESIZE_TARGET_GB}G" "$LV_PATH"
                fi
                resize2fs "$LV_PATH"
            fi

        else
            echo "  LVM detected, but no free space remains in Volume Group. Skipping."
        fi
    else
        echo "  Logical Volume $LV_PATH not found (System may not use LVM). Skipping."
    fi
else
    echo "  Skipping LVM configuration."
fi


echo ""
echo "--- 6. Configure Swap Space ---"
if [[ "$CONFIGURE_SWAP" =~ ^[Yy]$ ]]; then
    # 1. Check if swap is currently active (via /proc/swaps)
    # We ignore the header line; if the output is empty, no swap is active.
    CURRENT_SWAP_ACTIVE=$(tail -n +2 /proc/swaps)

    if [ -z "$CURRENT_SWAP_ACTIVE" ]; then
        echo "  No active swap detected."
        prompt_if_unset CONFIGURE_SWAP "Would you like to create a swap file? (y/n)" n "all"

        if [[ "$CONFIGURE_SWAP" =~ ^[Yy]$ ]]; then
            # Ask for size with a sensible default
            prompt_if_unset SWAP_SIZE_GB "Enter swap size in GB" n "2"

            # Define the path (using /swapfile as per your original script)
            SWAP_PATH="/swapfile"

            if [ ! -f "$SWAP_PATH" ]; then
                echo "  Creating ${SWAP_SIZE_GB}GB swap file at $SWAP_PATH..."
                # fallocate is faster, dd is the fallback
                fallocate -l "${SWAP_SIZE_GB}G" "$SWAP_PATH" || dd if=/dev/zero of="$SWAP_PATH" bs=1M count=$((SWAP_SIZE_GB * 1024))

                chmod 600 "$SWAP_PATH"
                mkswap "$SWAP_PATH"
                swapon "$SWAP_PATH"

                # Append to fstab if not already there
                if ! grep -q "$SWAP_PATH" /etc/fstab; then
                    echo "$SWAP_PATH none swap sw 0 0" >> /etc/fstab
                fi
                echo "  Swap file created and activated."
            else
                echo "  A file exists at $SWAP_PATH but is not active. Please check manually."
            fi
        fi
    else
        echo "  Active swap detected. Skipping swap creation."
        swapon --show
    fi
else
    echo "  Skipping swap configuration."
fi


echo ""
echo "--- 7. Uninstall unneeded packages ---"
if [[ "$UNINSTALL_PACKAGES" =~ ^[Yy]$ ]]; then
    apt-get purge -y --auto-remove modemmanager udisks2 apport bluetooth bluez snapd snapd-core || true

    # Cleanup leftover config packages
    # sudo apt-get autoremove -y ; sudo apt-get -y purge $(dpkg --list | grep ^rc | awk '{ print $2; }')
    mapfile -t RC_PACKAGES < <(dpkg --list | awk '/^rc/ {print $2}')
    if [ ${#RC_PACKAGES[@]} -gt 0 ]; then
        echo "  Purging leftover configuration packages: ${RC_PACKAGES[*]}"
        apt-get purge -y "${RC_PACKAGES[@]}" || true
    else
        echo "  No leftover config packages found."
    fi
    apt-get autoremove -y || true
else
    echo "  Skipping uninstall."
fi


echo ""
echo "--- 8. Update/Upgrade system packages ---"
# Remove any CISOfy Lynis repo files — Lynis is now installed via direct .deb download
# so this repo is never needed. Remove unconditionally to clean up any leftovers
# from previous runs that used the repo-based approach.
rm -f /etc/apt/sources.list.d/cisofy-lynis.list \
      /etc/apt/keyrings/cisofy-lynis.gpg 2>/dev/null || true

if [[ "$UPDATE_PACKAGES" =~ ^[Yy]$ ]]; then
    wait_for_apt
    echo "  Updating packages ..."
    apt-get update
    echo "  Upgrading packages ..."
    apt-get -y full-upgrade
elif [[ "$ANY_INSTALL_SET" =~ ^[Yy]$ ]]; then
    # update, but not ugprade
    wait_for_apt
    echo "  Updating packages ..."
    apt-get update
    echo "  Skipping upgrade ..."
else
    echo "  Skipping update and upgrade."
fi


echo ""
echo "--- 9. Install recommended tools ---"
if [[ "$INSTALL_PACKAGES" =~ ^[Yy]$ ]]; then
    wait_for_apt
    apt_install apt-file apt-show-versions apt-utils age arping btop ca-certificates curl debsums dnsutils \
          git git-lfs gnupg gnupg2 gpg iftop iotop iputils-ping jq lsb-release lsof mc micro mtr nano \
          ncdu ne needrestart net-tools nethogs nload nmap sqlite3 p7zip-full rsync sed socat sysstat \
          tmux traceroute tree speedtest-cli unattended-upgrades unzip update-notifier-common vim \
          vim-gui-common vnstat wget zip ethtool
    apt-file update

    # vnstat: lightweight per-interface traffic accounting (used by the health check)
    if systemctl list-unit-files vnstat.service 2>/dev/null | grep -q vnstat.service; then
        systemctl enable --now vnstat.service || echo "  [!] Warning: vnstat service failed to start"
    fi

    if [[ "$(systemd-detect-virt)" == "none" ]]; then
        echo "  Bare metal detected. Installing smartmontools"
        apt_install smartmontools || true
    else
        echo "  Running in $(systemd-detect-virt). Skipping smartmontools installation."
    fi
else
    echo "  Skipping tools installation."
fi


echo ""
echo "--- 9b. Install Lynis (security auditing tool) ---"
# Install by downloading the .deb directly from CISOfy — no repo added to sources.list.d,
# so subsequent apt-get update calls in this script are never affected.
# Falls back to the Ubuntu universe package if the download fails.
# Runs when INSTALL_PACKAGES=y, or when Lynis is already installed (to keep it current).
LYNIS_ALREADY_INSTALLED=$(command -v lynis &>/dev/null && echo "y" || echo "n")
LYNIS_INSTALLED=n

# Clean up any stale CISOfy repo files left by a previous run of this script
rm -f /etc/apt/sources.list.d/cisofy-lynis.list \
      /etc/apt/keyrings/cisofy-lynis.gpg 2>/dev/null || true

if [[ "$INSTALL_PACKAGES" =~ ^[Yy]$ || "$LYNIS_ALREADY_INSTALLED" == "y" ]]; then

    # Fetch latest version from CISOfy API
    LYNIS_LATEST=$(curl -fsSL --max-time 10 \
        "https://api.github.com/repos/CISOfy/lynis/releases/latest" 2>/dev/null \
        | grep -oP '(?<="tag_name": ")\d+\.\d+\.\d+' || true)

    if [[ -n "$LYNIS_LATEST" ]]; then
        echo "  Latest Lynis version: $LYNIS_LATEST"
        LYNIS_DEB_URL="https://packages.cisofy.com/community/lynis/deb/pool/main/l/lynis/lynis_${LYNIS_LATEST}_all.deb"
        LYNIS_DEB_TMP=$(mktemp /tmp/lynis-XXXXXX.deb)

        if curl -fsSL --max-time 60 "$LYNIS_DEB_URL" -o "$LYNIS_DEB_TMP" 2>/dev/null \
            && [[ -s "$LYNIS_DEB_TMP" ]] \
            && file "$LYNIS_DEB_TMP" | grep -q "Debian binary package"; then
            echo "  Installing Lynis $LYNIS_LATEST from CISOfy ..."
            dpkg -i "$LYNIS_DEB_TMP" 2>/dev/null && LYNIS_INSTALLED=y
            rm -f "$LYNIS_DEB_TMP"
        else
            rm -f "$LYNIS_DEB_TMP"
            echo "  [!] Could not download Lynis .deb from CISOfy — falling back to Ubuntu universe."
        fi
    else
        echo "  [!] Could not determine latest Lynis version — falling back to Ubuntu universe."
    fi

    # Fallback to universe if CISOfy download failed
    if [[ "$LYNIS_INSTALLED" == "n" ]]; then
        echo "  Installing Lynis from Ubuntu universe ..."
        if apt_install lynis; then
            LYNIS_INSTALLED=y
            echo "  [!] Note: Ubuntu universe package may be older than the current CISOfy release."
        else
            echo "  [!] Lynis installation failed from both CISOfy and Ubuntu universe."
        fi
    fi

    if [[ "$LYNIS_INSTALLED" == "y" ]]; then
        echo "  [V] Lynis installed: $(lynis show version 2>/dev/null || echo 'version unknown')"
        echo ""
        echo "  To run a security audit:"
        echo "    sudo lynis audit system"
        echo ""
        echo "  Note: Lynis is not a CIS benchmark scanner. For a CIS score see the Ubuntu Pro step."
        echo ""
        echo "  Reports are saved to /var/log/lynis.log and /var/log/lynis-report.dat"
        echo "  Show the score (hardening index):"
        echo "    sudo grep hardening_index /var/log/lynis-report.dat"
        echo "  Show warnings and suggestions:"
        echo "    sudo grep -E '^(warning|suggestion)\[\]' /var/log/lynis-report.dat"
        echo "  Details on a finding:  sudo lynis show details TEST-ID"
    fi
else
    echo "  Skipping Lynis (not requested and not currently installed)."
fi

echo ""
echo "--- 9c. Time synchronisation (chrony) ---"
# chrony compares its sources and ignores one that disagrees with the majority. systemd-timesyncd follows one server at
# a time and never compares. Fresh 26.04 has chrony (with authenticated time, NTS); 24.04, and servers upgraded from it,
# have timesyncd. Which one is there decides, not the Ubuntu version.
CHRONY_CONF_FILES=(/etc/chrony/chrony.conf /etc/chrony/conf.d/*.conf /etc/chrony/sources.d/*.sources /run/chrony-dhcp/*.sources)
# Number of time sources in the chrony config (a pool counts as its maxsources, 4 if not given)
chrony_configured_sources() {
    local f; local -a files=()
    for f in "$@"; do [[ -f "$f" ]] && files+=("$f"); done
    [[ ${#files[@]} -gt 0 ]] || { echo 0; return 0; }
    awk '{ d = tolower($1) }
         d == "server" || d == "peer" || d == "refclock" { n++ }
         d == "pool" { m = 4; for (i = 3; i < NF; i++) if (tolower($i) == "maxsources") m = $(i + 1); n += m }
         END { print n + 0 }' "${files[@]}"
}
OTHER_TIME_DAEMON=""
for pkg in ntpsec ntp openntpd ntpd-rs; do
    [[ "$(dpkg-query -W -f '${db:Status-Status}' "$pkg" 2>/dev/null || true)" == "installed" ]] && OTHER_TIME_DAEMON="$pkg"
done
if [[ ! "$CONFIGURE_TIME_SYNC" =~ ^[Yy]$ ]]; then
    echo "  Skipping time synchronisation (CONFIGURE_TIME_SYNC=$CONFIGURE_TIME_SYNC)."
elif systemd-detect-virt --container --quiet; then
    echo "  Running in a container ($(systemd-detect-virt --container || true)): the host sets the clock. Nothing to do."
elif [[ -n "$OTHER_TIME_DAEMON" ]]; then
    echo "  [!] $OTHER_TIME_DAEMON is installed: left as it is. To use chrony: sudo apt install chrony (replaces it)"
else
    if ! command -v chronyd >/dev/null 2>&1; then
        echo "  Installing chrony (replaces systemd-timesyncd)"
        wait_for_apt
        apt-get update || true      # step 8 skips it when only CONFIGURE_ options are selected
        apt_install chrony || true
    fi
    if ! command -v chronyd >/dev/null 2>&1; then
        echo "  [!] Warning: chrony is not installed - time synchronisation is unchanged"
    else
        # Never move the clock on the word of one server. Ubuntu's sources stay as they are. With fewer than 3 sources
        # configured (someone's own config) this could stop the clock from being corrected at all: then only a warning.
        CHRONY_DROPIN=/etc/chrony/conf.d/50-minsources.conf
        CHRONY_SOURCES=$(chrony_configured_sources "${CHRONY_CONF_FILES[@]}")
        if [[ "$CHRONY_SOURCES" -lt 3 ]]; then
            echo "  [!] Warning: only $CHRONY_SOURCES time source(s) in /etc/chrony: a wrong server cannot be recognised."
            echo "      Use at least 4 (in /etc/chrony/sources.d/), then run this step again. 'minsources 2' NOT set."
            rm -f "$CHRONY_DROPIN"
        else
            mkdir -p /etc/chrony/conf.d
            printf '%s\n' "# Written by ubuntu_provision.sh: at least two sources must agree before the clock is changed" \
                "minsources 2" > "$CHRONY_DROPIN"
            chmod 644 "$CHRONY_DROPIN"
            CHRONY_PARSED=$(chronyd -p -f /etc/chrony/chrony.conf 2>&1) || CHRONY_PARSED=""
            if grep -qx 'minsources 2' <<< "$CHRONY_PARSED"; then
                echo "  [V] $CHRONY_SOURCES time sources configured; two must agree before the clock is changed"
            else
                rm -f "$CHRONY_DROPIN"
                echo "  [!] Warning: chrony does not accept or read $CHRONY_DROPIN: removed. Check: sudo chronyd -p"
            fi
        fi
        # Written by earlier versions of this script for timesyncd; nothing reads it any more
        rm -f /etc/systemd/timesyncd.conf.d/cis.conf
        rmdir /etc/systemd/timesyncd.conf.d 2>/dev/null || true
        systemctl enable --quiet chrony.service || true
        if systemctl restart chrony.service; then
            echo "  Waiting for the first synchronisation (at most a minute) ..."
            if chronyc waitsync 30 0 0 2 >/dev/null 2>&1; then
                echo "  [V] Clock synchronised. Sources: $(chronyc -c -n sources 2>/dev/null | awk -F, '$2 ~ /^[*+-]$/ {u++} END {print u + 0 " usable of " NR}')"
            else
                echo "  [!] Warning: chrony has not synchronised. The provider's firewall must allow outbound UDP 123 and,"
                echo "      for authenticated time (NTS, the default on 26.04), TCP 4460. Not switched to unauthenticated time."
                echo "      Check: chronyc -n sources; chronyc -n authdata"
            fi
        else
            echo "  [!] Warning: chrony failed to start: journalctl -u chrony"
        fi
    fi
fi


echo ""
echo "--- 10. Install and configure ufw firewall ---"
if [[ "$INSTALL_UFW" =~ ^[Yy]$ ]]; then
    wait_for_apt
    if apt_install ufw rsyslog; then
        ufw default allow outgoing
        ufw default deny incoming
        ufw allow 22/tcp
        if [[ "$INSTALL_NGINX" =~ ^[Yy]$ ]]; then
            ufw allow 80/tcp
            ufw allow 443/tcp
        fi
        ufw --force enable
        # Copy and configure the rsyslog UFW log filter
        if [[ -f "$CONFIG_DIR/etc/rsyslog.d/20-ufw.conf" ]]; then
            mkdir -p /etc/rsyslog.d
            cp "$CONFIG_DIR/etc/rsyslog.d/20-ufw.conf" /etc/rsyslog.d/20-ufw.conf
            sed -i 's/#& stop/\& stop/' /etc/rsyslog.d/20-ufw.conf
        fi
        systemctl restart rsyslog || true
    else
        echo "  [!] Firewall installation failed — skipping configuration"
    fi
else
    echo "  Skipping ufw installation."
fi

echo ""
echo "--- 11. Install and configure OpenSSH ---"
if [[ "$INSTALL_SSH" =~ ^[Yy]$ ]]; then
    wait_for_apt
    if apt_install openssh-server; then

        # SSH Key Logic: Prompt for ssh key if none exists
        mkdir -p /home/$USER_SUDO_USER_USERNAME/.ssh
        chown $USER_SUDO_USER_USERNAME:$USER_SUDO_USER_USERNAME /home/$USER_SUDO_USER_USERNAME/.ssh
        chmod 700 /home/$USER_SUDO_USER_USERNAME/.ssh
        AUTH_KEYS="/home/$USER_SUDO_USER_USERNAME/.ssh/authorized_keys"
        if [ ! -f "$AUTH_KEYS" ] || [ ! -s "$AUTH_KEYS" ]; then
            echo "  SSH KEY SETUP"
            echo "  No existing keys found for $USER_SUDO_USER_USERNAME."
            echo "  Please paste your SSH PUBLIC KEY (starts with ssh-rsa, ssh-ed25519, etc.):"
            read -r SSH_PUBLIC_KEY
            if [ -n "$SSH_PUBLIC_KEY" ]; then
                mkdir -p /home/$USER_SUDO_USER_USERNAME/.ssh
                echo "$SSH_PUBLIC_KEY" > "$AUTH_KEYS"
                chmod 700 /home/$USER_SUDO_USER_USERNAME/.ssh
                chmod 600 "$AUTH_KEYS"
                chown -R $USER_SUDO_USER_USERNAME:$USER_SUDO_USER_USERNAME /home/$USER_SUDO_USER_USERNAME/.ssh
                echo "  SSH key installed for $USER_SUDO_USER_USERNAME."
            else
                echo "  [!] ERROR: No SSH key installed. Aborting to prevent lockout."
                die
            fi
        else
            echo "  SSH keys already present in $AUTH_KEYS. Skipping prompt."
        fi

        echo "  Hardening ssh..."
        # Build AllowUsers value before the heredoc for clarity
        SSH_ALLOW_USERS="$USER_SUDO_USER_USERNAME"
        # git over SSH: Forgejo's own account (RUN_USER, normally 'git')
        [[ "$INSTALL_FORGEJO" =~ ^[Yy]$ || "$ISINSTALLED_FORGEJO" == "y" ]] && SSH_ALLOW_USERS="$SSH_ALLOW_USERS $(forgejo_ssh_user)"
        [[ -n "$USER_EMERGENCY_USERNAME" ]] && SSH_ALLOW_USERS="$SSH_ALLOW_USERS $USER_EMERGENCY_USERNAME"
        # Web app user: only when asked for, or while this run is started by it (no lockout mid-run)
        if [[ -n "$USER_APP_USERNAME" ]] && [[ "$USER_APP_ALLOW_SSH" =~ ^[Yy]$ || "$APP_USER_TRANSITION" == "y" ]]; then
            SSH_ALLOW_USERS="$SSH_ALLOW_USERS $USER_APP_USERNAME"
        fi
        # Backup user: only together with a drop-in that limits it to read-only rsync (fail closed without rrsync)
        SSH_BACKUP_CONF=""
        if [[ -n "$USER_BACKUP_USERNAME" ]]; then
            command -v rsync >/dev/null 2>&1 || apt_install rsync || true
            RRSYNC_BIN=$(find_rrsync)
            if [[ -n "$RRSYNC_BIN" ]]; then
                SSH_ALLOW_USERS="$SSH_ALLOW_USERS $USER_BACKUP_USERNAME"
                SSH_BACKUP_CONF="/etc/ssh/sshd_config.d/90-$USER_BACKUP_USERNAME-readonly.conf"
            else
                echo "  [!] rrsync not found: '$USER_BACKUP_USERNAME' is NOT allowed to log in over SSH (backup machines cannot pull)."
            fi
        fi

        # A drop-in written for a previous admin user (e.g. when the admin changes from 'name' to 'name-root') would
        # still be read, and sshd uses the first value it finds - its AllowUsers could lock the new admin out.
        # Move it aside (sshd only reads *.conf); it is put back if the new config fails 'sshd -t'.
        SSH_OLD_HARDENED=()
        mapfile -t SSH_OLD_HARDENED < <(find /etc/ssh/sshd_config.d -maxdepth 1 -type f -name '*-hardened.conf' \
                                         ! -path "$SSH_HARDENED_CONF" | sort)
        if [[ ${#SSH_OLD_HARDENED[@]} -gt 1 ]]; then
            echo "  [!] ERROR: more than one other *-hardened.conf drop-in - merge them by hand first:"
            printf '      %s\n' "${SSH_OLD_HARDENED[@]}"
            die
        fi
        SSH_OLD_HARDENED_MOVED=""
        if [[ ${#SSH_OLD_HARDENED[@]} -eq 1 ]]; then
            SSH_OLD_HARDENED_MOVED="${SSH_OLD_HARDENED[0]}.replaced-$(date +%F_%H%M%S)"
            mv -- "${SSH_OLD_HARDENED[0]}" "$SSH_OLD_HARDENED_MOVED"
            echo "  Moved the previous drop-in aside: $SSH_OLD_HARDENED_MOVED"
        fi

        # Keep these settings in sync with ssh_managed_block() in utils/update_server_config.sh,
        # which re-applies them on existing servers.
        # Override file ensures custom settings take precedence in Ubuntu 26.04.
        # Using <<EOF, not <<'EOF', so that variables are expanded.
        cat <<EOF > $SSH_HARDENED_CONF
UsePAM yes
PermitRootLogin no
KbdInteractiveAuthentication no
PasswordAuthentication no
PermitEmptyPasswords no
MaxStartups 3:50:10
LoginGraceTime 10
MaxAuthTries 3
PubkeyAuthentication yes
AllowUsers $SSH_ALLOW_USERS
ClientAliveInterval 300
ClientAliveCountMax 2
MaxSessions 2
AllowTcpForwarding local
AllowStreamLocalForwarding local
AllowAgentForwarding no
PermitTunnel no
TCPKeepAlive no
X11Forwarding no
IgnoreRhosts yes
AuthenticationMethods publickey
PrintMotd yes
EOF
        # Backup user: read-only rsync whatever its authorized_keys say (ForceCommand wins over command="...").
        # A separate drop-in, because later steps append global settings to $SSH_HARDENED_CONF and a Match block
        # there would capture them.
        if [[ -n "$SSH_BACKUP_CONF" ]]; then
            cat <<EOF > "$SSH_BACKUP_CONF"
# Managed by ubuntu_provision.sh: '$USER_BACKUP_USERNAME' may only use read-only rsync, whatever its
# authorized_keys say. It can read only what '$USER_BACKUP_USERNAME' itself may read.
# Backup machines pull with e.g.:  rsync -a $USER_BACKUP_USERNAME@<this server>:/var/backups/<site>/ <target>/
Match User $USER_BACKUP_USERNAME
    ForceCommand $RRSYNC_BIN -ro /
    AllowTcpForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTTY no
    PermitTunnel no
EOF
            chmod 600 "$SSH_BACKUP_CONF"
        fi

        # Test before restarting: a restart with a broken config stops sshd and blocks every new login.
        if ! sshd -t; then
            echo "  [!] ERROR: sshd -t rejects the SSH config ($SSH_HARDENED_CONF). sshd was NOT restarted."
            if [[ -n "$SSH_OLD_HARDENED_MOVED" ]]; then
                rm -f -- "$SSH_HARDENED_CONF"
                [[ -n "$SSH_BACKUP_CONF" ]] && rm -f -- "$SSH_BACKUP_CONF"
                mv -- "$SSH_OLD_HARDENED_MOVED" "${SSH_OLD_HARDENED[0]}"
                echo "  Restored ${SSH_OLD_HARDENED[0]}."
            fi
            die
        fi
        # sshd is an alias to ssh
        systemctl restart ssh || true
    else
        echo "  [!] OpenSSH installation failed — skipping configuration"
    fi
else
    echo "  Skipping OpenSSH installation."
fi


echo ""
echo "--- 12. Harden PAM: Prevent Login to Accounts With Empty Password ---"
# Remove 'nullok' from PAM config to prevent authentication with empty passwords.
# This satisfies CIS Level 1 / USG benchmark: "Prevent Login to Accounts With Empty Password" (High severity).
# Check for accounts with empty passwords first — should return nothing on a properly set up server.
EMPTY_PASSWORD_ACCOUNTS=$(awk -F: '($2 == "") {print $1}' /etc/shadow 2>/dev/null || true)
if [[ -n "$EMPTY_PASSWORD_ACCOUNTS" ]]; then
    echo "  [!] WARNING: The following accounts have empty passwords: $EMPTY_PASSWORD_ACCOUNTS"
    echo "  [!] These accounts should be reviewed and locked immediately."
    for ACCOUNT in $EMPTY_PASSWORD_ACCOUNTS; do
        passwd -l "$ACCOUNT"
        echo "  Locked account: $ACCOUNT"
    done
else
    echo "  No accounts with empty passwords found."
fi

# Remove 'nullok' from all PAM config files to enforce the policy at the PAM level
NULLOK_FILES=$(grep -rl 'nullok' /etc/pam.d/ 2>/dev/null || true)
if [[ -n "$NULLOK_FILES" ]]; then
    echo "  Removing 'nullok' from PAM configuration files:"
    for PAM_FILE in $NULLOK_FILES; do
        sed -i 's/ nullok//g' "$PAM_FILE"
        echo "  [V] Patched: $PAM_FILE"
    done
else
    echo "  'nullok' not present in any PAM config files — already hardened."
fi


if [[ "$TUNE_SYSTEM" =~ ^[Yy]$ ]]; then

    echo ""
    echo "--- 13. Localization  ---"
    if [[ -n "$NEW_TIMEZONE" && "$NEW_TIMEZONE" != "$CURRENT_TIMEZONE" ]]; then
        timedatectl set-timezone "$NEW_TIMEZONE"
        echo "  Timezone changed from $CURRENT_TIMEZONE to $NEW_TIMEZONE."
    else
        echo "  Skipping changing timezone from $CURRENT_TIMEZONE"
    fi

    echo ""
    echo "--- 14. Override sudo settings ---"
    echo "Defaults timestamp_timeout=60" > /etc/sudoers.d/$USER_SUDO_USER_USERNAME-timeout
    # Without a password only commands that cannot be turned into a root shell:
    #   - not systemctl: 'systemctl edit', a unit that runs anything, or the pager of 'systemctl status'
    #   - not 'apt-get upgrade': dpkg's question about a changed config file offers 'Z' (start a root shell)
    #   - not the health check: nothing that runs a whole script as root
    # 'apt-get update' with exactly that argument has no prompts. Keep in sync with utils/migrate_users.sh.
    echo "  Adding /usr/bin/apt-get update to new sudoers file: /etc/sudoers.d/$USER_SUDO_USER_USERNAME-commands"
    echo "$USER_SUDO_USER_USERNAME ALL=(ALL) NOPASSWD:/usr/bin/apt-get update" > /etc/sudoers.d/$USER_SUDO_USER_USERNAME-commands
    # Protect sudoers files
    chmod 440 /etc/sudoers.d/*
    # verify sudoers syntax is valid
    if visudo -c; then
        echo "  Sudoers file is valid."
    else
        echo "  [!] Error: Sudoers file has errors."
        die
    fi

    echo ""
    echo "--- 15. Override update timer settings ---"
    mkdir -p /etc/systemd/system/apt-daily.timer.d/
    # The empty "OnCalendar=" resets the packaged schedule; without it the default timer (~6am) still fires as well.
    echo -e "[Timer]\nOnCalendar=\nOnCalendar=*-*-* ${AUTO_UPDATE_DAILY_HOUR},${AUTO_UPDATE_DAILY_HOUR_2}:00\nRandomizedDelaySec=60m" > /etc/systemd/system/apt-daily.timer.d/override.conf
    mkdir -p /etc/systemd/system/apt-daily-upgrade.timer.d/
    echo -e "[Timer]\nOnCalendar=\nOnCalendar=*-*-* ${AUTO_UPGRADE_DAILY_HOUR}:00\nRandomizedDelaySec=60m" > /etc/systemd/system/apt-daily-upgrade.timer.d/override.conf
    systemctl daemon-reload

    echo ""
    echo "--- 16. Configure system file limits ---"
    echo "  Writing file limits to /etc/security/limits.d/xlvisuals.conf"
    rm -f /etc/security/limits.d/xlvisuals.conf
    cat <<'EOF' > /etc/security/limits.d/xlvisuals.conf
# Recommended limits
# These limites apply to PAM-authenticated sessions. Services started by systemd (nginx, MySQL, PostgreSQL, ...)
# use their own LimitNOFILE= directive in the unit file (or a drop-in override).
* soft    nofile   65536
* hard    nofile   1048576
* soft    nproc    65536
* hard    nproc    1048576
root soft nofile   65536
root hard nofile   1048576
root soft nproc    65536
root hard nproc    1048576
EOF

    echo ""
    echo "--- 17. Kernel tuning and hardening ---"
    echo "  Writing sysctl kernel parameters to /etc/sysctl.d/99-xlvisuals.conf"
    rm -f /etc/sysctl.d/99-xlvisuals.conf
    cat <<'EOF' > /etc/sysctl.d/99-xlvisuals.conf
# XLVISUALS recommended kernel tuning

# Swap
vm.swappiness=10

# File system
fs.nr_open=1048576
fs.file-max=16777216

# set the restriction level for exposing kernel memory addresses
kernel.kptr_restrict=2

# set the restriction level for exposing kernel message buffer
kernel.dmesg_restrict=1

# Randomizing memory addresses used by processes.
# Adds overhead for MySQL (optional, uncomment to use)
# kernel.randomize_va_space=2

# Ignore ICMP redirects (prevents MITM attacks)
net.ipv4.conf.all.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0

# Ignore bogus ICMP errors
net.ipv4.icmp_ignore_bogus_error_responses = 1

# Prevent IP Spoofing
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1

# Do not accept source routed packets
net.ipv4.conf.all.accept_source_route = 0

# protect against SYN flood attacks (optional, uncomment to use)
# net.ipv4.tcp_syncookies=1

# Disable IPv6 if not needed (optional, uncomment to use)
# net.ipv6.conf.all.disable_ipv6 = 1
EOF

    echo "  Applying sysctl changes"
    sysctl --system

    echo "  Disabling MPTCP to mitigate CVE-2026-98432 (no fix yet for Ubuntu LTS kernels)"
    # Leading '-' makes sysctl ignore the key if the kernel has no MPTCP support, so a missing
    # key cannot abort the run under 'set -e'; with no MPTCP there is nothing to disable.
    echo "-net.mptcp.enabled = 0" > /etc/sysctl.d/99-MPTCP-off.conf
    sysctl --system
    echo "  MPTCP status (0 = disabled, or not present on this kernel):"
    sysctl -n net.mptcp.enabled 2>/dev/null || echo "  net.mptcp.enabled not present"

    echo "  Writing modprobe parameters to mitigate CVE-2026-31431 and Dirty Frag to /etc/modprobe.d/dirty-frag.conf"
    rm -f /etc/modprobe.d/dirty-frag.conf
    cat <<'EOF' > /etc/modprobe.d/dirty-frag.conf
# Disable vulnerable crypto/net modules to mitigate CVE-2026-31431 and Dirty Frag
install algif_aead /bin/false
install af_alg /bin/false
install esp4 /bin/false
install esp6 /bin/false
install rxrpc /bin/false
EOF

    echo "  Force kernel to read new rules"
    sudo update-initramfs -u -k all

    echo "  Check kernel module status (should say \"install\")"
    modprobe -n -v algif_aead esp4 esp6 rxrpc

    echo ""
    echo "--- 18. Secure Shared Memory ---"
    # allow MySQL to write to the memory space, but prevents an attacker from running executables or gain root
    if ! grep -q "none /run/shm tmpfs" /etc/fstab; then
        echo "none /run/shm tmpfs defaults,nosuid,nodev,noexec 0 0" >> /etc/fstab
        echo "  Modified /etc/fstab"
    fi
    # Re-mount immediately to apply changes without reboot
    mount -o remount,nosuid,nodev,noexec /run/shm 2>/dev/null || true
    echo "  Remounted /run/shm"


    echo ""
    echo "--- 19. Configure needrestart ---"
    # Set needrestart to automatic mode so kernel upgrades and service restarts never prompt during unattended runs
    if [[ -f /etc/needrestart/needrestart.conf ]]; then
        sed -i "s/#\$nrconf{restart} = 'i';/\$nrconf{restart} = 'a';/" /etc/needrestart/needrestart.conf \
            && echo "  needrestart set to automatic mode" \
            || echo "  [!] Warning: could not update needrestart.conf"
    fi

    echo ""
    echo "--- 20. Configure timeouts ---"
    # Set apt timeout so apt doesn't hang waiting on a temporarily unavailable mirror
    echo "  setting apt timeout set to 5s with no retries in /etc/apt/apt.conf.d/99timeout"
    echo -e "Acquire::http::Timeout \"5\";\nAcquire::https::Timeout \"5\";\nAcquire::Retries \"0\";" > /etc/apt/apt.conf.d/99timeout


    echo ""
    echo "--- 21. Ubuntu Pro ---"
    if [[ "$UBUNTU_PRO_ATTACHED" == "y" ]]; then
        echo "  Ubuntu Pro already attached — no changes"
    elif [[ "$CONFIGURE_UBUNTU_PRO" =~ ^[Yy]$ ]] && [[ -n "$UBUNTU_PRO_TOKEN" ]]; then
        echo "  Attaching Ubuntu Pro ..."
        if pro attach "$UBUNTU_PRO_TOKEN"; then
            echo "  [V] Ubuntu Pro attached successfully"
            echo "  Enabling ESM-Apps and ESM-Infra ..."
            pro enable esm-apps 2>/dev/null || true
            pro enable esm-infra 2>/dev/null || true
            UBUNTU_PRO_ATTACHED="y"
        else
            echo "  [!] Ubuntu Pro attach failed — check token and try manually: sudo pro attach <token>"
        fi
    else
        # Not attached and not attaching — disable background Pro services to reduce noise
        # Removing Ubuntu Pro can cause issues with apt on Ubuntu since it's fairly integrated.
        # Safer to just disable the services.
        echo "  Ubuntu Pro not attached — disabling Pro services"
        pro config set apt_news=false 2>/dev/null || true
        systemctl stop ubuntu-advantage ubuntu-pro-esm-cache.service ubuntu-pro-apt-news.service 2>/dev/null || true
        systemctl mask ubuntu-pro-esm-cache.service ubuntu-pro-apt-news.service 2>/dev/null || true
    fi

    if [[ "$UBUNTU_PRO_ATTACHED" == "y" ]]; then
        echo ""
        echo "  To run a CIS audit with Ubuntu Pro (USG):"
        echo "    sudo pro enable usg && sudo apt install usg"
        echo "    sudo usg audit cis_level1_server --html-file /root/cis_report.html"
        echo "  Other profiles: cis_level1_workstation, cis_level2_server (see: usg list)"
        echo "  Generate a fix script (review before running): sudo usg generate-fix"
    else
        echo ""
        echo "  To run a CIS audit without Ubuntu Pro (OpenSCAP):"
        echo "    sudo apt install openscap-scanner"
        SSG_CONTENT="ssg-ubuntu${VERSION_ID//./}-ds.xml"   # 24.04 -> ssg-ubuntu2404-ds.xml, 26.04 -> ssg-ubuntu2604-ds.xml
        echo "    Download $SSG_CONTENT from the ComplianceAsCode/content releases on GitHub"
        echo "    (check the release includes Ubuntu $VERSION_ID), then:"
        echo "    sudo oscap xccdf eval --profile xccdf_org.ssgproject.content_profile_cis_level1_server \\"
        echo "      --report /root/cis_report.html $SSG_CONTENT"
    fi


    echo ""
    echo " --- 22. Disabling noisy MOTD components ---"
    for f in \
        /etc/update-motd.d/10-help-text \
        /etc/update-motd.d/50-motd-news \
        /etc/update-motd.d/85-fwupd \
        /etc/update-motd.d/91-contract-ua-esm-status \
        /etc/update-motd.d/91-release-upgrade \
        /etc/update-motd.d/95-hwe-eol \
        /etc/update-motd.d/97-overlayroot \
        /etc/update-motd.d/98-fsck-at-reboot \
        /etc/update-motd.d/99-livepatch-kernel-upgrade-required; do
        [[ -f "$f" ]] && chmod -x "$f" && echo "  [-] Disabled: $(basename $f)"
    done
    systemctl disable --now motd-news.timer 2>/dev/null || true
    rm -f /var/cache/motd-news
    echo "  [V] MOTD noise disabled"

else
    echo ""
    echo "--- 13.-22. System Tuning ---"
    echo "  Skipping system tuning steps."
fi


echo ""
echo "--- 23. CIS Level 1 Hardening ---"
if [[ "${CONFIGURE_CIS_HARDENING:-}" =~ ^[Yy]$ ]]; then

    echo ""
    echo "  [CIS] Removing insecure packages (ftp, telnet) ..."
    apt-get purge -y ftp tnftp telnet 2>/dev/null || true

    echo ""
    echo "  [CIS] Disabling Apport crash reporting ..."
    systemctl disable --now apport.service 2>/dev/null || true
    systemctl mask apport.service 2>/dev/null || true

    echo ""
    echo "  [CIS] Installing pam_pwquality ..."
    wait_for_apt
    apt_install libpam-pwquality || true

    echo ""
    echo "  [CIS] Configuring password quality (pwquality.conf) ..."
#    cat <<'EOF' > /etc/security/pwquality.conf
## CIS Level 1 - Password quality requirements
#minlen = 14
#dcredit = -1
#ucredit = -1
#ocredit = -1
#lcredit = -1
#maxrepeat = 3
#EOF

    echo "    CIS exception: minclass=3, maxrepeat=5 to accommodate passphrase-style"
    echo "    passwords with repeated separator characters (e.g. hyphens in passphrases)"
    cat <<'EOF' > /etc/security/pwquality.conf
# Password quality requirements
# CIS exception: minclass=3, maxrepeat=5 to accommodate passphrase-style
# passwords with repeated separator characters (e.g. hyphens in passphrases)
minlen = 14
minclass = 3
maxrepeat = 5
maxsequence = 4
EOF

echo ""
echo "  [CIS] Configuring pam_pwquality and pam_pwhistory in common-password ..."

    # Idempotent: only modify if our marker isn't already present
    if ! grep -q '# CIS-MANAGED' /etc/pam.d/common-password; then
        # Back up original
        cp /etc/pam.d/common-password /etc/pam.d/common-password.pre-cis

        # Insert ABOVE the existing pam_unix line, in correct order:
        # pwquality must come first so the token exists for pwhistory and pam_unix
        sed -i '/pam_unix.so/i \
password        requisite                       pam_pwquality.so retry=3\
password        required                        pam_pwhistory.so remember=5 use_authtok' \
            /etc/pam.d/common-password

        # Add use_authtok to pam_unix only once
        sed -i '/pam_unix.so/ { /use_authtok/! s/$/ use_authtok/ }' /etc/pam.d/common-password

        # Mark as managed
        echo '# CIS-MANAGED' >> /etc/pam.d/common-password
    fi

    echo ""
    echo "  [CIS] Configuring pam_faillock (account lockout after failed attempts) ..."
    if ! grep -q '# CIS-MANAGED' /etc/pam.d/common-auth; then
        cp /etc/pam.d/common-auth /etc/pam.d/common-auth.pre-cis

        # Insert authfail and authsucc immediately after the pam_unix line
        sed -i '/pam_unix.so/a \
auth        [default=die]                   pam_faillock.so authfail deny=5 unlock_time=900\
auth        sufficient                      pam_faillock.so authsucc deny=5 unlock_time=900' \
            /etc/pam.d/common-auth

        # Insert preauth before the pam_unix line
        sed -i '/pam_unix.so/i \
auth        required                        pam_faillock.so preauth silent deny=5 unlock_time=900' \
            /etc/pam.d/common-auth

        # Mark as managed
        echo '# CIS-MANAGED' >> /etc/pam.d/common-auth
    fi
    # Also configure faillock.conf for permanence
    cat <<'EOF' > /etc/security/faillock.conf
# CIS Level 1 - Account lockout policy
deny = 5
unlock_time = 900
silent
EOF

    echo ""
    echo "  [CIS] Setting password maximum age and expiry defaults in login.defs ..."
    sed -i 's/^PASS_MAX_DAYS.*/PASS_MAX_DAYS   365/' /etc/login.defs
    sed -i 's/^PASS_MIN_DAYS.*/PASS_MIN_DAYS   1/'   /etc/login.defs
    sed -i 's/^PASS_WARN_AGE.*/PASS_WARN_AGE   14/'  /etc/login.defs
    # Apply max age to existing non-system accounts
    # (not the web app and backup users: they have no password, and expiry would block cron and SSH key logins;
    #  not the emergency admin: it may stay unused for years and must not be locked when it is needed)
    awk -F: '($3 >= 1000 && $1 != "nobody") {print $1}' /etc/passwd | while read -r USER_ACCOUNT; do
        [[ "$USER_ACCOUNT" == "$USER_APP_USERNAME" || "$USER_ACCOUNT" == "$USER_BACKUP_USERNAME" \
              || "$USER_ACCOUNT" == "$USER_EMERGENCY_USERNAME" ]] && continue
        chage --maxdays 365 --mindays 1 --warndays 14 "$USER_ACCOUNT" 2>/dev/null || true
    done

    echo ""
    echo "  [CIS] Setting account inactivity lock (30 days after password expiry) ..."
    useradd -D -f 30
    # Apply to existing non-system accounts
    awk -F: '($3 >= 1000 && $1 != "nobody") {print $1}' /etc/passwd | while read -r USER_ACCOUNT; do
        [[ "$USER_ACCOUNT" == "$USER_APP_USERNAME" || "$USER_ACCOUNT" == "$USER_BACKUP_USERNAME" \
              || "$USER_ACCOUNT" == "$USER_EMERGENCY_USERNAME" ]] && continue
        chage --inactive 30 "$USER_ACCOUNT" 2>/dev/null || true
    done

    echo ""
    echo "  [CIS] Setting default umask to 027 ..."
    # login.defs
    sed -i 's/^UMASK.*/UMASK           027/' /etc/login.defs
    # /etc/profile
    if grep -q '^umask' /etc/profile; then
        sed -i 's/^umask.*/umask 027/' /etc/profile
    else
        echo 'umask 027' >> /etc/profile
    fi
    # /etc/bash.bashrc
    if grep -q '^umask' /etc/bash.bashrc; then
        sed -i 's/^umask.*/umask 027/' /etc/bash.bashrc
    else
        echo 'umask 027' >> /etc/bash.bashrc
    fi

    echo ""
    echo "  [CIS] Restricting su to wheel group (pam_wheel) ..."
    # Create wheel group if it doesn't exist, ensure it's empty
    groupadd -f wheel
    # Remove all members from wheel — only explicitly added users should be in it
    grpck -r 2>/dev/null || true
    # Configure pam_wheel in su PAM config
    if ! grep -q 'pam_wheel' /etc/pam.d/su; then
        sed -i '1s/^/auth            required        pam_wheel.so use_uid group=wheel\n/' /etc/pam.d/su
    fi

    echo ""
    echo "  [CIS] Ensuring system accounts do not have a login shell ..."
    # Build exclusion list for service accounts that need a shell. Forgejo's (normally 'git'): git over SSH needs it
    SHELL_LOCK_EXCLUDE="nobody"
    [[ "$INSTALL_FORGEJO" =~ ^[Yy]$ || "$ISINSTALLED_FORGEJO" == "y" ]] && SHELL_LOCK_EXCLUDE="$SHELL_LOCK_EXCLUDE|forgejo|$(forgejo_ssh_user)"
    # Add other services here as needed e.g:
    # [[ "$INSTALL_GITLAB" =~ ^[Yy]$ ]] && SHELL_LOCK_EXCLUDE="$SHELL_LOCK_EXCLUDE|git"

    awk -F: -v exclude="$SHELL_LOCK_EXCLUDE" \
        '($3 < 1000 && $7 != "/usr/sbin/nologin" && $7 != "/bin/false" && $7 != "/sbin/nologin") {
            split(exclude, ex, "|")
            for (i in ex) if ($1 == ex[i]) next
            if ($1 != "root") print $1
        }' /etc/passwd | while read -r SYS_ACCOUNT; do
        usermod -s /usr/sbin/nologin "$SYS_ACCOUNT" 2>/dev/null \
            && echo "  Locked shell for system account: $SYS_ACCOUNT" || true
    done

    echo ""
    echo "  [CIS] Setting cron and at directory permissions ..."
    chmod 700 /etc/cron.d /etc/cron.daily /etc/cron.hourly /etc/cron.monthly /etc/cron.weekly 2>/dev/null || true
    chmod 600 /etc/crontab 2>/dev/null || true
    chown root:root /etc/cron.d /etc/cron.daily /etc/cron.hourly /etc/cron.monthly /etc/cron.weekly /etc/crontab 2>/dev/null || true

    echo ""
    echo "  [CIS] Creating /etc/cron.allow and /etc/at.allow (restrict to root only) ..."
    echo "root" > /etc/cron.allow
    [[ -n "$USER_SUDO_USER_USERNAME" ]] && echo "$USER_SUDO_USER_USERNAME" >> /etc/cron.allow
    # web app user: for its own cron jobs. The backup user is not added: backups run from systemd timers.
    [[ -n "$USER_APP_USERNAME" ]] && echo "$USER_APP_USERNAME" >> /etc/cron.allow
    chmod 644 /etc/cron.allow
    chown root:root /etc/cron.allow
    echo "root" > /etc/at.allow
    [[ -n "$USER_SUDO_USER_USERNAME" ]] && echo "$USER_SUDO_USER_USERNAME" >> /etc/at.allow
    [[ -n "$USER_APP_USERNAME" ]] && echo "$USER_APP_USERNAME" >> /etc/at.allow
    chmod 644 /etc/at.allow
    chown root:root /etc/at.allow
    rm -f /etc/cron.deny /etc/at.deny 2>/dev/null || true

    echo ""
    echo "  [CIS] Setting SSH config file permissions ..."
    chmod 600 /etc/ssh/sshd_config 2>/dev/null || true
    find /etc/ssh/sshd_config.d/ -type f -name '*.conf' -exec chmod 600 {} \; 2>/dev/null || true

    echo ""
    echo "  [CIS] Hardening SSH server settings ..."
    # Append CIS-specific settings to the existing hardened conf (SSH_HARDENED_CONF).
    # One file on disk avoids first-match-wins precedence issues with multiple drop-ins.
    # Remove any legacy 02-cis-hardening.conf left by older runs.
    rm -f /etc/ssh/sshd_config.d/02-cis-hardening.conf

    # Each directive only added if not already present.
    # Keep in sync with the CIS part of ssh_managed_block() in utils/update_server_config.sh.
    declare -A CIS_SSH_SETTINGS=(
        [LogLevel]="INFO"
        [Banner]="/etc/issue.net"
        [HostbasedAuthentication]="no"
        [PermitUserEnvironment]="no"
        [ClientAliveInterval]="300"
    )

    for KEY in "${!CIS_SSH_SETTINGS[@]}"; do
        VALUE="${CIS_SSH_SETTINGS[$KEY]}"
        if grep -qi "^${KEY}" "$SSH_HARDENED_CONF"; then
            # Already set by default hardening — skip
            echo "  [=] Already set: $KEY"
        else
            echo "$KEY $VALUE" >> "$SSH_HARDENED_CONF"
            echo "  [+] Added: $KEY $VALUE"
        fi
    done

    # Ciphers/MACs/KexAlgorithms — only added if not already present
    grep -qi "^Ciphers" "$SSH_HARDENED_CONF" || \
        echo "Ciphers aes128-ctr,aes192-ctr,aes256-ctr,aes128-gcm@openssh.com,aes256-gcm@openssh.com" \
        >> "$SSH_HARDENED_CONF"

    grep -qi "^MACs" "$SSH_HARDENED_CONF" || \
        echo "MACs hmac-sha2-256,hmac-sha2-512,hmac-sha2-256-etm@openssh.com,hmac-sha2-512-etm@openssh.com" \
        >> "$SSH_HARDENED_CONF"

    grep -qi "^KexAlgorithms" "$SSH_HARDENED_CONF" || \
        echo "KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group14-sha256,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512,ecdh-sha2-nistp256,ecdh-sha2-nistp384,ecdh-sha2-nistp521" \
        >> "$SSH_HARDENED_CONF"

    # Suppress SSH banner for Forgejo's git account (RUN_USER, normally 'git') — banner text corrupts the git protocol
    if [[ "$INSTALL_FORGEJO" =~ ^[Yy]$ || "$ISINSTALLED_FORGEJO" == "y" ]]; then
        FORGEJO_SSH_USER=$(forgejo_ssh_user)
        if ! grep -qx "Match User $FORGEJO_SSH_USER" "$SSH_HARDENED_CONF"; then
            printf '\nMatch User %s\n    Banner none\n' "$FORGEJO_SSH_USER" >> "$SSH_HARDENED_CONF"
            echo "  [+] Added Banner none for $FORGEJO_SSH_USER (Forgejo)"
        else
            echo "  [=] Banner none for $FORGEJO_SSH_USER (Forgejo) already present"
        fi
    fi

    # Create SSH warning banner
    cat <<'EOF' > /etc/issue.net
Authorized access only. All activity may be monitored and reported.
EOF
    # (only when OpenSSH is installed; without it there is nothing to test or restart)
    if command -v sshd >/dev/null 2>&1 && ! sshd -t; then
        echo "  [!] ERROR: sshd -t rejects the SSH config after the CIS settings ($SSH_HARDENED_CONF). sshd was NOT restarted."
        die
    fi
    systemctl restart ssh || true

    echo ""
    echo "  [CIS] Adding sudo logfile ..."
    if [[ "$VERSION_ID" == "26.04" ]]; then
        # Ubuntu 26.04 ships sudo-rs which does not support the 'logfile' Defaults directive.
        # sudo-rs logs natively to journald, captured by auditd and Wazuh — no drop-in needed.
        echo "  Ubuntu 26.04 detected (sudo-rs) — skipping sudo logfile drop-in; journald handles sudo logging."
        rm -f /etc/sudoers.d/cis-sudo-logfile 2>/dev/null || true
    else
        echo 'Defaults logfile="/var/log/sudo.log"' > /etc/sudoers.d/cis-sudo-logfile
        chmod 440 /etc/sudoers.d/cis-sudo-logfile
        visudo -c && echo "  Sudoers syntax valid." || echo "  [!] Sudoers syntax error — check /etc/sudoers.d/cis-sudo-logfile"
    fi

    echo ""
    echo "  [CIS] Disabling core dumps ..."
    # PAM limits
    echo '* hard core 0' > /etc/security/limits.d/cis-coredumps.conf
    # sysctl
    echo 'fs.suid_dumpable = 0' > /etc/sysctl.d/98-cis-coredumps.conf
    sysctl -w fs.suid_dumpable=0 2>/dev/null || true
    # systemd
    mkdir -p /etc/systemd/coredump.conf.d
    cat <<'EOF' > /etc/systemd/coredump.conf.d/cis.conf
[Coredump]
Storage=none
ProcessSizeMax=0
EOF

    echo ""
    echo "  [CIS] Configuring sysctl CIS additions ..."
    cat <<'EOF' > /etc/sysctl.d/98-cis-hardening.conf
# CIS Level 1 sysctl hardening

# ASLR - randomize virtual address space
kernel.randomize_va_space = 2

# TCP SYN flood protection
net.ipv4.tcp_syncookies = 1

# Log martian packets (unexpected source addresses)
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1

# Disable secure ICMP redirects
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0

# Disable sending ICMP redirects
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0

# Disable source routed packets (default interface)
net.ipv4.conf.default.accept_source_route = 0

# Disable IP forwarding
net.ipv4.ip_forward = 0

# IPv6 hardening
net.ipv6.conf.all.accept_ra = 0
net.ipv6.conf.default.accept_ra = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv6.conf.all.forwarding = 0
EOF
    sysctl --system

    echo ""
    echo "  [CIS] Blacklisting unused filesystem and USB storage modules ..."
    cat <<'EOF' > /etc/modprobe.d/cis-blacklist.conf
# CIS Level 1 - Disable unused filesystem modules
install cramfs /bin/false
blacklist cramfs
install freevxfs /bin/false
blacklist freevxfs
install hfs /bin/false
blacklist hfs
install hfsplus /bin/false
blacklist hfsplus
install jffs2 /bin/false
blacklist jffs2
install udf /bin/false
blacklist udf

# CIS Level 1 - Disable USB storage
install usb-storage /bin/false
blacklist usb-storage
EOF

    echo ""
    echo "  [CIS] Configuring /dev/shm mount options (nodev, nosuid, noexec) ..."
    if grep -q '/dev/shm' /etc/fstab; then
        # Update existing entry to ensure all three options are present
        sed -i '/\/dev\/shm/ s/defaults/defaults,nodev,nosuid,noexec/' /etc/fstab
        # Avoid duplicating options on re-runs
        sed -i '/\/dev\/shm/ s/\(nodev,nosuid,noexec\)\(.*\)\1/\1\2/' /etc/fstab
    else
        echo 'tmpfs /dev/shm tmpfs defaults,nodev,nosuid,noexec 0 0' >> /etc/fstab
    fi
    mount -o remount /dev/shm 2>/dev/null || true

    echo ""
    echo "  [CIS] Configuring journald to forward to rsyslog ..."
    mkdir -p /etc/systemd/journald.conf.d
    cat <<'EOF' > /etc/systemd/journald.conf.d/cis.conf
[Journal]
ForwardToSyslog=yes
EOF
    systemctl restart systemd-journald || true

    if [[ ! "$CONFIGURE_TIME_SYNC" =~ ^[Yy]$ ]]; then
        echo ""
        echo "  [CIS] [!] Time synchronisation was skipped (CONFIGURE_TIME_SYNC=$CONFIGURE_TIME_SYNC): check it yourself"
    fi

    echo ""
    echo "  [CIS] Setting interactive session timeout (TMOUT=900) ..."
    # /etc/profile only reads *.sh. Earlier versions wrote cis-timeout.conf, which was never read.
    rm -f /etc/profile.d/cis-timeout.conf
    cat <<'EOF' > /etc/profile.d/cis-timeout.sh
# CIS Level 1 - Auto-logout idle interactive sessions after 15 minutes
# (not again where it is already read-only: that would print an error)
if (unset TMOUT) 2>/dev/null; then
    TMOUT=900
    readonly TMOUT
    export TMOUT
fi
EOF
    chmod 644 /etc/profile.d/cis-timeout.sh

    echo ""
    echo "  [CIS] File integrity monitoring (AIDE) ..."
    if [[ "$INSTALL_WAZUHAGENT" =~ ^[Yy]$ || "$ISINSTALLED_WAZUHAGENT" == "y" || \
          "$INSTALL_WAZUHMANAGER" =~ ^[Yy]$ || "$ISINSTALLED_WAZUHMANAGER" == "y" ]]; then
        echo "  Wazuh is installed/selected — skipping AIDE. Wazuh FIM provides equivalent"
        echo "  real-time file integrity monitoring via the Wazuh dashboard."
    else
        wait_for_apt
        if apt_install aide aide-common; then
            # Only initialise if no database exists yet
            if [[ -f /var/lib/aide/aide.db || -f /var/lib/aide/aide.db.gz ]]; then
                echo "  AIDE database already exists — skipping initialisation."
            else
                # Initialise the AIDE database (takes a few minutes on first run)
                echo "  Building AIDE database — this may take a few minutes ..."
                # aideinit --yes is not reliable on Ubuntu; pipe yes to handle the overwrite prompt
                yes | aideinit 2>/dev/null || true
                # Activate the database
                if [[ -f /var/lib/aide/aide.db.new ]]; then
                    cp /var/lib/aide/aide.db.new /var/lib/aide/aide.db
                    echo "  [V] AIDE database initialised at /var/lib/aide/aide.db"
                elif [[ -f /var/lib/aide/aide.db.new.gz ]]; then
                    cp /var/lib/aide/aide.db.new.gz /var/lib/aide/aide.db.gz
                    echo "  [V] AIDE database initialised at /var/lib/aide/aide.db.gz"
                else
                    echo "  [!] AIDE database file not found — run 'sudo aideinit' manually after provisioning"
                fi
            fi
            # Add a daily cron job to check integrity. The job is rewritten on every run so older
            # installs pick up the logging change; it keeps the last result in /var/log/aide/aide-check.log
            # so the health check script can summarise it.
            cat <<'EOF' > /etc/cron.daily/aide-check
#!/bin/bash
LOG=/var/log/aide/aide-check.log
mkdir -p /var/log/aide
/usr/bin/aide --check > "$LOG" 2>&1
RC=$?
chmod 600 "$LOG"
mail -s "AIDE integrity check - $(hostname) (exit $RC)" root < "$LOG"
EOF
            chmod 700 /etc/cron.daily/aide-check
            chown root:root /etc/cron.daily/aide-check
            echo "  [+] AIDE daily check cron job installed."

            echo  "  AIDE installed. To uninstall AIDE, run:"
            echo  "    sudo apt-get purge -y aide aide-common"
            echo  "    sudo rm -rf /var/lib/aide /etc/aide /etc/aide.conf /etc/cron.daily/aide-check /var/log/aide"
        else
            echo "  [!] AIDE installation failed — skipping"
        fi
    fi

    echo ""
    echo "  [CIS] Configuring Postfix to listen on loopback only ..."
    if [[ "$ISINSTALLED_POSTFIX" == "y" ]] || [[ "$INSTALL_POSTFIX" =~ ^[Yy]$ ]]; then
        postconf -e 'inet_interfaces = loopback-only' 2>/dev/null || true
        echo "  inet_interfaces = loopback-only set"
    else
        echo "  Postfix not installed — skipping"
    fi

    echo ""
    echo "  [CIS] Setting up Monit password expiry alert for sudo user ..."
    MONIT_PASSWORD_EXPIRY_PENDING=n
    if [[ "$INSTALL_MONIT" =~ ^[Yy]$ || "$ISINSTALLED_MONIT" == "y" ]] && [[ -n "$USER_SUDO_USER_USERNAME" ]]; then
        if [[ -d /etc/monit/conf-available && -d /etc/monit/conf-enabled ]] && [[ ! "$INSTALL_MONIT" =~ ^[Yy]$ ]]; then
            # Monit is already installed and is not being (re)installed: configure now
            setup_monit_password_expiry || echo "  [!] Monit password expiry check could not be configured"
        else
            # Monit is installed later in this run (and a reinstall wipes /etc/monit): configure it there
            MONIT_PASSWORD_EXPIRY_PENDING=y
            echo "  Monit is installed later in this run — the password expiry check will be configured then"
        fi
    else
        echo "  Monit not installed/selected or no sudo user set — skipping password expiry check"
    fi

    echo ""
    echo "  [CIS] CIS Level 1 hardening complete."

else
    echo "  Skipping CIS hardening."
fi


echo ""
echo "--- 24. Install fonts ---"
if [[ "$INSTALL_FONTS" =~ ^[Yy]$ ]]; then
    # install fonts
    wait_for_apt
    if [[ "$INSTALL_LIBERATION_FONTS" =~ ^[Yy]$ ]]; then
        if apt_install fonts-liberation; then
            echo "  Installed Liberation fonts."
        fi
    fi
    if [[ "$INSTALL_FREEFONT_FONTS" =~ ^[Yy]$ ]]; then
        if apt_install fonts-freefont-ttf; then
            echo "  Installed GNU Freefont fonts."
        fi
    fi
    if [[ "$INSTALL_MS_FONTS" =~ ^[Yy]$ ]]; then
        echo ttf-mscorefonts-installer msttcorefonts/accepted-mscorefonts-eula select true | debconf-set-selections
        if apt_install ttf-mscorefonts-installer; then
            echo "  Installed Microsoft core fonts."
        fi
    fi
    fc-cache -f -v
else
    echo "  Skipping fonts installation."
fi


echo ""
echo "--- 25. Install Python ${CPYTHON_VERSION:-} ---"
if [[ "$INSTALL_CPYTHON" =~ ^[Yy]$ && -n "${CPYTHON_VERSION:-}" ]] && valid_python_version "$CPYTHON_VERSION"; then
    PY_V="$CPYTHON_VERSION"
    PY_OK=y
    if [[ "$PY_V" == "$SYSTEM_PYTHON" ]]; then
        # Ubuntu's own python$PY_V: never purged (the system depends on it), only venv and pipx are added
        PY_PACKAGES=("python$PY_V-venv" pipx)
    else
        PY_PACKAGES=("python$PY_V-full" "python$PY_V-venv" pipx)
        if [[ "$PROMPT_CPYTHON" == 'reinstall' ]]; then
            echo "  Uninstall Python $PY_V"
            wait_for_apt
            apt-get purge -y "python$PY_V-full" "python$PY_V-venv" || true
        fi
    fi
    wait_for_apt
    # Ubuntu archive first; the deadsnakes PPA only when Ubuntu does not have this version
    if ! apt-cache policy "${PY_PACKAGES[0]}" 2>/dev/null | grep -qE 'Candidate: [^(]'; then
        echo "  python$PY_V is not in the Ubuntu archive for $VERSION_ID - adding the deadsnakes PPA"
        if add-apt-repository -y ppa:deadsnakes/ppa 2>&1 && apt-get update; then
            apt-cache policy "${PY_PACKAGES[0]}" 2>/dev/null | grep -qE 'Candidate: [^(]' || PY_OK=n
        else
            PY_OK=n
        fi
    fi
    if [[ "$PY_OK" == "y" ]] && apt_install "${PY_PACKAGES[@]}"; then
        # Keep the system Python as the default python3; python$PY_V is available explicitly
        if [[ -n "$SYSTEM_PYTHON" && "$PY_V" != "$SYSTEM_PYTHON" && -x "/usr/bin/python$SYSTEM_PYTHON" && -x "/usr/bin/python$PY_V" ]]; then
            update-alternatives --install /usr/bin/python3 python3 "/usr/bin/python$SYSTEM_PYTHON" 2
            update-alternatives --install /usr/bin/python3 python3 "/usr/bin/python$PY_V" 1
        fi

        # Install virtualenv globally via pipx
        # pipx installs tools in isolated pockets, avoiding conflicts with system python
        pipx install virtualenv --include-deps --force

        VIRTUALENV_BIN=$(find /root/.local/bin /usr/local/bin -name virtualenv 2>/dev/null | head -n1)
        if [[ -n "$VIRTUALENV_BIN" && "$VIRTUALENV_BIN" != "/usr/local/bin/virtualenv" ]]; then
            ln -sf "$VIRTUALENV_BIN" /usr/local/bin/virtualenv
        fi

        echo "  Note: Python setuptools and wheel were NOT installed at the system level."
        echo "  Install them inside individual venvs as needed:"
        echo "     python$PY_V -m venv /path/to/venv"
        echo "     source /path/to/venv/bin/activate"
        echo "     pip install setuptools wheel"

        echo "  Python $PY_V and packaging tools (pipx/virtualenv) installed."
    else
        echo "  [!] Warning: python$PY_V is not available for Ubuntu $VERSION_ID (Ubuntu archive or deadsnakes PPA) - skipping Python installation"
        APT_PACKAGES_NOT_INSTALLED+=("${PY_PACKAGES[@]}")
    fi
else
    echo "  Skipping Python installation."
fi


echo ""
echo "--- 26. Install PyPy ${PYPY_PYVER} ---"
if [[ "$INSTALL_PYPY" =~ ^[Yy]$ && -n "$PYPY_PYVER" ]]; then

    # Fetch the latest PyPy release for this Python version, fall back to PYPY_FALLBACK_VERSION if unavailable
    PYPY_ARCH=$(uname -m | sed 's/x86_64/linux64/;s/aarch64/aarch64/')  # linux64 or aarch64
    PYPY_BASE_URL="https://downloads.python.org/pypy"
    PYPY_FILENAME=$(curl -fsSL https://downloads.python.org/pypy/versions.json | grep -oP "pypy${PYPY_PYVER//./\\.}-v[\\d.]+-${PYPY_ARCH}\\.tar\\.bz2" | sort -V | tail -n1) || true
    if [[ -z "$PYPY_FILENAME" ]]; then
        echo "  Could not determine latest PyPy $PYPY_PYVER version. Falling back to $PYPY_FALLBACK_VERSION on ${PYPY_ARCH}."
        PYPY_FILENAME="${PYPY_FALLBACK_VERSION}-${PYPY_ARCH}.tar.bz2"
    fi

    PYPY_DIRNAME="${PYPY_FILENAME%.tar.bz2}"
    echo "  Installing PyPy $PYPY_PYVER ($PYPY_DIRNAME) to /opt"
    pushd /opt > /dev/null

    if [ ! -d /opt/$PYPY_DIRNAME ]; then
        wget -q $PYPY_BASE_URL/$PYPY_FILENAME
        tar -xjf $PYPY_FILENAME
        rm $PYPY_FILENAME || true
    fi
    ln -sf /opt/$PYPY_DIRNAME/bin/pypy3 "/usr/local/bin/pypy${PYPY_PYVER}"
    ln -sf /opt/$PYPY_DIRNAME/bin/pypy3 /usr/local/bin/pypy3
    ln -sf /opt/$PYPY_DIRNAME/bin/pypy3 /usr/local/bin/pypy

    # Bootstrap pip for pypy - safe as this is isolated from the system Python
    "/usr/local/bin/pypy${PYPY_PYVER}" -m ensurepip
    "/usr/local/bin/pypy${PYPY_PYVER}" -m pip install --upgrade --root-user-action=ignore pip virtualenv

    echo "  Note: PyPy setuptools and wheel were NOT installed at the system level."
    echo "  Install them inside individual venvs as needed:"
    echo "     pypy${PYPY_PYVER} -m venv /path/to/venv"
    echo "     source /path/to/venv/bin/activate"
    echo "     pip install setuptools wheel"

    popd > /dev/null
    echo "  PyPy $PYPY_PYVER installation complete."
else
    echo "  Skipping PyPy installation."
fi


echo ""
echo "--- 27. Install weasyprint ---"
if [[ "$INSTALL_WEASYPRINT" =~ ^[Yy]$ ]]; then
    wait_for_apt
    apt_install weasyprint || true
else
    echo "  Skipping weasyprint installation."
fi


echo ""
echo "--- 28. Install imagemagick ---"
if [[ "$INSTALL_IMAGEMAGICK" =~ ^[Yy]$ ]]; then
    wait_for_apt
    apt_install imagemagick || true
else
    echo "  Skipping imagemagick installation."
fi


echo ""
echo "--- 29. Install nginx ---"
if [[ "$INSTALL_NGINX" =~ ^[Yy]$ ]]; then
    if [[ "$PROMPT_NGINX" == 'reinstall' ]]; then
        echo "  Uninstall nginx"
        wait_for_apt
        apt-get purge -y nginx || true
    fi
    wait_for_apt
    # apache2-utils needed for htpasswd utility
    apt_install nginx apache2-utils || true
    # nginx reads the web apps' static files and sockets through the group of the user that owns them
    usermod -a -G "${USER_APP_USERNAME:-$USER_SUDO_USER_USERNAME}" www-data
    systemctl enable --now nginx || true

    # log version and installed modules
    echo "  Installed nginx:"
    nginx -V || true

    if command -v ufw >/dev/null && ufw status | grep -q active; then
        ufw allow 80/tcp
        ufw allow 443/tcp
    fi
else
    echo "  Skipping nginx installation."
fi


echo ""
echo "--- 29b. Build Coraza WAF module for nginx ---"
if [[ "$INSTALL_NGINX" =~ ^[Yy]$ && "${INSTALL_CORAZA:-n}" =~ ^[Yy]$ ]]; then
    if [[ -f "$SCRIPT_DIR/utils/install_coraza_nginx.sh" ]]; then
        # Builds and installs the module in detect-only mode. It stays inactive until a site enables it
        # (coraza on; coraza_rules_file ...): see README, "Coraza WAF for nginx".
        if bash "$SCRIPT_DIR/utils/install_coraza_nginx.sh"; then
            echo "  Coraza module built. It is NOT active yet - see README, 'Coraza WAF for nginx'."
        else
            echo "  [!] Coraza build failed (see output above). Provisioning continues;"
            echo "      fix the cause and re-run: sudo $SCRIPT_DIR/utils/install_coraza_nginx.sh"
        fi
    else
        echo "  [!] $SCRIPT_DIR/utils/install_coraza_nginx.sh not found - skipping Coraza."
    fi
else
    echo "  Skipping Coraza WAF build."
fi


echo ""
echo "--- 30. Install Valkey ---"
if [[ "$INSTALL_VALKEY" =~ ^[Yy]$ ]]; then
    if [[ "$PROMPT_VALKEY" == 'reinstall' ]]; then
        echo "  Uninstall valkey-server valkey-tools"
        wait_for_apt
        apt-get purge -y valkey-server valkey-tools || true
    fi
    wait_for_apt
    if apt_install valkey-server valkey-tools; then
        systemctl enable --now valkey-server || true
    fi
else
    echo "  Skipping Valkey installation."
fi


echo ""
echo "--- 31. Install MySQL ---"
if [[ "$INSTALL_MYSQL" =~ ^[Yy]$ ]]; then
    if [[ "$PROMPT_MYSQL" == 'reinstall' ]]; then
        echo "  Uninstall mysql-server mysql-shell mysqltuner"
        apt-get purge -y mysql-server mysql-shell mysqltuner || true
    fi

    wait_for_apt
    if apt_install mysql-server mysql-shell mysqltuner; then
        systemctl enable --now mysql.service || echo "  [!] Warning: service failed to start"

        # Wait for MySQL to create the socket file before proceeding
        echo "  Waiting for MySQL to start..."
        MYSQL_READY=0
        for i in {1..6}; do
            if [ -S /var/run/mysqld/mysqld.sock ]; then
                MYSQL_READY=1
                break
            fi
            sleep 1
        done

        if [ "$MYSQL_READY" -ne 1 ]; then
            echo "  [!] Error: MySQL failed to start"
            die
        fi

        # Secure MySQL using the provided password. Does the same as mysql_secure_installation.
        # root also gets the same password for 127.0.0.1: with skip-name-resolve (set in mysqld.cnf) a TCP login
        # from 127.0.0.1 - an SSH tunnel, MySQL Workbench - does not match 'root'@'localhost'.
        mysql_root <<EOS
ALTER USER 'root'@'localhost' IDENTIFIED WITH caching_sha2_password BY '${MYSQL_PASSWORD_ESCAPED}';
CREATE USER IF NOT EXISTS 'root'@'127.0.0.1' IDENTIFIED WITH caching_sha2_password BY '${MYSQL_PASSWORD_ESCAPED}';
ALTER USER 'root'@'127.0.0.1' IDENTIFIED WITH caching_sha2_password BY '${MYSQL_PASSWORD_ESCAPED}';
GRANT ALL PRIVILEGES ON *.* TO 'root'@'127.0.0.1' WITH GRANT OPTION;
DELETE FROM mysql.user WHERE User='';
DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost', '127.0.0.1', '::1');
DROP DATABASE IF EXISTS test;
FLUSH PRIVILEGES;
EOS

        mysql_tzinfo_to_sql /usr/share/zoneinfo | mysql_root mysql

        # Create a passwordless read-only healthcheck user for the health check script. Needs no access to any table.
        mysql_root <<EOS
CREATE USER IF NOT EXISTS 'healthcheck'@'localhost';
FLUSH PRIVILEGES;
EOS

        echo "  MySQL root password set (localhost and 127.0.0.1) and security initialized."

        if [[ "${MYSQL_NATIVE_AUTH:-n}" =~ ^[Yy]$ ]]; then
            enable_mysql_native_password || echo "  [!] Warning: mysql_native_password was not enabled"
        fi
        if [[ "${CREATE_DB_USERS:-n}" =~ ^[Yy]$ ]]; then
            create_extra_db_users mysql || echo "  [!] Warning: not all extra schemas/users were created"
        fi
    else
        echo "  [!] MySQL installation failed — skipping configuration"
    fi
else
    echo "  Skipping MySQL installation."

    if [[ "$ISINSTALLED_MYSQL" == "y" ]]; then
        # Check if MySQL is currently running before attempting to connect
        if systemctl is-active --quiet mysql.service; then
            echo "  Testing if healthcheck user exists..."

            # Execute the query inside the 'if' condition to protect it from 'set -e'
            if mysql -u healthcheck -e "SELECT 1" &>/dev/null; then
                echo "  [+] Success: 'healthcheck' user exists."
            else
                echo "  [!] Warning: 'healthcheck' user does not exist or credentials are invalid."
            fi
        else
            echo "  [!] Warning: MySQL service is not running. Could not verify healthcheck user."
        fi
    fi
fi

echo ""
echo "--- 32. Install MariaDB ---"
if [[ "$INSTALL_MARIADB" =~ ^[Yy]$ ]]; then
    if [[ "$PROMPT_MARIADB" == 'reinstall' ]]; then
        echo "  Uninstall mariadb-server"
        apt-get purge -y mariadb-server mariadb-client mysqltuner || true
    fi

    wait_for_apt
    if apt_install mariadb-server mariadb-client mysqltuner; then
        systemctl enable --now mariadb.service || echo "Warning: service failed to start"

        echo "  Waiting for MariaDB to start..."
        MYSQL_READY=0
        for i in {1..6}; do
            if [ -S /var/run/mysqld/mysqld.sock ]; then
                MYSQL_READY=1
                break
            fi
            sleep 1
        done

        if [ "$MYSQL_READY" -ne 1 ]; then
            echo "  [!] Error: MariaDB failed to start"
            die
        fi

        # Secure MariaDB — uses mysql_native_password (caching_sha2_password not supported).
        # root also gets the same password for 127.0.0.1 (SSH tunnel / Workbench logins arrive as 127.0.0.1).
        mysql_root <<EOS
ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('${MYSQL_PASSWORD_ESCAPED}');
CREATE USER IF NOT EXISTS 'root'@'127.0.0.1' IDENTIFIED VIA mysql_native_password USING PASSWORD('${MYSQL_PASSWORD_ESCAPED}');
ALTER USER 'root'@'127.0.0.1' IDENTIFIED VIA mysql_native_password USING PASSWORD('${MYSQL_PASSWORD_ESCAPED}');
GRANT ALL PRIVILEGES ON *.* TO 'root'@'127.0.0.1' WITH GRANT OPTION;
DELETE FROM mysql.user WHERE User='';
DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost', '127.0.0.1', '::1');
DROP DATABASE IF EXISTS test;
FLUSH PRIVILEGES;
EOS

        mariadb-tzinfo-to-sql /usr/share/zoneinfo | mysql_root mysql

        # Create a passwordless read-only healthcheck user for the health check script. Needs no access to any table.
        mysql_root <<EOS
CREATE USER IF NOT EXISTS 'healthcheck'@'localhost';
FLUSH PRIVILEGES;
EOS
        echo "  MariaDB root password set (localhost and 127.0.0.1) and security initialized."

        if [[ "${CREATE_DB_USERS:-n}" =~ ^[Yy]$ ]]; then
            create_extra_db_users mariadb || echo "  [!] Warning: not all extra schemas/users were created"
        fi

        # Create MySQL compatibility symlinks for operator convenience.
        # mariadb-client-compat (which provides these) is only available from Ubuntu 25.04+,
        # so we create them manually on all supported releases for consistency.
        echo "  Creating MySQL compatibility symlinks..."
        declare -A MARIADB_COMPAT_MAP=(
            ["mysql"]="mariadb"
            ["mysqladmin"]="mariadb-admin"
            ["mysqldump"]="mariadb-dump"
            ["mysqlcheck"]="mariadb-check"
            ["mysqlimport"]="mariadb-import"
            ["mysqlshow"]="mariadb-show"
            ["mysqlslap"]="mariadb-slap"
            ["mysql_secure_installation"]="mariadb-secure-installation"
            ["mysql_tzinfo_to_sql"]="mariadb-tzinfo-to-sql"
        )
        for mysql_cmd in "${!MARIADB_COMPAT_MAP[@]}"; do
            mariadb_cmd="${MARIADB_COMPAT_MAP[$mysql_cmd]}"
            if command -v "$mariadb_cmd" &>/dev/null && ! command -v "$mysql_cmd" &>/dev/null; then
                ln -sf "$(command -v $mariadb_cmd)" "/usr/local/bin/$mysql_cmd"
                echo "  [+] $mysql_cmd -> $mariadb_cmd"
            fi
        done
    else
        echo "  [!] MariaDB installation failed — skipping configuration"
    fi
else
    echo "  Skipping MariaDB installation."

    if [[ "$ISINSTALLED_MARIADB" == "y" ]]; then
        # Check if MariaDB is currently running before attempting to connect

        if systemctl is-active --quiet mariadb.service; then
            echo "  Testing if healthcheck user exists..."

            # Execute the client query inside the 'if' condition to protect it from 'set -e'
            if mariadb -u healthcheck -e "SELECT 1" &>/dev/null; then
                echo "  [+] Success: 'healthcheck' user exists."
            else
                echo "  [!] Warning: 'healthcheck' user does not exist or credentials are invalid."
            fi
        else
            echo "  [!] Warning: MariaDB service is not running. Could not verify healthcheck user."
        fi
    fi
fi

echo ""
echo "--- 33. Install PostgreSQL $PG_VERSION ---"
if [[ "$INSTALL_POSTGRESQL" =~ ^[Yy]$ ]]; then

    if [[ "$PROMPT_POSTGRESQL" == 'reinstall' ]]; then
        echo "  Uninstall postgresql-$PG_VERSION postgresql-client-$PG_VERSION"
        apt-get purge -y postgresql-$PG_VERSION-pgaudit postgresql-$PG_VERSION-postgis-3 || true
        apt-get purge -y postgresql-client-$PG_VERSION || true
        apt-get purge -y postgresql-$PG_VERSION || true
        rm -rf /var/lib/postgresql/* || true
    fi

    # Remove Ubuntu 26.04 posgresql-17 and postgresql-17
    apt-get purge -y postgresql-16 || true
    apt-get purge -y postgresql-17 || true

    # Add PostgreSQL signing key
    # Keys for 3rd-party repos go into /etc/apt/keyrings/, not /usr/share/keyrings/ or anywhere else
    rm -f /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg || true
    rm -f /etc/apt/keyrings/postgresql.gpg || true
    rm -f /usr/share/keyrings/postgresql.gpg || true

    curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc | gpg --dearmor -o /etc/apt/keyrings/postgresql.gpg

    if [[ -f "/etc/apt/keyrings/postgresql.gpg" && -s "/etc/apt/keyrings/postgresql.gpg" ]]; then
        install -d /usr/share/postgresql-common/pgdg

        # Add PostgreSQL repository
        echo "deb [signed-by=/etc/apt/keyrings/postgresql.gpg] \
        http://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" \
        > /etc/apt/sources.list.d/pgdg.list

        # Update package lists
        wait_for_apt
        apt-get update

        # Prevent automatically installing v16 by using one of the two:
        # apt_install postgresql-$PG_VERSION postgresql-client-$PG_VERSION --no-install-recommends
        # apt-get purge -y postgresql-16 || true

        # Install PostgreSQL 18
        if apt_install postgresql-$PG_VERSION; then
            apt_install postgresql-client-$PG_VERSION || true

            # Optional: Install Useful PostgreSQL Tools
            apt_install postgresql-$PG_VERSION-pgaudit postgresql-$PG_VERSION-postgis-3 || true

            echo "  PostgreSQL version installed:"
            psql --version

            # Detect cluster path
            PG_CONF="/etc/postgresql/${PG_VERSION}/main/postgresql.conf"
            PG_HBA="/etc/postgresql/${PG_VERSION}/main/pg_hba.conf"

            echo "  Backing up configuration..."
            cp "$PG_CONF" "${PG_CONF}.bak"
            cp "$PG_HBA" "${PG_HBA}.bak"

            echo "  Enabling PostgreSQL..."
            systemctl enable --now postgresql || echo "Warning: service failed to start"
        else
            echo "  [!] PostgreSQL ${PG_VERSION} installation failed — skipping configuration"
        fi

    else
        echo "  Could not download gpg key. Skipping installation."
    fi
else
    echo "  Skipping PostgreSQL installation."
fi


echo ""
echo "--- 34. Install Mosquitto MQTT broker ---"
if [[ "$INSTALL_MOSQUITTO" =~ ^[Yy]$ ]]; then

    if [[ "$PROMPT_MOSQUITTO" == 'reinstall' ]]; then
        echo "  Uninstall mosquitto mosquitto-clients"
        wait_for_apt
        apt-get purge -y mosquitto mosquitto-clients  || true
    fi

    wait_for_apt
    if apt_install mosquitto mosquitto-clients; then
        mkdir -p /var/log/mosquitto/ /var/run/mosquitto/
        chown mosquitto: /var/log/mosquitto

        systemctl enable --now mosquitto.service || echo "Warning: service failed to start"
    else
        echo "  [!] mosquitto installation failed — skipping configuration"
    fi
else
    echo "  Skipping Mosquitto MQTT broker installation."
fi


echo ""
echo "--- 35. Install Postfix (relay-only) ---"
if [[ "$INSTALL_POSTFIX" =~ ^[Yy]$ ]]; then

    if [[ "$PROMPT_POSTFIX" == 'reinstall' ]]; then
        echo "  Uninstall postfix"
        wait_for_apt
        apt-get purge -y postfix mailutils bsd-mailx libsasl2-modules || true
        rm -rf /etc/postfix || true
    fi

    wait_for_apt
    # bsd-mailx, not mailutils: its 'mail' writes -1100 instead of +1300 in the Date header (NZ summer time)
    if apt_install postfix bsd-mailx libsasl2-modules; then

        # Postfix config is applied after installation alongside other services.
        # We just ensure the service is enabled here; section 36 restarts it
        # after main.cf and sasl_passwd are in place.
        systemctl enable postfix || echo "Warning: could not enable postfix"
    else
        echo "  [!] postfix installation failed — skipping configuration"
    fi
else
    echo "  Skipping Postfix installation."
fi


echo ""
echo "--- 36. Install Monit ---"
if [[ "$INSTALL_MONIT" =~ ^[Yy]$ ]]; then
    if [[ "$PROMPT_MONIT" == 'reinstall' ]]; then
        echo "  Uninstall monit"
        rm -rf /etc/monit/conf-enabled
        wait_for_apt
        apt-get purge -y monit  || true
    fi
    wait_for_apt
    if apt_install monit; then
        systemctl enable --now monit.service || echo "Warning: service failed to start"
    else
        echo "  [!] monit installation failed — skipping configuration"
    fi
else
    echo "  Skipping Monit installation."
fi


echo ""
echo "--- 37. Install Webmin ---"
if [[ "$INSTALL_WEBMIN" =~ ^[Yy]$ ]]; then
    if [[ "$PROMPT_WEBMIN" == 'reinstall' ]]; then
        echo "  Uninstall webmin"
        wait_for_apt
        apt-get purge -y webmin || true
    fi

    WEBMIN_INSTALLED=n

    # Try repo install via official setup script
    curl -fsSL --max-time 30 https://raw.githubusercontent.com/webmin/webmin/master/webmin-setup-repo.sh \
        -o /tmp/webmin-setup-repo.sh 2>/dev/null || true

    if [[ -f /tmp/webmin-setup-repo.sh && -s /tmp/webmin-setup-repo.sh ]]; then
        sh /tmp/webmin-setup-repo.sh --force || true
        rm -f /tmp/webmin-setup-repo.sh
        wait_for_apt
        if apt_install webmin --install-recommends; then
            WEBMIN_INSTALLED=y
        else
            echo "  apt install failed — trying direct download..."
        fi
    else
        echo "  Could not download Webmin setup script — trying direct download..."
    fi

    # Fall back to direct download if repo install failed or setup script unavailable
    if [[ "$WEBMIN_INSTALLED" == "n" ]]; then
        echo "  Installing via https://webmin.com/download/deb/webmin-current.deb (SourceForge)"
        if curl -fsSL --max-time 60 "https://webmin.com/download/deb/webmin-current.deb" \
                -o /tmp/webmin-current.deb 2>/dev/null; then
            dpkg -i /tmp/webmin-current.deb || true
            apt-get install -f -y || true
            rm -f /tmp/webmin-current.deb
            WEBMIN_INSTALLED=y
            echo "  [V] Webmin installed via direct download"
        else
            echo "  [!] Webmin direct download also failed"
            APT_PACKAGES_NOT_INSTALLED+=("webmin")
        fi
    fi

    if [[ "$WEBMIN_INSTALLED" == "y" ]]; then
        systemctl enable --now webmin.service \
            && echo "  [V] Webmin service started" \
            || echo "  [!] Warning: Webmin service failed to start"
    fi
else
    echo "  Skipping Webmin installation."
fi


echo ""
echo "--- 38. Install Grafana ---"
if [[ "$INSTALL_GRAFANA" =~ ^[Yy]$ ]]; then
    if [[ "$PROMPT_GRAFANA" == 'reinstall' ]]; then
        echo "  Uninstall grafana"
        wait_for_apt
        apt-get purge -y grafana  || true
        rm -rf /etc/grafana || true
    fi

    # Keys for 3rd-party repos go into /etc/apt/keyrings/, not /usr/share/keyrings/
    mkdir -p /etc/apt/keyrings/
    rm -f /etc/apt/keyrings/grafana.gpg || true
    rm -f /usr/share/keyrings/grafana.gpg || true

    #wget -q -O - https://apt.grafana.com/gpg.key | gpg --dearmor | tee /etc/apt/keyrings/grafana.gpg > /dev/null || true
    curl -fsSL https://apt.grafana.com/gpg.key | gpg --dearmor -o /etc/apt/keyrings/grafana.gpg || true
    chmod 644 /etc/apt/keyrings/grafana.gpg

    if [[ -f "/etc/apt/keyrings/grafana.gpg" && -s "/etc/apt/keyrings/grafana.gpg" ]]; then
        echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" > /etc/apt/sources.list.d/grafana.list
        wait_for_apt
        apt-get update
        sleep 1
        wait_for_apt
        if apt_install grafana; then
            # ensure group grafana exists
            if ! getent group grafana >/dev/null; then
                groupadd grafana
            fi
            usermod -a -G grafana $USER_SUDO_USER_USERNAME
            systemctl enable --now grafana-server.service || echo "Warning: service failed to start"
        else
          echo "  [!] Grafana installation failed — skipping configuration"
        fi
    else
        echo "  Could not download gpg key. Skipping installation."
    fi
else
    echo "  Skipping Grafana installation."
fi


echo ""
echo "--- 39. Install Forgejo ---"
if [[ "$INSTALL_FORGEJO" =~ ^[Yy]$ ]]; then
    if [[ "$PROMPT_FORGEJO" == 'reinstall' ]]; then
        echo "  Uninstall forgejo (deleting folders)"
        rm -f /usr/local/bin/forgejo || true
        rm -rf /var/lib/forgejo || true
        rm -rf /etc/forgejo || true
    fi

    if ! id "git" &>/dev/null; then
        echo "  Adding user git"
        adduser --system --shell /bin/bash --group --disabled-password --home /home/git git || true
    fi
    if ! getent group git >/dev/null; then
        echo "  Adding group git"
        groupadd git
    fi

    echo "  Determining latest forgejo version"
    rm -f forgejo-latest || true
    FORGEJO_LATEST=$(curl -s --max-time 10 https://codeberg.org/api/v1/repos/forgejo/forgejo/releases/latest 2>/dev/null \
    | jq -r .tag_name 2>/dev/null \
    | sed 's/v//' || true)

    if [[ -z "$FORGEJO_LATEST" ]]; then
        echo "  [!] Warning: could not determine latest Forgejo version — using fallback $FORGEJO_FALLBACK_VERSION"
        FORGEJO_LATEST="$FORGEJO_FALLBACK_VERSION"
    fi
    echo "  Downloading forgejo $FORGEJO_LATEST ..."
    FORGEJO_ARCH=$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')   # amd64 or arm64
    wget -q -O forgejo-latest "https://codeberg.org/forgejo/forgejo/releases/download/v${FORGEJO_LATEST}/forgejo-${FORGEJO_LATEST}-linux-${FORGEJO_ARCH}" || true

    if [[ -f "forgejo-latest" &&  -s "forgejo-latest" ]]; then
        install -m 755 forgejo-latest /usr/local/bin/forgejo
        mkdir -p /var/lib/forgejo /etc/forgejo
        echo "  Forgejo $FORGEJO_LATEST installed"

        chown git:git /var/lib/forgejo && chmod 750 /var/lib/forgejo
        chown root:git /etc/forgejo && chmod 770 /etc/forgejo
        usermod -a -G git $USER_SUDO_USER_USERNAME

        # cleanup
        rm -f forgejo-latest || true

        # configure
        if [[ "$INSTALL_GRAFANA" =~ ^[Yy]$ || "$ISINSTALLED_GRAFANA" =~ ^[Yy]$ ]]; then
            # Grafana and Forgejo both use port 3000 by default. -> Change Forgejo port
            echo "  Installing Forgejo on port $FORGEJO_PORT"
            cat <<EOF > /etc/forgejo/app.ini
[server]
SSH_DOMAIN = $FORGEJO_DOMAIN
DOMAIN = $FORGEJO_DOMAIN
HTTP_ADDR = ${FORGEJO_HTTP_ADDR:-127.0.0.1}
HTTP_PORT = $FORGEJO_PORT
ROOT_URL = http://$FORGEJO_DOMAIN:$FORGEJO_PORT/
EOF
        fi

        # make app.ini writeable for Forgejo so that it can update the configuration
        chown git:git /etc/forgejo/app.ini || true
        chmod 640 /etc/forgejo/app.ini || true

        # install systemd service script
        echo "  Installing Forgejo service script"
        rm -f /etc/systemd/system/forgejo.service || true
        wget -q -O /etc/systemd/system/forgejo.service https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/contrib/systemd/forgejo.service || true
        if [[ -f "/etc/systemd/system/forgejo.service" && -s "/etc/systemd/system/forgejo.service" ]]; then
            # Increase startup timeout — Forgejo takes longer on first start
            # as it initialises the database and generates keys
            mkdir -p /etc/systemd/system/forgejo.service.d
            cat > /etc/systemd/system/forgejo.service.d/timeout.conf <<EOF
[Service]
TimeoutStartSec=120
EOF
            systemctl daemon-reload
            systemctl enable --now forgejo.service || echo "  [!] Warning: service failed to start"
        else
            echo "  Could not download service script. Skipping systemd setup for Forgejo."
        fi
    else
        echo "  Could not download Forgejo ${FORGEJO_LATEST}. Skipping installation."
    fi
else
    echo "  Skipping Forgejo installation."
fi
if [[ "$ISINSTALLED_FORGEJO" == "y" && -z "${FORGEJO_PORT:-}" ]]; then
    # Resolve FORGEJO_PORT from app.ini if not already set in conf or prompted
    FORGEJO_PORT=$(grep -oP '(?<=HTTP_PORT\s=\s)\d+' /etc/forgejo/app.ini 2>/dev/null || echo "3000")
fi
# Ensure FORGEJO_PORT always has a value to avoid unbound variable errors
FORGEJO_PORT="${FORGEJO_PORT:-3000}"

echo ""
echo "--- 40. Disable TCP Transmit Offloading ---"
if [[ "$DISABLE_TX_OFFLOAD" =~ ^[Yy]$ ]]; then

    if [[ -f $CONFIG_DIR/etc/systemd/system/disable-offload.service ]]; then
        cp $CONFIG_DIR/etc/systemd/system/disable-offload.service /etc/systemd/system/disable-offload.service
        # The device unit name needs systemd escaping (a '-' in the interface name becomes \x2d)
        sed -i "s|%%PRIMARY_INTERFACE_UNIT%%|$(systemd-escape "$PRIMARY_INTERFACE")|g" /etc/systemd/system/disable-offload.service
        sed -i "s|%%PRIMARY_INTERFACE%%|$PRIMARY_INTERFACE|g" /etc/systemd/system/disable-offload.service
        systemctl daemon-reload
        systemctl enable --now disable-offload.service \
            && echo "  TCP transmit offloading disabled on $PRIMARY_INTERFACE." \
            || echo "  [!] Warning: could not enable disable-offload service."
    else
        echo "  File $CONFIG_DIR/etc/systemd/system/disable-offload.service not found"
    fi
else
    echo "  Skipping TCP transmit offload configuration."
fi

echo ""
echo "--- 41. Install Fail2Ban ---"
if [[ "$INSTALL_FAIL2BAN" =~ ^[Yy]$ ]]; then
    if [[ "$PROMPT_FAIL2BAN" == 'reinstall' ]]; then
        echo "  Uninstall fail2ban"
        wait_for_apt
        apt-get purge -y fail2ban  || true
    fi

    wait_for_apt
    if apt_install fail2ban; then
        cat <<'EOF' > /etc/fail2ban/jail.local
[sshd]
enabled = true
port = 22
filter = sshd
logpath = /var/log/auth.log
maxretry = 3
bantime = 1h
bantime.increment = true
bantime.factor = 2
EOF
        systemctl enable --now fail2ban.service
    else
        echo "  [!] Fail2Ban installation failed — skipping configuration"
    fi
else
    echo "  Skipping Fail2Ban installation."
fi


echo ""
echo "--- 42. Install auditd ---"
if [[ "$INSTALL_AUDITD" =~ ^[Yy]$ ]]; then
    if [[ "$PROMPT_AUDITD" == 'reinstall' ]]; then
        echo "  Uninstall auditd"
        wait_for_apt
        apt-get purge -y auditd  || true
    fi

    wait_for_apt
    if apt_install auditd; then
        systemctl enable --now auditd.service || echo "  [!] Warning: service failed to start"

        # Configuring Auditd Rules for Wazuh
        # Install a basic set of rules (e.g., tracking execve, file deletions, etc.)
        curl -s https://raw.githubusercontent.com/Neo23x0/auditd/master/audit.rules -o /etc/audit/rules.d/audit.rules

        # FIX: Comment out rules for users that don't exist on this system
        # This prevents the "Unknown user" errors from breaking the rule load
        if [[ -f /etc/audit/rules.d/audit.rules ]]; then
            sed -i 's/^-a always,exit -F arch=b64 -S connect -F auid>=1000 -F auid!=4294967295 -F key=export/#&/' /etc/audit/rules.d/audit.rules
            sed -i '/-u chrony/s/^/#/' /etc/audit/rules.d/audit.rules
            sed -i '/-u ntp/s/^/#/' /etc/audit/rules.d/audit.rules
        else
            echo "  [!] Warning: audit.rules download failed — skipping rule customisation"
        fi

        # increase the backlog limit
        echo "-b 8192" > /etc/audit/rules.d/00-backlog.conf

        # Load rules and capture any errors
        echo "  Loading audit rules..."
        AUGENRULES_OUTPUT=$(augenrules --load 2>&1) || true

        # Check for rule loading errors and report which lines/rules failed
        # Rules that fail to load are simply not active in the kernel — they're ignored.
        # The kernel audit subsystem loads rules sequentially and skips any it can't process
        RULE_ERRORS=$(echo "$AUGENRULES_OUTPUT" | grep -i "error\|No such file" || true)
        if [[ -n "$RULE_ERRORS" ]]; then
            echo "  [!] Some audit rules failed to load:"
            echo "$RULE_ERRORS" | while IFS= read -r line; do
                # Extract line number if present and show the offending rule
                LINENO_=$(echo "$line" | grep -oP '(?<=line )\d+' || true)
                if [[ -n "$LINENO_" ]]; then
                    RULE=$(sed -n "${LINENO_}p" /etc/audit/audit.rules 2>/dev/null || true)
                    echo "    line $LINENO_: $RULE"
                else
                    echo "    $line"
                fi
            done
            echo "  These rules will be skipped. Review /etc/audit/rules.d/audit.rules to fix."
        fi

        # Report final loaded rule count
        RULE_COUNT=$(auditctl -l 2>/dev/null | grep -c "^-" || true)
        echo "  [V] Audit rules loaded: $RULE_COUNT rules active"
        echo "  Run 'sudo auditctl -l' to see all loaded rules"
    else
        echo "  [!] auditd installation failed — skipping configuration"
    fi

else
    echo "  Skipping auditd installation."
fi


echo ""
echo "--- 43. Install ip blocklist (ipset + ipsum) ---"
if [[ "$INSTALL_IPBLOCK" =~ ^[Yy]$ ]]; then
    if [[ "$PROMPT_IPBLOCK" == 'reinstall' ]]; then
        echo "  Uninstall ip blocklist"

        if [[ -f /etc/ufw/after.init.orig  && -s /etc/ufw/after.init.orig ]]; then
            # restore backup
            cp /etc/ufw/after.init.orig /etc/ufw/after.init || true
        fi
        rm -f /etc/cron.daily/ufw-blocklist-ipsum || true
        rm -f /etc/ipsum.4.txt || true

        # Remove iptables rules referencing the blocklist chains from parent chains
        for chain in INPUT FORWARD OUTPUT; do
            while true; do
                RULENUM=$(iptables -L "$chain" -n --line-numbers 2>/dev/null | grep "ufw-blocklist" | awk '{print $1}' | head -n1) || true
                if [[ -z "$RULENUM" ]]; then break; fi
                iptables -D "$chain" "$RULENUM" 2>/dev/null || break
            done
        done

        # Flush and delete the blocklist chains
        for chain in ufw-blocklist-input ufw-blocklist-forward ufw-blocklist-output; do
            iptables -F "$chain" 2>/dev/null || true
            iptables -X "$chain" 2>/dev/null || true
        done

        # Now safe to destroy the ipset
        ipset flush ufw-blocklist-ipsum 2>/dev/null || true
        ipset destroy ufw-blocklist-ipsum 2>/dev/null || true

        echo "  Remaining setlist:"
        ipset list -n || true
    fi

    wait_for_apt
    if apt_install ipset; then

        # Backup the original ufw after.init if it exists and not already backed up
        if [ -f /etc/ufw/after.init ] && [ ! -f /etc/ufw/after.init.orig ]; then
            echo "  Backing up the original ufw after.init to /etc/ufw/after.init.orig"
            cp /etc/ufw/after.init /etc/ufw/after.init.orig
        fi

        # Use a temporary directory for the git clone
        TEMP_DIR=$(mktemp -d)

        # git may not be installed if INSTALL_PACKAGES was skipped
        if ! command -v git &>/dev/null; then
            echo "  git not found — installing ..."
            apt_install git || { echo "  [!] Could not install git — skipping IP blocklist."; rm -rf "$TEMP_DIR"; }
        fi

        if command -v git &>/dev/null; then
            git clone https://github.com/poddmo/ufw-blocklist.git "$TEMP_DIR"
        else
            echo "  [!] git unavailable — skipping IP blocklist clone."
            rm -rf "$TEMP_DIR"
            TEMP_DIR=""
        fi

        # Install the ufw-blocklist files
        if [ -f "$TEMP_DIR/after.init" ]; then
            echo "  Installing the ufw-blocklist files"
            cp "$TEMP_DIR/after.init" /etc/ufw/after.init
            chown root:root /etc/ufw/after.init
            chmod 750 /etc/ufw/after.init
        fi
        if [ -f "$TEMP_DIR/ufw-blocklist-ipsum" ]; then
            echo "  Installing the ufw-blocklist cron job"
            cp "$TEMP_DIR/ufw-blocklist-ipsum" /etc/cron.daily/ufw-blocklist-ipsum
            chown root:root /etc/cron.daily/ufw-blocklist-ipsum
            chmod 750 /etc/cron.daily/ufw-blocklist-ipsum

            # Append save-to-file step so /etc/ipsum.4.txt stays in sync after
            # each cron run and is restored correctly after a reboot
            cat >> /etc/cron.daily/ufw-blocklist-ipsum << 'CRONEOF'

# Save current ipset to file for restoration after reboot
$ipset_exe save "$ipsetname" | grep "^add " | awk '{print $3}' > /etc/ipsum.4.txt
$logger "saved $cnt entries to /etc/ipsum.4.txt for boot restoration"
CRONEOF
        fi

        # Download an initial IP blocklist from IPsum (Level 4: IPs found in 4+ blacklists)
        echo "  Downloading initial setlist"
        curl -sS -f --compressed -o /etc/ipsum.4.txt 'https://raw.githubusercontent.com/stamparm/ipsum/master/levels/4.txt'
        chmod 640 /etc/ipsum.4.txt

        # Clean up temp directory
        rm -rf "$TEMP_DIR"

        # Initialize ipset and reload UFW to apply the blocklist
        if command -v ufw &>/dev/null; then
            /etc/ufw/after.init start
            ufw reload
        else
            echo "  [!] ufw not installed — skipping blocklist activation. Install ufw and run 'sudo /etc/ufw/after.init start && sudo ufw reload' manually."
        fi
    else
        echo "  [!] IP blocklist installation failed — skipping configuration"
    fi
else
    echo "  Skipping IP blocklist installation."
fi


echo ""
echo "--- 44. Install Suricata IDS ---"
if [[ "$INSTALL_SURICATA" =~ ^[Yy]$ ]]; then
    # The idea is that wazuh agent monitors /var/log/suricata/eve.json for attacks and responses are configured and triggered via wazuh manager

    if [[ "$PROMPT_SURICATA" == 'reinstall' ]]; then
        echo "  Uninstall suricata"
        # Backup original config

        if [[ -f /etc/suricata/suricata.yaml ]]; then
          cp /etc/suricata/suricata.yaml /etc/suricata/suricata.yaml.bak
        fi
        wait_for_apt
        apt-get purge -y suricata suricata-update  || true
        rm -rf /etc/suricata || true

        rm -rf /var/run/suricata || true
        rm -rf /var/log/suricata || true
        rm -rf var/lib/suricata || true
        rm -rf /usr/lib/suricata || true
    fi

    if [[ "$VERSION_ID" == "24.04" ]]; then
        # Use official Suricata PPA for Ubuntu 24.04
        wait_for_apt
        add-apt-repository -y ppa:oisf/suricata-stable
        apt-get update
    fi

    # FIX: Remove the standalone suricata-update first to avoid the overwrite conflict
    # Then install suricata with a 'force-overwrite' flag just in case
    wait_for_apt
    apt-get purge -y suricata-update
    if apt_install -o Dpkg::Options::="--force-overwrite" suricata; then

        # Configure Suricata to use the correct network interface. Commented, because seems to be taken care of by 'apt-get install'
        # Update the interface in the config file
        # echo "Configure suricate to use interface $PRIMARY_INTERFACE"
        # sed -i "s/interface: eth0/interface: $PRIMARY_INTERFACE/g" /etc/suricata/suricata.yaml
        # sed -i "s/^\s*-\s*interface:.*/  - interface: $PRIMARY_INTERFACE/" /etc/suricata/suricata.yaml
        sed -i "s/interface: .*/interface: $PRIMARY_INTERFACE/" /etc/suricata/suricata.yaml

        # Enable community-id for easier log correlation with other tools
        sed -i 's/community-id: false/community-id: true/' /etc/suricata/suricata.yaml

        # Update rules. Installs /var/lib/suricata/rules/suricata.rules
        suricata-update --no-test || true

        echo "  Verify suricata config file /etc/suricata/suricata.yaml"
        suricata -T -c /etc/suricata/suricata.yaml || echo "Warning: Suricata config test returned warnings"

        # Enable and start service
        systemctl enable --now suricata.service || echo "Warning: service failed to start"

        # Verify Suricata is running in IDS mode
        systemctl status suricata --no-pager -l | head -n 20
        echo "  Suricata installed on interface: $PRIMARY_INTERFACE. Logs at /var/log/suricata/eve.json"
        echo "  To watch live what's going on, run:  tail -f /var/log/suricata/eve.json | jq"
    else
        echo "  [!] Suricata IDS installation failed — skipping configuration"
    fi
else
    echo "  Skipping Suricata IDS installation."
fi


echo ""
echo "--- 44b. Install and configure Wazuh Server (manager, indexer, filebeat, dashboard) ---"
if [[ "$INSTALL_WAZUHMANAGER" =~ ^[Yy]$ ]]; then

    WZ_INSTALL_DIR=/root/wazuh-install
    WZ_TUNE_SCRIPT="$SCRIPT_DIR/utils/wazuh_server_tune.sh"
    WZ_SERVER_READY=n

    if [[ "$ISINSTALLED_WAZUHMANAGER" == "y" ]]; then
        # Never re-run the installer over an existing server and never purge: that would destroy the indexer data.
        echo "  Wazuh Server is already installed — installer not run, tuning only."
        WZ_SERVER_READY=y
    else
        WZ_STREAM=""
        if [[ "$WAZUH_SERVER_VERSION" =~ ^([0-9]+)\.([0-9]+)(\.[0-9]+)?$ ]]; then
            WZ_STREAM="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
        else
            echo "  [!] Wazuh version '$WAZUH_SERVER_VERSION' is not of the form 4.14 or 4.14.9 — skipping Wazuh Server."
        fi

        if [[ -n "$WZ_STREAM" ]]; then
            install -d -m 700 "$WZ_INSTALL_DIR"
            WZ_INSTALLER="$WZ_INSTALL_DIR/wazuh-install.sh"
            wait_for_apt

            # Port 443 must be free while the installer starts the dashboard
            WZ_NGINX_STOPPED=n
            if systemctl is-active --quiet nginx 2>/dev/null; then
                echo "  Stopping nginx while the Wazuh dashboard claims its port ..."
                systemctl stop nginx && WZ_NGINX_STOPPED=y
            fi

            echo "  Downloading https://packages.wazuh.com/${WZ_STREAM}/wazuh-install.sh"
            if curl -fsSL --max-time 120 -o "$WZ_INSTALLER" "https://packages.wazuh.com/${WZ_STREAM}/wazuh-install.sh" \
               && [[ -s "$WZ_INSTALLER" ]] && head -c 2 "$WZ_INSTALLER" | grep -q '^#!'; then
                echo "  Running the Wazuh installation assistant (all-in-one, takes 10-20 minutes) ..."
                # The installer prints the generated admin password at the end. Mask it so it never reaches the log file.
                if (cd "$WZ_INSTALL_DIR" && bash ./wazuh-install.sh -a 2>&1 \
                        | sed -u -E 's/(Password:[[:space:]]*).*/\1********/I'); then
                    echo "  [V] Wazuh installation assistant finished"
                else
                    echo "  [!] Wazuh installation assistant failed — see /var/log/wazuh-install.log"
                fi
            else
                echo "  [!] Could not download a valid installer for ${WZ_STREAM} — skipping Wazuh Server."
            fi

            # Credentials end up in these files: root only
            chmod 600 /var/log/wazuh-install.log "$WZ_INSTALL_DIR/wazuh-install-files.tar" 2>/dev/null || true

            check_service_installed wazuh-manager PROMPT_WAZUHMANAGER ISINSTALLED_WAZUHMANAGER
            if [[ "$ISINSTALLED_WAZUHMANAGER" == "y" ]]; then
                WZ_SERVER_READY=y

                # Pin the server packages: Ubuntu's unattended upgrades must not move manager/indexer/dashboard
                # out of step (indexer first, then manager+filebeat, then dashboard is the supported upgrade order).
                if [[ "$WAZUH_SERVER_HOLD_PACKAGES" =~ ^[Yy]$ ]]; then
                    for WZ_PKG in wazuh-indexer wazuh-manager filebeat wazuh-dashboard; do
                        if dpkg -s "$WZ_PKG" >/dev/null 2>&1; then
                            apt-mark hold "$WZ_PKG" >/dev/null && echo "  [V] $WZ_PKG pinned (apt-mark hold)"
                        fi
                    done
                    echo "  To upgrade later: apt-mark unhold the four packages, upgrade in the order above, hold again."
                fi

                # Dashboard on another port if requested (default 443 stays untouched)
                DASH_CFG=/etc/wazuh-dashboard/opensearch_dashboards.yml
                if [[ "$WAZUH_DASHBOARD_PORT" =~ ^[0-9]+$ ]] && (( WAZUH_DASHBOARD_PORT >= 1 && WAZUH_DASHBOARD_PORT <= 65535 )); then
                    if [[ "$WAZUH_DASHBOARD_PORT" != "443" && -f "$DASH_CFG" ]]; then
                        sed -i -E "s/^server\.port:.*/server.port: ${WAZUH_DASHBOARD_PORT}/" "$DASH_CFG"
                        if grep -q "^server.port: ${WAZUH_DASHBOARD_PORT}$" "$DASH_CFG"; then
                            systemctl restart wazuh-dashboard && echo "  [V] Wazuh dashboard now on port $WAZUH_DASHBOARD_PORT"
                        else
                            echo "  [!] Could not set server.port in $DASH_CFG — dashboard stays on 443"
                        fi
                    fi
                else
                    echo "  [!] Dashboard port '$WAZUH_DASHBOARD_PORT' is not 1-65535 — dashboard port left unchanged"
                fi
            fi

            if [[ "$WZ_NGINX_STOPPED" == "y" ]]; then
                systemctl start nginx && echo "  nginx started again" || echo "  [!] nginx failed to start — check: systemctl status nginx"
            fi
        fi
    fi

    if [[ "$WZ_SERVER_READY" == "y" ]]; then
        # Agents on other hosts: UFW 1514 (events) and 1515 (enrolment). API (55000), indexer (9200) and dashboard stay closed.
        if [[ "$WAZUH_OPEN_AGENT_PORTS" =~ ^[Yy]$ ]]; then
            if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "^Status: active"; then
                if [[ -z "$WAZUH_AGENT_ALLOW_FROM" ]]; then
                    ufw allow 1514/tcp && ufw allow 1515/tcp && echo "  [V] UFW: 1514/tcp and 1515/tcp open to anywhere"
                elif [[ "$WAZUH_AGENT_ALLOW_FROM" =~ ^[0-9a-fA-F:.]+(/[0-9]{1,3})?$ ]] \
                     && command -v python3 >/dev/null 2>&1 \
                     && python3 -I -c 'import ipaddress,sys; ipaddress.ip_network(sys.argv[1], strict=False)' "$WAZUH_AGENT_ALLOW_FROM" 2>/dev/null; then
                    ufw allow from "$WAZUH_AGENT_ALLOW_FROM" to any port 1514 proto tcp \
                        && ufw allow from "$WAZUH_AGENT_ALLOW_FROM" to any port 1515 proto tcp \
                        && echo "  [V] UFW: 1514/tcp and 1515/tcp open to $WAZUH_AGENT_ALLOW_FROM"
                else
                    echo "  [!] '$WAZUH_AGENT_ALLOW_FROM' is not a valid IP/CIDR — no UFW rule added for agents"
                fi
            else
                echo "  [!] UFW is not active — agent ports not opened by this script"
            fi
        else
            echo "  Agent ports 1514/1515 not opened in UFW (remote agents cannot connect until you open them)."
        fi

        if [[ "$(sysctl -n vm.max_map_count 2>/dev/null || echo 0)" -lt 262144 ]]; then
            echo "  [!] vm.max_map_count is below 262144 — the indexer may fail to start. Fix: sysctl -w vm.max_map_count=262144"
        fi

        WZ_INSTALLED_SERVER_VERSION=$(/var/ossec/bin/wazuh-control info 2>/dev/null | sed -n 's/^WAZUH_VERSION="v\{0,1\}\(.*\)"$/\1/p' | head -1) || true
        [[ -n "$WZ_INSTALLED_SERVER_VERSION" ]] && echo "  Wazuh Server version: $WZ_INSTALLED_SERVER_VERSION"

        # Tuning: heap, shards of new alert indices, retention policy, read-only health user.
        # The admin password is read from the installer's credentials archive and handed to the child via its
        # environment only; if it is not available (existing server) the script asks, and Enter skips those steps.
        if [[ -f "$WZ_TUNE_SCRIPT" ]]; then
            WZ_TMP_PASSWORD=""
            if [[ -f "$WZ_INSTALL_DIR/wazuh-install-files.tar" ]]; then
                WZ_TMP_PASSWORD=$(tar -O -xf "$WZ_INSTALL_DIR/wazuh-install-files.tar" wazuh-install-files/wazuh-passwords.txt 2>/dev/null \
                    | awk '/indexer_username: \047admin\047/ {f=1; next} f && /indexer_password:/ {sub(/^[^\047]*\047/, ""); sub(/\047[^\047]*$/, ""); print; exit}') || true
            fi
            echo "  Tuning the Wazuh Server ..."
            WAZUH_ADMIN_PASSWORD="$WZ_TMP_PASSWORD" \
            WAZUH_INDEXER_HEAP_MB="$WAZUH_INDEXER_HEAP_MB" \
            WAZUH_ALERTS_SHARDS="$WAZUH_ALERTS_SHARDS" \
            WAZUH_ALERTS_RETENTION_DAYS="$WAZUH_ALERTS_RETENTION_DAYS" \
            WAZUH_CREATE_HEALTH_USER=y \
                bash "$WZ_TUNE_SCRIPT" || echo "  [!] Wazuh tuning reported errors — re-run later: sudo $WZ_TUNE_SCRIPT"
            WZ_TMP_PASSWORD=""
        else
            echo "  [!] $WZ_TUNE_SCRIPT not found — skipping tuning"
        fi

        echo ""
        echo "  Wazuh dashboard: https://localhost:${WAZUH_DASHBOARD_PORT:-443} (use the SSH port forward printed at the end; user 'admin')"
        if [[ -f "$WZ_INSTALL_DIR/wazuh-install-files.tar" ]]; then
            echo "  Generated passwords (root only): sudo tar -O -xf $WZ_INSTALL_DIR/wazuh-install-files.tar wazuh-install-files/wazuh-passwords.txt"
            echo "  Store them in your password manager. If you change them (wazuh-passwords-tool.sh), the archive becomes outdated."
        fi
    fi
else
    echo "  Skipping Wazuh Server installation."
fi


echo ""
echo "--- 45. Install and configure Wazuh Agent ---"
if [[ "$INSTALL_WAZUHAGENT" =~ ^[Yy]$ ]]; then

    # A manager installed in this run decides the agent version: the agent must never be newer than the manager.
    if [[ -n "$WZ_INSTALLED_SERVER_VERSION" && "$INSTALL_WAZUHMANAGER" =~ ^[Yy]$ ]]; then
        if [[ "$WAZUH_AGENT_VERSION" != "$WZ_INSTALLED_SERVER_VERSION" ]]; then
            echo "  Agent version set to the installed manager version: $WZ_INSTALLED_SERVER_VERSION (was: ${WAZUH_AGENT_VERSION:-unset})"
        fi
        WAZUH_AGENT_VERSION="$WZ_INSTALLED_SERVER_VERSION"
    fi

    if [[ "$PROMPT_WAZUHAGENT" == 'reinstall' ]]; then
        echo "  Uninstall wazuh-agent"
        wait_for_apt
        apt-get purge -y wazuh-agent || true
    fi

    if [ -n "$WAZUH_MANAGER" ]; then

        # Keys for 3rd-party repos go into /etc/apt/keyrings/, not /usr/share/keyrings/
        # Setup Keyring
        mkdir -p /etc/apt/keyrings

        # Add Wazuh Repository
        rm -f /etc/apt/keyrings/wazuh.gpg || true
        rm -f /usr/share/keyrings/wazuh.gpg || true

        curl -s https://packages.wazuh.com/key/GPG-KEY-WAZUH | gpg --dearmor -o /etc/apt/keyrings/wazuh.gpg || true
        if [[ -f "/etc/apt/keyrings/wazuh.gpg" &&  -s "/etc/apt/keyrings/wazuh.gpg" ]]; then
            echo "deb [signed-by=/etc/apt/keyrings/wazuh.gpg] https://packages.wazuh.com/4.x/apt/ stable main" > /etc/apt/sources.list.d/wazuh.list
            apt-get update

            wait_for_apt
            # Install specific version so the agent never runs ahead of the manager
            WAZUH_PKG="wazuh-agent=${WAZUH_AGENT_VERSION}-1"
            if apt_install "$WAZUH_PKG"; then
                # Pin the version — agent must not auto-upgrade past the manager
                apt-mark hold wazuh-agent
                echo "  [V] wazuh-agent pinned at $WAZUH_AGENT_VERSION"
                echo "  To upgrade: ensure manager is upgraded first, then:"
                echo "    sudo apt-mark unhold wazuh-agent && sudo apt-get install wazuh-agent=<version>-1 && sudo apt-mark hold wazuh-agent"
                # Configure Manager Address
                sed -i "s/<address>MANAGER_IP<\/address>/<address>$WAZUH_MANAGER<\/address>/" /var/ossec/etc/ossec.conf
                systemctl enable --now wazuh-agent.service || echo "Warning: service failed to start"
            else
                echo "  [!] Wazuh Agent installation failed — skipping configuration"
            fi
        else
            echo "  [!] Could not download gpg key. Skipping installation."
        fi
    else
        echo "  No Wazuh Manager IP provided. Skipping installation."
    fi
else
    echo "  Skipping Wazuh Agent installation."
fi


echo ""
echo "--- 46. Configure AppArmor ---"
if [[ "$CONFIGURE_APPARMOR" =~ ^[Yy]$ ]]; then

    # Always ensure utilities and profiles are installed
    wait_for_apt
    if apt_install apparmor apparmor-utils apparmor-profiles apparmor-profiles-extra; then

        if [[ "$APPARMOR_ENABLE" =~ ^[Yy]$ ]]; then
            # Ensure AppArmor is enabled in grub if not already
            if ! grep -q "apparmor=1" /etc/default/grub; then
                sed -i 's/GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"/GRUB_CMDLINE_LINUX_DEFAULT="\1 apparmor=1 security=apparmor"/' /etc/default/grub
                update-grub
            fi
            systemctl enable --now apparmor || echo "Warning: could not enable AppArmor"
            echo "  AppArmor enabled."
        else
            systemctl disable apparmor || true
            echo "  AppArmor disabled."
        fi

        if [[ "$APPARMOR_ENABLE" =~ ^[Yy]$ && "$APPARMOR_ENFORCE" =~ ^[Yy]$ ]]; then
            echo "  Setting available profiles to enforce mode..."

            # Enforce all profiles that exist on disk — works across Ubuntu 24 and 26
            # since profile availability differs between releases
            for PROFILE in \
                "usr.sbin.mysqld" \
                "usr.sbin.rsyslogd" \
                "mosquitto" \
                "usr.sbin.nginx" \
                "usr.sbin.sshd"; do
                if [[ -f "/etc/apparmor.d/$PROFILE" ]]; then
                    aa-enforce "/etc/apparmor.d/$PROFILE" \
                        && echo "  [V] $PROFILE: enforce" \
                        || echo "  [!] $PROFILE: failed to enforce"
                else
                    echo "  [-] $PROFILE: no profile available on this release"
                fi
            done

            # For installed services without profiles, generate a minimal profile
            # and set to complain mode so aa-logprof can build a proper profile
            # from real usage. Run aa-logprof after normal use, then aa-enforce.
            echo ""
            echo "  Setting installed services without profiles to complain mode..."
            declare -A APPARMOR_SERVICE_MAP=(
                ["/usr/sbin/nginx"]="nginx"
                ["/usr/sbin/postfix"]="postfix"
                ["/usr/lib/postgresql/$PG_VERSION/bin/postgres"]="postgresql"
                ["/usr/bin/grafana-server"]="grafana-server"
                ["/usr/bin/forgejo"]="forgejo"
            )
            for SERVICE_BIN in "${!APPARMOR_SERVICE_MAP[@]}"; do
                SERVICE="${APPARMOR_SERVICE_MAP[$SERVICE_BIN]}"
                # Skip if binary not installed
                [[ ! -f "$SERVICE_BIN" ]] && continue
                # Skip if service not running
                systemctl is-active --quiet "$SERVICE" 2>/dev/null || continue
                # Skip if profile already loaded
                if aa-status 2>/dev/null | grep -qF "$SERVICE_BIN"; then
                    echo "  [-] $(basename $SERVICE_BIN): profile already loaded, skipping"
                    continue
                fi
                # Generate minimal profile and set to complain mode
                # hangs waiting for input: aa-genprof "$SERVICE_BIN" -f /dev/null 2>/dev/null || true
                aa-complain "$SERVICE_BIN" 2>/dev/null \
                    && echo "  [~] $(basename $SERVICE_BIN): complain mode (run sudo aa-logprof after normal use)" \
                    || echo "  [!] $(basename $SERVICE_BIN): failed to set complain mode"
            done

            # Summary
            echo ""
            echo "  AppArmor status summary:"
            aa-status 2>/dev/null | grep -E "profiles are in enforce|profiles are in complain|processes are in enforce|processes are unconfined"
        else
            echo "  [!] AppArmor installation failed — skipping configuration"
        fi
    elif [[ "$APPARMOR_ENABLE" =~ ^[Yy]$ ]]; then
        echo "  Leaving profiles in complain mode."
        aa-status 2>/dev/null | grep -E "profiles are in enforce|profiles are in complain"
    fi
else
    echo "  Skipping AppArmor configuration."
fi

# Configure modulejail only after all services are running. Otherwise detecting unused modules will be wrong.
echo ""
echo "--- 47. Configure Modulejail kernel blocklist ---"
if [[ "${CONFIGURE_MODULEJAIL:-}" =~ ^[Yy]$ ]]; then

    # Dynamically fetch the latest tag name via the GitHub API
    MODULEJAIL_LATEST=$(curl -sSL https://api.github.com/repos/jnuyens/modulejail/releases/latest 2>/dev/null \
    | jq -r .tag_name 2>/dev/null \
    | sed 's/v//' || true)

    if [[ -z "$MODULEJAIL_LATEST" ]]; then
        echo "  [!] Warning: could not determine latest modulejail version — using fallback $MODULEJAIL_FALLBACK_VERSION"
        MODULEJAIL_LATEST="$MODULEJAIL_FALLBACK_VERSION"
    fi

    echo "  Downloading modulejail script v${MODULEJAIL_LATEST} ..."
    curl -fsSL https://raw.githubusercontent.com/jnuyens/modulejail/v${MODULEJAIL_LATEST}/modulejail -o /tmp/modulejail || true
    if [[ -f "/tmp/modulejail" ]]; then

        # Create a whitelist in case modulejail is installed in a separate run before other networking services
        echo "  Creating module whitelist for networking, firewall, and IDS at /etc/modprobe.d/modulejail-whitelist.conf"
        rm -f /etc/modulejail/whitelist.conf || true
        install -d -m 0755 /etc/modulejail || true
        cat << EOF > /etc/modulejail/whitelist.conf
# Netfilter and Firewall Core
ip_tables
iptable_filter
nf_tables
nfnetlink
x_tables

# Fail2Ban and IP Sets
ip_set
ip_set_hash_ip
ip_set_hash_net

# Suricata IDS Packet Capture
af_packet
nfnetlink_queue
nf_conntrack
# egress-limits (step 49c; 'egress-limits modules' lists them): ct, fib, limit, log, reject
nft_ct
nft_fib
nft_fib_inet
nft_fib_ipv4
nft_fib_ipv6
nft_limit
nft_log
nf_log_syslog
nft_reject
nft_reject_inet
nf_reject_ipv4
nf_reject_ipv6
EOF
        chmod 0644 /etc/modulejail/whitelist.conf || true

        echo "  Running modulejail script to jail unused modules..."
        rm -f /etc/modprobe.d/modulejail-blacklist.conf || true
        sh /tmp/modulejail || true

        if [[ -f "/etc/modprobe.d/modulejail-blacklist.conf" ]]; then
            echo "  [V] Success. To revert: sudo rm /etc/modprobe.d/modulejail-blacklist.conf "
        else
            echo "  [!] No modules jailed"
        fi
    else
        echo "  [!] modulejail download failed"
    fi
else
    echo "  Skipping modulejail."
fi

echo ""
echo "--- 48. Install configuration files ---"

if [[ "$ANY_INSTALL_SET" =~ ^[Yy]$ ]]; then
    # Re-detect installed services now that installation is complete.
    # This updates ISINSTALLED_ variables to include services installed during this run,
    # so config files, Monit links, and restarts apply to all currently installed services.
    sleep 2
    echo "  Detecting installed services (post-install):"
    check_service_installed nginx PROMPT_NGINX ISINSTALLED_NGINX
    check_service_installed valkey-server PROMPT_VALKEY ISINSTALLED_VALKEY
    check_service_installed mysql PROMPT_MYSQL ISINSTALLED_MYSQL
    check_service_installed mariadb PROMPT_MARIADB ISINSTALLED_MARIADB
    check_service_installed postgresql PROMPT_POSTGRESQL ISINSTALLED_POSTGRESQL
    check_service_installed mosquitto PROMPT_MOSQUITTO ISINSTALLED_MOSQUITTO
    check_service_installed postfix PROMPT_POSTFIX ISINSTALLED_POSTFIX
    check_service_installed monit PROMPT_MONIT ISINSTALLED_MONIT
    check_service_installed webmin PROMPT_WEBMIN ISINSTALLED_WEBMIN
    check_service_installed grafana-server PROMPT_GRAFANA ISINSTALLED_GRAFANA
    check_service_installed forgejo PROMPT_FORGEJO ISINSTALLED_FORGEJO
    check_service_installed fail2ban PROMPT_FAIL2BAN ISINSTALLED_FAIL2BAN
    check_service_installed auditd PROMPT_AUDITD ISINSTALLED_AUDITD
    check_service_installed suricata PROMPT_SURICATA ISINSTALLED_SURICATA
    check_service_installed wazuh-agent PROMPT_WAZUHAGENT ISINSTALLED_WAZUHAGENT
    check_service_installed wazuh-manager PROMPT_WAZUHMANAGER ISINSTALLED_WAZUHMANAGER
    check_service_installed livekit PROMPT_LIVEKIT ISINSTALLED_LIVEKIT

    # Snapshot the config folders that have a config test, so a copy that fails its test can be put
    # back before anything is restarted (see cfg_check below). Root only: these folders hold credentials.
    CFG_BACKUP="/root/config-backup/provision_$(date +%F_%H%M%S)"
    install -d -m 700 "$CFG_BACKUP"
    for CFG_DIR in /etc/nginx /etc/mysql /etc/monit; do
        [[ -d "$CFG_DIR" ]] && cp -a --parents "$CFG_DIR" "$CFG_BACKUP"
    done
    echo "  Config snapshot (nginx, mysql, monit) in $CFG_BACKUP"

    # cfg_check <name> <folder> <test command...>
    # Runs the test. On failure: shows the error, restores <folder> from the snapshot and returns 1,
    # so the caller skips that service's restart and it keeps running on the config it already had.
    cfg_check() {
        local name="$1" dir="$2"; shift 2
        if "$@" >/dev/null 2>&1; then
            echo "  [V] $name config test passed"
            return 0
        fi
        echo "  [!] $name config test FAILED ($*):"
        { "$@" 2>&1 || true; } | tail -n 8 | sed 's/^/        /'
        # Copy the snapshot next to the folder, then swap it in (no rsync needed; files added by this run disappear)
        if [[ -d "$CFG_BACKUP$dir" ]] && rm -rf "$dir.cfg-restore" "$dir.cfg-failed" \
           && cp -a "$CFG_BACKUP$dir" "$dir.cfg-restore" \
           && mv "$dir" "$dir.cfg-failed" && mv "$dir.cfg-restore" "$dir"; then
            rm -rf "$dir.cfg-failed"
            echo "      Restored $dir from $CFG_BACKUP; $name is NOT restarted."
            if "$@" >/dev/null 2>&1; then
                echo "      The previous config passes the test."
            else
                echo "      [!] The previous config fails the test too - fix $dir by hand before restarting $name."
            fi
        else
            echo "      [!] Could not restore $dir - fix it by hand before restarting $name."
        fi
        return 1
    }

    if [[ "$INSTALL_MYSQL" =~ ^[Yy]$ && "$ISINSTALLED_MYSQL" == "y" ]]; then
        echo "  Copying MySQL config files"

        if [[ -f $CONFIG_DIR/etc/mysql/mysql.conf.d/mysqld.cnf ]]; then
            cp $CONFIG_DIR/etc/mysql/mysql.conf.d/mysqld.cnf /etc/mysql/mysql.conf.d/mysqld.cnf

            sed -i "s|%%INNODB_BUFFER_POOL_SIZE%%|${MYSQL_BUFFER_POOL_MB}M|g"            /etc/mysql/mysql.conf.d/mysqld.cnf
            sed -i "s|%%INNODB_BUFFER_POOL_INSTANCES%%|${MYSQL_BUFFER_POOL_INSTANCES}|g"  /etc/mysql/mysql.conf.d/mysqld.cnf
            sed -i "s|%%INNODB_BUFFER_POOL_CHUNK_SIZE%%|${MYSQL_BUFFER_POOL_CHUNK_MB}M|g" /etc/mysql/mysql.conf.d/mysqld.cnf
            sed -i "s|%%MAX_CONNECTIONS%%|${MYSQL_MAX_CONNECTIONS}|g"                    /etc/mysql/mysql.conf.d/mysqld.cnf
            sed -i "s|%%INNODB_LOG_BUFFER_SIZE%%|${MYSQL_LOG_BUFFER_MB}M|g"              /etc/mysql/mysql.conf.d/mysqld.cnf
            sed -i "s|%%BINLOG_CACHE_SIZE%%|${MYSQL_BINLOG_CACHE_MB}M|g"                 /etc/mysql/mysql.conf.d/mysqld.cnf
            sed -i "s|%%JOIN_BUFFER_SIZE%%|${MYSQL_JOIN_BUFFER_KB}K|g"                   /etc/mysql/mysql.conf.d/mysqld.cnf
            sed -i "s|%%SORT_BUFFER_SIZE%%|${MYSQL_SORT_BUFFER_KB}K|g"                   /etc/mysql/mysql.conf.d/mysqld.cnf
            sed -i "s|%%READ_BUFFER_SIZE%%|${MYSQL_READ_BUFFER_KB}K|g"                   /etc/mysql/mysql.conf.d/mysqld.cnf
            sed -i "s|%%READ_RND_BUFFER_SIZE%%|${MYSQL_READ_RND_BUFFER_KB}K|g"           /etc/mysql/mysql.conf.d/mysqld.cnf
        fi

        if [[ -f $CONFIG_DIR/etc/systemd/system/mysql.service.d/override.conf ]]; then
            # /etc/security/limits.d/ changes only apply to PAM-authenticated sessions. Services managed by systemd use their own LimitNOFILE directives in their unit files.
            mkdir -p /etc/systemd/system/mysql.service.d
            cp $CONFIG_DIR/etc/systemd/system/mysql.service.d/override.conf /etc/systemd/system/mysql.service.d/override.conf
        fi
    fi

    if [[ "$INSTALL_MARIADB" =~ ^[Yy]$ && "$ISINSTALLED_MARIADB" == "y" ]]; then
        echo "  Copying MariaDB config files"
        # MariaDB uses the same template as MySQL — reuse mysqld.cnf with same placeholders
        if [[ -f $CONFIG_DIR/etc/mysql/mariadb.conf.d/50-server.cnf ]]; then
            mkdir -p /etc/mysql/mariadb.conf.d/
            cp $CONFIG_DIR/etc/mysql/mariadb.conf.d/50-server.cnf /etc/mysql/mariadb.conf.d/50-server.cnf

            sed -i "s|%%INNODB_BUFFER_POOL_SIZE%%|${MYSQL_BUFFER_POOL_MB}M|g"            /etc/mysql/mariadb.conf.d/50-server.cnf
            sed -i "s|%%INNODB_BUFFER_POOL_INSTANCES%%|${MYSQL_BUFFER_POOL_INSTANCES}|g"  /etc/mysql/mariadb.conf.d/50-server.cnf
            sed -i "s|%%INNODB_BUFFER_POOL_CHUNK_SIZE%%|${MYSQL_BUFFER_POOL_CHUNK_MB}M|g" /etc/mysql/mariadb.conf.d/50-server.cnf
            sed -i "s|%%MAX_CONNECTIONS%%|${MYSQL_MAX_CONNECTIONS}|g"                    /etc/mysql/mariadb.conf.d/50-server.cnf
            sed -i "s|%%INNODB_LOG_BUFFER_SIZE%%|${MYSQL_LOG_BUFFER_MB}M|g"              /etc/mysql/mariadb.conf.d/50-server.cnf
            sed -i "s|%%BINLOG_CACHE_SIZE%%|${MYSQL_BINLOG_CACHE_MB}M|g"                 /etc/mysql/mariadb.conf.d/50-server.cnf
            sed -i "s|%%JOIN_BUFFER_SIZE%%|${MYSQL_JOIN_BUFFER_KB}K|g"                   /etc/mysql/mariadb.conf.d/50-server.cnf
            sed -i "s|%%SORT_BUFFER_SIZE%%|${MYSQL_SORT_BUFFER_KB}K|g"                   /etc/mysql/mariadb.conf.d/50-server.cnf
            sed -i "s|%%READ_BUFFER_SIZE%%|${MYSQL_READ_BUFFER_KB}K|g"                   /etc/mysql/mariadb.conf.d/50-server.cnf
            sed -i "s|%%READ_RND_BUFFER_SIZE%%|${MYSQL_READ_RND_BUFFER_KB}K|g"           /etc/mysql/mariadb.conf.d/50-server.cnf
        fi
    fi

    if [[ "$INSTALL_NGINX" =~ ^[Yy]$ && "$ISINSTALLED_NGINX" == "y" ]]; then
        echo "  Copying Nginx config files"
        if [[ -f $CONFIG_DIR/etc/nginx/nginx.conf ]]; then
            cp $CONFIG_DIR/etc/nginx/nginx.conf /etc/nginx/nginx.conf
            NGINX_WORKER_PROCESSES=${NGINX_WORKER_PROCESSES:-auto}
            NGINX_CLIENT_BODY_MAX_SIZE=${NGINX_CLIENT_BODY_MAX_SIZE:-20M}
            sed -i "s|%%NGINX_WORKER_PROCESSES%%|$NGINX_WORKER_PROCESSES|g" /etc/nginx/nginx.conf
            sed -i "s|%%NGINX_CLIENT_BODY_MAX_SIZE%%|$NGINX_CLIENT_BODY_MAX_SIZE|g" /etc/nginx/nginx.conf
        fi

        if [[ -f $CONFIG_DIR/etc/nginx/sites-available/default ]]; then
            # Catch-all site: closes connections for unknown Host / SNI instead of serving /var/www/html
            cp $CONFIG_DIR/etc/nginx/sites-available/default /etc/nginx/sites-available/default
            if [[ ! -d /proc/sys/net/ipv6 || "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" != "0" ]]; then
                sed -i '/listen \[::\]/d' /etc/nginx/sites-available/default   # IPv6 off: [::] listeners would stop nginx
            fi
            nginx_https_behind_stream /etc/nginx/sites-available/default   # LiveKit TURN/TLS owns 443 (no-op otherwise)
            ln -sfn /etc/nginx/sites-available/default /etc/nginx/sites-enabled/default
        fi

        if [[ -f $CONFIG_DIR/etc/systemd/system/nginx.service.d/override.conf ]]; then
            # /etc/security/limits.d/ changes only apply to PAM-authenticated sessions. Services managed by systemd use their own LimitNOFILE directives in their unit files.
            mkdir -p /etc/systemd/system/nginx.service.d
            cp $CONFIG_DIR/etc/systemd/system/nginx.service.d/override.conf /etc/systemd/system/nginx.service.d/override.conf
        fi

        echo "  Testing nginx configuration"
        nginx -T || true
    fi

    if [[ "$INSTALL_VALKEY" =~ ^[Yy]$ && "$ISINSTALLED_VALKEY" == "y" ]]; then
        echo "  Copying Valkey config files"
        if [[ -f $CONFIG_DIR/etc/valkey/valkey.conf ]]; then
            install -m 640 -o root -g valkey $CONFIG_DIR/etc/valkey/valkey.conf /etc/valkey/valkey.conf
            [[ "$VALKEY_SAVE" == "none" ]] && VALKEY_SAVE_VALUE="''" || VALKEY_SAVE_VALUE="$VALKEY_SAVE"
            sed -i "s|%%VALKEY_SAVE%%|$VALKEY_SAVE_VALUE|; s|%%VALKEY_MAXMEMORY%%|$VALKEY_MAXMEMORY|; s|%%VALKEY_POLICY%%|$VALKEY_POLICY|" \
                /etc/valkey/valkey.conf
        fi
        if [[ -f $CONFIG_DIR/etc/systemd/system/valkey-server.service.d/override.conf ]]; then
            # Keeps /etc/valkey read-only for valkey (see the comments in the file); applied by the restart below
            mkdir -p /etc/systemd/system/valkey-server.service.d
            cp $CONFIG_DIR/etc/systemd/system/valkey-server.service.d/override.conf /etc/systemd/system/valkey-server.service.d/override.conf
            systemctl daemon-reload
        fi
        if [[ -n "${VALKEY_PASSWORD:-}" ]]; then
            echo "  Setting the Valkey password (/etc/valkey/valkey-auth.conf)"
            install -m 640 -o root -g valkey /dev/null /etc/valkey/valkey-auth.conf
            printf 'requirepass "%s"\n' "$VALKEY_PASSWORD" > /etc/valkey/valkey-auth.conf
            # include it LAST in valkey.conf, so it overrides any requirepass there
            sed -i '/^include \/etc\/valkey\/valkey-auth\.conf$/d' /etc/valkey/valkey.conf
            printf '\n# Password (requirepass), written by ubuntu_provision.sh\ninclude /etc/valkey/valkey-auth.conf\n' >> /etc/valkey/valkey.conf
        fi
    fi

    if [[ "$INSTALL_POSTGRESQL" =~ ^[Yy]$ && "$ISINSTALLED_POSTGRESQL" == "y" ]]; then
        echo "  Copying PostgreSQL config files"
        PG_CONF="/etc/postgresql/${PG_VERSION}/main/postgresql.conf"
        PG_HBA="/etc/postgresql/${PG_VERSION}/main/pg_hba.conf"

        if [[ -f $CONFIG_DIR/etc/postgresql/postgresql.conf ]]; then
            cp $CONFIG_DIR/etc/postgresql/postgresql.conf "$PG_CONF"

            sed -i "s|%%PG_MAX_CONNECTIONS%%|$PG_MAX_CONNECTIONS|g"                  "$PG_CONF"
            sed -i "s|%%PG_SHARED_BUFFERS%%|${PG_SHARED_BUFFERS_MB}MB|g"             "$PG_CONF"
            sed -i "s|%%PG_WORK_MEM%%|${PG_WORK_MEM_MB}MB|g"                        "$PG_CONF"
            sed -i "s|%%PG_EFFECTIVE_CACHE_SIZE%%|${PG_EFFECTIVE_CACHE_MB}MB|g"      "$PG_CONF"
            sed -i "s|%%PG_MAX_WORKER_PROCESSES%%|$PG_MAX_WORKER_PROCESSES|g"        "$PG_CONF"
            sed -i "s|%%PG_MAX_PARALLEL_WORKERS%%|$PG_MAX_PARALLEL_WORKERS|g"        "$PG_CONF"
            sed -i "s|%%PG_MAX_PARALLEL_WORKERS_PG%%|$PG_MAX_PARALLEL_WORKERS_PG|g"  "$PG_CONF"
            sed -i "s|%%PG_EFFECTIVE_IO_CONCURRENCY%%|$PG_EFFECTIVE_IO_CONCURRENCY|g" "$PG_CONF"
        fi

        if [[ -f $CONFIG_DIR/etc/postgresql/pg_hba.conf ]]; then
            cp $CONFIG_DIR/etc/postgresql/pg_hba.conf "$PG_HBA"
        fi

        if [[ -f $CONFIG_DIR/etc/systemd/system/postgresql.service.d/override.conf ]]; then
            # /etc/security/limits.d/ changes only apply to PAM-authenticated sessions. Services managed by systemd use their own LimitNOFILE directives in their unit files.
            mkdir -p /etc/systemd/system/postgresql.service.d
            cp $CONFIG_DIR/etc/systemd/system/postgresql.service.d/override.conf /etc/systemd/system/postgresql.service.d/override.conf
        fi

        # Set superuser password (PostgreSQL must be running)
        echo "  Setting PostgreSQL superuser password..."
        PG_PASSWORD_ESCAPED=$(printf "%s" "$PG_PASSWORD" | sed "s/'/''/g")
        sudo -u postgres psql -c "ALTER USER postgres WITH PASSWORD '${PG_PASSWORD_ESCAPED}';" || true
    fi

    if [[ "$INSTALL_GRAFANA" =~ ^[Yy]$ && "$ISINSTALLED_GRAFANA" == "y" ]]; then
        echo "  Copying Grafana config files"

        if [[ -f $CONFIG_DIR/etc/grafana/grafana.ini ]]; then
            cp $CONFIG_DIR/etc/grafana/grafana.ini /etc/grafana/grafana.ini

            GRAFANA_RANDOM_SECRET=$(openssl rand -hex 32)
            sed -i "s|%%GRAFANA_RANDOM_SECRET%%|$GRAFANA_RANDOM_SECRET|g"            /etc/grafana/grafana.ini
            sed -i "s|%%GRAFANA_SMTP_ENABLED%%|$GRAFANA_SMTP_ENABLED|g"              /etc/grafana/grafana.ini
            sed -i "s|%%GRAFANA_SMTP_HOST%%|$GRAFANA_SMTP_HOST|g"                    /etc/grafana/grafana.ini
            sed -i "s|%%GRAFANA_SMTP_PORT%%|$GRAFANA_SMTP_PORT|g"                    /etc/grafana/grafana.ini
            sed -i "s|%%GRAFANA_SMTP_USER%%|$GRAFANA_SMTP_USER|g"                    /etc/grafana/grafana.ini
            sed -i "s|%%GRAFANA_SMTP_PASSWORD%%|$GRAFANA_SMTP_PASSWORD|g"            /etc/grafana/grafana.ini
            sed -i "s|%%GRAFANA_SMTP_FROM_ADDRESS%%|$GRAFANA_SMTP_FROM_ADDRESS|g"    /etc/grafana/grafana.ini
            sed -i "s|%%GRAFANA_SMTP_FROM_NAME%%|$GRAFANA_SMTP_FROM_NAME|g"          /etc/grafana/grafana.ini
            sed -i "s|%%GRAFANA_SMTP_EHLO_IDENTITY%%|$GRAFANA_SMTP_EHLO_IDENTITY|g"  /etc/grafana/grafana.ini
            sed -i "s|%%GRAFANA_SMTP_STARTTLS_POLICY%%|$GRAFANA_SMTP_STARTTLS_POLICY|g" /etc/grafana/grafana.ini
        fi
    fi

    if [[ "$INSTALL_FORGEJO" =~ ^[Yy]$ && "$ISINSTALLED_FORGEJO" == "y" ]]; then
        echo "  Copying Forgejo config files"
        if [[ -f $CONFIG_DIR/etc/forgejo/app.ini ]]; then
            cp $CONFIG_DIR/etc/forgejo/app.ini /etc/forgejo/app.ini

            # A separate random secret for each purpose. The two JWT secrets must be 32 bytes in
            # unpadded base64url (Forgejo rejects anything else and rewrites app.ini with its own).
            FORGEJO_SECRET_KEY=$(openssl rand -hex 32)
            FORGEJO_INTERNAL_TOKEN=$(openssl rand -hex 32)
            FORGEJO_LFS_JWT_SECRET=$(openssl rand 32 | base64 | tr '+/' '-_' | tr -d '=\n')
            FORGEJO_JWT_SECRET=$(openssl rand 32 | base64 | tr '+/' '-_' | tr -d '=\n')
            if [[ ${#FORGEJO_SECRET_KEY} -ne 64 || ${#FORGEJO_INTERNAL_TOKEN} -ne 64 \
                  || ${#FORGEJO_LFS_JWT_SECRET} -ne 43 || ${#FORGEJO_JWT_SECRET} -ne 43 ]]; then
                echo "  [!] ERROR: could not generate the Forgejo secrets (openssl). app.ini is incomplete; Forgejo not configured."
                systemctl stop forgejo || true
                die
            fi

            sed -i "s|%%FORGEJO_DOMAIN%%|$FORGEJO_DOMAIN|g"             /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_PORT%%|$FORGEJO_PORT|g"                 /etc/forgejo/app.ini
            # Empty would mean "all interfaces" to Forgejo, so an unset value falls back to the stricter 127.0.0.1
            sed -i "s|%%FORGEJO_HTTP_ADDR%%|${FORGEJO_HTTP_ADDR:-127.0.0.1}|g" /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_SECRET_KEY%%|$FORGEJO_SECRET_KEY|g"     /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_INTERNAL_TOKEN%%|$FORGEJO_INTERNAL_TOKEN|g" /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_LFS_JWT_SECRET%%|$FORGEJO_LFS_JWT_SECRET|g" /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_JWT_SECRET%%|$FORGEJO_JWT_SECRET|g"     /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_DB_TYPE%%|$FORGEJO_DB_TYPE|g"           /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_DB_HOST%%|$FORGEJO_DB_HOST|g"           /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_DB_NAME%%|$FORGEJO_DB_NAME|g"           /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_DB_USER%%|$FORGEJO_DB_USER|g"           /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_DB_PASSWORD%%|$FORGEJO_DB_PASSWORD|g"   /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_MAILER_ENABLED%%|$FORGEJO_MAILER_ENABLED|g" /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_SMTP_ADDR%%|$FORGEJO_SMTP_ADDR|g"           /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_SMTP_PORT%%|$FORGEJO_SMTP_PORT|g"           /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_SMTP_PROTOCOL%%|$FORGEJO_SMTP_PROTOCOL|g"   /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_SMTP_FROM%%|$FORGEJO_SMTP_FROM|g"           /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_SMTP_USER%%|$FORGEJO_SMTP_USER|g"           /etc/forgejo/app.ini
            sed -i "s|%%FORGEJO_SMTP_PASSWORD%%|$FORGEJO_SMTP_PASSWORD|g"   /etc/forgejo/app.ini

            # make app.ini writeable for Forgejo so that it can update the configuration
            chown git:git /etc/forgejo/app.ini || true
            chmod 640 /etc/forgejo/app.ini || true

            # Fail closed: a placeholder left in app.ini (e.g. an empty secret) means the config is incomplete
            FORGEJO_LEFT=$( { grep -o '%%[A-Z_]*%%' /etc/forgejo/app.ini || true; } | sort -u | tr '\n' ' ')
            if [[ -n "$FORGEJO_LEFT" ]]; then
                echo "  [!] /etc/forgejo/app.ini still contains: $FORGEJO_LEFT- Forgejo stopped, fix the file and start it by hand"
                systemctl stop forgejo || true
            fi

            # Restart Forgejo to pick up new config, wait for it to be ready
            FORGEJO_READY=0
            [[ -z "$FORGEJO_LEFT" ]] && echo "  Starting Forgejo..." && { systemctl restart forgejo || true; }
            # 0.0.0.0 also answers on 127.0.0.1; a specific address has to be asked directly
            FORGEJO_CHECK_ADDR="${FORGEJO_HTTP_ADDR:-127.0.0.1}"
            [[ "$FORGEJO_CHECK_ADDR" == "0.0.0.0" ]] && FORGEJO_CHECK_ADDR=127.0.0.1
            for i in {1..30}; do
                [[ -n "$FORGEJO_LEFT" ]] && break
                if curl -s -o /dev/null -4 --max-time 2 "http://${FORGEJO_CHECK_ADDR}:${FORGEJO_PORT}" 2>/dev/null; then
                    FORGEJO_READY=1
                    break
                fi
                sleep 2
            done

            if [[ "$FORGEJO_READY" -eq 1 ]]; then
                echo "  [V] Forgejo is responding — creating admin user..."
                sudo -u git forgejo admin user create \
                    --username "$FORGEJO_ADMIN_USERNAME" \
                    --password "$FORGEJO_ADMIN_PASSWORD" \
                    --email "$FORGEJO_ADMIN_EMAIL" \
                    --admin \
                    --must-change-password=false \
                    --config /etc/forgejo/app.ini 2>/dev/null \
                    && echo "  [V] Admin user created: $FORGEJO_ADMIN_USERNAME" \
                    || echo "  [!] Could not create admin user — may already exist"
            else
                echo "  [!] Forgejo did not respond within 60s — skipping admin user creation"
                echo "      Run manually: sudo -u git forgejo admin user create --username admin --password <pwd> --email <email> --admin"
            fi
        fi
    fi

    if [[ "$INSTALL_POSTFIX" =~ ^[Yy]$ && "$ISINSTALLED_POSTFIX" == "y" ]]; then
        echo "  Configuring Postfix relay"

        if [[ -f $CONFIG_DIR/etc/postfix/main.cf ]]; then
            cp $CONFIG_DIR/etc/postfix/main.cf /etc/postfix/main.cf

            sed -i "s|%%POSTFIX_RELAY_HOST%%|$POSTFIX_RELAY_HOST|g"      /etc/postfix/main.cf
            sed -i "s|%%POSTFIX_RELAY_PORT%%|$POSTFIX_RELAY_PORT|g"      /etc/postfix/main.cf
            sed -i "s|%%POSTFIX_DOMAIN%%|$POSTFIX_DOMAIN|g"              /etc/postfix/main.cf
            sed -i "s|%%POSTFIX_SERVER_HOSTNAME%%|$LOCAL_HOSTNAME|g"     /etc/postfix/main.cf
        fi

        # Set mailname, otherwise outgoing mail will show the server hostname
        echo "$POSTFIX_DOMAIN" > /etc/mailname || true

        # Write and secure SASL credentials, hash, then delete plaintext
        echo "[$POSTFIX_RELAY_HOST]:$POSTFIX_RELAY_PORT $POSTFIX_RELAY_USERNAME:$POSTFIX_RELAY_PASSWORD" > /etc/postfix/sasl_passwd || true
        chmod 600 /etc/postfix/sasl_passwd || true
        postmap /etc/postfix/sasl_passwd || true
        rm -f /etc/postfix/sasl_passwd || true

        # sender_canonical_maps - rewrites envelope and header sender to FROM address
        echo "/.+/    $POSTFIX_FROM_ADDRESS" > /etc/postfix/sender_canonical_maps
        chmod 644 /etc/postfix/sender_canonical_maps
        postmap /etc/postfix/sender_canonical_maps

        # header_check - rewrites From header to FROM address
        echo "/From:.*/    REPLACE From: $POSTFIX_FROM_ADDRESS" > /etc/postfix/header_check
        chmod 644 /etc/postfix/header_check
        postmap /etc/postfix/header_check

        # generic - maps local user@hostname addresses to external FROM address
        HOSTNAME=$(hostname)
        # Users mapped by an earlier run but not named in this one (e.g. INSTALL_DEFAULT=n) keep their mapping
        GENERIC_OLD_USERS=$(sed -nE 's/^([a-z_][a-z0-9_-]*)@.*/\1/p' /etc/postfix/generic 2>/dev/null | sort -u || true)
        echo "root@${HOSTNAME}    $POSTFIX_FROM_ADDRESS" > /etc/postfix/generic
        echo "${USER_SUDO_USER_USERNAME}@${HOSTNAME}    $POSTFIX_FROM_ADDRESS" >> /etc/postfix/generic
        [[ -n "$USER_APP_USERNAME" ]]    && echo "${USER_APP_USERNAME}@${HOSTNAME}    $POSTFIX_FROM_ADDRESS" >> /etc/postfix/generic
        [[ -n "$USER_BACKUP_USERNAME" ]] && echo "${USER_BACKUP_USERNAME}@${HOSTNAME}    $POSTFIX_FROM_ADDRESS" >> /etc/postfix/generic
        [[ -n "$USER_EMERGENCY_USERNAME" ]] && echo "${USER_EMERGENCY_USERNAME}@${HOSTNAME}    $POSTFIX_FROM_ADDRESS" >> /etc/postfix/generic
        for GENERIC_USER in $GENERIC_OLD_USERS; do
            id "$GENERIC_USER" &>/dev/null || continue
            grep -q "^${GENERIC_USER}@" /etc/postfix/generic && continue
            echo "${GENERIC_USER}@${HOSTNAME}    $POSTFIX_FROM_ADDRESS" >> /etc/postfix/generic
        done
        chmod 644 /etc/postfix/generic
        postmap /etc/postfix/generic

        # Forward root mail to alias
        if grep -q "^root:" /etc/aliases; then
            sed -i "s|^root:.*|root: $POSTFIX_ROOT_ALIAS|" /etc/aliases
        else
            echo "root: $POSTFIX_ROOT_ALIAS" >> /etc/aliases
        fi
        newaliases

        systemctl enable --now postfix || echo "Warning: could not start postfix"
    fi

    if [[ "$INSTALL_MONIT" =~ ^[Yy]$ && "$ISINSTALLED_MONIT" == "y" ]]; then
        echo "  Copying Monit config files"

        if [[ -f $CONFIG_DIR/etc/monit/monitrc ]]; then
            cp $CONFIG_DIR/etc/monit/monitrc /etc/monit/monitrc
            chmod 600 /etc/monit/monitrc   # before the mail password goes in

            # Through the local Postfix: no login and no TLS on this hop (Postfix only has a self-signed certificate)
            [[ "$MONIT_USE_POSTFIX" =~ ^[Yy]$ ]] && sed -i '/# mail-login$/d' /etc/monit/monitrc
            sed -i "s|%%MONIT_HOST_NAME%%|$MONIT_HOST_NAME|g"            /etc/monit/monitrc
            sed -i "s|%%MONIT_MAILSERVER_HOST%%|$MONIT_MAILSERVER_HOST|g"    /etc/monit/monitrc
            sed -i "s|%%MONIT_MAILSERVER_PORT%%|$MONIT_MAILSERVER_PORT|g"    /etc/monit/monitrc
            sed -i "s|%%MONIT_MAILSERVER_USERNAME%%|$MONIT_MAILSERVER_USERNAME|g" /etc/monit/monitrc
            sed -i "s|%%MONIT_MAILSERVER_PASSWORD%%|$MONIT_MAILSERVER_PASSWORD|g" /etc/monit/monitrc
            sed -i "s|%%MONIT_ALERT_SENDER%%|$MONIT_ALERT_SENDER|g"          /etc/monit/monitrc
            sed -i "s|%%MONIT_ALERT_RECIPIENT%%|$MONIT_ALERT_RECIPIENT|g"    /etc/monit/monitrc
        fi

        # Set strict permissions since monitrc contains credentials
        chmod 600 /etc/monit/monitrc

        # Monit needs to be in group sudo to give its socket to that group: Ubuntu's unit takes CAP_CHOWN away from it.
        # The reasoning is in the drop-in. It takes effect with the daemon-reload and restart below (a reload is not enough).
        MONIT_DROPIN=etc/systemd/system/monit.service.d/socket-group.conf
        if [[ -f "$CONFIG_DIR/$MONIT_DROPIN" ]]; then
            install -D -m 644 -o root -g root "$CONFIG_DIR/$MONIT_DROPIN" "/$MONIT_DROPIN"
        else
            echo "  [!] $CONFIG_DIR/$MONIT_DROPIN not found - Monit cannot create its socket without it"
        fi

        # The openssh-server check expects mode 600, as CIS hardening and the web app setup's install.sh make it
        [[ -f /etc/ssh/sshd_config ]] && chmod 600 /etc/ssh/sshd_config

        # Valkey's check used to be called valkey-server. The web app setup installs the same check as 'valkey', and
        # Monit refuses its whole config when a check exists twice.
        rm -f /etc/monit/conf-enabled/valkey-server /etc/monit/conf-available/valkey-server

        # Copy and link only the conf-available files for installed services
        for SERVICE in \
            "$( [[ "$ISINSTALLED_MYSQL"      == "y" ]] && echo mysql )" \
            "$( [[ "$ISINSTALLED_MARIADB"    == "y" ]] && echo mariadb )" \
            "$( [[ "$ISINSTALLED_NGINX"      == "y" ]] && echo nginx )" \
            "$( [[ "$ISINSTALLED_VALKEY"     == "y" ]] && echo valkey )" \
            "$( [[ "$ISINSTALLED_POSTGRESQL" == "y" ]] && echo postgresql )" \
            "$( [[ "$ISINSTALLED_MOSQUITTO"  == "y" ]] && echo mosquitto )" \
            "$( [[ "$ISINSTALLED_POSTFIX"    == "y" ]] && echo postfix )" \
            "$( [[ "$ISINSTALLED_WEBMIN"     == "y" ]] && echo webmin )" \
            "$( [[ "$ISINSTALLED_GRAFANA"    == "y" ]] && echo grafana-server )" \
            "$( [[ "$ISINSTALLED_FORGEJO"    == "y" ]] && echo forgejo )" \
            "$( [[ "$ISINSTALLED_LIVEKIT"    == "y" ]] && echo livekit )" \
            "$( [[ "$ISINSTALLED_WAZUHMANAGER" == "y" ]] && echo wazuh-indexer )" \
            "$( [[ "$ISINSTALLED_WAZUHMANAGER" == "y" ]] && echo wazuh-manager )" \
            "$( [[ "$ISINSTALLED_WAZUHMANAGER" == "y" ]] && echo wazuh-dashboard )" \
            "openssh-server"; do
            [[ -z "$SERVICE" ]] && continue
            SRC="$CONFIG_DIR/etc/monit/conf-available/$SERVICE"
            DEST="/etc/monit/conf-available/$SERVICE"
            LINK="/etc/monit/conf-enabled/$SERVICE"
            if [[ -f "$SRC" ]]; then
                cp -f "$SRC" "$DEST"
                # Substitute version-specific paths
                if [[ "$SERVICE" == "postgresql" ]]; then
                    sed -i "s|%%PG_VERSION%%|$PG_VERSION|g" "$DEST"
                fi
                rm -f "$LINK"
                ln -s "$DEST" /etc/monit/conf-enabled/
            else
                echo "  Warning: Monit config not found for $SERVICE, skipping."
            fi
        done

        # Link remaining utilities. The file is always refreshed (a re-run picks up a changed check);
        # the link is only created when missing.
        for UTILITY in "reboot-required" "disk-alerts"; do
            SRC="$CONFIG_DIR/etc/monit/conf-available/$UTILITY"
            DEST="/etc/monit/conf-available/$UTILITY"
            LINK="/etc/monit/conf-enabled/$UTILITY"
            [[ ! -f "$SRC" ]] && continue
            if [[ "$UTILITY" == "reboot-required" ]]; then
                # The check runs this helper; without it Monit would alert on every cycle
                if [[ -f "$CONFIG_DIR/usr/local/sbin/reboot-required-check" ]]; then
                    install -m 755 -o root -g root "$CONFIG_DIR/usr/local/sbin/reboot-required-check" /usr/local/sbin/reboot-required-check
                else
                    echo "  [!] $CONFIG_DIR/usr/local/sbin/reboot-required-check not found - reboot-required check not enabled"
                    rm -f "$LINK"; continue
                fi
            fi
            cp -f "$SRC" "$DEST"
            [[ -L "$LINK" ]] || ln -s "$DEST" /etc/monit/conf-enabled/
        done

        # Password expiry check requested by the CIS hardening step (Monit did not exist yet at that point)
        if [[ "${MONIT_PASSWORD_EXPIRY_PENDING:-n}" == "y" ]]; then
            setup_monit_password_expiry || echo "  [!] Monit password expiry check could not be configured"
            MONIT_PASSWORD_EXPIRY_PENDING=done
        fi

        # Remove conf-enabled links for services that are no longer installed
        declare -A SERVICE_VAR_MAP=(
            ["mysql"]="ISINSTALLED_MYSQL"
            ["mariadb"]="ISINSTALLED_MARIADB"
            ["nginx"]="ISINSTALLED_NGINX"
            ["valkey"]="ISINSTALLED_VALKEY"
            ["postgresql"]="ISINSTALLED_POSTGRESQL"
            ["mosquitto"]="ISINSTALLED_MOSQUITTO"
            ["postfix"]="ISINSTALLED_POSTFIX"
            ["webmin"]="ISINSTALLED_WEBMIN"
            ["grafana-server"]="ISINSTALLED_GRAFANA"
            ["forgejo"]="ISINSTALLED_FORGEJO"
            ["livekit"]="ISINSTALLED_LIVEKIT"
            ["wazuh-indexer"]="ISINSTALLED_WAZUHMANAGER"
            ["wazuh-manager"]="ISINSTALLED_WAZUHMANAGER"
            ["wazuh-dashboard"]="ISINSTALLED_WAZUHMANAGER"
        )
        for LINK in /etc/monit/conf-enabled/*; do
            [[ -L "$LINK" ]] || continue
            SERVICE=$(basename "$LINK")
            [[ "$SERVICE" == "openssh-server" ]] && continue
            ISINSTALLED_VAR="${SERVICE_VAR_MAP[$SERVICE]:-}"
            if [[ -n "$ISINSTALLED_VAR" && "${!ISINSTALLED_VAR}" == "n" ]]; then
                rm -f "$LINK"
                echo "  Removed Monit link for $SERVICE (no longer installed)"
            fi
        done
    fi

    if [[ "${MONIT_PASSWORD_EXPIRY_PENDING:-n}" == "y" ]]; then
        echo "  [!] Monit was not installed/configured, so the CIS password expiry check was NOT set up."
    fi

    # Wazuh Agent log monitoring configuration
    if [[ "$INSTALL_WAZUHAGENT" =~ ^[Yy]$ && "$ISINSTALLED_WAZUHAGENT" == "y" && -f /var/ossec/etc/ossec.conf ]]; then
        echo "  Configuring Wazuh log monitoring..."

        append_localfile_to_ossec() {
            local guard="$1"
            local xml="$2"
            if ! grep -qF "$guard" /var/ossec/etc/ossec.conf; then
                printf "\n<ossec_config>\n%s\n</ossec_config>\n" "$xml" \
                    >> /var/ossec/etc/ossec.conf
                echo "  [+] Added log monitor: $guard"
            else
                echo "  [=] Already present: $guard"
            fi
        }

        append_localfile_to_ossec "/var/log/syslog" \
    '  <localfile>
        <log_format>syslog</log_format>
        <location>/var/log/syslog</location>
      </localfile>'

        if [[ "$ISINSTALLED_AUDITD" == "y" ]]; then
            append_localfile_to_ossec "/var/log/audit/audit.log" \
    '  <localfile>
        <log_format>audit</log_format>
        <location>/var/log/audit/audit.log</location>
      </localfile>'
        fi

        if [[ "$ISINSTALLED_NGINX" == "y" ]]; then
            append_localfile_to_ossec "/var/log/nginx/access.log" \
    '  <localfile>
        <log_format>apache</log_format>
        <location>/var/log/nginx/access.log</location>
      </localfile>
      <localfile>
        <log_format>apache</log_format>
        <location>/var/log/nginx/error.log</location>
      </localfile>'

            if [[ -f /var/lib/coraza-nginx/build.stamp ]]; then
                append_localfile_to_ossec "/var/log/nginx/coraza_audit.json" \
    '  <localfile>
        <log_format>json</log_format>
        <location>/var/log/nginx/coraza_audit.json</location>
      </localfile>'
            fi
        fi

        if [[ "$ISINSTALLED_MYSQL" == "y" || "$ISINSTALLED_MARIADB" == "y" ]]; then
            append_localfile_to_ossec "/var/log/mysql/error.log" \
    '  <localfile>
        <log_format>mysql_log</log_format>
        <location>/var/log/mysql/error.log</location>
      </localfile>'
        fi

        if [[ "$ISINSTALLED_POSTGRESQL" == "y" ]]; then
            append_localfile_to_ossec "postgresql-${PG_VERSION}-main.log" \
    "  <localfile>
        <log_format>postgresql_log</log_format>
        <location>/var/log/postgresql/postgresql-${PG_VERSION}-main.log</location>
      </localfile>"
        fi

        if [[ "$ISINSTALLED_GRAFANA" == "y" ]]; then
            append_localfile_to_ossec "/var/log/grafana/grafana.log" \
    '  <localfile>
        <log_format>syslog</log_format>
        <location>/var/log/grafana/grafana.log</location>
      </localfile>'
        fi

        if [[ "$ISINSTALLED_FORGEJO" == "y" ]]; then
            append_localfile_to_ossec "/var/lib/forgejo/log/gitea.log" \
    '  <localfile>
        <log_format>syslog</log_format>
        <location>/var/lib/forgejo/log/gitea.log</location>
      </localfile>
      <localfile>
        <log_format>syslog</log_format>
        <location>/var/lib/forgejo/log/access.log</location>
      </localfile>'
        fi

        if [[ "$ISINSTALLED_SURICATA" == "y" ]]; then
            append_localfile_to_ossec "/var/log/suricata/eve.json" \
    '  <localfile>
        <log_format>json</log_format>
        <location>/var/log/suricata/eve.json</location>
      </localfile>'
        fi

        if [[ "$ISINSTALLED_POSTFIX" == "y" ]]; then
            append_localfile_to_ossec "/var/log/mail.log" \
    '  <localfile>
        <log_format>syslog</log_format>
        <location>/var/log/mail.log</location>
      </localfile>'
        fi

        echo "  Wazuh log monitoring configured."
    fi
    
    # Wazuh-Agent self-monitoring adjustment for server running Wazuh-Manager
    if [[ "$INSTALL_WAZUHAGENT" =~ ^[Yy]$ && "$ISINSTALLED_WAZUHAGENT" == "y" && -f /var/ossec/etc/ossec.conf ]]; then
        if [[ "$INSTALL_WAZUHMANAGER" =~ ^[Yy]$ || "$ISINSTALLED_WAZUHMANAGER" == "y" ]]; then
            echo "  [Wazuh] Manager detected — adjusting agent for local self-monitoring ..."
    
            # Point agent to localhost instead of external manager IP
            sed -i 's|<address>.*</address>|<address>127.0.0.1</address>|' \
                /var/ossec/etc/ossec.conf
    
            # Add syscheck exclusions and monitors (idempotent)
            if ! grep -qF 'Exclude noisy Wazuh runtime directories' /var/ossec/etc/ossec.conf; then
                sed -i '/<\/syscheck>/i \
        <!-- Exclude noisy Wazuh runtime directories -->\
        <ignore>/var/ossec/queue</ignore>\
        <ignore>/var/ossec/logs</ignore>\
        <ignore>/var/ossec/stats</ignore>\
        <ignore>/var/ossec/var</ignore>\
        <ignore>/var/ossec/tmp</ignore>\
        <!-- Monitor sensitive Wazuh config and binaries -->\
        <directories check_all="yes" realtime="yes">/var/ossec/etc</directories>\
        <directories check_all="yes" realtime="yes">/var/ossec/bin</directories>\
        <directories check_all="yes" realtime="yes">/var/ossec/active-response</directories>' \
                    /var/ossec/etc/ossec.conf
                echo "  [+] Wazuh syscheck exclusions and monitors added"
            else
                echo "  [=] Wazuh syscheck config already present"
            fi
    
            # Restart agent after config changes (manager must already be running)
            systemctl restart wazuh-agent || echo "  [!] Warning: wazuh-agent restart failed"
            echo "  [V] Wazuh agent configured for manager self-monitoring"
        fi
    fi    


    # Which services to test and restart: in a full run every installed one, in a targeted run (INSTALL_DEFAULT=n) only the
    # selected ones - nothing changed for the others. Monit always: it remembers the checksums of the programs it watches,
    # so without a restart it would stop monitoring a service that was just reinstalled.
    restart_wanted() {   # restart_wanted KEY
        local inst="ISINSTALLED_$1" sel="INSTALL_$1"
        [[ "${!inst:-n}" == "y" ]] || return 1
        [[ "$TARGETED_RUN" != "y" || "$1" == "MONIT" || "${!sel:-n}" =~ ^[Yy]$ ]]
    }

    # Test the copied configs first. A failed test restores the snapshot and skips that restart.
    # (MariaDB, Valkey and the rest have no reliable offline config test and are restarted as before.)
    echo "  Testing configs before restarting"
    CFG_OK_MYSQL=y; CFG_OK_NGINX=y; CFG_OK_MONIT=y
    systemctl daemon-reload
    if restart_wanted MYSQL; then
        cfg_check MySQL /etc/mysql mysqld --validate-config || CFG_OK_MYSQL=n
    fi
    if restart_wanted NGINX; then
        cfg_check nginx /etc/nginx nginx -t || CFG_OK_NGINX=n
    fi
    if restart_wanted MONIT; then
        cfg_check Monit /etc/monit monit -t || CFG_OK_MONIT=n
    fi

    # Restart services to apply new configs
    echo "  Restarting services to apply configs"
    RESTART_KEPT=()   # installed, but left running as they are
    for RESTART_ITEM in MYSQL:mysql MARIADB:mariadb NGINX:nginx VALKEY:valkey-server POSTGRESQL:postgresql POSTFIX:postfix \
                        GRAFANA:grafana-server FORGEJO:forgejo MOSQUITTO:mosquitto MONIT:monit WAZUHAGENT:wazuh-agent; do
        RESTART_KEY="${RESTART_ITEM%%:*}"; RESTART_UNIT="${RESTART_ITEM#*:}"
        if restart_wanted "$RESTART_KEY"; then
            RESTART_OK="CFG_OK_$RESTART_KEY"   # only set for the services with a config test
            [[ "${!RESTART_OK:-y}" == "y" ]] || continue
            echo "  Restarting $RESTART_UNIT"
            systemctl restart "$RESTART_UNIT" || echo "  [!] $RESTART_UNIT did not restart - check: journalctl -u $RESTART_UNIT"
        else
            RESTART_INST="ISINSTALLED_$RESTART_KEY"
            [[ "${!RESTART_INST:-n}" == "y" ]] && RESTART_KEPT+=("$RESTART_UNIT")
        fi
    done
    sleep 2
    if (( ${#RESTART_KEPT[@]} > 0 )); then
        echo "  Not selected, so not restarted: ${RESTART_KEPT[*]}"
        if [[ "$CONFIGURE_APPARMOR" =~ ^[Yy]$ ]]; then
            echo "  [!] AppArmor profiles only apply to these once they are restarted: sudo systemctl restart <service>"
        fi
    fi
    # When Monit cannot set up its socket it only logs that and keeps running, and 'monit -t' does not notice: check it here.
    # Only for our own 'set httpd' line; a server with another Monit setup is left alone.
    if restart_wanted MONIT && [[ "$CFG_OK_MONIT" == "y" ]] \
       && grep -qsE '^set httpd unixsocket /run/monit\.sock uid root gid sudo permission 0660( |$)' /etc/monit/monitrc; then
        MONIT_SOCK=""
        for _ in {1..10}; do
            MONIT_SOCK=$(stat -c '%F %U:%G %a' /run/monit.sock 2>/dev/null || true)
            [[ "$MONIT_SOCK" == "socket root:sudo 660" ]] && break
            sleep 1
        done
        if [[ "$MONIT_SOCK" == "socket root:sudo 660" ]]; then
            echo "  [V] Monit socket /run/monit.sock is there (root and group sudo only)"
        else
            echo "  [!] Monit socket /run/monit.sock: expected 'socket root:sudo 660', found '${MONIT_SOCK:-nothing}'"
            echo "      Monit's web interface, 'monit status' and 'monit summary' do not work. Last HTTP message in its log:"
            { grep -a 'HTTP server' /var/log/monit.log 2>/dev/null || true; } | tail -n 1 | sed 's/^/        /'
            echo "      See howto/howto-monit.md, Troubleshoot"
        fi
    fi
    if [[ "$CFG_OK_MYSQL$CFG_OK_NGINX$CFG_OK_MONIT" != "yyy" ]]; then
        echo "  [!] At least one config failed its test and was rolled back (see above). Snapshot: $CFG_BACKUP"
    fi

    echo "  Configuration files installed."

else
    echo "  Skipping configuration files"
fi

echo ""
echo "--- 48b. Let's Encrypt certificate and placeholder site ---"

# Creates the placeholder nginx site for LETSENCRYPT_DOMAIN, gets the certificate and turns on the forced
# http -> https redirect. Returns 1 on any failure (set -e is off inside, so every step is checked).
# Nothing that already exists is overwritten: a site file of that name that this script did not write stops it.
setup_letsencrypt_site() {
    local d="$LETSENCRYPT_DOMAIN" site link mark webroot v6=""
    site="/etc/nginx/sites-available/$d"
    link="/etc/nginx/sites-enabled/$d"
    webroot="/var/www/$d"
    mark="# Managed by ubuntu_provision.sh (Let's Encrypt placeholder site)"

    valid_le_domain "$d" >/dev/null || { echo "  [!] Invalid domain '$d' - skipped"; return 1; }
    valid_le_email "${LETSENCRYPT_EMAIL:-}" >/dev/null || { echo "  [!] Missing or invalid contact email - skipped"; return 1; }
    command -v nginx >/dev/null 2>&1 || { echo "  [!] nginx is not installed - skipped"; return 1; }
    if [[ -e "$site" || -L "$link" ]] && ! grep -qF "$mark" "$site" 2>/dev/null; then
        echo "  [!] $site or $link already exists and was not written by this script - not touching it"
        return 1
    fi
    if [[ -d /proc/sys/net/ipv6 && "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" == "0" ]]; then
        v6="y"
    fi

    apt_install certbot python3-certbot-nginx || { echo "  [!] certbot could not be installed - skipped"; return 1; }
    if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
        ufw allow 80/tcp && ufw allow 443/tcp
    fi

    # 1. Temporary HTTP-only site for the challenge (no certificate exists yet)
    if [[ ! -f "/etc/letsencrypt/live/$d/fullchain.pem" ]]; then
        {
            echo "$mark"
            echo "server {"
            echo "    listen 80;"
            [[ -n "$v6" ]] && echo "    listen [::]:80;"
            echo "    server_name $d;"
            echo "    location / { return 404; }"
            echo "}"
        } > "$site"
        ln -sfn "$site" "$link"
        if ! nginx -t || ! systemctl reload nginx; then
            echo "  [!] nginx rejects even the temporary site - fix the nginx config first"
            rm -f -- "$link" "$site"
            return 1
        fi
        local args=(certonly --nginx -d "$d" --non-interactive --agree-tos --no-eff-email -m "$LETSENCRYPT_EMAIL")
        [[ "${LETSENCRYPT_STAGING:-n}" =~ ^[Yy]$ ]] && args+=(--staging)
        echo "  Requesting the certificate for $d ..."
        if ! certbot "${args[@]}" || [[ ! -f "/etc/letsencrypt/live/$d/fullchain.pem" ]]; then
            echo "  [!] Certificate request failed. Check that $d points to this server and that ports 80/443 are reachable."
            echo "      Retry later with: certbot ${args[*]}"
            rm -f -- "$link" "$site"
            systemctl reload nginx || true
            return 1
        fi
    else
        echo "  A certificate for $d already exists - reusing it."
    fi

    # 2. The real site: port 80 only redirects to https, port 443 serves a placeholder page
    mkdir -p "$webroot" || return 1
    printf '<!doctype html>\n<html><head><meta charset="utf-8"><title>%s</title></head>\n<body><p>%s</p></body></html>\n' "$d" "$d" > "$webroot/index.html"
    chmod 755 "$webroot"; chmod 644 "$webroot/index.html"
    {
        echo "$mark"
        echo "server {"
        echo "    listen 80;"
        [[ -n "$v6" ]] && echo "    listen [::]:80;"
        echo "    server_name $d;"
        echo "    return 301 https://\$host\$request_uri;"
        echo "}"
        echo ""
        echo "server {"
        echo "    listen 443 ssl;"
        [[ -n "$v6" ]] && echo "    listen [::]:443 ssl;"
        echo "    server_name $d;"
        echo "    ssl_certificate     /etc/letsencrypt/live/$d/fullchain.pem;"
        echo "    ssl_certificate_key /etc/letsencrypt/live/$d/privkey.pem;"
        echo "    root $webroot;"
        echo "    index index.html;"
        echo "    location / { try_files \$uri \$uri/ =404; }"
        echo "}"
    } > "$site"
    nginx_https_behind_stream "$site"   # LiveKit TURN/TLS owns 443 (no-op otherwise)
    ln -sfn "$site" "$link"
    if ! nginx -t || ! systemctl reload nginx; then
        echo "  [!] nginx rejects the final site config - disabling it again (certificate kept)"
        rm -f -- "$link"
        systemctl reload nginx || true
        return 1
    fi

    systemctl enable --now certbot.timer >/dev/null 2>&1 || echo "  [!] Could not enable certbot.timer - renewals will not run automatically"
    echo "  [V] $d: certificate installed, http -> https redirect active, placeholder page in $webroot"
    echo "  Renewal test (certbot renew --dry-run):"
    certbot renew --dry-run >/dev/null 2>&1 && echo "  [V] Renewal dry-run succeeded" || echo "  [!] Renewal dry-run failed - run 'certbot renew --dry-run' to see why"
    echo "  Local check: https -> $(curl -sk --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$d:443:127.0.0.1" "https://$d/" 2>/dev/null || true)," \
         "http -> $(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$d:80:127.0.0.1" "http://$d/" 2>/dev/null || true) (expected 200 and 301)"
    return 0
}

if [[ "${INSTALL_LETSENCRYPT:-n}" =~ ^[Yy]$ ]]; then
    setup_letsencrypt_site || echo "  [!] Let's Encrypt setup did not complete (see above); provisioning continues"
else
    echo "  Skipping Let's Encrypt."
fi

echo ""
echo "--- 48c. LiveKit media server ---"

LK_ETC=/etc/livekit
LK_CONF="$LK_ETC/livekit.yaml"
LK_KEYS="$LK_ETC/keys.yaml"
LK_BIN=/usr/local/bin/livekit-server
LK_UNIT=/etc/systemd/system/livekit.service
LK_SITE=/etc/nginx/sites-available/livekit
LK_SITE_LINK=/etc/nginx/sites-enabled/livekit
LK_REALIP_CONF=/etc/nginx/conf.d/livekit-realip.conf
LK_ACME_ROOT=/var/www/letsencrypt
LK_RENEW_HOOK=/etc/letsencrypt/renewal-hooks/deploy/50-livekit-nginx-reload
LK_MARK="# Managed by ubuntu_provision.sh (LiveKit)"
LK_HTTP_PORT=7880      # LiveKit signalling + server API, bound to 127.0.0.1 only (nginx in front)
LK_TCP_PORT=7881       # ICE over TCP, public
LK_TURN_UDP_PORT=3478  # TURN/UDP, public
LK_TURN_TLS_PORT=5349  # plain TURN behind nginx (PROXY protocol), never opened in UFW
LK_TURN_TLS_LOCAL=5350 # nginx stream TLS terminator for the TURN domain, 127.0.0.1 only
LK_HTTPS_LOCAL=8443    # http-block https servers when the stream router owns 443, 127.0.0.1 only

# Prints "KEY SECRET" from an existing keys file written by this script, when it is well-formed.
lk_existing_keys() {
    local line
    [[ -f "$LK_KEYS" ]] && grep -qF "$LK_MARK" "$LK_KEYS" || return 1
    line=$(grep -vE '^[[:space:]]*(#|$)' "$LK_KEYS" | head -n1)
    [[ "$line" =~ ^([A-Za-z0-9]{8,64}):[[:space:]]+([A-Za-z0-9]{32,128})$ ]] || return 1
    printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
}

# Downloads the release archive and its checksum file, and installs livekit-server only when the archive's
# SHA-256 is listed in that file. Sets LK_VERSION. Returns 1 (nothing installed) on any failure.
lk_install_binary() {
    local ver arch tmp tgz sums base line
    ver=$(curl -fsS --max-time 10 https://api.github.com/repos/livekit/livekit/releases/latest 2>/dev/null \
          | jq -r '.tag_name // empty' 2>/dev/null | sed 's/^v//' || true)
    if [[ ! "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "  [!] Could not determine the latest LiveKit version - using fallback $LIVEKIT_FALLBACK_VERSION"
        ver="$LIVEKIT_FALLBACK_VERSION"
    fi
    [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "  [!] Invalid LiveKit version '$ver'"; return 1; }
    case "$MACHINE_ARCH" in
        x86_64)  arch=amd64 ;;
        aarch64) arch=arm64 ;;
        *) echo "  [!] No LiveKit build for $MACHINE_ARCH"; return 1 ;;
    esac
    tgz="livekit_${ver}_linux_${arch}.tar.gz"
    sums="livekit_${ver}_checksums.txt"
    base="https://github.com/livekit/livekit/releases/download/v${ver}"
    tmp=$(mktemp -d) || return 1
    echo "  Downloading LiveKit $ver ($tgz) ..."
    if ! curl -fsSL --max-time 300 -o "$tmp/$tgz" "$base/$tgz" || ! curl -fsSL --max-time 30 -o "$tmp/$sums" "$base/$sums"; then
        echo "  [!] Could not download $base/$tgz or its checksum file"
        rm -rf "$tmp"; return 1
    fi
    # Fail closed: exactly one well-formed checksum line for this archive, and it must match
    line=$(awk -v f="$tgz" '$2 == f || $2 == "*" f' "$tmp/$sums")
    if [[ $(printf '%s\n' "$line" | grep -c .) -ne 1 || ! "$line" =~ ^[0-9a-f]{64}[[:space:]] ]] \
       || ! (cd "$tmp" && printf '%s  %s\n' "${line%% *}" "$tgz" | sha256sum -c --status -); then
        echo "  [!] $tgz does not match the SHA-256 in $sums - LiveKit NOT installed"
        rm -rf "$tmp"; return 1
    fi
    mkdir "$tmp/x"
    if ! tar -xzf "$tmp/$tgz" -C "$tmp/x" --no-same-owner --no-same-permissions || [[ ! -f "$tmp/x/livekit-server" ]]; then
        echo "  [!] livekit-server not found in $tgz"
        rm -rf "$tmp"; return 1
    fi
    install -m 755 -o root -g root "$tmp/x/livekit-server" "$LK_BIN"
    rm -rf "$tmp"
    LK_VERSION="$ver"
    echo "  [V] LiveKit $ver installed in $LK_BIN (SHA-256 verified)"
}

# certonly via the webroot served by the port-80 server of the LiveKit site
lk_get_cert() {
    local d="$1" args
    if [[ -f "/etc/letsencrypt/live/$d/fullchain.pem" && -f "/etc/letsencrypt/live/$d/privkey.pem" ]]; then
        echo "  A certificate for $d already exists - reusing it."
        return 0
    fi
    args=(certonly --webroot -w "$LK_ACME_ROOT" -d "$d" --cert-name "$d" --non-interactive --agree-tos --no-eff-email -m "$LIVEKIT_LE_EMAIL")
    [[ "${LIVEKIT_LE_STAGING:-n}" =~ ^[Yy]$ ]] && args+=(--staging)
    echo "  Requesting the certificate for $d ..."
    if ! certbot "${args[@]}" || [[ ! -f "/etc/letsencrypt/live/$d/fullchain.pem" ]]; then
        echo "  [!] Certificate request for $d failed. Check that $d points to this server and port 80 is reachable."
        echo "      Retry later with: certbot ${args[*]}"
        return 1
    fi
}

# Port 80 server of the LiveKit site: ACME challenges for both names, everything else redirects to https
lk_http_server_block() {
    echo "server {"
    echo "    listen 80;"
    [[ -n "$1" ]] && echo "    listen [::]:80;"
    echo "    server_name $LIVEKIT_DOMAIN${LIVEKIT_TURN_DOMAIN:+ $LIVEKIT_TURN_DOMAIN};"
    echo "    location ^~ /.well-known/acme-challenge/ { root $LK_ACME_ROOT; default_type text/plain; }"
    echo "    location / { return 301 https://\$host\$request_uri; }"
    echo "}"
}

setup_livekit() {
    local sni="" v6="" keypair api_key api_secret webhook allow a f rc
    local -a lk_sites_changed=()

    # 1. Fail closed: every value is checked again here (it may come from an edited .conf); nothing is guessed
    valid_le_domain "${LIVEKIT_DOMAIN:-}" >/dev/null       || { echo "  [!] Missing or invalid LIVEKIT_DOMAIN - skipped"; return 1; }
    valid_le_email "${LIVEKIT_LE_EMAIL:-}" >/dev/null      || { echo "  [!] Missing or invalid LIVEKIT_LE_EMAIL - skipped"; return 1; }
    valid_lk_node_ip "${LIVEKIT_NODE_IP:-}" >/dev/null     || { echo "  [!] Missing or invalid LIVEKIT_NODE_IP - skipped"; return 1; }
    valid_lk_port "${LIVEKIT_RTC_PORT_START:-}" >/dev/null && valid_lk_port "${LIVEKIT_RTC_PORT_END:-}" >/dev/null \
        && (( LIVEKIT_RTC_PORT_END > LIVEKIT_RTC_PORT_START )) || { echo "  [!] Missing or invalid LIVEKIT_RTC_PORT_START/END - skipped"; return 1; }
    for a in $LK_HTTP_PORT $LK_TCP_PORT $LK_TURN_UDP_PORT $LK_TURN_TLS_PORT $LK_TURN_TLS_LOCAL $LK_HTTPS_LOCAL; do
        if (( a >= LIVEKIT_RTC_PORT_START && a <= LIVEKIT_RTC_PORT_END )); then
            echo "  [!] The media port range $LIVEKIT_RTC_PORT_START-$LIVEKIT_RTC_PORT_END includes port $a used by LiveKit/nginx - skipped"; return 1
        fi
    done
    valid_lk_participants "${LIVEKIT_ROOM_MAX_PARTICIPANTS:-}" >/dev/null || { echo "  [!] Missing or invalid LIVEKIT_ROOM_MAX_PARTICIPANTS - skipped"; return 1; }
    valid_lk_webhook "${LIVEKIT_WEBHOOK_URL:-}" >/dev/null     || { echo "  [!] Missing or invalid LIVEKIT_WEBHOOK_URL (use 'none' for no webhook) - skipped"; return 1; }
    valid_lk_allow_list "${LIVEKIT_API_ALLOW_FROM:-}" >/dev/null || { echo "  [!] Missing or invalid LIVEKIT_API_ALLOW_FROM (use 'none' for nobody) - skipped"; return 1; }
    case "${LIVEKIT_TURN_TLS:-}" in
        [Yy])
            valid_le_domain "${LIVEKIT_TURN_DOMAIN:-}" >/dev/null || { echo "  [!] Missing or invalid LIVEKIT_TURN_DOMAIN - skipped"; return 1; }
            [[ "$LIVEKIT_TURN_DOMAIN" != "$LIVEKIT_DOMAIN" ]]      || { echo "  [!] LIVEKIT_TURN_DOMAIN must differ from LIVEKIT_DOMAIN - skipped"; return 1; }
            sni=y ;;
        [Nn]) LIVEKIT_TURN_DOMAIN="" ;;
        *) echo "  [!] LIVEKIT_TURN_TLS must be y or n - skipped"; return 1 ;;
    esac
    webhook="$LIVEKIT_WEBHOOK_URL"; [[ "$webhook" == "none" ]] && webhook=""
    allow="$LIVEKIT_API_ALLOW_FROM"; [[ "$allow" == "none" ]] && allow=""
    command -v nginx >/dev/null 2>&1 || { echo "  [!] nginx is not installed - skipped"; return 1; }
    nginx_has_ipv6 && v6=y

    # 2. Port 443 must be free for nginx: another program there (e.g. the Wazuh dashboard) stops the setup
    if ss -ltnpH 'sport = :443' 2>/dev/null | grep -v '"nginx"' | grep -q .; then
        echo "  [!] Port 443 is used by a program other than nginx:"
        ss -ltnpH 'sport = :443' 2>/dev/null | grep -v '"nginx"' | sed 's/^/      /'
        echo "      LiveKit needs 443 for signalling and TURN/TLS - skipped"
        return 1
    fi

    # 3. Packages. The stream router needs the stream, ssl_preread and realip modules.
    wait_for_apt
    apt_install certbot jq openssl || { echo "  [!] certbot/jq/openssl could not be installed - skipped"; return 1; }
    if [[ -n "$sni" ]]; then
        apt_install libnginx-mod-stream || { echo "  [!] libnginx-mod-stream could not be installed - skipped"; return 1; }
        for a in stream_ssl_module stream_ssl_preread_module stream_realip_module; do
            if ! nginx -V 2>&1 | grep -q -- "--with-$a"; then
                echo "  [!] This nginx build lacks $a - TURN/TLS on 443 is not possible. Re-run with LIVEKIT_TURN_TLS=n - skipped"
                return 1
            fi
        done
        # Other https sites must move behind the router. Only sites this script wrote are rewritten automatically.
        for f in /etc/nginx/sites-enabled/*; do
            [[ -e "$f" ]] || continue
            [[ "$(readlink -f "$f")" == "$LK_SITE" || "$(readlink -f "$f")" == "/etc/nginx/sites-available/default" ]] && continue
            grep -qE '^[[:space:]]*listen[[:space:]]+(\[::\]:|0\.0\.0\.0:)?443([[:space:];])' "$f" || continue
            if grep -qF "# Managed by ubuntu_provision.sh" "$f"; then
                lk_sites_changed+=("$(readlink -f "$f")")
            else
                echo "  [!] $f listens on 443 and was not written by this script."
                echo "      Change its https listen lines to 'listen 127.0.0.1:$LK_HTTPS_LOCAL ssl proxy_protocol;' (and drop [::]:443),"
                echo "      or re-run with LIVEKIT_TURN_TLS=n - skipped"
                return 1
            fi
        done
        if ! grep -qE '^[[:space:]]*include[[:space:]]+/etc/nginx/main\.d/\*\.conf;' /etc/nginx/nginx.conf \
           && ! grep -qE '^[[:space:]]*include[[:space:]]+/etc/nginx/modules-enabled/\*\.conf;' /etc/nginx/nginx.conf; then
            echo "  [!] /etc/nginx/nginx.conf has no top-level 'include /etc/nginx/modules-enabled/*.conf;' to anchor the stream block - skipped"
            return 1
        fi
    fi

    # 4. Service account and binary
    if ! id livekit &>/dev/null; then
        useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin livekit \
            || { echo "  [!] Could not create the livekit user - skipped"; return 1; }
    fi
    systemctl stop livekit.service 2>/dev/null || true
    LK_VERSION=""
    if ! lk_install_binary; then
        if [[ -x "$LK_BIN" && "$PROMPT_LIVEKIT" == "reinstall" ]]; then
            echo "  [!] Keeping the LiveKit binary that is already installed: $("$LK_BIN" --version 2>/dev/null || echo unknown)"
        else
            echo "  [!] LiveKit NOT installed"
            return 1
        fi
    fi

    # 5. API key and secret: kept across re-runs unless LIVEKIT_ROTATE_KEYS=y. The secret is never printed or logged.
    install -d -m 750 -o root -g livekit "$LK_ETC" || { echo "  [!] Could not create $LK_ETC - skipped"; return 1; }
    if [[ ! "${LIVEKIT_ROTATE_KEYS:-n}" =~ ^[Yy]$ ]] && keypair=$(lk_existing_keys); then
        api_key="${keypair%% *}"; api_secret="${keypair#* }"
        echo "  Keeping the existing API key $api_key (set LIVEKIT_ROTATE_KEYS=y to replace it)"
    else
        api_key="API$(openssl rand -hex 8 | tr 'a-f' 'A-F')"
        api_secret="$(openssl rand -base64 96 | tr -dc 'A-Za-z0-9' | head -c 48)"
        echo "  New API key generated: $api_key"
    fi
    if [[ ! "$api_key" =~ ^[A-Za-z0-9]{8,64}$ || ! "$api_secret" =~ ^[A-Za-z0-9]{32,128}$ ]]; then
        echo "  [!] Could not create a valid API key/secret - LiveKit NOT configured"; return 1
    fi
    ( umask 027
      { echo "$LK_MARK"
        echo "# API key: secret for access tokens. Copy both to the web app's configuration; keep the secret out of git."
        echo "$api_key: $api_secret"
      } > "$LK_KEYS" )
    chown root:livekit "$LK_KEYS"; chmod 640 "$LK_KEYS"   # LiveKit refuses a key file readable by others
    api_secret=""
    if ! grep -qE "^$api_key: [A-Za-z0-9]{32,128}\$" "$LK_KEYS" 2>/dev/null; then
        echo "  [!] Could not write $LK_KEYS - LiveKit NOT configured"; return 1
    fi

    # 6. LiveKit configuration (signalling bound to localhost: nginx is the only way in)
    {
        echo "$LK_MARK"
        echo "# Rewritten by every run of ubuntu_provision.sh with INSTALL_LIVEKIT=y. Keys are in $LK_KEYS."
        echo "port: $LK_HTTP_PORT"
        echo "bind_addresses:"
        echo "  - 127.0.0.1"
        echo "key_file: $LK_KEYS"
        echo "rtc:"
        echo "  tcp_port: $LK_TCP_PORT"
        echo "  port_range_start: $LIVEKIT_RTC_PORT_START"
        echo "  port_range_end: $LIVEKIT_RTC_PORT_END"
        echo "  # fixed public address: no STUN lookup to a third-party server at start-up"
        echo "  use_external_ip: false"
        echo "  node_ip: $LIVEKIT_NODE_IP"
        echo "turn:"
        echo "  enabled: true"
        echo "  udp_port: $LK_TURN_UDP_PORT"
        echo "  relay_range_start: 40000"
        echo "  relay_range_end: 49999"
        if [[ -n "$sni" ]]; then
            echo "  domain: $LIVEKIT_TURN_DOMAIN"
            echo "  # nginx ends TLS on 443 and forwards plain TURN here with a PROXY header; clients are told turns:<domain>:443"
            echo "  tls_port: $LK_TURN_TLS_PORT"
            echo "  external_tls: true"
            echo "  proxy_protocol: true"
            echo "  proxy_protocol_trusted_cidrs:"
            echo "    - 127.0.0.1/32"
        else
            echo "  domain: $LIVEKIT_DOMAIN"
            echo "  tls_port: 0"
        fi
        echo "room:"
        echo "  empty_timeout: 300"
        echo "  departure_timeout: 20"
        echo "  max_participants: $LIVEKIT_ROOM_MAX_PARTICIPANTS"
        if [[ -n "$webhook" ]]; then
            echo "webhook:"
            echo "  api_key: $api_key"
            echo "  urls:"
            echo "    - '$webhook'"
        fi
        echo "logging:"
        echo "  level: info"
    } > "$LK_CONF"
    chown root:livekit "$LK_CONF"; chmod 640 "$LK_CONF"
    grep -q "^key_file: $LK_KEYS\$" "$LK_CONF" 2>/dev/null || { echo "  [!] Could not write $LK_CONF - LiveKit NOT configured"; return 1; }

    # 7. systemd unit: unprivileged, no capabilities (all ports are above 1024), read-only system
    cat > "$LK_UNIT" <<EOF
$LK_MARK
[Unit]
Description=LiveKit media server
Documentation=https://docs.livekit.io
After=network-online.target
Wants=network-online.target

[Service]
User=livekit
Group=livekit
ExecStart=$LK_BIN --config $LK_CONF
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=
AmbientCapabilities=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
ProtectProc=invisible
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallErrorNumber=EPERM

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$LK_UNIT"
    systemctl daemon-reload

    # Start LiveKit now: it does not need the certificates (nginx ends TLS), and a later nginx problem leaves it running
    systemctl enable livekit.service >/dev/null 2>&1 || true
    if ! systemctl restart livekit.service; then
        echo "  [!] LiveKit did not start - check 'journalctl -u livekit'"; return 1
    fi

    # 8. Certificates: port-80 server first (ACME webroot), then one certificate per domain
    install -d -m 755 "$LK_ACME_ROOT"
    if [[ -e "$LK_SITE" ]] && ! grep -qF "$LK_MARK" "$LK_SITE"; then
        echo "  [!] $LK_SITE exists and was not written by this script - not touching it"; return 1
    fi
    if [[ ! -f "/etc/letsencrypt/live/$LIVEKIT_DOMAIN/fullchain.pem" || ( -n "$sni" && ! -f "/etc/letsencrypt/live/$LIVEKIT_TURN_DOMAIN/fullchain.pem" ) ]]; then
        { echo "$LK_MARK (temporary: ACME challenge only)"; lk_http_server_block "$v6"; } > "$LK_SITE"
        ln -sfn "$LK_SITE" "$LK_SITE_LINK"
        if ! nginx -t || ! systemctl reload nginx; then
            echo "  [!] nginx rejects the temporary LiveKit site - fix the nginx config first"
            rm -f -- "$LK_SITE_LINK" "$LK_SITE"; systemctl reload nginx || true; return 1
        fi
        if command -v ufw >/dev/null 2>&1; then ufw allow 80/tcp >/dev/null; fi
        rc=0
        lk_get_cert "$LIVEKIT_DOMAIN" || rc=1
        [[ -n "$sni" ]] && { lk_get_cert "$LIVEKIT_TURN_DOMAIN" || rc=1; }
        if (( rc )); then
            rm -f -- "$LK_SITE_LINK" "$LK_SITE"; systemctl reload nginx || true; return 1
        fi
    fi
    install -d -m 755 "$(dirname "$LK_RENEW_HOOK")"
    printf '#!/bin/sh\n%s\n# Renewed certificates are read by nginx (LiveKit signalling and TURN/TLS)\nsystemctl reload nginx\n' "$LK_MARK" > "$LK_RENEW_HOOK"
    chmod 755 "$LK_RENEW_HOOK"
    systemctl enable --now certbot.timer >/dev/null 2>&1 || echo "  [!] Could not enable certbot.timer - renewals will not run automatically"

    # 9. nginx: keep copies so a rejected config can be put back as it was
    local bak; bak=$(mktemp -d) || return 1
    cp -a /etc/nginx/nginx.conf /etc/nginx/sites-available/default "$bak/" 2>/dev/null || true
    [[ -f "$LK_SITE" ]] && cp -a "$LK_SITE" "$bak/livekit_site"
    [[ -L "$LK_SITE_LINK" ]] && touch "$bak/livekit_site_was_enabled"
    for f in "${lk_sites_changed[@]}"; do cp -a "$f" "$bak/site_$(basename "$f")"; done
    [[ -f "$LIVEKIT_STREAM_CONF" ]] && cp -a "$LIVEKIT_STREAM_CONF" "$bak/stream.conf"

    if [[ -n "$sni" ]]; then
        if ! grep -qE '^[[:space:]]*include[[:space:]]+/etc/nginx/main\.d/\*\.conf;' /etc/nginx/nginx.conf; then
            sed -i -E '0,/^[[:space:]]*include[[:space:]]+\/etc\/nginx\/modules-enabled\/\*\.conf;/s//&\ninclude \/etc\/nginx\/main.d\/*.conf;/' /etc/nginx/nginx.conf
        fi
        install -d -m 755 /etc/nginx/main.d
        {
            echo "$LK_MARK"
            echo "# Port 443 is routed by SNI: the TURN domain to the TURN/TLS terminator, everything else to the http block."
            echo "# Every https server in the http block listens on 127.0.0.1:$LK_HTTPS_LOCAL with proxy_protocol."
            echo "stream {"
            echo "    map \$ssl_preread_server_name \$livekit_tls_upstream {"
            echo "        $LIVEKIT_TURN_DOMAIN 127.0.0.1:$LK_TURN_TLS_LOCAL;"
            echo "        default 127.0.0.1:$LK_HTTPS_LOCAL;"
            echo "    }"
            echo "    server {"
            echo "        listen 443;"
            [[ -n "$v6" ]] && echo "        listen [::]:443;"
            echo "        ssl_preread on;"
            echo "        proxy_pass \$livekit_tls_upstream;"
            echo "        proxy_protocol on;"
            echo "        proxy_connect_timeout 5s;"
            echo "        proxy_timeout 1h;"
            echo "    }"
            echo "    server {"
            echo "        listen 127.0.0.1:$LK_TURN_TLS_LOCAL ssl proxy_protocol;"
            echo "        set_real_ip_from 127.0.0.1;"
            echo "        ssl_certificate     /etc/letsencrypt/live/$LIVEKIT_TURN_DOMAIN/fullchain.pem;"
            echo "        ssl_certificate_key /etc/letsencrypt/live/$LIVEKIT_TURN_DOMAIN/privkey.pem;"
            echo "        ssl_protocols TLSv1.2 TLSv1.3;"
            echo "        proxy_pass 127.0.0.1:$LK_TURN_TLS_PORT;"
            echo "        proxy_protocol on;"
            echo "        proxy_connect_timeout 5s;"
            echo "        proxy_timeout 1h;"
            echo "    }"
            echo "}"
        } > "$LIVEKIT_STREAM_CONF"
        # Client addresses for https sites behind the router (only from the local PROXY header)
        printf '%s\nset_real_ip_from 127.0.0.1;\nreal_ip_header proxy_protocol;\n' "$LK_MARK" > "$LK_REALIP_CONF"
        nginx_https_behind_stream /etc/nginx/sites-available/default
        for f in "${lk_sites_changed[@]}"; do nginx_https_behind_stream "$f"; done
    else
        # TURN/TLS switched off (or never on): give 443 back to the http block
        if [[ -f "$LIVEKIT_STREAM_CONF" ]] && grep -qF "$LK_MARK" "$LIVEKIT_STREAM_CONF"; then
            rm -f -- "$LIVEKIT_STREAM_CONF" "$LK_REALIP_CONF"
            for f in /etc/nginx/sites-available/*; do
                [[ "$f" == "$LK_SITE" ]] && continue
                grep -qE "listen[[:space:]]+127\.0\.0\.1:${LK_HTTPS_LOCAL}[^;]*proxy_protocol;" "$f" 2>/dev/null || continue
                if [[ "$f" == /etc/nginx/sites-available/default ]] || grep -qF "# Managed by ubuntu_provision.sh" "$f"; then
                    cp -a "$f" "$bak/site_$(basename "$f")"; lk_sites_changed+=("$f")
                    nginx_https_restore "$f"
                else
                    echo "  [!] $f still listens on 127.0.0.1:$LK_HTTPS_LOCAL - change it back to 443 yourself"
                fi
            done
        fi
    fi

    # The LiveKit site: port 80 for ACME + redirect, https for signalling. /twirp/ (server API) only from the allow list.
    {
        echo "$LK_MARK"
        echo "map \$http_upgrade \$livekit_connection_upgrade {"
        echo "    default upgrade;"
        echo "    ''      close;"
        echo "}"
        echo ""
        lk_http_server_block "$v6"
        echo ""
        echo "server {"
        if [[ -n "$sni" ]]; then
            echo "    listen 127.0.0.1:$LK_HTTPS_LOCAL ssl proxy_protocol;"
        else
            echo "    listen 443 ssl;"
            [[ -n "$v6" ]] && echo "    listen [::]:443 ssl;"
        fi
        echo "    server_name $LIVEKIT_DOMAIN;"
        echo "    ssl_certificate     /etc/letsencrypt/live/$LIVEKIT_DOMAIN/fullchain.pem;"
        echo "    ssl_certificate_key /etc/letsencrypt/live/$LIVEKIT_DOMAIN/privkey.pem;"
        echo "    ssl_protocols TLSv1.2 TLSv1.3;"
        echo "    client_max_body_size 1m;"
        echo ""
        echo "    # Server API (RoomService etc.): denied unless the address is listed in LIVEKIT_API_ALLOW_FROM"
        echo "    location /twirp/ {"
        for a in $allow; do echo "        allow $a;"; done
        echo "        deny all;"
        echo "        proxy_pass http://127.0.0.1:$LK_HTTP_PORT;"
        echo "        proxy_http_version 1.1;"
        echo "        proxy_set_header Host \$host;"
        echo "        proxy_set_header X-Forwarded-For \$remote_addr;"
        echo "        proxy_set_header X-Forwarded-Proto https;"
        echo "    }"
        echo ""
        echo "    # Signalling (WebSocket /rtc) and the health page"
        echo "    location / {"
        echo "        proxy_pass http://127.0.0.1:$LK_HTTP_PORT;"
        echo "        proxy_http_version 1.1;"
        echo "        proxy_set_header Upgrade \$http_upgrade;"
        echo "        proxy_set_header Connection \$livekit_connection_upgrade;"
        echo "        proxy_set_header Host \$host;"
        echo "        proxy_set_header X-Forwarded-For \$remote_addr;"
        echo "        proxy_set_header X-Forwarded-Proto https;"
        echo "        proxy_buffering off;"
        echo "        proxy_read_timeout 1h;"
        echo "        proxy_send_timeout 1h;"
        echo "    }"
        echo "}"
    } > "$LK_SITE"
    ln -sfn "$LK_SITE" "$LK_SITE_LINK"

    if ! nginx -t; then
        echo "  [!] nginx rejects the LiveKit configuration - putting the previous nginx config back"
        cp -a "$bak/nginx.conf" /etc/nginx/nginx.conf 2>/dev/null || true
        cp -a "$bak/default" /etc/nginx/sites-available/default 2>/dev/null || true
        for f in "${lk_sites_changed[@]}"; do cp -a "$bak/site_$(basename "$f")" "$f"; done
        if [[ -f "$bak/stream.conf" ]]; then cp -a "$bak/stream.conf" "$LIVEKIT_STREAM_CONF"; else rm -f -- "$LIVEKIT_STREAM_CONF" "$LK_REALIP_CONF"; fi
        if [[ -f "$bak/livekit_site" && -f "$bak/livekit_site_was_enabled" ]]; then
            cp -a "$bak/livekit_site" "$LK_SITE"          # the previous, working LiveKit site stays in use
        else
            rm -f -- "$LK_SITE_LINK"
        fi
        rm -rf "$bak"
        nginx -t >/dev/null 2>&1 && systemctl reload nginx || true
        return 1
    fi
    rm -rf "$bak"
    # restart, not reload: the listening sockets change when the stream router is added or removed
    systemctl restart nginx || { echo "  [!] nginx did not restart - check 'journalctl -u nginx'"; return 1; }

    # 10. Firewall: only what participants need. 7880 (API), 5349/5350/8443 (local hops) stay closed.
    if command -v ufw >/dev/null 2>&1; then
        ufw allow 80/tcp >/dev/null
        ufw allow 443/tcp >/dev/null
        ufw allow "$LK_TCP_PORT/tcp" comment 'LiveKit ICE/TCP' >/dev/null
        ufw allow "$LIVEKIT_RTC_PORT_START:$LIVEKIT_RTC_PORT_END/udp" comment 'LiveKit media' >/dev/null
        ufw allow "$LK_TURN_UDP_PORT/udp" comment 'LiveKit TURN/UDP' >/dev/null
        ufw status | grep -q "Status: active" || echo "  [!] UFW is installed but not active - nothing is filtered"
        echo "  UFW: 80,443,$LK_TCP_PORT/tcp and $LIVEKIT_RTC_PORT_START-$LIVEKIT_RTC_PORT_END,$LK_TURN_UDP_PORT/udp allowed"
    else
        echo "  [!] UFW is not installed - open 80,443,$LK_TCP_PORT/tcp and $LIVEKIT_RTC_PORT_START-$LIVEKIT_RTC_PORT_END,$LK_TURN_UDP_PORT/udp in your firewall"
    fi

    # 11. Monit (step 48 only links services that existed before this step)
    if [[ -d /etc/monit/conf-available && -d /etc/monit/conf-enabled && -f "$CONFIG_DIR/etc/monit/conf-available/livekit" ]]; then
        cp -f "$CONFIG_DIR/etc/monit/conf-available/livekit" /etc/monit/conf-available/livekit
        ln -sfn /etc/monit/conf-available/livekit /etc/monit/conf-enabled/livekit
        if monit -t >/dev/null 2>&1; then
            monit reload >/dev/null 2>&1 || true
        else
            echo "  [!] Monit rejects the LiveKit check - link removed"; rm -f /etc/monit/conf-enabled/livekit
        fi
    fi

    # 12. Checks
    local health=""
    for a in {1..15}; do
        health=$(curl -s --noproxy '*' --max-time 3 "http://127.0.0.1:$LK_HTTP_PORT/" 2>/dev/null || true)
        [[ "$health" == "OK" ]] && break
        sleep 1
    done
    [[ "$health" == "OK" ]] && echo "  [V] LiveKit answers on 127.0.0.1:$LK_HTTP_PORT" || echo "  [!] LiveKit does not answer on 127.0.0.1:$LK_HTTP_PORT - check 'journalctl -u livekit'"
    echo "  Local check: https://$LIVEKIT_DOMAIN/ -> $(curl -sk --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$LIVEKIT_DOMAIN:443:127.0.0.1" "https://$LIVEKIT_DOMAIN/" 2>/dev/null || true)," \
         "/twirp/ -> $(curl -sk --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$LIVEKIT_DOMAIN:443:127.0.0.1" -X POST "https://$LIVEKIT_DOMAIN/twirp/livekit.RoomService/ListRooms" 2>/dev/null || true) (expected 200 and 403)"
    if [[ -n "$sni" ]]; then
        local -a verify=(-verify_return_error -verify_hostname "$LIVEKIT_TURN_DOMAIN")
        [[ "${LIVEKIT_LE_STAGING:-n}" =~ ^[Yy]$ ]] && verify=()   # staging certificates are not trusted
        if echo | timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$LIVEKIT_TURN_DOMAIN" "${verify[@]}" >/dev/null 2>&1; then
            echo "  [V] TURN/TLS: $LIVEKIT_TURN_DOMAIN:443 completes a TLS handshake"
        else
            echo "  [!] TURN/TLS: no valid TLS handshake for $LIVEKIT_TURN_DOMAIN on 443"
        fi
    fi
    echo ""
    echo "  LiveKit version    : ${LK_VERSION:-$("$LK_BIN" --version 2>/dev/null || echo unknown)}"
    echo "  Web app settings for this server:"
    echo "    LIVEKIT_URL        = wss://$LIVEKIT_DOMAIN"
    echo "    LIVEKIT_API_KEY    = $api_key"
    echo "    LIVEKIT_API_SECRET = see: sudo cat $LK_KEYS   (not printed here: this output is logged)"
    [[ -z "$webhook" ]] && echo "    Webhooks           : off (set LIVEKIT_WEBHOOK_URL to receive room events, signed with this key)"
    return 0
}

if [[ "${INSTALL_LIVEKIT:-n}" =~ ^[Yy]$ ]]; then
    setup_livekit || echo "  [!] LiveKit setup did not complete (see above); provisioning continues"
else
    echo "  Skipping LiveKit."
fi

echo ""
echo "--- 49. Finalise installation ---"

if [[ "$ANY_INSTALL_SET" =~ ^[Yy]$ ]]; then
    sysctl --system

    apt-get --fix-broken install || true
    # Cleanup leftover config packages. Not in a targeted run: they have nothing to do with the selected service.
    # apt-get autoremove -y ; apt-get -y purge $(dpkg --list | grep ^rc | awk '{ print $2; }')
    mapfile -t RC_PACKAGES < <(dpkg --list | awk '/^rc/ {print $2}')
    if [[ "$TARGETED_RUN" == "y" ]]; then
        echo "  Targeted run: no other packages are removed. To clean up: sudo apt autoremove"
        [[ ${#RC_PACKAGES[@]} -eq 0 ]] || echo "  Configuration left by removed packages: ${RC_PACKAGES[*]}"
    elif [ ${#RC_PACKAGES[@]} -gt 0 ]; then
        echo "  Purging leftover configuration packages: ${RC_PACKAGES[*]}"
        apt-get purge -y "${RC_PACKAGES[@]}" || true
    else
        echo "  No leftover config packages found."
    fi
    [[ "$TARGETED_RUN" == "y" ]] || apt-get -y autoremove || true

    echo "  Restarting unattended upgrades"
    restart_autoupdate
else
    echo "  Skipping finalising"
fi


echo ""
echo "--- 49b. Exclude packages from unattended upgrades, pin (hold) packages, notify about pending updates ---"
# Unattended-upgrades exclusion: patterns are Python regexes matched at the start of the package name.
# They cover the same packages as the hold globs below; shared packages (mysql-common, postgresql-common,
# postgresql-client-common) are left out so libraries that depend on them keep getting fixes.
declare -A UU_PATTERNS=(
    [NGINX]="nginx libnginx-mod-"
    [VALKEY]="valkey"
    [MYSQL]="mysql-server mysql-client"
    [MARIADB]="mariadb-server mariadb-client"
    [POSTGRESQL]="postgresql\$ postgresql-[0-9] postgresql-client-[0-9]"
    [GRAFANA]="grafana"
)
UU_TMP=$(mktemp)
{
    echo "// Managed by ubuntu_provision.sh - re-run the script to change it (edits here are overwritten)."
    echo "// Packages listed here are skipped by unattended-upgrades (security fixes too)."
    echo "// A manual 'sudo apt update && sudo apt upgrade' still upgrades them."
    echo "Unattended-Upgrade::Package-Blacklist {"
} > "$UU_TMP"
UU_COUNT=0
for UPG_KEY in "${UPG_KEYS[@]}"; do
    UPG_VAR="EXCLUDE_UNATTENDED_$UPG_KEY"
    if [[ "${!UPG_VAR}" =~ ^[Yy]$ ]]; then
        read -ra UU_PATS <<<"${UU_PATTERNS[$UPG_KEY]}"   # read -a: no glob expansion of [0-9]
        for UU_PAT in "${UU_PATS[@]}"; do
            printf '    "%s";  // %s\n' "$UU_PAT" "$UPG_KEY" >> "$UU_TMP"
        done
        UU_COUNT=$((UU_COUNT + 1))
        echo "  [V] $UPG_KEY excluded from unattended upgrades: ${UU_PATTERNS[$UPG_KEY]}"
    elif [[ "$UU_KEEP" == "n" ]] && uu_is_excluded "$UPG_KEY"; then
        echo "  [!] $UPG_KEY removed from the unattended-upgrades exclusion list as requested"
    fi
done
echo "};" >> "$UU_TMP"
if [[ "$UU_KEEP" == "y" ]]; then
    rm -f "$UU_TMP"
    echo "  Exclusions from unattended upgrades: kept as they are."
elif (( UU_COUNT == 0 )); then
    rm -f "$UU_EXCLUDE_FILE" "$UU_TMP"
    echo "  No service excluded from unattended upgrades."
elif apt-config -c "$UU_TMP" dump >/dev/null 2>&1; then
    # Checked before installing: a syntax error in apt.conf.d would break every apt command
    install -m 644 -o root -g root "$UU_TMP" "$UU_EXCLUDE_FILE"
    rm -f "$UU_TMP"
else
    echo "  [!] Generated exclusion list did not parse - $UU_EXCLUDE_FILE left unchanged. Check: apt-config -c $UU_TMP dump"
fi

# Packages that really make up each service (globs are matched against what is installed, so modules,
# clients and extensions that must stay in step with the server are held with it).
declare -A HLD_GLOBS=(
    [NGINX]="nginx nginx-common nginx-core nginx-full nginx-light nginx-extras libnginx-mod-*"
    [VALKEY]="valkey valkey-server valkey-tools"
    [MYSQL]="mysql-server mysql-server-* mysql-client mysql-client-*"
    [MARIADB]="mariadb-server mariadb-server-* mariadb-client mariadb-client-*"
    [POSTGRESQL]="postgresql postgresql-$PG_VERSION postgresql-client-$PG_VERSION postgresql-$PG_VERSION-*"
    [GRAFANA]="grafana"
)
hld_installed_pkgs() {   # print installed packages matching the globs given as arguments
    local g
    for g in "$@"; do
        # dpkg-query exits 1 for a glob that matches nothing; that must not end the loop under set -e / pipefail
        dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' "$g" 2>/dev/null | awk '$1 == "ii" {print $2}' || true
    done | sort -u
}
[[ "$HLD_KEEP" == "y" ]] && echo "  Pinned (held) packages: kept as they are."
for HLD_KEY in NGINX VALKEY MYSQL MARIADB POSTGRESQL GRAFANA; do
    [[ "$HLD_KEEP" == "n" ]] || break
    HLD_VAR="HOLD_$HLD_KEY"
    # shellcheck disable=SC2086   # the globs are meant to be split into separate arguments
    mapfile -t HLD_PKGS < <(hld_installed_pkgs ${HLD_GLOBS[$HLD_KEY]})
    [[ ${#HLD_PKGS[@]} -gt 0 ]] || continue
    if [[ "${!HLD_VAR}" =~ ^[Yy]$ ]]; then
        apt-mark hold "${HLD_PKGS[@]}" >/dev/null && echo "  [V] $HLD_KEY held: ${HLD_PKGS[*]}"
    else
        mapfile -t HLD_HELD_NOW < <(apt-mark showhold | grep -Fx -f <(printf '%s\n' "${HLD_PKGS[@]}") || true)
        if [[ ${#HLD_HELD_NOW[@]} -gt 0 ]]; then
            apt-mark unhold "${HLD_HELD_NOW[@]}" >/dev/null && echo "  [!] $HLD_KEY hold lifted as requested: ${HLD_HELD_NOW[*]}"
        fi
    fi
done

# The notice covers held packages and packages excluded from unattended upgrades: both miss security fixes.
UPG_NEEDS_NOTICE=n
[[ -n "$(apt-mark showhold)" || -f "$UU_EXCLUDE_FILE" ]] && UPG_NEEDS_NOTICE=y
if [[ "$UPG_NEEDS_NOTICE" == "y" && -n "$HELD_UPDATE_MAIL_TO" ]]; then
    for HLD_FILE in held-package-updates upgrade-held-packages reboot-required-check; do
        if [[ -f "$CONFIG_DIR/usr/local/sbin/$HLD_FILE" ]]; then
            install -m 750 -o root -g root "$CONFIG_DIR/usr/local/sbin/$HLD_FILE" "/usr/local/sbin/$HLD_FILE"
        else
            echo "  [!] $CONFIG_DIR/usr/local/sbin/$HLD_FILE not found"
        fi
    done
    printf 'MAIL_TO=%s\nREMINDER_DAYS=%s\n' "$HELD_UPDATE_MAIL_TO" "$HELD_UPDATE_REMINDER_DAYS" > /etc/held-package-updates.conf
    chmod 644 /etc/held-package-updates.conf
    # Run right after every apt-daily (= apt-get update) so the check sees fresh package lists
    mkdir -p /etc/systemd/system/apt-daily.service.d
    printf '[Service]\nExecStartPost=-/usr/local/sbin/held-package-updates\n' > /etc/systemd/system/apt-daily.service.d/held-package-updates.conf
    systemctl daemon-reload
    echo "  [V] Update notices for excluded/pinned packages go to $HELD_UPDATE_MAIL_TO after each apt update (reminder every $HELD_UPDATE_REMINDER_DAYS days)"
    echo "      Upgrade pinned packages with:   sudo upgrade-held-packages   (lifts the hold, upgrades, restores the hold)"
    echo "      Upgrade excluded packages with: sudo apt update && sudo apt upgrade"
    echo "      Preview the mail:               sudo held-package-updates --dry-run"
elif [[ "$UPG_NEEDS_NOTICE" == "n" ]]; then
    rm -f /etc/systemd/system/apt-daily.service.d/held-package-updates.conf
    systemctl daemon-reload
    echo "  Nothing is excluded or pinned - no update notices needed."
elif [[ -z "$HELD_UPDATE_MAIL_TO" && -s /etc/held-package-updates.conf ]]; then
    echo "  Update notices for excluded/pinned packages: /etc/held-package-updates.conf kept as it is."
else
    echo "  [!] Packages are excluded or pinned but no valid notice address was given - NO mail will be sent about pending updates."
fi


echo ""
echo "--- 49c. Outbound limits per service user (egress-limits) ---"

# Writes a starting /etc/egress-limits.conf from what is installed here. Every service user that exists is listed;
# those with known needs get them (mail relay from Postfix's relayhost, Wazuh manager from ossec.conf), the rest only
# this server. Destinations of web apps, nginx proxies and Grafana data sources on other hosts are not known here:
# they show up in the log (mode log) and are added by hand.
write_egress_conf() {
    local f=$1 mode=$2 u relay host port wz_addrs wz_port fj
    {
        echo "# /etc/egress-limits.conf -- where these users may connect (outbound, TCP). Loaded by egress-limits"
        echo "# (nftables table inet egress_limits, separate from ufw) at boot, and refreshed daily (host names)."
        echo "# Written by ubuntu_provision.sh on $(date +%F) from what was installed; edit it, then: sudo egress-limits apply"
        echo "#"
        echo "# Always allowed for everyone: loopback (local databases, DNS through 127.0.0.53), this server's own addresses,"
        echo "# and replies on connections made TO this server. For the users below, anything else is logged"
        echo "# ('egress-limits: ' in the kernel log, UID=<n> is the user) and rejected - or only logged in mode log."
        echo "# Users not listed are not limited: root, _apt (updates), systemd-timesync/_chrony, livekit (media to clients),"
        echo "# and wazuh on a Wazuh server."
        echo "#"
        echo "#   user   host[,host...]   port[,port...]     a destination"
        echo "#   user   -                                   only this server"
        echo "#"
        echo "# To see what would be blocked: sudo egress-limits status   (or journalctl -k -g 'egress-limits: ')"
        echo "mode $mode"
        echo ""
        if id postfix >/dev/null 2>&1; then
            relay=$(postconf -h relayhost 2>/dev/null | tr -d '[]' || true)
            if [[ -n "$relay" ]]; then
                host=${relay%:*}; port=${relay##*:}; [[ "$relay" == *:* ]] || port=25
                echo "postfix           $host    $port    # mail relay (Postfix relayhost)"
            else
                echo "# postfix: not listed - no relayhost, so it delivers to any mail server (port 25)"
            fi
        fi
        if id wazuh >/dev/null 2>&1 && [[ -f /var/ossec/etc/ossec.conf ]] && \
           ! [[ "${INSTALL_WAZUHMANAGER:-n}" =~ ^[Yy]$ || -x /var/ossec/bin/wazuh-analysisd ]]; then
            wz_addrs=$(sed -n 's:.*<address>\([^<]*\)</address>.*:\1:p' /var/ossec/etc/ossec.conf | sort -u | paste -sd, -)
            wz_port=$(sed -n '/<server>/,/<\/server>/s:.*<port>\([0-9]*\)</port>.*:\1:p' /var/ossec/etc/ossec.conf | head -n 1)
            [[ -n "$wz_addrs" ]] && echo "wazuh             $wz_addrs    ${wz_port:-1514},1515    # Wazuh manager (events, enrollment)"
        fi
        id www-data >/dev/null 2>&1 && \
            echo "www-data          -    # nginx; add proxy_pass targets on other hosts:  www-data  <host>  <port>"
        for u in "${USER_APP_USERNAME:-}"; do
            [[ -n "$u" ]] && id "$u" >/dev/null 2>&1 && \
                echo "$u    -    # web apps, daemons: add the APIs they call. pip needs PyPI (pypi.org,files.pythonhosted.org 443)"
        done
        [[ -n "${USER_BACKUP_USERNAME:-}" ]] && id "$USER_BACKUP_USERNAME" >/dev/null 2>&1 && \
            echo "$USER_BACKUP_USERNAME    -    # backups are pulled from here; add hosts it pulls from"
        fj=$(forgejo_ssh_user 2>/dev/null || true)
        [[ -n "$fj" ]] && [[ -x /usr/local/bin/forgejo ]] && id "$fj" >/dev/null 2>&1 && \
            echo "$fj               -    # Forgejo (mirrors, webhooks and federation need their hosts)"
        id grafana >/dev/null 2>&1 && echo "grafana           -    # add data sources on other hosts:  grafana  <host>  <port>"
        for u in mysql postgres valkey redis mosquitto; do
            if id "$u" >/dev/null 2>&1; then printf '%-17s -\n' "$u"; fi
        done
        true
    } > "$f"
    return 0
}

if [[ "$CONFIGURE_EGRESS" =~ ^[Yy]$ ]]; then
    command -v nft >/dev/null 2>&1 || apt_install nftables
    if [[ -f "$CONFIG_DIR/usr/local/sbin/egress-limits" ]]; then
        install -o root -g root -m 755 "$CONFIG_DIR/usr/local/sbin/egress-limits" /usr/local/sbin/egress-limits
        install -o root -g root -m 644 "$CONFIG_DIR/etc/systemd/system/egress-limits.service" \
            "$CONFIG_DIR/etc/systemd/system/egress-limits-refresh.service" \
            "$CONFIG_DIR/etc/systemd/system/egress-limits-refresh.timer" /etc/systemd/system/
        systemctl daemon-reload
        if [[ -f /etc/egress-limits.conf ]]; then
            echo "  Kept /etc/egress-limits.conf ($(awk '$1 == "mode" {print "mode " $2}' /etc/egress-limits.conf | tail -n 1))"
        else
            [[ "$EGRESS_MODE" =~ ^(log|enforce)$ ]] || EGRESS_MODE=log
            write_egress_conf /etc/egress-limits.conf "$EGRESS_MODE"
            chmod 644 /etc/egress-limits.conf
            echo "  Wrote /etc/egress-limits.conf (mode $EGRESS_MODE) for: $(awk '!/^[[:space:]]*(#|$)/ && $1 != "mode" {print $1}' /etc/egress-limits.conf | tr '\n' ' ')"
        fi
        # A modulejail run from before this step may have blocked the modules the rules need: unblock only those, in every
        # blacklist modulejail wrote (default modulejail-blacklist.conf, but -o can name it anything: "# modulejail" header)
        MJ_MODS=$(/usr/local/sbin/egress-limits modules)
        MJ_RE="^(install|blacklist)[[:space:]]+($(tr ' ' '|' <<< "$MJ_MODS"))([[:space:]]|\$)"
        for MJ_FILE in /etc/modprobe.d/*.conf; do
            [[ -f "$MJ_FILE" ]] && head -n 3 "$MJ_FILE" | grep -q '^# modulejail' || continue
            install -d -m 0755 /etc/modulejail
            for m in $MJ_MODS; do
                grep -qxF "$m" /etc/modulejail/whitelist.conf 2>/dev/null || echo "$m" >> /etc/modulejail/whitelist.conf
            done
            grep -qE "$MJ_RE" "$MJ_FILE" || continue
            install -d -m 700 /root/config-backup
            cp -a "$MJ_FILE" "/root/config-backup/$(basename "$MJ_FILE").$(date +%F_%H%M%S)"
            grep -vE "$MJ_RE" "$MJ_FILE" > "$MJ_FILE.tmp" && chmod 644 "$MJ_FILE.tmp" && mv -f "$MJ_FILE.tmp" "$MJ_FILE"
            echo "  modulejail: unblocked the netfilter modules egress-limits needs in $MJ_FILE (added to /etc/modulejail/whitelist.conf)"
        done
        if EGRESS_OUT=$(/usr/local/sbin/egress-limits apply 2>&1); then
            sed 's/^egress-limits: /  /' <<< "$EGRESS_OUT"
            systemctl enable --quiet egress-limits.service && systemctl enable --quiet --now egress-limits-refresh.timer
            echo "  [V] Outbound limits loaded (at boot too). Blocked connections: sudo egress-limits status"
        else
            echo "  [!] Outbound limits NOT loaded (nothing changed):"
            sed 's/^/      /' <<< "$EGRESS_OUT"
        fi
    else
        echo "  [!] $CONFIG_DIR/usr/local/sbin/egress-limits missing: outbound limits not set up"
    fi
else
    echo "  Skipped (CONFIGURE_EGRESS=n)"
fi


echo ""
echo "--- 50. Generating Health Check Script ---"

if [[ "$CREATE_HEALTHSCRIPT" =~ ^[Yy]$ ]]; then
    # Root-owned, outside the admin's home: it runs as root (sudo), so only root may change it
    HEALTH_CHECK_SCRIPT="/usr/local/sbin/ubuntu_health_check.sh"
    # We start the file with the header and basic checks.
    # use 'EOF' to tell bash not to expand variables (e.g. 1, 2, GREEN)
    cat <<'EOF' > $HEALTH_CHECK_SCRIPT
#!/bin/bash
# UBUNTU 24.04 and 26.04 SERVER HEALTH CHECK SCRIPT
# by Xlvisuals Limited
#
# Usage: ubuntu_health_check.sh           colour-coded report
#        ubuntu_health_check.sh --json    the same checks as one JSON document on stdout (needs jq)
# --json never prompts and never changes anything. Exit code: 0 = report printed (also when checks failed: read
# .summary.status), 1 = no report (not root, or it could not be built), 2 = wrong option, 3 = jq is missing.

usage() { echo "Usage: $(basename "$0") [--json]"; }
JSON=n
for arg in "$@"; do
    case "$arg" in
        --json)    JSON=y ;;
        -h|--help) usage; exit 0 ;;
        *)         echo "Unknown option: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

# Ensure the script is run as root
if [ "$EUID" -ne 0 ]; then
  echo "Please run as root (sudo)" >&2
  exit 1
fi

# --- JSON output (--json) ---
# Every check prints its text line and records the same value with j_set / j_add. With --json the text goes to
# /dev/null and the recorded values are turned into one document at the end, so stdout is a complete document or empty.
# Call j_* in the main shell only: what is recorded inside $( ) or behind a pipe is lost.
# status: ok (green), info (grey, only a fact), warning (yellow), critical (red), unknown (could not be checked).
if [[ "$JSON" == "y" ]]; then
    export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"      # cron and other programs often run without the sbin directories
    command -v jq >/dev/null 2>&1 || { echo "--json needs jq: sudo apt install jq" >&2; exit 3; }
    export LC_ALL=C.UTF-8                # the output of other tools is parsed: no translations, no decimal comma
    exec 3>&1 >/dev/null </dev/null      # fd 3 = the real stdout
fi
J=()               # flat list of path, type (s string, r number/boolean, a empty list), value
declare -A J_N=()  # number of items per list
_j_fields() {      # _j_fields PATH key=text key:=number|true|false ... (empty text or an invalid number becomes null)
    local path="$1" kv k; shift
    for kv in "$@"; do
        k=${kv%%=*}
        if [[ "$k" == *: ]]; then J+=("$path/${k%:}" r "${kv#*=}"); else J+=("$path/$k" s "${kv#*=}"); fi
    done
}
j_set() { [[ "$JSON" == "y" ]] || return 0; _j_fields "$@"; }     # j_set PATH key=value ... : fields of an object
j_add() {          # j_add PATH key=value ... : append an object to the list PATH
    [[ "$JSON" == "y" ]] || return 0
    local path="$1" n=${J_N[$1]:-0}; shift
    J_N[$path]=$((n + 1))
    _j_fields "$path/$n" "$@"
}
j_list() {         # j_list PATH [text ...] : append texts to the list PATH; without texts it is an empty list
    [[ "$JSON" == "y" ]] || return 0
    local path="$1" v; shift
    J+=("$path" a "")
    for v in "$@"; do J+=("$path/${J_N[$path]:-0}" s "$v"); J_N[$path]=$(( ${J_N[$path]:-0} + 1 )); done
}
j_time() { date -d "$1" +%Y-%m-%dT%H:%M:%S%:z 2>/dev/null; }       # any date text -> ISO 8601, empty if unreadable
j_print() {        # build the document from J, add the summary, print it on the real stdout
    local doc
    # shellcheck disable=SC2016 # jq variables
    doc=$(printf '%s\0' "${J[@]}" | jq -Rs '
        split("\u0000") as $t
        | reduce range(0; ($t | length) - 2; 3) as $i ({};
            ($t[$i] | split("/") | map(if test("^[0-9]+$") then tonumber else . end)) as $path
            | $t[$i + 1] as $type | $t[$i + 2] as $v
            | if $type == "a" then (if getpath($path) == null then setpath($path; []) else . end)
              else setpath($path;
                if $type == "s" then (if $v == "" then null else $v end)
                elif $v == "true" then true elif $v == "false" then false
                elif ($v | test("^-?[0-9]+([.][0-9]+)?$")) then ($v | tonumber)
                else null end) end)
        | . as $doc
        | [paths(type == "object" and (.status | type) == "string") as $p | ($doc | getpath($p))
           + {section: $p[0], key: ($p | map(select(type == "string")) | last)}] as $checks
        | ($checks | map(.status)) as $st
        | .summary = {
            status: (if any($st[]; . == "critical") then "critical" elif any($st[]; . == "unknown") then "unknown"
                     elif any($st[]; . == "warning") then "warning" else "ok" end),
            counts: (reduce $st[] as $s ({critical: 0, unknown: 0, warning: 0, ok: 0, info: 0}; .[$s] += 1)),
            problems: [$checks[] | select(.status == "critical" or .status == "unknown" or .status == "warning")
                       | {section, name: (.name // .path // .key), status, message}]
          }
        | {schema_version, generated_at, hostname, summary} + .') || doc=""
    [[ -n "$doc" ]] || { echo "Could not build the JSON report." >&2; return 1; }
    printf '%s\n' "$doc" >&3
}
J+=(schema_version r 1  generated_at s "$(date +%Y-%m-%dT%H:%M:%S%:z)"  hostname s "$(hostname)")
# Lists that are always present, also when empty
for j_l in ssh_config kernel_modules recent_failed_ssh_logins password_expiry services service_versions \
           certificates apparmor_denials ports smoke_tests; do j_list "$j_l"; done

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
GREY='\033[0;37m'
NC='\033[0m'

# --- Function to check service status ---
check_service_status() {
    local service="$1"
    local name="$2"
    local units
    units=$(systemctl list-unit-files "${service}.service" 2>/dev/null) || true
    if ! echo "$units" | grep -q "${service}.service"; then
        echo -e "$name: ${GREY}[NOT INSTALLED]${NC}"
        j_add services name="$name" unit="$service" state=not_installed status=info
    elif systemctl is-active --quiet "$service" 2>/dev/null; then
        echo -e "$name: ${GREEN}[RUNNING]${NC}"
        j_add services name="$name" unit="$service" state=running status=ok
    elif systemctl is-failed --quiet "$service" 2>/dev/null; then
        echo -e "$name: ${RED}[FAILED]${NC}"
        j_add services name="$name" unit="$service" state=failed status=critical message="service failed"
    else
        echo -e "$name: ${YELLOW}[STOPPED]${NC}"
        j_add services name="$name" unit="$service" state=stopped status=warning message="service stopped"
    fi
}


echo "==========================================="
echo "      XLVISUALS SERVER HEALTH CHECK "
echo "==========================================="

echo ""
echo "SSH config"
echo "==========================================="
# sudo sshd -T | egrep -i '^(UsePAM|PermitRootLogin|KbdInteractiveAuthentication|PasswordAuthentication|PermitEmptyPasswords|MaxStartups|LoginGraceTime|MaxAuthTries|PubkeyAuthentication|AllowUsers|ClientAliveInterval|ClientAliveCountMax|MaxSessions|AllowTcpForwarding|AllowStreamLocalForwarding|AllowAgentForwarding|PermitTunnel|TCPKeepAlive|X11Forwarding|IgnoreRhosts|AuthenticationMethods|PrintMotd) '
# Fetch the active runtime configuration from sshd
# Anchored (^...<space>): otherwise 'MaxStartups' also matches PerSourceMaxStartups, which has no rule.
while read -r param value; do
    # Normalize parameter name to lowercase for easy matching
    param_lower=$(echo "$param" | tr '[:upper:]' '[:lower:]')
    is_safe=false

    case "$param_lower" in
        # These parameters should strictly be "no"
        # tcpkeepalive: "no" is the hardened value; ClientAliveInterval does the (encrypted, unspoofable) keepalive instead
        permitrootlogin|passwordauthentication|kbdinteractiveauthentication|permitemptypasswords|x11forwarding|allowagentforwarding|permittunnel|tcpkeepalive)
            if [ "$value" = "no" ]; then is_safe=true; fi
            ;;
        # These parameters should strictly be "yes"
        usepam|pubkeyauthentication|ignorerhosts|printmotd)
            if [ "$value" = "yes" ]; then is_safe=true; fi
            ;;
        # MaxAuthTries should be 4 or fewer
        maxauthtries)
            if [ "$value" -le 4 ]; then is_safe=true; fi
            ;;
        # LoginGraceTime should be 60 seconds or fewer; 0 = no limit
        logingracetime)
            if [ "$value" -ge 1 ] && [ "$value" -le 60 ]; then is_safe=true; fi
            ;;
        # MaxSessions should be restricted (e.g., 10 or fewer)
        maxsessions)
            if [ "$value" -le 10 ]; then is_safe=true; fi
            ;;
        # ClientAliveInterval must be on (0 = off, then ClientAliveCountMax does nothing) and at most 5 minutes
        clientaliveinterval)
            if [ "$value" -ge 1 ] && [ "$value" -le 300 ]; then is_safe=true; fi
            ;;
        # ClientAliveCountMax should be low (e.g., 2 or fewer); 0 = dead sessions are never dropped
        clientalivecountmax)
            if [ "$value" -ge 1 ] && [ "$value" -le 2 ]; then is_safe=true; fi
            ;;
        # Pass-through rules: parameters that vary wildly by environment (like AllowUsers, MaxStartups, AllowTcpForwarding)
        # We default them to green if they exist, or you can customize their rules below
        allowusers|maxstartups|allowtcpforwarding|allowstreamlocalforwarding|authenticationmethods)
            is_safe=true
            ;;
    esac

    # Print the result with the evaluated color
    if [ "$is_safe" = true ]; then
        echo -e "${param} ${value} -> ${GREEN}[OK]${NC}"
        j_add ssh_config name="$param" value="$value" status=ok
    else
        echo -e "${param} ${value} -> ${RED}[WARNING]${NC}"
        j_add ssh_config name="$param" value="$value" status=critical message="$param is set to $value"
    fi
done < <(sudo sshd -T | egrep -i '^(UsePAM|PermitRootLogin|KbdInteractiveAuthentication|PasswordAuthentication|PermitEmptyPasswords|MaxStartups|LoginGraceTime|MaxAuthTries|PubkeyAuthentication|AllowUsers|ClientAliveInterval|ClientAliveCountMax|MaxSessions|AllowTcpForwarding|AllowStreamLocalForwarding|AllowAgentForwarding|PermitTunnel|TCPKeepAlive|X11Forwarding|IgnoreRhosts|AuthenticationMethods|PrintMotd) ')
[[ -n "${J_N[ssh_config]:-}" ]] || j_add ssh_config name="sshd -T" status=unknown message="could not read the sshd configuration"

echo ""
echo "Swap config"
echo "==========================================="
if [ -n "$(swapon --show)" ]; then
    SWAP_VAL=$(cat /proc/sys/vm/swappiness)
    if [ "$SWAP_VAL" -gt 10 ]; then
        echo "WARNING: Swappiness is set to $SWAP_VAL."
        echo "A value of 10 or lower is recommended for high-performance."
        j_set swap enabled:=true swappiness:="$SWAP_VAL" status=warning message="swappiness is $SWAP_VAL, 10 or lower is recommended"
        FIX_SWAP=n
        # --json only reports: never ask, never change
        [[ "$JSON" == "y" ]] || read -p "Would you like to set swappiness to 10 now? (y/n)" FIX_SWAP
        if [[ "$FIX_SWAP" =~ ^[Yy]$ ]]; then
            sysctl vm.swappiness=10
            # Make it permanent
            if [ -d /etc/sysctl.d ]; then
                echo "vm.swappiness=10" > /etc/sysctl.d/99-swappiness.conf
            else
                echo "vm.swappiness=10" >> /etc/sysctl.conf
            fi
            echo "Swappiness optimized to 10."
        fi
    else
        echo "Swappiness is already optimized ($SWAP_VAL)."
        j_set swap enabled:=true swappiness:="$SWAP_VAL" status=ok
    fi
else
    echo "No swap space detected."
    j_set swap enabled:=false status=info
fi
if [[ "$JSON" == "y" ]]; then
    read -r _ J_TOTAL J_USED _ < <(free -b | grep '^Swap:')
    j_set swap total_bytes:="$J_TOTAL" used_bytes:="$J_USED"
fi

echo ""
echo "Disk space"
echo "==========================================="
df -h / | tail -n1 | awk '{print "Used: " $3 " / " $2 " (" $5 " full)"}'
if [[ "$JSON" == "y" ]]; then
    read -r J_TOTAL J_USED J_AVAIL J_PCT < <(df -B1 --output=size,used,avail,pcent / | tail -n1)
    j_set disk mount=/ total_bytes:="$J_TOTAL" used_bytes:="$J_USED" available_bytes:="$J_AVAIL" used_percent:="${J_PCT%\%}"
fi

echo ""
echo "Memory"
echo "==========================================="
free -h | awk '/^Mem:/ {print "Used: " $3 " / " $2}'
if [[ "$JSON" == "y" ]]; then
    read -r _ J_TOTAL J_USED _ _ _ J_AVAIL < <(free -b | grep '^Mem:')
    j_set memory total_bytes:="$J_TOTAL" used_bytes:="$J_USED" available_bytes:="$J_AVAIL"
fi

echo ""
echo "Inodes"
echo "==========================================="
INODE_PCT=$(df -i / | awk 'NR==2 {gsub("%","",$5); print $5}')
if [[ "$INODE_PCT" =~ ^[0-9]+$ ]]; then
    if [ "$INODE_PCT" -ge 90 ]; then
        echo -e "Root filesystem inodes: ${INODE_PCT}% used -> ${RED}[WARNING]${NC}"
        j_set inodes mount=/ used_percent:="$INODE_PCT" status=critical message="${INODE_PCT}% of the inodes are used"
    else
        echo -e "Root filesystem inodes: ${INODE_PCT}% used -> ${GREEN}[OK]${NC}"
        j_set inodes mount=/ used_percent:="$INODE_PCT" status=ok
    fi
else
    echo "Could not determine inode usage."
    j_set inodes mount=/ used_percent:= status=unknown message="could not determine inode usage"
fi

echo ""
echo "Uptime and load"
echo "==========================================="
echo "Uptime : $(uptime -p)"
LOAD1=$(cut -d' ' -f1 /proc/loadavg)
echo "Load   : $(cut -d' ' -f1-3 /proc/loadavg) ($(nproc) cores)"
if [[ "$JSON" == "y" ]]; then
    read -r J_UP _ < /proc/uptime
    read -r J_L1 J_L5 J_L15 _ < /proc/loadavg
    j_set uptime seconds:="${J_UP%.*}" booted_at="$(j_time "$(uptime -s)")"
    j_set load load1:="$J_L1" load5:="$J_L5" load15:="$J_L15" cores:="$(nproc)" status=ok
fi
if awk -v l="$LOAD1" -v c="$(nproc)" 'BEGIN {exit !(l > c)}'; then
    echo -e "  1-min load exceeds core count -> ${YELLOW}[HIGH]${NC}"
    j_set load status=warning message="1-min load exceeds core count"
fi

echo ""
echo "Reboot required"
echo "==========================================="
# reboot_reasons — print one line per reason this server needs a reboot; nothing when it does not.
# Does not rely only on /var/run/reboot-required: that flag is written by update-notifier-common's kernel hook
# (missing on minimized installs) and vanishes on any reboot, also one that booted the old kernel again.
# A line starting with "info: " is a note (kernel could not be compared), not a reason to reboot.
reboot_reasons() {
    local run flavour run_ver newest="" newest_ver="" f v btime inst ksta ucsta RR_INFO=""
    if [[ -f /var/run/reboot-required ]]; then
        echo "reboot-required flag set by: $(sort -u /var/run/reboot-required.pkgs 2>/dev/null | tr '\n' ' ')"
    fi
    run=$(uname -r)
    # Ubuntu kernel releases look like 6.8.0-101-generic: version-ABI-flavour
    if [[ "$run" =~ ^([0-9]+\.[0-9]+\.[0-9]+-[0-9]+)-(.+)$ ]]; then
        run_ver=${BASH_REMATCH[1]}; flavour=${BASH_REMATCH[2]}
        for f in /boot/vmlinuz-*-"$flavour"; do
            [[ -f "$f" ]] || continue
            v=${f#/boot/vmlinuz-}
            [[ -d "/lib/modules/$v" ]] || continue          # leftovers of a removed kernel do not count
            v=${v%-"$flavour"}
            [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$ ]] || continue
            if [[ -z "$newest_ver" ]] || dpkg --compare-versions "$v" gt "$newest_ver"; then
                newest_ver=$v; newest="$v-$flavour"
            fi
        done
        if [[ -z "$newest" ]]; then
            RR_INFO="no installed $flavour kernel found in /boot (container or custom kernel) - kernel not compared"
        elif dpkg --compare-versions "$newest_ver" gt "$run_ver"; then
            echo "running kernel $run, newer kernel $newest is installed"
            btime=$(awk '/^btime/ {print $2}' /proc/stat)
            inst=$(stat -c %Z "/boot/vmlinuz-$newest" 2>/dev/null)   # ctime = when it was written here
            if [[ -n "$btime" && -n "$inst" ]] && (( btime > inst )); then
                echo "  the server was rebooted after $newest was installed but still booted $run:"
                echo "  check the GRUB default (grep GRUB_DEFAULT /etc/default/grub; grub-editenv list)"
            fi
        fi
    else
        RR_INFO="kernel release '$run' is not an Ubuntu kernel name - kernel not compared"
    fi
    [[ -n "$RR_INFO" ]] && echo "info: $RR_INFO"
    if [[ ! -d "/lib/modules/$run" && -z "$RR_INFO" ]]; then
        echo "modules of the running kernel $run were removed (autoremove?) - new hardware/modules cannot load"
    fi
    # needrestart's own view (kernel and CPU microcode); -r l only lists, it never restarts anything
    if command -v needrestart >/dev/null 2>&1; then
        local nr
        nr=$(needrestart -b -r l 2>/dev/null) || nr=""
        ksta=$(sed -n 's/^NEEDRESTART-KSTA: //p' <<<"$nr")
        ucsta=$(sed -n 's/^NEEDRESTART-UCSTA: //p' <<<"$nr")
        if [[ "$ksta" == "2" || "$ksta" == "3" ]] && [[ -z "$newest" || "$newest" == "$run" ]]; then
            echo "needrestart: a kernel upgrade is pending (expected $(sed -n 's/^NEEDRESTART-KEXP: //p' <<<"$nr"))"
        fi
        [[ "$ucsta" == "2" ]] && echo "needrestart: a CPU microcode update is waiting for a reboot"
    fi
    return 0
}
RR_OUT=$(reboot_reasons)
RR_REASONS=$(grep -v '^info: ' <<<"$RR_OUT" || true)
if [[ -n "$RR_REASONS" ]]; then
    echo -e "${YELLOW}[REBOOT REQUIRED]${NC}"
    sed 's/^/  /' <<<"$RR_REASONS"
    j_set reboot required:=true status=warning message="$(head -n1 <<<"$RR_REASONS")"
else
    echo -e "${GREEN}[NO REBOOT NEEDED]${NC}"
    j_set reboot required:=false status=ok
fi
grep '^info: ' <<<"$RR_OUT" | sed 's/^info: /  Note: /' || true
if [[ "$JSON" == "y" ]]; then
    mapfile -t J_LINES < <(sed 's/^ *//' <<<"$RR_REASONS" | grep .)
    j_list reboot/reasons "${J_LINES[@]}"
    mapfile -t J_LINES < <(sed -n 's/^info: //p' <<<"$RR_OUT")
    j_list reboot/notes "${J_LINES[@]}"
    j_set reboot running_kernel="$(uname -r)"
fi

echo ""
echo "Time synchronisation"
echo "==========================================="
# "Synchronised" also holds for a clock that follows a wrong server. chrony compares its sources, so ask it for the ones
# it rejects (x) and how many are usable (* + -). systemd-timesyncd follows one server and cannot tell.
TS_DAEMON=none TS_USABLE="" TS_REJECTED="" TS_STATUS=ok TS_MSG="" TS_SOURCES=""
if systemctl is-active --quiet chrony.service 2>/dev/null; then TS_DAEMON=chrony
elif systemctl is-active --quiet systemd-timesyncd.service 2>/dev/null; then TS_DAEMON=systemd-timesyncd
elif systemd-detect-virt --container --quiet 2>/dev/null; then TS_DAEMON=host
fi
if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ]; then
    TS_SYNCED=true
    echo -e "Clock synchronised -> ${GREEN}[OK]${NC}"
else
    TS_SYNCED=false TS_STATUS=critical TS_MSG="clock is not synchronised"
    echo -e "Clock NOT synchronised -> ${RED}[WARNING]${NC}"
fi
ts_warn() {      # ts_warn STATUS MESSAGE: print it; a clock that is not synchronised stays the main problem
    echo -e "$2 -> ${YELLOW}[WARNING]${NC}"
    [[ "$TS_STATUS" == "critical" ]] || TS_STATUS="$1"
    TS_MSG="${TS_MSG:+$TS_MSG; }$2"
}
case "$TS_DAEMON" in
    chrony)
        if TS_SOURCES=$(chronyc -c -n sources 2>/dev/null) && [[ -n "$TS_SOURCES" ]]; then
            read -r TS_USABLE TS_REJECTED < <(awk -F, '$2 ~ /^[*+-]$/ {u++} $2 == "x" {x++} END {print u + 0, x + 0}' <<< "$TS_SOURCES")
            echo "Time sources (chrony): $TS_USABLE usable, $TS_REJECTED rejected"
            [[ "$TS_USABLE" -ge 3 ]] || ts_warn warning "Only $TS_USABLE usable time source(s), 3 or more are needed to recognise a wrong one (chronyc -n sources)"
            [[ "$TS_REJECTED" -eq 0 ]] || ts_warn warning "Rejected as wrong by chrony: $(awk -F, '$2 == "x" {print $3}' <<< "$TS_SOURCES" | paste -sd' ')"
        else
            ts_warn unknown "Time sources of chrony could not be read, or there are none (chronyc -n sources)"
        fi ;;
    systemd-timesyncd) ts_warn warning "systemd-timesyncd follows one server and cannot recognise a wrong one: use chrony" ;;
    host) echo "Container: the host sets the clock" ;;
    *) ts_warn warning "Neither chrony nor systemd-timesyncd is running" ;;
esac
j_set time synchronised:="$TS_SYNCED" daemon="$TS_DAEMON" sources_usable:="$TS_USABLE" sources_rejected:="$TS_REJECTED" status="$TS_STATUS" message="$TS_MSG"
echo "Timezone: $(timedatectl show -p Timezone --value 2>/dev/null)"
[[ "$JSON" == "y" ]] && j_set time timezone="$(timedatectl show -p Timezone --value 2>/dev/null)"

echo ""
echo "TCP Transmit Offloading"
echo "==========================================="
PRIMARY_INTERFACE=$(ip -o -4 route show to default | awk '{print $5}')
if systemctl is-active --quiet disable-offload.service; then
    # The service can be active while offloading is still on: go by the value ethtool reports
    J_TX=$(ethtool -k "$PRIMARY_INTERFACE" 2>/dev/null | awk '/^tx-checksumming:/ {print $2}')
    [[ -n "$J_TX" ]] && echo "tx-checksumming: $J_TX"
    case "$J_TX" in
        off) echo -e "${GREEN}[DISABLED]${NC}"
             j_set tx_offload configured:=true interface="$PRIMARY_INTERFACE" tx_checksumming=off status=ok ;;
        on)  echo -e "${YELLOW}[STILL ON]${NC} although disable-offload.service is active (try: sudo systemctl restart disable-offload)"
             j_set tx_offload configured:=true interface="$PRIMARY_INTERFACE" tx_checksumming=on status=warning \
                   message="disable-offload.service is active but tx-checksumming is still on" ;;
        *)   echo -e "${RED}[UNKNOWN]${NC}"
             j_set tx_offload configured:=true interface="$PRIMARY_INTERFACE" tx_checksumming= status=unknown \
                   message="could not read the offload settings" ;;
    esac
else
    echo -e "${NC}[NOT CONFIGURED]${NC}"
    j_set tx_offload configured:=false interface="$PRIMARY_INTERFACE" status=info
fi

echo ""
echo "Network traffic (vnstat)"
echo "==========================================="
if ! command -v vnstat &>/dev/null; then
    echo -e "vnstat: ${GREY}[NOT INSTALLED]${NC}"
    j_set network_traffic state=not_installed status=info
elif ! systemctl is-active --quiet vnstat.service 2>/dev/null; then
    echo -e "vnstat: ${RED}[SERVICE NOT RUNNING]${NC}  (try: sudo systemctl enable --now vnstat)"
    j_set network_traffic state=not_running status=critical message="vnstat service is not running"
else
    if vnstat -i "$PRIMARY_INTERFACE" &>/dev/null; then
        echo "Interface: $PRIMARY_INTERFACE"
        echo ""
        echo "Last 3 days:"
        vnstat -i "$PRIMARY_INTERFACE" -d 3 2>/dev/null | tail -n +4 | sed 's/^/  /'
        echo ""
        echo "Last 2 months:"
        vnstat -i "$PRIMARY_INTERFACE" -m 2 2>/dev/null | tail -n +4 | sed 's/^/  /'
        if [[ "$JSON" == "y" ]]; then
            j_set network_traffic state=ok interface="$PRIMARY_INTERFACE" status=ok
            j_list network_traffic/days; j_list network_traffic/months
            # bytes; only jsonversion 2 (vnstat 2.x) reports them as such
            while read -r J_D J_RX J_TX; do
                j_add network_traffic/days date="$J_D" rx_bytes:="$J_RX" tx_bytes:="$J_TX"
            done < <(vnstat -i "$PRIMARY_INTERFACE" --json d 3 2>/dev/null | jq -r 'select(.jsonversion == "2")
                | .interfaces[0].traffic.day[] | "\(.date.year)-\("0\(.date.month)"[-2:])-\("0\(.date.day)"[-2:]) \(.rx) \(.tx)"' 2>/dev/null)
            while read -r J_D J_RX J_TX; do
                j_add network_traffic/months month="$J_D" rx_bytes:="$J_RX" tx_bytes:="$J_TX"
            done < <(vnstat -i "$PRIMARY_INTERFACE" --json m 2 2>/dev/null | jq -r 'select(.jsonversion == "2")
                | .interfaces[0].traffic.month[] | "\(.date.year)-\("0\(.date.month)"[-2:]) \(.rx) \(.tx)"' 2>/dev/null)
        fi
    else
        echo -e "No data for $PRIMARY_INTERFACE yet -> ${YELLOW}[COLLECTING]${NC}"
        j_set network_traffic state=collecting interface="$PRIMARY_INTERFACE" status=warning message="no data for $PRIMARY_INTERFACE yet"
        echo "  vnstat needs a few minutes after install to start recording."
        echo "  If the interface is missing: sudo vnstat --add -i $PRIMARY_INTERFACE"
    fi
fi

echo ""
echo "Vulnerable Kernel Modules (Page-Cache Exploits)"
echo "==========================================="
# Test if modprobe evaluates these modules to /bin/false
for module in algif_aead af_alg esp4 esp6 rxrpc; do
    status=$(modprobe -n -v "$module" 2>&1)
    if echo "$status" | grep -q "install /bin/false"; then
        echo -e "${module}: ${GREEN}[BLOCKED]${NC}"
        j_add kernel_modules name="$module" blocked:=true status=ok
    else
        echo -e "${module}: ${RED}[VULNERABLE / ALLOWED]${NC}"
        j_add kernel_modules name="$module" blocked:=false status=critical message="module is not blocked"
    fi
done

echo ""
echo "Failed systemd units"
echo "==========================================="
systemctl --failed --no-legend | grep -v "^$" || echo -e "${GREEN}None${NC}"
if [[ "$JSON" == "y" ]]; then
    j_list failed_units/units
    if J_OUT=$(systemctl --failed --no-legend --plain 2>/dev/null); then
        mapfile -t J_LINES < <(awk 'NF {print $1}' <<<"$J_OUT")
        j_list failed_units/units "${J_LINES[@]}"
        if (( ${#J_LINES[@]} > 0 )); then j_set failed_units status=critical message="${#J_LINES[@]} failed: ${J_LINES[*]}"
        else j_set failed_units status=ok; fi
    else
        j_set failed_units status=unknown message="systemctl could not list the units"
    fi
fi

echo ""
echo "Recent failed SSH logins"
echo "==========================================="
journalctl _SYSTEMD_UNIT=ssh.service --no-pager -n 5 --grep "Failed|Invalid"
if [[ "$JSON" == "y" ]]; then
    # "2026-01-31T10:00:00+13:00 host sshd[123]: text"
    while read -r J_D _ _ J_MSG; do
        j_add recent_failed_ssh_logins time="$(j_time "$J_D")" message="$J_MSG"
    done < <(journalctl _SYSTEMD_UNIT=ssh.service --no-pager -q -o short-iso -n 5 --grep "Failed|Invalid" 2>/dev/null)
fi

echo ""
echo "Password expiry (login accounts)"
echo "==========================================="
# root and every account with UID >= 1000, from /etc/shadow (not 'chage -l': its output depends on the locale).
# An expired password must be changed at the next login (sudo refuses until then); after the inactive days
# the account is locked and SSH key logins are refused too.
TODAY_DAYS=$(( $(date +%s) / 86400 ))
day_to_date() { date -u -d "@$(( $1 * 86400 ))" +%Y-%m-%d; }
printf '  %-18s %-6s %s\n' "Account" "sudo" "Password"
while read -r ACC; do
    IFS=: read -r _ PW LAST _ MAX _ INACT ACCEXP <<< "$(getent shadow "$ACC")"
    SUDO=no
    id -nG "$ACC" 2>/dev/null | tr ' ' '\n' | grep -qxE 'sudo|admin' && SUDO=yes
    [[ "$ACC" == "root" ]] && SUDO=-
    J_EXP=""; J_LEFT=""; J_LOCK=""; J_AST=ok    # J_AST: status of an account expiry date
    if [[ -z "$PW" ]]; then
        STATE="${RED}[EMPTY PASSWORD]${NC}"
        J_STATE=empty_password; J_ST=critical
    elif [[ "$PW" == "*" || "$PW" == "!"* ]]; then
        J_ST=info
        if [[ "$PW" == "*" ]]; then STATE="${GREY}no password (SSH key only)${NC}"; J_STATE=no_password
        else STATE="${GREY}password locked (passwd -l; SSH key only)${NC}"; J_STATE=password_locked; fi
        # still subject to ageing: an "expired" account also blocks key logins and cron
        if [[ -n "$MAX" && "$MAX" -ge 0 && "$MAX" -lt 99999 && -n "$LAST" ]]; then
            STATE="$STATE, ${YELLOW}[password ageing on: expires $(day_to_date $(( LAST + MAX )))]${NC}"
            J_ST=warning; J_EXP=$(day_to_date $(( LAST + MAX ))); J_LEFT=$(( LAST + MAX - TODAY_DAYS ))
        fi
    elif [[ "$LAST" == "0" ]]; then
        STATE="${YELLOW}[must be changed at next login]${NC}"
        J_STATE=must_change; J_ST=warning
    elif [[ -z "$MAX" || "$MAX" -lt 0 || "$MAX" -ge 99999 || -z "$LAST" ]]; then
        STATE="${GREEN}[never expires]${NC}"
        J_STATE=never_expires; J_ST=ok
    else
        EXP=$(( LAST + MAX )); LEFT=$(( EXP - TODAY_DAYS ))
        LOCK=""
        [[ -n "$INACT" && "$INACT" -ge 0 ]] && LOCK=$(( EXP + INACT ))
        J_STATE=valid; J_EXP=$(day_to_date "$EXP"); J_LEFT=$LEFT
        [[ -n "$LOCK" ]] && J_LOCK=$(day_to_date "$LOCK")
        if [[ -n "$LOCK" && "$TODAY_DAYS" -gt "$LOCK" ]]; then
            STATE="${RED}[LOCKED since $(day_to_date "$LOCK"): expired $(day_to_date "$EXP")]${NC}"
            J_STATE=locked; J_ST=critical
        elif [[ "$LEFT" -lt 0 ]]; then
            STATE="${RED}[EXPIRED $(day_to_date "$EXP")${LOCK:+, locks $(day_to_date "$LOCK")}]${NC}"
            J_STATE=expired; J_ST=critical
        elif [[ "$LEFT" -lt 14 ]]; then
            STATE="${RED}[expires $(day_to_date "$EXP"), ${LEFT}d left${LOCK:+; locks $(day_to_date "$LOCK")}]${NC}"
            J_ST=critical
        elif [[ "$LEFT" -lt 30 ]]; then
            STATE="${YELLOW}[expires $(day_to_date "$EXP"), ${LEFT}d left${LOCK:+; locks $(day_to_date "$LOCK")}]${NC}"
            J_ST=warning
        else
            STATE="${GREEN}[expires $(day_to_date "$EXP"), ${LEFT}d left${LOCK:+; locks $(day_to_date "$LOCK")}]${NC}"
            J_ST=ok
        fi
    fi
    J_ACCEXP=""
    if [[ -n "$ACCEXP" && "$ACCEXP" -ge 0 ]]; then
        J_ACCEXP=$(day_to_date "$ACCEXP")
        if [[ "$ACCEXP" -le "$TODAY_DAYS" ]]; then
            STATE="$STATE, ${RED}[ACCOUNT EXPIRED $(day_to_date "$ACCEXP")]${NC}"
            J_AST=critical
        else
            STATE="$STATE, account expires $(day_to_date "$ACCEXP")"
        fi
    fi
    printf '  %-18s %-6s ' "$ACC" "$SUDO"
    echo -e "$STATE"
    if [[ "$JSON" == "y" ]]; then
        case "$SUDO" in yes) J_SUDO=true ;; no) J_SUDO=false ;; *) J_SUDO="" ;; esac     # null for root
        [[ "$J_AST" == "critical" ]] && J_ST=critical
        J_MSG=""
        [[ "$J_ST" == "warning" || "$J_ST" == "critical" ]] && J_MSG=$(echo -e "$STATE" | sed 's/\x1b\[[0-9;]*m//g; s/[][]//g')
        j_add password_expiry name="$ACC" sudo:="$J_SUDO" state="$J_STATE" password_expires="$J_EXP" days_left:="$J_LEFT" \
              locks_on="$J_LOCK" account_expires="$J_ACCEXP" status="$J_ST" message="$J_MSG"
    fi
done < <(awk -F: '$1 == "root" || ($3 >= 1000 && $1 != "nobody") { print $1 }' /etc/passwd)

echo ""
echo "Outbound limits (egress-limits)"
echo "==========================================="
# Service users may only connect where /etc/egress-limits.conf allows; blocked attempts are logged as "egress-limits: ".
if [[ ! -x /usr/local/sbin/egress-limits ]]; then
    echo -e "  ${YELLOW}Not installed${NC} (ubuntu_provision.sh: CONFIGURE_EGRESS=y)"
    j_set egress_limits installed:=false status=warning message="egress-limits is not installed"
elif ! nft list table inet egress_limits >/dev/null 2>&1; then
    echo -e "  ${RED}Rules not loaded${NC}: sudo egress-limits apply"
    j_set egress_limits installed:=true rules_loaded:=false status=critical message="rules are not loaded"
else
    EG_MODE=$(awk '$1 == "mode" {print $2}' /etc/egress-limits.conf 2>/dev/null | tail -n 1)
    EG_USERS=$(awk '!/^[[:space:]]*(#|$)/ && $1 != "mode" {print $1}' /etc/egress-limits.conf 2>/dev/null | sort -u | tr '\n' ' ')
    EG_BLOCKED=$(journalctl -k --since "24 hours ago" -g 'egress-limits: ' --no-pager -q 2>/dev/null | wc -l)
    if [[ "$EG_MODE" == "enforce" ]]; then
        echo -e "  Mode: ${GREEN}enforce${NC}"
        J_ST=ok; J_MSG=""
    else
        J_ST=warning; J_MSG="mode is ${EG_MODE:-not set}: blocked connections are only logged"
        echo -e "  Mode: ${YELLOW}${EG_MODE:-?}${NC} (only logs: set 'mode enforce' in /etc/egress-limits.conf, then: sudo egress-limits apply)"
    fi
    echo "  Limited users: ${EG_USERS:-none}"
    if [[ "$EG_BLOCKED" -gt 0 ]]; then
        echo -e "  ${YELLOW}$EG_BLOCKED blocked connection(s) logged in 24 hours${NC} (log mode: would be blocked). Last ones:"
        journalctl -k --since "24 hours ago" -g 'egress-limits: ' --no-pager -q 2>/dev/null | tail -n 5 |
            sed -E 's/.*(DST=[^ ]+).*(DPT=[0-9]+).*(UID=[0-9]+).*/\3 \1 \2/' | while read -r U D P; do
                printf '    %-10s %-26s %s\n' "$(getent passwd "${U#UID=}" | cut -d: -f1)" "$D" "$P"
            done
    else
        echo -e "  ${GREEN}No blocked connections in 24 hours${NC}"
    fi
    J_BOOT=true
    systemctl is-enabled --quiet egress-limits.service 2>/dev/null || {
        echo -e "  ${RED}egress-limits.service is not enabled: the rules are not loaded at boot${NC}"
        J_BOOT=false
    }
    if [[ "$JSON" == "y" ]]; then
        [[ "$EG_BLOCKED" -gt 0 ]] && { J_ST=warning; J_MSG="${J_MSG:+$J_MSG; }$EG_BLOCKED blocked connection(s) logged in 24 hours"; }
        [[ "$J_BOOT" == "false" ]] && { J_ST=critical; J_MSG="${J_MSG:+$J_MSG; }the rules are not loaded at boot"; }
        j_set egress_limits installed:=true rules_loaded:=true enabled_at_boot:="$J_BOOT" mode="$EG_MODE" \
              blocked_24h:="$EG_BLOCKED" status="$J_ST" message="$J_MSG"
        read -ra J_LINES <<<"$EG_USERS"
        j_list egress_limits/limited_users "${J_LINES[@]}"
        j_list egress_limits/recent_blocked
        while read -r J_UID J_DST J_PORT; do
            j_add egress_limits/recent_blocked user="$(getent passwd "$J_UID" | cut -d: -f1)" uid:="$J_UID" destination="$J_DST" port:="$J_PORT"
        done < <(journalctl -k --since "24 hours ago" -g 'egress-limits: ' --no-pager -q 2>/dev/null | tail -n 5 |
                 sed -nE 's/.*DST=([^ ]+).*DPT=([0-9]+).*UID=([0-9]+).*/\3 \1 \2/p')
    fi
fi

echo ""
echo "Pending updates"
echo "==========================================="
APT_LINE=$(apt-get -s upgrade 2>/dev/null | grep -P "^\d+ upgraded")
echo "${APT_LINE:-Could not check.}"
if [[ "$APT_LINE" =~ ^([0-9]+)\ upgraded,.*\ ([0-9]+)\ not\ upgraded ]]; then
    j_set updates upgradable:="${BASH_REMATCH[1]}" not_upgraded:="${BASH_REMATCH[2]}" status=info
else
    j_set updates upgradable:= not_upgraded:= status=unknown message="could not check for pending updates"
fi

echo ""
echo "Excluded from unattended upgrades (a manual apt upgrade still installs them)"
echo "==========================================="
UU_PATS=$(apt-config dump Unattended-Upgrade::Package-Blacklist 2>/dev/null \
          | sed -n 's/^Unattended-Upgrade::Package-Blacklist:: "\(.*\)";$/\1/p')
HELD_LIST=$(apt-mark showhold 2>/dev/null)
upg_status() {   # upg_status PACKAGE sets UPG_LINE="version: [status]"; returns 1 when an update is available
    local p="$1" inst cand
    inst=$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null) || inst="?"
    cand=$(apt-cache policy "$p" 2>/dev/null | awk '/^ +Candidate:/ {print $2; exit}')
    if [[ -n "$cand" && "$cand" != "(none)" && "$inst" != "?" ]] && dpkg --compare-versions "$cand" gt "$inst"; then
        UPG_LINE="$inst: ${YELLOW}[UPDATE AVAILABLE: $cand]${NC}"
        J_UPG=(installed="$inst" candidate="$cand" update_available:=true status=warning message="update available: $cand")
        return 1
    fi
    UPG_LINE="$inst: ${GREEN}[up to date]${NC}"
    J_UPG=(installed="$inst" candidate="$cand" update_available:=false status=ok)
    if [[ "$inst" == "?" || -z "$cand" || "$cand" == "(none)" ]]; then     # nothing to compare with
        J_UPG=(installed="${inst#\?}" candidate= update_available:= status=unknown message="no installed or candidate version found")
    fi
}
j_list excluded_packages/patterns; j_list excluded_packages/packages; j_list pinned_packages/packages
if [[ -z "$UU_PATS" ]]; then
    echo "  None"
else
    echo "  Patterns: $(tr '\n' ' ' <<<"$UU_PATS")"
    mapfile -t J_LINES <<<"$UU_PATS"
    j_list excluded_packages/patterns "${J_LINES[@]}"
    UU_WAITING=0; UU_FOUND=0
    while read -r up; do
        [[ -n "$up" ]] || continue
        while read -r pat; do
            [[ -n "$pat" && "$up" =~ ^($pat) ]] || continue
            UU_FOUND=$((UU_FOUND + 1))
            hp_note=""; grep -qxF "$up" <<<"$HELD_LIST" && hp_note=" (also pinned)"
            if upg_status "$up"; then :; else UU_WAITING=$((UU_WAITING + 1)); fi
            echo -e "  $up $UPG_LINE$hp_note"
            j_add excluded_packages/packages name="$up" pinned:="$([[ -n "$hp_note" ]] && echo true || echo false)" "${J_UPG[@]}"
            break
        done <<<"$UU_PATS"
    done < <(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 == "ii" {print $2}')
    (( UU_FOUND == 0 )) && echo "  No installed package matches."
    (( UU_WAITING > 0 )) && echo -e "  ${YELLOW}$UU_WAITING excluded package(s) have updates: sudo apt update && sudo apt upgrade${NC}"
fi

echo ""
echo "Pinned packages (apt-mark hold: skipped by unattended AND manual apt upgrade)"
echo "==========================================="
if [[ -z "$HELD_LIST" ]]; then
    echo "  None"
else
    HELD_WAITING=0
    while read -r hp; do
        [[ -n "$hp" ]] || continue
        if upg_status "$hp"; then :; else HELD_WAITING=$((HELD_WAITING + 1)); fi
        echo -e "  $hp $UPG_LINE"
        j_add pinned_packages/packages name="$hp" "${J_UPG[@]}"
    done <<<"$HELD_LIST"
    (( HELD_WAITING > 0 )) && echo -e "  ${YELLOW}$HELD_WAITING pinned package(s) have updates: sudo upgrade-held-packages${NC}"
fi
if [[ -n "$UU_PATS" || -n "$HELD_LIST" ]]; then
    if [[ -x /usr/local/sbin/held-package-updates && -f /etc/systemd/system/apt-daily.service.d/held-package-updates.conf ]]; then
        HELD_MAIL=$(sed -n 's/^MAIL_TO=//p' /etc/held-package-updates.conf 2>/dev/null | head -1)
        echo -e "  Update notice mail: ${GREEN}[to ${HELD_MAIL:-?}]${NC}"
        j_set update_notice_mail configured:=true to="$HELD_MAIL" status=ok
    else
        echo -e "  Update notice mail: ${RED}[NOT CONFIGURED - you will not be told when an update is waiting]${NC}"
        j_set update_notice_mail configured:=false status=critical message="you will not be told when an update is waiting"
    fi
fi

echo ""
echo "Service status"
echo "==========================================="
echo -n "UFW Firewall "
ufw status | grep -q "^Status: active" && echo -e "${GREEN}[ACTIVE]${NC}" || echo -e "${RED}[INACTIVE]${NC}"
if ufw status 2>/dev/null | grep -q "^Status: active"; then j_set firewall name=UFW active:=true status=ok
else j_set firewall name=UFW active:=false status=critical message="UFW is not active"; fi
check_service_status "nginx" "NGINX Web Server"
# Coraza WAF module: only reported if it was built by utils/install_coraza_nginx.sh
echo -n "Coraza WAF module "
if [[ ! -f /var/lib/coraza-nginx/build.stamp ]]; then
    echo -e "${GREY}[NOT INSTALLED]${NC}"
    j_set coraza_waf state=not_installed status=info
elif /usr/local/sbin/install_coraza_nginx.sh check >/dev/null 2>&1; then
    CORAZA_MODE=$(grep -oP '^SecRuleEngine \K\S+' /etc/nginx/coraza/coraza.conf 2>/dev/null)
    echo -e "${GREEN}[OK]${NC} mode: ${CORAZA_MODE:-unknown}"
    j_set coraza_waf state=ok mode="$CORAZA_MODE" status=ok
else
    j_set coraza_waf state=mismatch_or_broken status=critical message="run: sudo /usr/local/sbin/install_coraza_nginx.sh"
    echo -e "${RED}[MISMATCH OR BROKEN]${NC} - run: sudo /usr/local/sbin/install_coraza_nginx.sh"
fi
check_service_status "valkey-server" "Valkey Server"
check_service_status "mysql" "MySQL Server"
check_service_status "mariadb" "MariaDB Server"
check_service_status "postgresql" "PostgreSQL Server"
check_service_status "mosquitto" "Mosquitto Broker"
check_service_status "monit" "Monit Server"
check_service_status "webmin" "Webmin Server"
check_service_status "grafana-server" "Grafana Server"
check_service_status "forgejo" "Forgejo Git Server"
check_service_status "livekit" "LiveKit Media Server"
check_service_status "fail2ban" "Fail2Ban IDS"
check_service_status "auditd" "Auditd Daemon"
check_service_status "suricata" "Suricata IDS"
check_service_status "wazuh-agent" "Wazuh Agent"
check_service_status "wazuh-indexer" "Wazuh Indexer"
check_service_status "wazuh-manager" "Wazuh Manager"
check_service_status "filebeat" "Filebeat (Wazuh)"
check_service_status "wazuh-dashboard" "Wazuh Dashboard"
check_service_status "postfix" "Postfix Mail Relay"
check_service_status "vnstat" "vnStat Traffic Monitor"
check_service_status "unattended-upgrades" "Unattended Upgrades"

echo ""
echo "Installed service versions (last update)"
echo "==========================================="
# Version from dpkg (authoritative). Date = the last "status installed" line in /var/log/dpkg.log*
# for that same version, i.e. what this shows for each package:
#   zgrep -h "status installed nginx" /var/log/dpkg.log* | sort | tail -n 1
# Read all logs once; zcat -f also reads the uncompressed dpkg.log and dpkg.log.1
DPKG_INSTALLED=$(zcat -f /var/log/dpkg.log* 2>/dev/null \
    | awk '$3 == "status" && $4 == "installed" {p = $5; sub(/:.*/, "", p); print $1 " " $2 " " p " " $6}' \
    | sort)
DPKG_OLDEST=$(head -n1 <<<"$DPKG_INSTALLED" | awk '{print $1}')
NOW_S=$(date +%s)
pkg_age() {   # pkg_age "YYYY-MM-DD HH:MM:SS" -> " (Nd ago)", empty if the date cannot be read
    local s
    s=$(date -d "$1" +%s 2>/dev/null) || return 0
    echo " ($(( (NOW_S - s) / 86400 ))d ago)"
}
j_version() {   # j_version "Label" service package version "YYYY-MM-DD HH:MM:SS"|"" - age as in pkg_age
    [[ "$JSON" == "y" ]] || return 0
    local t age=""
    t=$(date -d "$5" +%s 2>/dev/null) && [[ -n "$5" ]] && age=$(( (NOW_S - t) / 86400 ))
    j_add service_versions name="$1" unit="$2" package="$3" version="$4" updated_at="$([[ -n "$5" ]] && j_time "$5")" age_days:="$age"
}
pkg_update_line() {   # pkg_update_line "Label" service pkg [pkg...] - first installed package is shown
    local label="$1" service="$2" p pkg="" ver when
    shift 2
    systemctl list-unit-files "${service}.service" 2>/dev/null | grep -q "${service}.service" || return 0
    for p in "$@"; do
        if [[ "$(dpkg-query -W -f='${db:Status-Abbrev}' "$p" 2>/dev/null)" == ii* ]]; then pkg="$p"; break; fi
    done
    if [[ -z "$pkg" ]]; then
        printf "  %-24s %s\n" "$label" "$(echo -e "${GREY}[no package found: $*]${NC}")"
        j_version "$label" "$service" "" "" ""
        return 0
    fi
    ver=$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null)
    when=$(awk -v p="$pkg" -v v="$ver" '$3 == p && $4 == v {d = $1 " " $2} END {print d}' <<<"$DPKG_INSTALLED")
    j_version "$label" "$service" "$pkg" "$ver" "$when"
    if [[ -n "$when" ]]; then
        printf "  %-24s %-44s %s\n" "$label" "$pkg $ver" "$when$(pkg_age "$when")"
    else
        printf "  %-24s %-44s %s\n" "$label" "$pkg $ver" "$(echo -e "${GREY}[not in dpkg logs: updated before ${DPKG_OLDEST:-the oldest log}]${NC}")"
    fi
}
bin_update_line() {   # bin_update_line "Label" service /path/to/binary - for services installed without apt
    local label="$1" service="$2" bin="$3" ver when
    systemctl list-unit-files "${service}.service" 2>/dev/null | grep -q "${service}.service" || return 0
    if [[ ! -x "$bin" ]]; then
        printf "  %-24s %s\n" "$label" "$(echo -e "${GREY}[$bin not found]${NC}")"
        j_version "$label" "$service" "" "" ""
        return 0
    fi
    ver=$("$bin" --version 2>/dev/null | grep -oP '\d+\.\d+\.\d+\S*' | head -1)
    when=$(date -r "$bin" '+%Y-%m-%d %H:%M:%S')   # 'install' sets the time the binary was copied in
    printf "  %-24s %-44s %s\n" "$label" "$(basename "$bin") ${ver:-unknown} (binary)" "$when$(pkg_age "$when")"
    j_version "$label" "$service" "$(basename "$bin")" "$ver" "$when"
}
PG_PKGS=$(dpkg-query -W -f='${Package}\n' 'postgresql-[0-9]*' 2>/dev/null | grep -E '^postgresql-[0-9]+$' | sort -V -r)
pkg_update_line "OpenSSH Server"        "ssh"                 openssh-server
pkg_update_line "UFW Firewall"          "ufw"                 ufw
pkg_update_line "NGINX Web Server"      "nginx"               nginx
pkg_update_line "Valkey Server"         "valkey-server"       valkey-server
pkg_update_line "MySQL Server"          "mysql"               mysql-server
pkg_update_line "MariaDB Server"        "mariadb"             mariadb-server
# shellcheck disable=SC2086 # PG_PKGS is a list of package names
pkg_update_line "PostgreSQL Server"     "postgresql"          $PG_PKGS postgresql
pkg_update_line "Mosquitto Broker"      "mosquitto"           mosquitto
pkg_update_line "Monit Server"          "monit"               monit
pkg_update_line "Webmin Server"         "webmin"              webmin
pkg_update_line "Grafana Server"        "grafana-server"      grafana grafana-enterprise
bin_update_line "Forgejo Git Server"    "forgejo"             /usr/local/bin/forgejo
bin_update_line "LiveKit Media Server"  "livekit"             /usr/local/bin/livekit-server
pkg_update_line "Fail2Ban IDS"          "fail2ban"            fail2ban
pkg_update_line "Auditd Daemon"         "auditd"              auditd
pkg_update_line "Suricata IDS"          "suricata"            suricata
pkg_update_line "Wazuh Agent"           "wazuh-agent"         wazuh-agent
pkg_update_line "Wazuh Indexer"         "wazuh-indexer"       wazuh-indexer
pkg_update_line "Wazuh Manager"         "wazuh-manager"       wazuh-manager
pkg_update_line "Filebeat (Wazuh)"      "filebeat"            filebeat
pkg_update_line "Wazuh Dashboard"       "wazuh-dashboard"     wazuh-dashboard
pkg_update_line "Postfix Mail Relay"    "postfix"             postfix
pkg_update_line "vnStat Traffic Monitor" "vnstat"             vnstat
pkg_update_line "Unattended Upgrades"   "unattended-upgrades" unattended-upgrades

echo ""
echo "AppArmor"
echo "==========================================="
if command -v aa-status &>/dev/null; then
    if aa-status --enabled 2>/dev/null; then
        aa-status 2>/dev/null | grep -E "profiles are in enforce|profiles are in complain|processes are unconfined"
        if [[ "$JSON" == "y" ]]; then
            J_OUT=$(aa-status 2>/dev/null)
            j_set apparmor state=enabled status=ok \
                  profiles_enforce:="$(awk '/profiles are in enforce mode/ {print $1; exit}' <<<"$J_OUT")" \
                  profiles_complain:="$(awk '/profiles are in complain mode/ {print $1; exit}' <<<"$J_OUT")" \
                  processes_unconfined:="$(awk '/processes are unconfined/ {print $1; exit}' <<<"$J_OUT")"
            j_list apparmor/services
        fi
        echo ""
        echo "Per-service profile status:"

        check_apparmor() {
            local label="$1"
            local profile="$2"
            local service="$3"
            if ! systemctl is-active --quiet "$service" 2>/dev/null; then
                return
            fi
            local aa_out
            aa_out=$(aa-status 2>/dev/null)
            if ! echo "$aa_out" | grep -qF "$profile"; then
                echo -e "  $label: ${YELLOW}[NO PROFILE]${NC}"
                j_add apparmor/services name="$label" unit="$service" mode=no_profile status=warning message="no AppArmor profile"
                return
            fi
            # Extract section headings and profile names, check which section our profile falls under
            local section
            section=$(echo "$aa_out" | awk -v prof="$profile" '
                /profiles are in enforce mode/  { mode="enforce" }
                /profiles are in complain mode/ { mode="complain" }
                /profiles are in prompt mode/   { mode="prompt" }
                /profiles are in kill mode/     { mode="kill" }
                /profiles are in unconfined/    { mode="unconfined" }
                index($0, prof) && mode != "" { print mode; exit }
            ')
            case "$section" in
                enforce)    echo -e "  $label: ${GREEN}[ENFORCE]${NC}"
                            j_add apparmor/services name="$label" unit="$service" mode=enforce status=ok ;;
                complain)   echo -e "  $label: ${YELLOW}[COMPLAIN]${NC}"
                            j_add apparmor/services name="$label" unit="$service" mode=complain status=warning message="profile only logs (complain mode)" ;;
                *)          echo -e "  $label: ${YELLOW}[UNCONFINED]${NC}"
                            j_add apparmor/services name="$label" unit="$service" mode=unconfined status=warning message="not confined by its profile" ;;
            esac
        }

        check_apparmor "Nginx"          "nginx"              "nginx"
        check_apparmor "MySQL"          "/usr/sbin/mysqld"   "mysql"
        check_apparmor "MariaDB"        "/usr/sbin/mariadbd" "mariadb"
        check_apparmor "PostgreSQL"     "postgres"           "postgresql"
        check_apparmor "Valkey"         "valkey"             "valkey-server"
        check_apparmor "Mosquitto"      "mosquitto"          "mosquitto"
        check_apparmor "Postfix"        "postfix"            "postfix"
        check_apparmor "Monit"          "monit"              "monit"
        check_apparmor "Webmin"         "webmin"             "webmin"
        check_apparmor "Grafana"        "grafana"            "grafana-server"
        check_apparmor "Forgejo"        "forgejo"            "forgejo"
        check_apparmor "Fail2Ban"       "fail2ban"           "fail2ban"
        check_apparmor "Auditd"         "auditd"             "auditd"
        check_apparmor "Suricata"       "suricata"           "suricata"
        check_apparmor "Wazuh Agent"    "wazuh"              "wazuh-agent"
        check_apparmor "SSH"            "sshd"               "ssh"
    else
        echo -e "AppArmor: ${RED}[DISABLED]${NC}"
        j_set apparmor state=disabled status=critical message="AppArmor is disabled"
    fi
else
    echo -e "AppArmor: ${RED}[NOT INSTALLED]${NC}"
    j_set apparmor state=not_installed status=critical message="AppArmor is not installed"
fi

echo ""
echo "IP Blocklist"
echo "==========================================="
if [[ -n "$(sudo ipset list -n 2>/dev/null | grep ufw-blocklist-ipsum)" ]]; then
    # Number of entries currently loaded in the ipset
    COUNT=$(sudo ipset list ufw-blocklist-ipsum 2>/dev/null | awk '/^Number of entries:/ {print $4}')
    # Last update time from syslog
    UPDATED=$(grep "finished updating ufw-blocklist-ipsum" /var/log/syslog 2>/dev/null | tail -1 | awk '{print $1}')
    echo -e "  Blocked IPs  : ${COUNT:-unknown}"
    echo -e "  Last updated : ${UPDATED:-unknown}"
    if [[ "$COUNT" =~ ^[0-9]+$ ]]; then
        j_set ip_blocklist active:=true entries:="$COUNT" last_updated="$UPDATED" status=ok
    else
        j_set ip_blocklist active:=true entries:= last_updated="$UPDATED" status=unknown message="could not read the number of entries"
    fi
else
    echo -e "  ${RED}[NOT ACTIVE]${NC}"
    j_set ip_blocklist active:=false status=critical message="the IP blocklist is not active"
fi

echo ""
echo "Fail2Ban"
echo "==========================================="
if ! command -v fail2ban-client &>/dev/null; then
    echo -e "  Fail2Ban: ${GREY}[NOT INSTALLED]${NC}"
    j_set fail2ban state=not_installed status=info
elif ! systemctl is-active --quiet fail2ban 2>/dev/null; then
    echo -e "  Fail2Ban: ${RED}[NOT RUNNING]${NC}"
    j_set fail2ban state=not_running status=critical message="Fail2Ban is not running"
else
    F2B_JAILS=$(fail2ban-client status 2>/dev/null | awk -F'Jail list:' '/Jail list:/ {gsub(/[ \t]/,"",$2); gsub(",", " ", $2); print $2}')
    if [[ -z "$F2B_JAILS" ]]; then
        echo -e "  No active jails -> ${YELLOW}[WARNING]${NC}"
        j_set fail2ban state=running status=warning message="no active jails"
        j_list fail2ban/jails
    else
        j_set fail2ban state=running status=ok
        for JAIL in $F2B_JAILS; do
            JSTAT=$(fail2ban-client status "$JAIL" 2>/dev/null)
            CUR_BANNED=$(echo "$JSTAT" | awk -F':' '/Currently banned/ {gsub(/[ \t]/,"",$2); print $2}')
            TOT_BANNED=$(echo "$JSTAT" | awk -F':' '/Total banned/ {gsub(/[ \t]/,"",$2); print $2}')
            CUR_FAILED=$(echo "$JSTAT" | awk -F':' '/Currently failed/ {gsub(/[ \t]/,"",$2); print $2}')
            echo "  Jail $JAIL: currently banned ${CUR_BANNED:-?}, total banned ${TOT_BANNED:-?}, currently failed ${CUR_FAILED:-?}"
            # not split on ":" (IPv6 addresses contain it)
            BANNED_IPS=$(sed -n 's/.*Banned IP list:[[:space:]]*//p' <<<"$JSTAT")
            if [[ "${CUR_BANNED:-0}" =~ ^[0-9]+$ && "${CUR_BANNED:-0}" -gt 0 ]]; then
                echo "    Banned IPs: $BANNED_IPS"
            fi
            if [[ "$JSON" == "y" ]]; then
                read -ra J_LINES <<<"$BANNED_IPS"
                J_IDX=${J_N[fail2ban/jails]:-0}
                j_add fail2ban/jails name="$JAIL" currently_banned:="$CUR_BANNED" total_banned:="$TOT_BANNED" currently_failed:="$CUR_FAILED"
                j_list "fail2ban/jails/$J_IDX/banned_ips" "${J_LINES[@]}"
            fi
        done
    fi
fi

echo ""
echo "AIDE file integrity"
echo "==========================================="
if ! command -v aide &>/dev/null; then
    echo -e "  AIDE: ${GREY}[NOT INSTALLED]${NC}"
    j_set aide installed:=false status=info
else
    j_set aide installed:=true
    AIDE_DB=""
    for f in /var/lib/aide/aide.db /var/lib/aide/aide.db.gz; do
        [[ -f "$f" ]] && AIDE_DB="$f" && break
    done
    if [[ -z "$AIDE_DB" ]]; then
        echo -e "  Database: ${RED}[MISSING]${NC} (run: sudo aideinit)"
        j_set aide/database path= status=critical message="database is missing (run: sudo aideinit)"
    else
        echo "  Database     : $AIDE_DB (built $(date -r "$AIDE_DB" '+%Y-%m-%d %H:%M'))"
        j_set aide/database path="$AIDE_DB" built_at="$(date -r "$AIDE_DB" +%Y-%m-%dT%H:%M:%S%:z)" status=ok
    fi
    if [[ -x /etc/cron.daily/aide-check ]]; then
        echo -e "  Daily check  : ${GREEN}[SCHEDULED]${NC}"
        j_set aide/daily_check scheduled:=true status=ok
    else
        echo -e "  Daily check  : ${YELLOW}[NO CRON JOB]${NC}"
        j_set aide/daily_check scheduled:=false status=warning message="no daily cron job"
    fi
    AIDE_LOG=/var/log/aide/aide-check.log
    if [[ -s "$AIDE_LOG" ]]; then
        AIDE_AGE_DAYS=$(( ( $(date +%s) - $(stat -c %Y "$AIDE_LOG") ) / 86400 ))
        echo "  Last check   : $(date -r "$AIDE_LOG" '+%Y-%m-%d %H:%M') (${AIDE_AGE_DAYS}d ago)"
        j_set aide/last_check checked_at="$(date -r "$AIDE_LOG" +%Y-%m-%dT%H:%M:%S%:z)" age_days:="$AIDE_AGE_DAYS" log="$AIDE_LOG" status=ok
        if [ "$AIDE_AGE_DAYS" -gt 2 ]; then
            echo -e "    -> ${YELLOW}[STALE]${NC} the daily check has not run recently"
            j_set aide/last_check status=warning message="the daily check has not run recently"
        fi
        if grep -q "found differences between database and filesystem" "$AIDE_LOG"; then
            AIDE_ADDED=$(awk -F: '/^ *Added entries/   {gsub(/[ \t]/,"",$2); print $2}' "$AIDE_LOG" | head -1)
            AIDE_REMOVED=$(awk -F: '/^ *Removed entries/ {gsub(/[ \t]/,"",$2); print $2}' "$AIDE_LOG" | head -1)
            AIDE_CHANGED=$(awk -F: '/^ *Changed entries/ {gsub(/[ \t]/,"",$2); print $2}' "$AIDE_LOG" | head -1)
            echo -e "  Result       : ${YELLOW}[DIFFERENCES FOUND]${NC} added ${AIDE_ADDED:-?}, removed ${AIDE_REMOVED:-?}, changed ${AIDE_CHANGED:-?}"
            j_set aide/result result=differences_found added:="$AIDE_ADDED" removed:="$AIDE_REMOVED" changed:="$AIDE_CHANGED" \
                  status=warning message="differences found: added ${AIDE_ADDED:-?}, removed ${AIDE_REMOVED:-?}, changed ${AIDE_CHANGED:-?}"
            echo "    Review: sudo less $AIDE_LOG"
            echo "    After confirming the changes are legitimate: sudo aide --update && sudo cp /var/lib/aide/aide.db.new /var/lib/aide/aide.db"
        elif grep -q "looks okay" "$AIDE_LOG"; then
            echo -e "  Result       : ${GREEN}[NO CHANGES]${NC}"
            j_set aide/result result=no_changes status=ok
        else
            echo -e "  Result       : ${RED}[CHECK FAILED / UNKNOWN]${NC} see $AIDE_LOG"
            j_set aide/result result=failed_or_unknown status=critical message="check failed or gave no result, see $AIDE_LOG"
        fi
    else
        echo "  Last check   : no log yet (written by the daily job to $AIDE_LOG)"
        j_set aide/last_check checked_at= log="$AIDE_LOG" status=unknown message="no log yet"
    fi
fi

echo ""
echo "Certificate expiry"
echo "==========================================="
CERT_FILES=$(
    {
        ls /etc/letsencrypt/live/*/cert.pem 2>/dev/null
        # paths can be quoted (\047 = single quote) or relative to /etc/nginx
        grep -rhE '^\s*ssl_certificate\s' /etc/nginx/ 2>/dev/null \
            | awk '{gsub(/[;"\047]/, "", $2); if ($2 !~ /^(\/|\$|data:)/) $2 = "/etc/nginx/" $2; print $2}'
    } | sort -u
)
cert_in_use() {   # cert_in_use PATH - returns 1 when only config that nginx does not load refers to it
    local f
    [[ "$1" == /etc/letsencrypt/live/* ]] && return 0
    # -R follows the symlinks in sites-enabled. Not loaded: a site that is not enabled, a snippet that nothing includes
    # (nginx ships snippets/snakeoil.conf, but its certificate only comes with the package ssl-cert)
    while read -r f; do
        case "$f" in
            /etc/nginx/sites-available/*) ;;
            /etc/nginx/snippets/*)
                grep -RqE --exclude-dir=sites-available "^[^#]*include[[:space:]].*(${f##*/}|snippets/[^;]*[*])" /etc/nginx/ 2>/dev/null && return 0 ;;
            *) return 0 ;;
        esac
    done < <(grep -RlF -- "${1#/etc/nginx/}" /etc/nginx/ 2>/dev/null)
    return 1
}
if [[ -z "$CERT_FILES" ]]; then
    echo "  No certificates found (Let's Encrypt or nginx ssl_certificate)."
elif ! command -v openssl &>/dev/null; then
    echo -e "  ${RED}[NOT CHECKED]${NC} certificates found, but openssl is not installed"
    j_add certificates name=openssl status=unknown message="certificates found, but openssl is not installed"
else
    for CERT in $CERT_FILES; do
        if [[ ! -r "$CERT" ]]; then
            cert_in_use "$CERT" || continue
            if [[ "$CERT" == *'$'* || "$CERT" == data:* ]]; then
                echo -e "  $CERT: ${YELLOW}[NOT CHECKED]${NC} nginx variable, not a fixed file"
                j_add certificates path="$CERT" status=unknown message="not checked: nginx variable, not a fixed file"
                continue
            fi
            echo -e "  $CERT: ${RED}[FILE MISSING OR NOT READABLE]${NC}"
            j_add certificates path="$CERT" status=unknown message="certificate file is missing or not readable"
            continue
        fi
        END=$(openssl x509 -enddate -noout -in "$CERT" 2>/dev/null | cut -d= -f2)
        if [[ -z "$END" ]]; then
            echo -e "  $CERT: ${RED}[NOT A VALID CERTIFICATE FILE]${NC}"
            j_add certificates path="$CERT" status=unknown message="not a valid certificate file"
            continue
        fi
        DAYS=$(( ( $(date -d "$END" +%s) - $(date +%s) ) / 86400 ))
        J_CERT=(path="$CERT" expires_at="$(j_time "$END")" days_left:="$DAYS")
        if [ "$DAYS" -lt 0 ]; then
            echo -e "  $CERT: ${RED}[EXPIRED $((-DAYS))d ago]${NC}"
            j_add certificates "${J_CERT[@]}" status=critical message="expired $((-DAYS)) days ago"
        elif [ "$DAYS" -lt 14 ]; then
            echo -e "  $CERT: ${RED}[${DAYS}d left]${NC}"
            j_add certificates "${J_CERT[@]}" status=critical message="expires in $DAYS days"
        elif [ "$DAYS" -lt 30 ]; then
            echo -e "  $CERT: ${YELLOW}[${DAYS}d left]${NC}"
            j_add certificates "${J_CERT[@]}" status=warning message="expires in $DAYS days"
        else
            echo -e "  $CERT: ${GREEN}[${DAYS}d left]${NC}"
            j_add certificates "${J_CERT[@]}" status=ok
        fi
    done
fi

echo ""
echo "Recent AppArmor denials"
echo "==========================================="
DENIALS=$(grep "apparmor=\"DENIED\"" /var/log/syslog 2>/dev/null \
    | grep -v "ubuntu_pro\|who" \
    | tail -20)
if [[ -n "$DENIALS" ]]; then
    # One row per operation, profile and name; "?" when the log entry does not have one (e.g. capable has no name)
    DENIAL_ROWS=$(awk 'function f(k) { return match($0, " " k "=\"[^\"]*\"") ? substr($0, RSTART + length(k) + 3, RLENGTH - length(k) - 4) : "?" }
                       { n[f("operation") "\t" f("profile") "\t" f("name")]++ }
                       END { for (i in n) printf "%7d %s\n", n[i], i }' <<<"$DENIALS" | sort -rn)
    echo "$DENIAL_ROWS"
    while read -r J_CNT J_ROW; do
        IFS=$'\t' read -r J_OP J_PROF J_NAME <<<"$J_ROW"
        j_add apparmor_denials count:="$J_CNT" profile="${J_PROF#\?}" operation="${J_OP#\?}" target="${J_NAME#\?}"
    done <<<"$DENIAL_ROWS"
else
    echo "  None"
fi

echo ""
echo "Port usage"
echo "==========================================="
ufw_status() {   # ufw_status PORT sets UFW_TEXT (coloured) and UFW_STATE (ufw_inactive, allowed, blocked, unknown)
    local port="$1"
    if ufw status | grep -q "^Status: inactive"; then
        UFW_TEXT="${RED}[ALLOWED (UFW inactive)]${NC}"; UFW_STATE=ufw_inactive
    elif ufw status | grep -qE "^${port}(/tcp)?\s+ALLOW"; then
        UFW_TEXT="${RED}[ALLOWED]${NC}"; UFW_STATE=allowed
    else
        UFW_TEXT="${RED}[UNKNOWN - no answer from ufw]${NC}"; UFW_STATE=unknown
        # only a running ufw without a rule for the port means blocked
        ufw status 2>/dev/null | grep -q "^Status: active" && { UFW_TEXT="${GREEN}[BLOCKED]${NC}"; UFW_STATE=blocked; }
    fi
}

check_port() {
    local service="$1"
    local port="$2"
    if systemctl is-active --quiet "$service" 2>/dev/null; then
        ufw_status "$port"
        echo -e "  $service ($port): $UFW_TEXT"
        case "$UFW_STATE:$service:$port" in
            unknown:*)      j_add ports name="$service ($port)" unit="$service" port:="$port" ufw=unknown status=unknown message="could not read the UFW status" ;;
            blocked:*)      j_add ports name="$service ($port)" unit="$service" port:="$port" ufw=blocked status=ok ;;
            ufw_inactive:*) j_add ports name="$service ($port)" unit="$service" port:="$port" ufw=inactive status=critical message="not protected: UFW is not active" ;;
            # meant to be reachable from outside: web server, LiveKit ICE over TCP
            allowed:nginx:80|allowed:nginx:443|allowed:livekit:7881)
                            j_add ports name="$service ($port)" unit="$service" port:="$port" ufw=allowed status=info ;;
            *)              j_add ports name="$service ($port)" unit="$service" port:="$port" ufw=allowed status=critical message="port $port is open in UFW" ;;
        esac
    fi
}

check_port "nginx"          "80"
check_port "nginx"          "443"
check_port "mysql"          "3306"
check_port "mariadb"        "3306"
check_port "postgresql"     "5432"
check_port "valkey-server"  "6379"
check_port "mosquitto"      "1883"
check_port "postfix"        "25"
if [[ -S /run/monit.sock ]]; then
    echo "  monit: /run/monit.sock (no port; root and group sudo only)"
    j_add ports name="monit (socket)" unit=monit socket=/run/monit.sock status=ok
else
    check_port "monit" "2812"
fi
check_port "grafana-server" "3000"
check_port "forgejo"        "$(grep -oP '(?<=HTTP_PORT\s=\s)\d+' /etc/forgejo/app.ini 2>/dev/null || echo 3000)"
check_port "webmin"         "10000"
check_port "livekit"        "7880"
check_port "livekit"        "7881"
check_port "wazuh-indexer"   "9200"
check_port "wazuh-manager"   "55000"
WZ_PORT_DASH=$(sed -n 's/^server\.port:[[:space:]]*\([0-9]\{1,5\}\).*/\1/p' /etc/wazuh-dashboard/opensearch_dashboards.yml 2>/dev/null | head -1)
[[ -n "$WZ_PORT_DASH" ]] && check_port "wazuh-dashboard" "$WZ_PORT_DASH"

echo ""
echo "Smoke Tests"
echo "==========================================="

# Texts are "name: result"
smoke_ok()   { echo -e "  ${GREEN}[V]${NC} $1"; j_add smoke_tests name="${1%%: *}" status=ok message="${1#*: }"; }
smoke_warn() { echo -e "  ${RED}[!]${NC} $1"; j_add smoke_tests name="${1%%: *}" status=critical message="${1#*: }"; }
smoke_skip() { echo "  [-] $1 (not installed)"; j_add smoke_tests name="$1" status=info message="skipped: not installed or not running"; }

smoke_http() {
    local label="$1" url="$2" expected="$3" extra_args="${4:-}"
    local code
    # set -4 to use ipv4, since curl might use ipv6 otherwise which will fail for some services
    local ipv="-4"
    [[ "$extra_args" == *--unix-socket* ]] && ipv=""   # curl cannot combine -4 with a Unix socket
    code=$(curl -s -o /dev/null -w "%{http_code}" $ipv $extra_args --max-time 5 "$url" 2>/dev/null || true)
    if [[ -z "$code" || "$code" == "000" ]]; then
        smoke_warn "$label: could not connect — is the service running?"
    elif [[ "$code" == "$expected" || ( "$code" =~ ^(200|301|302|401|403)$ && "$expected" == "ok" ) ]]; then
        smoke_ok "$label: HTTP $code"
    else
        smoke_warn "$label: unexpected HTTP $code (expected $expected)"
    fi
}

# HTTP checks
# Catch-all default site (return 444 / ssl_reject_handshake): unknown hosts must get a closed connection
smoke_closed() {   # smoke_closed "label" url [curl args]
    local label="$1" url="$2" extra_args="${3:-}" code rc
    code=$(curl -s -o /dev/null -w "%{http_code}" -4 $extra_args --max-time 5 "$url" 2>/dev/null); rc=$?
    case "$rc" in
        52|35) smoke_ok "$label: connection closed for unknown host (catch-all)" ;;   # 52 empty reply, 35 TLS refused
        0)     smoke_warn "$label: catch-all answered HTTP $code instead of closing the connection" ;;
        *)     smoke_warn "$label: could not connect (curl exit $rc) — is nginx listening?" ;;
    esac
}
if systemctl is-active --quiet nginx 2>/dev/null; then
    if grep -qs "return 444" /etc/nginx/sites-enabled/default; then
        smoke_closed "Nginx HTTP"  "http://localhost"
        grep -qs "ssl_reject_handshake on" /etc/nginx/sites-enabled/default && smoke_closed "Nginx HTTPS" "https://localhost" "-k"
    else
        smoke_http "Nginx HTTP"  "http://localhost"  "ok"
    fi
    # Each site with a Let's Encrypt certificate, requested by its own name but sent to this server
    NGX_TLS_SITES=0
    for le_dir in /etc/letsencrypt/live/*/; do
        le_name=$(basename "$le_dir")
        [[ -f "$le_dir/fullchain.pem" ]] || continue
        grep -RqsF "$le_name" /etc/nginx/sites-enabled/ || continue   # -R: sites-enabled holds symlinks
        smoke_http "Nginx HTTPS $le_name" "https://$le_name/" "ok" "-k --noproxy $le_name --resolve $le_name:443:127.0.0.1"
        NGX_TLS_SITES=$((NGX_TLS_SITES + 1))
    done
    (( NGX_TLS_SITES > 0 )) || smoke_skip "Nginx HTTPS site with a Let's Encrypt certificate"
else smoke_skip "Nginx"; fi

if systemctl is-active --quiet grafana-server 2>/dev/null; then
    smoke_http "Grafana" "http://localhost:3000" "ok"
else smoke_skip "Grafana"; fi

if systemctl is-active --quiet forgejo 2>/dev/null; then
    FORGEJO_HC_PORT=$(grep -oP '(?<=HTTP_PORT\s=\s)\d+' /etc/forgejo/app.ini 2>/dev/null || echo 3000)
    smoke_http "Forgejo" "http://localhost:${FORGEJO_HC_PORT}" "ok"
else smoke_skip "Forgejo"; fi

if systemctl is-active --quiet monit 2>/dev/null; then
    if [[ -S /run/monit.sock ]]; then
        smoke_http "Monit" "http://localhost/" "200" "--unix-socket /run/monit.sock"
    else
        smoke_http "Monit" "http://localhost:2812" "401"   # set up before Monit moved to a socket
    fi
else smoke_skip "Monit"; fi

if systemctl is-active --quiet webmin 2>/dev/null; then
    smoke_http "Webmin" "https://localhost:10000" "ok" "-k"
else smoke_skip "Webmin"; fi

# Database checks
if systemctl is-active --quiet mysql 2>/dev/null; then
    if mysql -u healthcheck -e "SELECT 1;" &>/dev/null; then
        smoke_ok "MySQL: connection OK"
    else
        smoke_warn "MySQL: connection failed — check service status"
    fi
else smoke_skip "MySQL"; fi

if systemctl is-active --quiet mariadb 2>/dev/null; then
    if mysql -u healthcheck -e "SELECT 1;" &>/dev/null; then
        smoke_ok "MariaDB: connection OK"
    else
        smoke_warn "MariaDB: connection failed — check service status"
    fi
else smoke_skip "MariaDB"; fi

if systemctl is-active --quiet postgresql 2>/dev/null; then
    if sudo -u postgres psql -c "SELECT 1;" &>/dev/null; then
        smoke_ok "PostgreSQL: connection OK"
    else
        smoke_warn "PostgreSQL: connection failed — check service status"
    fi
else smoke_skip "PostgreSQL"; fi

if systemctl is-active --quiet valkey-server 2>/dev/null; then
    # the password set by ubuntu_provision.sh (file readable by root/valkey only); empty if none is set.
    # valkey-cli reads it from REDISCLI_AUTH / VALKEYCLI_AUTH, so it is not on the command line
    VALKEY_AUTH=$(sed -n 's/^requirepass "\(.*\)"$/\1/p' /etc/valkey/valkey-auth.conf 2>/dev/null)
    if REDISCLI_AUTH="$VALKEY_AUTH" VALKEYCLI_AUTH="$VALKEY_AUTH" valkey-cli ping 2>/dev/null | grep -q "PONG"; then
        smoke_ok "Valkey: PONG received"
    else
        smoke_warn "Valkey: no PONG — check service status"
    fi
else smoke_skip "Valkey"; fi

if systemctl is-active --quiet mosquitto 2>/dev/null; then
    TMPFILE=$(mktemp)
    mosquitto_sub -t "_smoke_test" -C 1 -W 3 > "$TMPFILE" 2>/dev/null &
    MSUB_PID=$!
    sleep 0.3
    mosquitto_pub -t "_smoke_test" -m "ok" -q 0 2>/dev/null || true
    wait $MSUB_PID || true
    MSG=$(cat "$TMPFILE")
    rm -f "$TMPFILE"
    if [[ "$MSG" == "ok" ]]; then
        smoke_ok "Mosquitto: pub/sub OK"
    else
        smoke_warn "Mosquitto: pub/sub failed — check service status"
    fi
else smoke_skip "Mosquitto"; fi

if systemctl is-active --quiet livekit 2>/dev/null; then
    if [[ "$(curl -s --noproxy '*' --max-time 5 http://127.0.0.1:7880/ 2>/dev/null)" == "OK" ]]; then
        smoke_ok "LiveKit: answers on 127.0.0.1:7880"
    else
        smoke_warn "LiveKit: no answer on 127.0.0.1:7880 — check 'journalctl -u livekit'"
    fi
    LK_DOM=$(sed -n 's/^[[:space:]]*server_name[[:space:]]\+\([^ ;]*\).*/\1/p' /etc/nginx/sites-available/livekit 2>/dev/null | tail -1)
    if [[ -n "$LK_DOM" ]]; then
        LK_CODE=$(curl -sk --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$LK_DOM:443:127.0.0.1" "https://$LK_DOM/" 2>/dev/null || true)
        [[ "$LK_CODE" == "200" ]] && smoke_ok "LiveKit: https://$LK_DOM/ through nginx" || smoke_warn "LiveKit: https://$LK_DOM/ returned '$LK_CODE' (expected 200)"
    fi
    LK_CERT=$(sed -n 's/^[[:space:]]*ssl_certificate[[:space:]]\+\(\/etc\/letsencrypt\/live\/[^ ;]*\/fullchain.pem\).*/\1/p' /etc/nginx/main.d/livekit-stream.conf /etc/nginx/sites-available/livekit 2>/dev/null)
    for LK_C in $LK_CERT; do
        if openssl x509 -checkend 1209600 -noout -in "$LK_C" >/dev/null 2>&1; then
            smoke_ok "LiveKit: certificate $(basename "$(dirname "$LK_C")") valid for 14+ days"
        else
            smoke_warn "LiveKit: certificate $LK_C expires within 14 days or is unreadable — check 'certbot renew --dry-run'"
        fi
    done
else smoke_skip "LiveKit"; fi

# --- Wazuh Server (shown only when a server component is installed) ---
WAZUH_SERVER_PRESENT=n
for wz_unit in wazuh-manager wazuh-indexer wazuh-dashboard; do
    systemctl list-unit-files "${wz_unit}.service" 2>/dev/null | grep -q "${wz_unit}.service" && WAZUH_SERVER_PRESENT=y
done

if [[ "$WAZUH_SERVER_PRESENT" == "y" ]]; then
j_set wazuh installed:=true
echo ""
echo "Wazuh Server"
echo "==========================================="

wz() {   # wz ok|warn|bad "label" "message"
    local c
    case "$1" in ok) c="$GREEN" ;; warn) c="$YELLOW" ;; *) c="$RED" ;; esac
    echo -e "  $2: ${c}$3${NC}"
    local m="${3#\[}" st=critical
    case "$1" in ok) st=ok ;; warn) st=warning ;; esac
    j_add wazuh/checks name="$2" status="$st" message="${m%\]}"
}

# Versions and upgrade protection (an unplanned apt upgrade of one component breaks the others)
WZ_VER=$(/var/ossec/bin/wazuh-control info 2>/dev/null | sed -n 's/^WAZUH_VERSION="v\{0,1\}\(.*\)"$/\1/p' | head -1)
echo "  Version: ${WZ_VER:-unknown}"
j_set wazuh version="$WZ_VER"
WZ_HELD=$(apt-mark showhold 2>/dev/null)
for wz_pkg in wazuh-indexer wazuh-manager filebeat wazuh-dashboard; do
    dpkg -s "$wz_pkg" >/dev/null 2>&1 || continue
    wz_pv=$(dpkg-query -W -f='${Version}' "$wz_pkg" 2>/dev/null)
    if grep -qx "$wz_pkg" <<<"$WZ_HELD"; then
        wz ok "$wz_pkg $wz_pv" "[HELD]"
        continue
    fi
    # Not held. Also safe if no enabled apt source offers the package (Wazuh's recommended
    # "comment out wazuh.list"): then the only entry in apt's version table is the installed copy
    # (/var/lib/dpkg/status). Anything else — another source, or apt-cache output we cannot read — warns.
    wz_policy=$(apt-cache policy "$wz_pkg" 2>/dev/null)
    wz_sources=$(awk '/^ +Version table:/ {t=1; next} t && /^ +[0-9]+ (\/|[a-z]+:)/ {print $2}' <<<"$wz_policy" | sort -u)
    if grep -q '^ *Installed:' <<<"$wz_policy" && [[ "$wz_sources" == "/var/lib/dpkg/status" ]]; then
        wz ok "$wz_pkg $wz_pv" "[NOT HELD, but no enabled apt source offers it — repo disabled]"
    else
        wz warn "$wz_pkg $wz_pv" "[NOT HELD — unattended-upgrades can upgrade it on its own]"
    fi
done

# Memory: heap vs RAM, swap use of the indexer, kernel map count
WZ_RAM_MB=$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)
WZ_XMX=$(sed -n 's/^-Xmx\([0-9]\+[mMgG]\)$/\1/p' /etc/wazuh-indexer/jvm.options 2>/dev/null | head -1)
if [[ -n "$WZ_XMX" ]]; then
    case "${WZ_XMX: -1}" in g|G) WZ_HEAP_MB=$(( ${WZ_XMX%?} * 1024 )) ;; *) WZ_HEAP_MB=${WZ_XMX%?} ;; esac
    WZ_HEAP_PCT=$(( WZ_HEAP_MB * 100 / WZ_RAM_MB ))
    j_set wazuh/metrics indexer_heap_mb:="$WZ_HEAP_MB" indexer_heap_percent_of_ram:="$WZ_HEAP_PCT"
    if (( WZ_HEAP_PCT > 55 )); then
        wz bad  "Indexer heap" "[${WZ_HEAP_MB} MB = ${WZ_HEAP_PCT}% of ${WZ_RAM_MB} MB RAM — above half of RAM]"
    elif (( WZ_HEAP_PCT < 25 )); then
        wz warn "Indexer heap" "[${WZ_HEAP_MB} MB = ${WZ_HEAP_PCT}% of ${WZ_RAM_MB} MB RAM — small; circuit_breaking_exception risk]"
    else
        wz ok   "Indexer heap" "[${WZ_HEAP_MB} MB = ${WZ_HEAP_PCT}% of ${WZ_RAM_MB} MB RAM]"
    fi
else
    wz warn "Indexer heap" "[could not read -Xmx from /etc/wazuh-indexer/jvm.options]"
fi
WZ_PID=$(systemctl show -p MainPID --value wazuh-indexer 2>/dev/null)
if [[ -n "$WZ_PID" && "$WZ_PID" != "0" && -r "/proc/$WZ_PID/status" ]]; then
    WZ_SWAP_KB=$(awk '/^VmSwap:/ {print $2}' "/proc/$WZ_PID/status")
    j_set wazuh/metrics indexer_swap_kb:="$WZ_SWAP_KB"
    if (( ${WZ_SWAP_KB:-0} > 262144 )); then
        wz warn "Indexer swap use" "[$(( WZ_SWAP_KB / 1024 )) MB swapped out — memory pressure]"
    else
        wz ok   "Indexer swap use" "[$(( ${WZ_SWAP_KB:-0} / 1024 )) MB]"
    fi
fi
WZ_MAPS=$(sysctl -n vm.max_map_count 2>/dev/null || echo 0)
j_set wazuh/metrics max_map_count:="$WZ_MAPS"
if (( WZ_MAPS >= 262144 )); then wz ok "vm.max_map_count" "[$WZ_MAPS]"; else wz bad "vm.max_map_count" "[$WZ_MAPS — indexer needs >= 262144]"; fi

# Circuit breaker trips in the last 24 hours (the failure that makes the dashboard say "internal server error")
WZ_CB=$(journalctl -u wazuh-indexer -u wazuh-dashboard --since "24 hours ago" --no-pager -q 2>/dev/null | grep -c 'circuit_breaking_exception')
j_set wazuh/metrics circuit_breaking_exceptions_24h:="$WZ_CB"
if (( ${WZ_CB:-0} > 0 )); then
    wz bad "circuit_breaking_exception, last 24h" "[${WZ_CB} — indexer heap exhausted: raise heap/RAM or reduce shards]"
else
    wz ok  "circuit_breaking_exception, last 24h" "[none]"
fi

# Exposure: the indexer must listen on loopback only
WZ_LISTEN=$(ss -H -ltn 'sport = :9200' 2>/dev/null | awk '{print $4}' | paste -sd' ' -)
if [[ -z "$WZ_LISTEN" ]]; then
    wz bad "Indexer listening (9200)" "[not listening]"
elif grep -qE '(^| )(0\.0\.0\.0|\*|\[::\]):9200' <<<"$WZ_LISTEN"; then
    wz bad "Indexer listening (9200)" "[$WZ_LISTEN — reachable beyond localhost]"
else
    wz ok  "Indexer listening (9200)" "[$WZ_LISTEN]"
fi

# Agent ports in UFW (informational: they are meant to be open for remote agents)
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "^Status: active"; then
    for wz_port in 1514 1515; do
        wz_rule=$(ufw status | grep -E "^${wz_port}(/tcp)?[[:space:]]+ALLOW" | awk '{print $NF}' | paste -sd',' -)
        if [[ -z "$wz_rule" ]]; then
            wz warn "Agent port ${wz_port}/tcp" "[not open in UFW — remote agents cannot connect]"
        elif [[ "$wz_rule" == *Anywhere* ]]; then
            wz warn "Agent port ${wz_port}/tcp" "[open to Anywhere]"
        else
            wz ok   "Agent port ${wz_port}/tcp" "[open to ${wz_rule}]"
        fi
    done
fi

# Manager daemons
if [[ -x /var/ossec/bin/wazuh-control ]]; then
    WZ_STATUS=$(/var/ossec/bin/wazuh-control status 2>/dev/null)
    WZ_DOWN=""
    for wz_d in wazuh-analysisd wazuh-remoted wazuh-db wazuh-modulesd wazuh-monitord wazuh-authd wazuh-apid; do
        grep -q "^${wz_d} is running" <<<"$WZ_STATUS" || WZ_DOWN="$WZ_DOWN $wz_d"
    done
    if [[ -z "$WZ_DOWN" ]]; then wz ok "Manager daemons" "[all core daemons running]"; else wz bad "Manager daemons" "[not running:${WZ_DOWN}]"; fi
fi

# Agents (local query, no API credentials needed)
if [[ -x /var/ossec/bin/agent_control ]]; then
    WZ_AGENTS=$(/var/ossec/bin/agent_control -l 2>/dev/null | grep -E '^[[:space:]]*ID:' | grep -vE '^[[:space:]]*ID: 000,')
    WZ_A_TOTAL=$(grep -c . <<<"$WZ_AGENTS"); [[ -z "$WZ_AGENTS" ]] && WZ_A_TOTAL=0
    WZ_A_ACTIVE=$(grep -c ', Active$' <<<"$WZ_AGENTS")
    WZ_A_DISC=$(grep -c ', Disconnected$' <<<"$WZ_AGENTS")
    WZ_A_NEVER=$(grep -c ', Never connected$' <<<"$WZ_AGENTS")
    j_set wazuh/agents total:="$WZ_A_TOTAL" active:="$WZ_A_ACTIVE" disconnected:="$WZ_A_DISC" never_connected:="$WZ_A_NEVER"
    if [[ "$JSON" == "y" ]]; then
        mapfile -t J_LINES < <(grep -E ', (Disconnected|Never connected)$' <<<"$WZ_AGENTS" | sed 's/^[[:space:]]*//')
        j_list wazuh/agents/not_connected "${J_LINES[@]}"
    fi
    if (( WZ_A_TOTAL == 0 )); then
        wz warn "Agents" "[none enrolled]"
    elif (( WZ_A_DISC + WZ_A_NEVER > 0 )); then
        wz warn "Agents" "[${WZ_A_TOTAL} enrolled: ${WZ_A_ACTIVE} active, ${WZ_A_DISC} disconnected, ${WZ_A_NEVER} never connected]"
        grep -E ', (Disconnected|Never connected)$' <<<"$WZ_AGENTS" | sed 's/^[[:space:]]*/      /'
    else
        wz ok "Agents" "[${WZ_A_TOTAL} enrolled, all active]"
    fi
fi

# Alert pipeline: alerts written by the manager, shipped by filebeat
WZ_ALERTS=/var/ossec/logs/alerts/alerts.json
if [[ -f "$WZ_ALERTS" ]]; then
    WZ_AGE_MIN=$(( ( $(date +%s) - $(stat -c %Y "$WZ_ALERTS") ) / 60 ))
    j_set wazuh/metrics last_alert_age_minutes:="$WZ_AGE_MIN"
    if (( WZ_AGE_MIN > 120 )); then wz warn "Last alert written" "[${WZ_AGE_MIN} min ago]"; else wz ok "Last alert written" "[${WZ_AGE_MIN} min ago]"; fi
fi
if command -v filebeat >/dev/null 2>&1 && systemctl is-active --quiet filebeat 2>/dev/null; then
    if timeout 30 filebeat test output 2>&1 | grep -q 'talk to server... OK'; then
        wz ok  "Filebeat -> indexer" "[connection and login OK]"
    else
        wz bad "Filebeat -> indexer" "[cannot talk to the indexer — keystore password or indexer down; alerts are not being indexed]"
    fi
fi

# Endpoints
WZ_DASH_PORT=$(sed -n 's/^server\.port:[[:space:]]*\([0-9]\{1,5\}\).*/\1/p' /etc/wazuh-dashboard/opensearch_dashboards.yml 2>/dev/null | head -1)
if systemctl is-active --quiet wazuh-dashboard 2>/dev/null; then
    if [[ -n "$WZ_DASH_PORT" ]]; then
        smoke_http "Wazuh Dashboard (port $WZ_DASH_PORT)" "https://127.0.0.1:${WZ_DASH_PORT}" "ok" "-k"
    else
        smoke_warn "Wazuh Dashboard: server.port not found in /etc/wazuh-dashboard/opensearch_dashboards.yml"
    fi
fi
systemctl is-active --quiet wazuh-indexer 2>/dev/null && smoke_http "Wazuh Indexer API" "https://127.0.0.1:9200" "401" "-k"
systemctl is-active --quiet wazuh-manager 2>/dev/null && smoke_http "Wazuh Manager API" "https://127.0.0.1:55000" "401" "-k"

# Cluster, shards, disk: need the read-only health user from utils/wazuh_server_tune.sh
WZ_CRED=/etc/wazuh-health.conf
WZ_USER=""; WZ_PASS=""; WZ_RET=""
if [[ -e "$WZ_CRED" ]]; then
    if [[ "$(stat -c '%U:%G %a' "$WZ_CRED")" == "root:root 600" ]]; then
        WZ_USER=$(sed -n 's/^WAZUH_HEALTH_USER=//p' "$WZ_CRED" | head -1)
        WZ_PASS=$(sed -n 's/^WAZUH_HEALTH_PASSWORD=//p' "$WZ_CRED" | head -1)
        WZ_RET=$(sed -n 's/^WAZUH_ALERTS_RETENTION_DAYS=//p' "$WZ_CRED" | head -1)
        [[ "$WZ_USER" =~ ^[A-Za-z0-9_.-]+$ && "$WZ_PASS" =~ ^[A-Za-z0-9]+$ ]] || { WZ_USER=""; WZ_PASS=""; wz bad "Health credentials" "[$WZ_CRED has an unusable user/password — ignored]"; }
        [[ "$WZ_RET" =~ ^[0-9]+$ ]] || WZ_RET=""
    else
        wz bad "Health credentials" "[$WZ_CRED must be owned by root with mode 600 — ignored]"
    fi
else
    wz warn "Cluster checks" "[skipped — no $WZ_CRED; create it: sudo WAZUH_CREATE_HEALTH_USER=y utils/wazuh_server_tune.sh]"
fi

if [[ -n "$WZ_USER" && -n "$WZ_PASS" ]]; then
    if ! command -v jq >/dev/null 2>&1; then
        wz warn "Cluster checks" "[skipped — jq is not installed]"
    else
        WZ_CFG=$(mktemp); chmod 600 "$WZ_CFG"
        printf 'user = "%s:%s"\n' "$WZ_USER" "$WZ_PASS" > "$WZ_CFG"
        wz_api() { curl -sk --max-time 30 -K "$WZ_CFG" "https://127.0.0.1:9200$1" 2>/dev/null; }

        WZ_H=$(wz_api "/_cluster/health")
        if ! jq -e '.status' >/dev/null 2>&1 <<<"$WZ_H"; then
            wz bad "Cluster health" "[indexer unreachable or login rejected for $WZ_USER]"
        else
            WZ_ST=$(jq -r '.status' <<<"$WZ_H"); WZ_ACT=$(jq -r '.active_shards' <<<"$WZ_H")
            WZ_UNA=$(jq -r '.unassigned_shards' <<<"$WZ_H"); WZ_DN=$(jq -r '.number_of_data_nodes' <<<"$WZ_H")
            j_set wazuh/cluster state="$WZ_ST" active_shards:="$WZ_ACT" unassigned_shards:="$WZ_UNA" data_nodes:="$WZ_DN"
            case "$WZ_ST" in
                green)  wz ok   "Cluster health" "[green — ${WZ_ACT} active shards]" ;;
                yellow) wz warn "Cluster health" "[yellow — ${WZ_UNA} unassigned shards (replicas on a single node are normal)]" ;;
                *)      wz bad  "Cluster health" "[${WZ_ST} — ${WZ_UNA} unassigned shards, some data is unavailable]" ;;
            esac

            # Shards against the per-node limit (new daily indices cannot be created once it is reached)
            WZ_LIMIT=$(wz_api "/_cluster/settings?include_defaults=true&flat_settings=true" \
                | jq -r '[.transient, .persistent, .defaults] | map(select(. != null) | ."cluster.max_shards_per_node") | map(select(. != null)) | .[0] // empty' 2>/dev/null)
            if [[ "$WZ_LIMIT" =~ ^[0-9]+$ && "$WZ_DN" =~ ^[0-9]+$ && "$WZ_DN" -gt 0 ]]; then
                WZ_MAX=$(( WZ_LIMIT * WZ_DN )); WZ_SH_PCT=$(( WZ_ACT * 100 / WZ_MAX ))
                j_set wazuh/cluster shard_limit:="$WZ_MAX" shard_limit_used_percent:="$WZ_SH_PCT"
                if   (( WZ_SH_PCT >= 90 )); then wz bad  "Shards vs limit" "[${WZ_ACT} of ${WZ_MAX} (${WZ_SH_PCT}%) — new indices will fail soon]"
                elif (( WZ_SH_PCT >= 70 )); then wz warn "Shards vs limit" "[${WZ_ACT} of ${WZ_MAX} (${WZ_SH_PCT}%)]"
                else                             wz ok   "Shards vs limit" "[${WZ_ACT} of ${WZ_MAX} (${WZ_SH_PCT}%)]"; fi
            else
                wz warn "Shards vs limit" "[limit not readable — ${WZ_ACT} active shards]"
            fi

            # JVM heap and parent circuit breaker
            WZ_N=$(wz_api "/_nodes/stats/jvm,breaker?filter_path=nodes.*.jvm.mem.heap_used_percent,nodes.*.breakers.parent")
            WZ_HEAP_USED=$(jq -r '[.nodes[].jvm.mem.heap_used_percent] | max // empty' <<<"$WZ_N" 2>/dev/null)
            j_set wazuh/cluster jvm_heap_used_percent:="$WZ_HEAP_USED"
            if [[ "$WZ_HEAP_USED" =~ ^[0-9]+$ ]]; then
                if   (( WZ_HEAP_USED >= 85 )); then wz bad  "JVM heap in use" "[${WZ_HEAP_USED}%]"
                elif (( WZ_HEAP_USED >= 75 )); then wz warn "JVM heap in use" "[${WZ_HEAP_USED}%]"
                else                                wz ok   "JVM heap in use" "[${WZ_HEAP_USED}%]"; fi
            fi
            WZ_TRIPPED=$(jq -r '[.nodes[].breakers.parent.tripped] | add // empty' <<<"$WZ_N" 2>/dev/null)
            j_set wazuh/cluster parent_breaker_trips:="$WZ_TRIPPED"
            if [[ "$WZ_TRIPPED" =~ ^[0-9]+$ ]]; then
                if (( WZ_TRIPPED > 0 )); then wz warn "Parent breaker trips since start" "[${WZ_TRIPPED}]"; else wz ok "Parent breaker trips since start" "[0]"; fi
            fi

            # Alert indices: size, shard sizing, age against retention
            WZ_I=$(wz_api "/_cat/indices/wazuh-alerts-*?h=index,pri,store.size,creation.date&bytes=b&format=json")
            if jq -e 'length > 0' >/dev/null 2>&1 <<<"$WZ_I"; then
                WZ_IDX_N=$(jq 'length' <<<"$WZ_I")
                WZ_IDX_PRI=$(jq '[.[] | .pri | tonumber] | add' <<<"$WZ_I")
                WZ_IDX_BYTES=$(jq '[.[] | ."store.size" | tonumber] | add' <<<"$WZ_I")
                WZ_OLDEST_MS=$(jq '[.[] | ."creation.date" | tonumber] | min' <<<"$WZ_I")
                WZ_OLDEST_DAYS=$(( ( $(date +%s) - WZ_OLDEST_MS / 1000 ) / 86400 ))
                WZ_AVG_SHARD_MB=$(( WZ_IDX_BYTES / WZ_IDX_PRI / 1048576 ))
                echo "  Alert indices: ${WZ_IDX_N} (${WZ_IDX_PRI} primary shards, $(( WZ_IDX_BYTES / 1073741824 )) GB), oldest ${WZ_OLDEST_DAYS} days"
                j_set wazuh/alert_indices count:="$WZ_IDX_N" primary_shards:="$WZ_IDX_PRI" size_bytes:="$WZ_IDX_BYTES" \
                      oldest_days:="$WZ_OLDEST_DAYS" average_shard_mb:="$WZ_AVG_SHARD_MB" retention_days:="$WZ_RET"
                if (( WZ_IDX_PRI > 300 && WZ_AVG_SHARD_MB < 1024 )); then
                    wz warn "Shard sizing" "[average shard ${WZ_AVG_SHARD_MB} MB — many tiny shards cost heap; use fewer shards per index]"
                else
                    wz ok   "Shard sizing" "[average shard ${WZ_AVG_SHARD_MB} MB]"
                fi
                if [[ -n "$WZ_RET" && "$WZ_RET" != "0" ]]; then
                    if (( WZ_OLDEST_DAYS > WZ_RET + 2 )); then
                        wz warn "Alert retention ${WZ_RET} days" "[oldest index is ${WZ_OLDEST_DAYS} days — policy not attached to older indices]"
                    else
                        wz ok   "Alert retention ${WZ_RET} days" "[oldest index ${WZ_OLDEST_DAYS} days]"
                    fi
                else
                    wz warn "Alert retention" "[none configured — indices grow until the disk is full]"
                fi
            fi
            WZ_TPL=$(wz_api "/_template/wazuh?filter_path=wazuh.settings.index.number_of_shards" | jq -r '.wazuh.settings.index.number_of_shards // empty' 2>/dev/null)
            [[ -n "$WZ_TPL" ]] && echo "  New alert indices get ${WZ_TPL} primary shard(s)"
            j_set wazuh/cluster new_index_primary_shards:="$WZ_TPL"
        fi
        rm -f "$WZ_CFG"
    fi
fi

# Indexer data disk (no credentials needed). OpenSearch stops allocating at 85%, goes read-only at 95%.
WZ_DISK_PCT=$(df --output=pcent /var/lib/wazuh-indexer 2>/dev/null | tail -n1 | tr -dc '0-9')
j_set wazuh/metrics indexer_disk_used_percent:="$WZ_DISK_PCT"
if [[ -n "$WZ_DISK_PCT" ]]; then
    if   (( WZ_DISK_PCT >= 90 )); then wz bad  "Indexer data disk" "[${WZ_DISK_PCT}% full — allocation watermarks reached]"
    elif (( WZ_DISK_PCT >= 80 )); then wz warn "Indexer data disk" "[${WZ_DISK_PCT}% full]"
    else                               wz ok   "Indexer data disk" "[${WZ_DISK_PCT}% full]"; fi
fi
else
j_set wazuh installed:=false
fi

echo ""

if [[ "$JSON" == "y" ]]; then
    j_print || exit 1
fi
exit 0
EOF
    echo "  Script $HEALTH_CHECK_SCRIPT created"

    chown root:root "$HEALTH_CHECK_SCRIPT"
    chmod 755 "$HEALTH_CHECK_SCRIPT"
    # Earlier versions wrote it to the admin's home, editable by the admin (and allowed without a password)
    OLD_HEALTH_CHECK="/home/$USER_SUDO_USER_USERNAME/ubuntu_health_check.sh"
    if [[ -f "$OLD_HEALTH_CHECK" && ! -L "$OLD_HEALTH_CHECK" ]]; then
        rm -f -- "$OLD_HEALTH_CHECK"
        echo "  Removed the old copy $OLD_HEALTH_CHECK (now: sudo ubuntu_health_check.sh)"
    fi

    echo "  Running $HEALTH_CHECK_SCRIPT ..."
    echo ""
    # Run health check
    $HEALTH_CHECK_SCRIPT
else
    echo "  Skipping Health Check script"
fi


echo ""
echo "--- 51. Postfix Test ---"

# HTTP, database, Valkey and Mosquitto tests are in the health check script.
# Only the Postfix test email runs here since we don't want it firing on every health check.
if [[ "$INSTALL_POSTFIX" =~ ^[Yy]$ && "$ISINSTALLED_POSTFIX" == "y" ]]; then
    echo ""
    echo "  Sending Postfix test mail to $POSTFIX_ROOT_ALIAS..."
    echo "Postfix test mail from $(hostname) after provisioning." \
        | mail -s "Postfix Test - $(hostname)" "$POSTFIX_ROOT_ALIAS" \
        && echo "  [V] Test mail sent to $POSTFIX_ROOT_ALIAS." \
        || echo "  [!] Test mail failed — check: sudo tail -n 20 /var/log/mail.log"
else
    echo "  Skipping Postfix test email."
fi


# Clear password variables
unset VALKEY_PASSWORD
unset MYSQL_PASSWORD
unset MYSQL_PASSWORD_ESCAPED
unset PG_PASSWORD
unset PG_PASSWORD_ESCAPED
unset MONIT_MAILSERVER_PASSWORD
unset POSTFIX_RELAY_PASSWORD
unset GRAFANA_SMTP_PASSWORD
unset FORGEJO_SMTP_PASSWORD


echo ""
echo "--- 52. Setup Complete ---"

if [ ${#APT_PACKAGES_NOT_INSTALLED[@]} -ne 0 ]; then
    echo "Failed packages"
    echo "==========================================="
    echo "The following packages could NOT be installed"
    for PKG in "${APT_PACKAGES_NOT_INSTALLED[@]}"; do
        echo -e "  ${RED}[!]${NC} $PKG"
    done
    echo ""
fi


echo "  Logfile written to: $LOG_FILE"
echo "  Config backup written to current directory by ubuntu_backup_config.sh"

echo ""
echo "  SSH connect command with port forwards (localport:hostname:hostport):"
SSH_CMD="  ssh"
[[ "$ISINSTALLED_MOSQUITTO" =~ ^[Yy]$ ]]  && SSH_CMD="$SSH_CMD -L 11883:localhost:1883"
[[ "$ISINSTALLED_MONIT" =~ ^[Yy]$ ]]      && SSH_CMD="$SSH_CMD -L 12812:/run/monit.sock"
[[ "$ISINSTALLED_GRAFANA" =~ ^[Yy]$ ]]    && SSH_CMD="$SSH_CMD -L 13000:localhost:3000"
[[ "$ISINSTALLED_FORGEJO" =~ ^[Yy]$ ]]    && SSH_CMD="$SSH_CMD -L 1${FORGEJO_PORT}:localhost:${FORGEJO_PORT}"
[[ "$ISINSTALLED_MYSQL" =~ ^[Yy]$ ]]      && SSH_CMD="$SSH_CMD -L 13306:localhost:3306"
[[ "$ISINSTALLED_MARIADB" =~ ^[Yy]$ ]]    && SSH_CMD="$SSH_CMD -L 13306:localhost:3306"
[[ "$ISINSTALLED_POSTGRESQL" =~ ^[Yy]$ ]] && SSH_CMD="$SSH_CMD -L 15432:localhost:5432"
[[ "$ISINSTALLED_VALKEY" =~ ^[Yy]$ ]]     && SSH_CMD="$SSH_CMD -L 16379:localhost:6379"
[[ "$ISINSTALLED_WEBMIN" =~ ^[Yy]$ ]]     && SSH_CMD="$SSH_CMD -L 20000:localhost:10000"
if [[ "$ISINSTALLED_WAZUHMANAGER" =~ ^[Yy]$ ]]; then
    WZ_DASH_PORT_NOW=$(sed -n 's/^server\.port:[[:space:]]*\([0-9]\{1,5\}\).*/\1/p' /etc/wazuh-dashboard/opensearch_dashboards.yml 2>/dev/null | head -1) || true
    [[ -n "$WZ_DASH_PORT_NOW" ]] && SSH_CMD="$SSH_CMD -L 1${WZ_DASH_PORT_NOW}:localhost:${WZ_DASH_PORT_NOW}"
fi
SSH_CMD="$SSH_CMD $USER_SUDO_USER_USERNAME@$LOCAL_IP"
echo "$SSH_CMD"

if [[ "$CONFIGURE_APPARMOR" =~ ^[Yy]$ ]]; then
    echo ""
    echo "  AppArmor: nginx, postgresql, postfix, grafana set to complain mode."
    echo "  After normal use, run: sudo aa-logprof"
    echo "  Then to enforce: sudo aa-enforce /etc/apparmor.d/<profile>"
fi

echo ""
if [[ "$INSTALL_SSH" =~ ^[Yy]$ ]]; then
    echo "ACTION REQUIRED: Test SSH login in a NEW window before closing this one or you may be locked out."
fi
if [[ "$APP_USER_TRANSITION" == "y" ]]; then
    echo "ACTION REQUIRED: '$USER_APP_USERNAME' still has sudo and SSH. Log in as '$USER_SUDO_USER_USERNAME' in a NEW window,"
    echo "                 test 'sudo -v', then run this script again as '$USER_SUDO_USER_USERNAME' to remove them."
fi
if [[ -n "$USER_EMERGENCY_USERNAME" ]]; then
    echo "Emergency admin '$USER_EMERGENCY_USERNAME': give them its password through a secure channel, put their SSH key in"
    echo "  /home/$USER_EMERGENCY_USERNAME/.ssh/authorized_keys, and ask them to test a login. Each login emails root."
fi
if [[ -n "$USER_BACKUP_USERNAME" ]]; then
    echo "Backup machines: add each one's public key to /home/$USER_BACKUP_USERNAME/.ssh/authorized_keys, e.g."
    echo "    from=\"<backup machine IP>\",restrict ssh-ed25519 AAAA... <machine name>"
    echo "  sshd only allows read-only rsync for '$USER_BACKUP_USERNAME' (${SSH_BACKUP_CONF:-not set up: rrsync missing or SSH not installed})."
    if [[ -n "$USER_APP_USERNAME" ]]; then
        echo "  Give it read access to each web app folder:  sudo grant-backup-read /home/$USER_APP_USERNAME/<app folder>"
    fi
fi

if [[ "$TUNE_SYSTEM" =~ ^[Yy]$ ]]; then
    echo "ACTION REQUIRED: Reboot the system to apply all changes."
fi