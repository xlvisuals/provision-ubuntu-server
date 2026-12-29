#!/bin/bash
# migrate_users.sh — move an existing server from one shared sudo account to three accounts:
#   admin (sudo)        setup and maintenance                                         e.g. example-root
#   web app user        owns the web app folders, runs the apps and daemons; no sudo  e.g. example
#   backup user         makes the backups; backup machines log in as it, and sshd
#                       allows it read-only rsync only; no sudo                       e.g. example-backup
# The same as ubuntu_provision.sh does for new servers (README, "Users"); nothing else is installed or changed.
#
# Usage: sudo ./utils/migrate_users.sh [--admin NAME] [--app NAME] [--backup NAME|none] [--app-ssh]
#                                      [--emergency NAME] [--yes]
#   --admin NAME    admin user (created when missing)           default: <you>-root, or you when your name ends in -root
#   --app NAME      web app user (normally the old shared account) default: you, or <you> without -root
#   --backup NAME   backup user, or 'none'                       default: <web app user>-backup
#   --app-ssh       keep SSH login for the web app user (default: no; the admin uses the alias 'app')
#   --emergency NAME  an emergency admin for someone else (e.g. a client's fallback if you are unavailable):
#                   kept in sudo and AllowUsers, never locked by password ageing, root gets an email at each login
#   --yes           do not ask for confirmation (passwords and a missing SSH key are still asked)
#
# Two runs, so you cannot lock yourself out:
#   1. Run as the old shared account (e.g. example). Creates the admin (asks for its password; copies the old
#      account's SSH keys or asks for one) and the backup user, and updates sshd. The old account keeps its sudo
#      rights and SSH login for now.
#   2. Log in as the admin in a NEW window and run 'sudo -v'.
#   3. Run again as the admin. The web app user loses sudo, the adm group, its password and (without --app-ssh)
#      its SSH login; the sudoers files written for it when it was the admin are removed, other sudo rules it still
#      has are listed. This step only happens when the admin has a password, an SSH key sshd accepts, and sudo.
# Run as root without sudo (console), both steps happen in one run when the admin is already ready.
#
# The web app user's login shell is not changed: the command to remove it is shown at the end of the last run.
#
# Also: the alias 'app' for the admin (a shell as the web app user), sudoers for the admin (password-free only 'apt-get update'), the health check moves
# to /usr/local/sbin (root-owned), AllowUsers gets Forgejo's git account when Forgejo is installed, www-data joins
# the web app user's group, cron.allow/at.allow, Postfix generic map, the Monit password-expiry check, and
# grant-backup-read (+ hourly timer) so the backup user can read the web app folders.
#
# Every file changed is backed up to /root/config-backup/migrate_users_<time>/. sshd is tested with 'sshd -t'
# and reloaded only when the test passes (existing sessions are never closed by a reload).
# Keep in sync with ubuntu_provision.sh (users, step 11 and 14).
set -uo pipefail

SSHD_DIR=/etc/ssh/sshd_config.d
SSHD_MAIN=/etc/ssh/sshd_config
TS=$(date +%F_%H%M%S)
BACKUP_DIR="/root/config-backup/migrate_users_$TS"
REPO_DIR=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
RUNNER=${SUDO_USER:-root}
ADMIN="" APP="" BACKUP="" APP_SSH=n YES=n EMERGENCY=""

usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit "${1:-0}"; }
fail() { echo "  [!] $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --admin)   shift; ADMIN="${1:-}" ;;
        --app)     shift; APP="${1:-}" ;;
        --backup)  shift; BACKUP="${1:-}" ;;
        --app-ssh) APP_SSH=y ;;
        --emergency) shift; EMERGENCY="${1:-}" ;;
        --yes)     YES=y ;;
        -h|--help) usage 0 ;;
        *) echo "Unknown argument: $1" >&2; usage 2 ;;
    esac
    shift
done

[[ $EUID -eq 0 ]] || { echo "[!] Run as root (sudo)." >&2; exit 1; }
# shellcheck disable=SC1091
source /etc/os-release
[[ "$ID" == "ubuntu" && ( "$VERSION_ID" == "24.04" || "$VERSION_ID" == "26.04" ) ]] \
    || { echo "[!] This script is for Ubuntu 24.04 and 26.04." >&2; exit 1; }
SSHD=$(command -v sshd || echo /usr/sbin/sshd)
[[ -x "$SSHD" ]] || fail "sshd not found"
exec 9>/run/lock/migrate_users.lock
flock -n 9 || fail "Another migrate_users.sh is running."

ask() {   # ask VAR "prompt" default
    local __v="$1" __p="$2" __d="${3:-}" __a=""
    read -rp "  $__p [${__d}]: " __a || { echo; fail "no input"; }
    printf -v "$__v" '%s' "${__a:-$__d}"
}
ask_yn() {   # ask_yn VAR "prompt" default(y/n) — anything but y/Y/yes is n
    local __v="$1" __yn=""
    ask __yn "$2 (y/n)" "$3"
    [[ "$__yn" =~ ^([Yy]|[Yy][Ee][Ss])$ ]] && printf -v "$__v" y || printf -v "$__v" n
}
valid_name() { [[ "$1" =~ ^[a-z_][a-z0-9_-]{3,31}$ && "$1" != "root" ]]; }
in_group() { id -nG "$1" 2>/dev/null | tr ' ' '\n' | grep -qx "$2"; }
backup_file() {   # copies files/folders (with their path) into BACKUP_DIR before they are changed
    local f
    for f in "$@"; do
        [[ -e "$f" || -L "$f" ]] || continue
        mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR"
        cp -a --parents -- "$f" "$BACKUP_DIR/" || fail "cannot back up $f"
    done
}

# --- the same helpers as ubuntu_provision.sh / update_server_config.sh -----------------------------------

# Forgejo's SSH account (RUN_USER, normally 'git'), or nothing when Forgejo is not installed
forgejo_ssh_user() {
    local u
    [[ -x /usr/local/bin/forgejo ]] || return 0
    u=$(sed -n 's/^[[:space:]]*RUN_USER[[:space:]]*=[[:space:]]*\([a-z_][a-z0-9_-]*\)[[:space:]]*$/\1/p' \
          /etc/forgejo/app.ini 2>/dev/null | head -n 1)
    u=${u:-git}
    id "$u" >/dev/null 2>&1 && echo "$u"
}

# rrsync path, installing it from the rsync docs when only those have it; nothing when not available
find_rrsync() {
    local f
    if command -v rrsync >/dev/null 2>&1; then command -v rrsync; return 0; fi
    for f in /usr/share/doc/rsync/scripts/rrsync /usr/share/doc/rsync/scripts/rrsync.gz; do
        [[ -f "$f" ]] || continue
        if [[ "$f" == *.gz ]]; then gzip -dc -- "$f" > /usr/local/bin/rrsync; else cp -- "$f" /usr/local/bin/rrsync; fi
        chown root:root /usr/local/bin/rrsync && chmod 755 /usr/local/bin/rrsync
        echo /usr/local/bin/rrsync
        return 0
    done
}

# Number of public keys sshd would accept for USER (honours AuthorizedKeysFile and StrictModes), or 0
ssh_usable_keys() {
    local user="$1" home akf f path count=0 n
    home=$(getent passwd "$user" | cut -d: -f6)
    [[ -n "$home" && -d "$home" ]] || { echo 0; return; }
    akf=$("$SSHD" -T -C "user=$user,host=localhost,addr=127.0.0.1" 2>/dev/null | awk '$1 == "authorizedkeysfile" { $1 = ""; print }')
    [[ -n "$akf" ]] || akf=".ssh/authorized_keys .ssh/authorized_keys2"
    for f in $akf; do
        path="${f//%h/$home}"; path="${path//%u/$user}"; path="${path//%%/%}"
        [[ "$path" == /* ]] || path="$home/$path"
        [[ -f "$path" && -s "$path" ]] || continue
        ssh_path_ok "$user" "$path" || continue
        n=$(ssh-keygen -l -f "$path" 2>/dev/null | grep -c .) || n=0
        count=$((count + n))
    done
    echo "$count"
}
ssh_path_ok() {   # the file and every folder above it: owned by root or the user, not group/other-writable
    local user="$1" p="$2" uid owner mode
    uid=$(id -u "$user")
    while [[ -n "$p" && "$p" != "/" ]]; do
        owner=$(stat -c %u "$p" 2>/dev/null) || return 1
        mode=$(stat -c %a "$p" 2>/dev/null) || return 1
        [[ "$owner" == "0" || "$owner" == "$uid" ]] || return 1
        (( (8#$mode & 8#022) == 0 )) || return 1
        p=$(dirname "$p")
    done
}

# A user without sudo: no password ('*', so SSH key logins still pass PAM where sshd allows them), not in
# sudo/admin/adm, the sudoers files written when it was the admin removed, no password ageing.
nosudo_user() {   # nosudo_user NAME HOME_MODE
    local u="$1" mode="$2" g f rules
    if ! id "$u" >/dev/null 2>&1; then
        adduser --gecos "" --disabled-password "$u" >/dev/null || fail "cannot create $u"
        echo "  Created user $u"
    fi
    for g in sudo admin adm; do
        if in_group "$u" "$g"; then gpasswd -d "$u" "$g" >/dev/null && echo "  Removed $u from group $g"; fi
    done
    for f in "/etc/sudoers.d/$u-timeout" "/etc/sudoers.d/$u-commands"; do
        if [[ -e "$f" ]]; then backup_file "$f"; rm -f -- "$f"; echo "  Removed $f"; fi
    done
    usermod -p '*' "$u"
    chage --mindays 0 --maxdays -1 --inactive -1 --expiredate -1 "$u"
    chmod "$mode" "/home/$u"
    rules=$( { sudo -l -U "$u" 2>/dev/null || true; } | sed -n '/may run the following/,$p' | tail -n +2)
    if [[ -n "$rules" ]]; then
        echo "  [!] $u still has sudo rules this script did not write - check that they are intended:"
        echo "$rules" | sed 's/^/      /'
    fi
}

# Alias 'app' for the admin: a shell as the web app user, also when that user has no login shell ('sudo -i' needs one).
# An 'app' alias that is already there is left alone. Keep in sync with ubuntu_provision.sh.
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

# ---- users -------------------------------------------------------------------------------------------

if [[ "$RUNNER" != "root" ]]; then
    if [[ "$RUNNER" == *-root ]]; then ADMIN_D="$RUNNER"; APP_D="${RUNNER%-root}"; else APP_D="$RUNNER"; ADMIN_D="$RUNNER-root"; fi
else
    ADMIN_D=""; APP_D=""
fi
echo ""
echo "Users (Enter keeps the suggestion):"
[[ -n "$ADMIN" ]] || { [[ "$YES" == y && -n "$ADMIN_D" ]] && ADMIN="$ADMIN_D" || ask ADMIN "Admin user (sudo)" "$ADMIN_D"; }
[[ -n "$APP" ]]   || { [[ "$YES" == y && -n "$APP_D" ]] && APP="$APP_D" || ask APP "Web app user (no sudo)" "$APP_D"; }
[[ -n "$BACKUP" ]] || { [[ "$YES" == y ]] && BACKUP="$APP-backup" || ask BACKUP "Backup user (no sudo), or none" "$APP-backup"; }
[[ "$BACKUP" == "none" ]] && BACKUP=""

valid_name "$ADMIN" || fail "admin user '$ADMIN': 4-32 characters a-z 0-9 _ -"
valid_name "$APP"   || fail "web app user '$APP': 4-32 characters a-z 0-9 _ -"
[[ -z "$BACKUP" ]] || valid_name "$BACKUP" || fail "backup user '$BACKUP': 4-32 characters a-z 0-9 _ -"
[[ "$ADMIN" != "$APP" && "$BACKUP" != "$ADMIN" && "$BACKUP" != "$APP" ]] || fail "the three user names must differ"
if [[ -n "$EMERGENCY" ]]; then
    valid_name "$EMERGENCY" || fail "emergency admin '$EMERGENCY': 4-32 characters a-z 0-9 _ -"
    [[ "$EMERGENCY" != "$ADMIN" && "$EMERGENCY" != "$APP" && "$EMERGENCY" != "$BACKUP" ]] \
        || fail "the emergency admin must differ from the other users"
fi
[[ -z "$BACKUP" || "$RUNNER" != "$BACKUP" ]] || fail "run this as the admin or the web app user, not as the backup user"
id "$APP" >/dev/null 2>&1 || fail "web app user '$APP' does not exist (this script migrates an existing account)"

# Step 3 (take sudo and SSH from the web app user) only when it cannot lock anyone out
admin_ready() {
    id "$ADMIN" >/dev/null 2>&1 && in_group "$ADMIN" sudo \
        && [[ "$(passwd -S "$ADMIN" 2>/dev/null | awk '{print $2}')" == "P" ]] \
        && [[ "$(ssh_usable_keys "$ADMIN")" -ge 1 ]]
}
FINAL=n
if [[ "$RUNNER" != "$APP" ]] && admin_ready; then FINAL=y; fi

echo ""
echo "Plan:"
echo "  Admin (sudo)     : $ADMIN $(id "$ADMIN" >/dev/null 2>&1 && echo "(exists)" || echo "(new: asks for its password and SSH key)")"
echo "  Web app user     : $APP  $([[ "$FINAL" == y ]] && echo "-> loses sudo, adm, its password$([[ "$APP_SSH" == y ]] || echo ", SSH login")" || echo "-> keeps sudo and SSH in this run")"
echo "  Backup user      : ${BACKUP:-none} $([[ -n "$BACKUP" ]] && echo "(no sudo; SSH: read-only rsync only)")"
echo "  Emergency admin  : ${EMERGENCY:-none}$([[ -n "$EMERGENCY" ]] && echo " (sudo, never locked by password ageing, login alert)")"
echo "  Running as       : $RUNNER"
if [[ "$FINAL" == n && "$RUNNER" != "$APP" ]]; then
    echo "  [!] '$ADMIN' is not ready yet (needs sudo, a password and an SSH key sshd accepts):"
    echo "      '$APP' keeps sudo and SSH in this run."
fi
echo "  Backups of changed files: $BACKUP_DIR"
if [[ "$YES" != y ]]; then
    ask_yn go "Go ahead?" n
    [[ "$go" == y ]] || { echo "  Nothing changed."; exit 0; }
fi

echo ""
echo "--- Admin user: $ADMIN"
if ! id "$ADMIN" >/dev/null 2>&1; then
    adduser --gecos "" --disabled-password "$ADMIN" >/dev/null || fail "cannot create $ADMIN"
    echo "  Created $ADMIN. Set its password (needed for sudo):"
    tries=0
    until passwd "$ADMIN"; do
        tries=$((tries + 1)); [[ $tries -lt 3 ]] || fail "no password set for $ADMIN - run this script again"
    done
fi
for g in sudo adm; do in_group "$ADMIN" "$g" || { usermod -aG "$g" "$ADMIN" && echo "  Added $ADMIN to group $g"; }; done
chmod 750 "/home/$ADMIN"
if [[ "$(passwd -S "$ADMIN" | awk '{print $2}')" != "P" ]]; then
    echo "  [!] $ADMIN has no password, so it cannot use sudo. Set one now:"
    passwd "$ADMIN" || fail "no password set for $ADMIN"
fi

if [[ "$(ssh_usable_keys "$ADMIN")" -lt 1 ]]; then
    install -d -o "$ADMIN" -g "$ADMIN" -m 700 "/home/$ADMIN/.ssh"
    AK="/home/$ADMIN/.ssh/authorized_keys"
    APP_AK="$(getent passwd "$APP" | cut -d: -f6)/.ssh/authorized_keys"
    copy=n
    if [[ -s "$APP_AK" ]]; then
        echo "  $APP's SSH keys:"; ssh-keygen -l -f "$APP_AK" 2>/dev/null | sed 's/^/      /'
        ask_yn copy "Let these keys log in as '$ADMIN' too?" y
    fi
    if [[ "$copy" == y ]]; then
        backup_file "$AK"
        cat -- "$APP_AK" >> "$AK"
    else
        read -rp "  Paste the SSH public key for $ADMIN: " key || key=""
        [[ -n "$key" ]] && printf '%s\n' "$key" >> "$AK"
    fi
    [[ -f "$AK" ]] && { chown "$ADMIN:$ADMIN" "$AK"; chmod 600 "$AK"; }
    [[ "$(ssh_usable_keys "$ADMIN")" -ge 1 ]] || fail "$ADMIN has no SSH key sshd would accept - nothing else changed"
fi
echo "  $ADMIN: sudo, password set, $(ssh_usable_keys "$ADMIN") SSH key(s)"
setup_app_alias "$ADMIN" "$APP"

if [[ -n "$BACKUP" ]]; then
    echo ""
    echo "--- Backup user: $BACKUP"
    nosudo_user "$BACKUP" 700
    install -d -o "$BACKUP" -g "$BACKUP" -m 700 "/home/$BACKUP/.ssh"
fi

if [[ -n "$EMERGENCY" ]]; then
    echo ""
    echo "--- Emergency admin: $EMERGENCY"
    if ! id "$EMERGENCY" >/dev/null 2>&1; then
        adduser --gecos "" --disabled-password "$EMERGENCY" >/dev/null || fail "cannot create $EMERGENCY"
        echo "  Created $EMERGENCY. Set its password (they need it for sudo; send it to them securely):"
        passwd "$EMERGENCY" || echo "  [!] No password set: $EMERGENCY cannot use sudo until you run: sudo passwd $EMERGENCY"
    fi
    in_group "$EMERGENCY" sudo || { usermod -aG sudo "$EMERGENCY" && echo "  Added $EMERGENCY to group sudo"; }
    # It may stay unused for years: password ageing must never lock it
    chage --mindays 0 --maxdays -1 --inactive -1 --expiredate -1 "$EMERGENCY"
    chmod 750 "/home/$EMERGENCY"
    install -d -o "$EMERGENCY" -g "$EMERGENCY" -m 700 "/home/$EMERGENCY/.ssh"
    [[ "$(passwd -S "$EMERGENCY" | awk '{print $2}')" == "P" ]] \
        || echo "  [!] $EMERGENCY has no usable password, so it cannot use sudo. Set one: sudo passwd $EMERGENCY"
    echo "  $EMERGENCY: sudo, password never expires or locks, $(ssh_usable_keys "$EMERGENCY") SSH key(s)"
    [[ "$(ssh_usable_keys "$EMERGENCY")" -ge 1 ]] \
        || echo "  [!] No SSH key yet: put theirs in /home/$EMERGENCY/.ssh/authorized_keys (owner $EMERGENCY, mode 600)"
    # Login alert (same as ubuntu_provision.sh setup_login_alert)
    if [[ -f "$REPO_DIR/usr/local/sbin/notify-login" && -f /etc/pam.d/sshd ]]; then
        backup_file /etc/pam.d/sshd /etc/notify-login.conf /usr/local/sbin/notify-login
        install -o root -g root -m 755 "$REPO_DIR/usr/local/sbin/notify-login" /usr/local/sbin/notify-login
        touch /etc/notify-login.conf && chmod 644 /etc/notify-login.conf
        grep -qxF -- "$EMERGENCY" /etc/notify-login.conf || echo "$EMERGENCY" >> /etc/notify-login.conf
        grep -qF "pam_exec.so quiet /usr/local/sbin/notify-login" /etc/pam.d/sshd \
            || echo "session optional pam_exec.so quiet /usr/local/sbin/notify-login" >> /etc/pam.d/sshd
        echo "  Login alert: root gets an email whenever $EMERGENCY logs in over SSH"
    else
        echo "  [!] notify-login or /etc/pam.d/sshd missing - no login alert for $EMERGENCY"
    fi
fi

echo ""
echo "--- Web app user: $APP"
if [[ "$FINAL" == y ]]; then
    nosudo_user "$APP" 750
    if crontab -l -u "$APP" 2>/dev/null | grep -v '^[[:space:]]*#' | grep -qw sudo; then
        echo "  [!] $APP's crontab uses sudo, which no longer works:"
        crontab -l -u "$APP" | grep -v '^[[:space:]]*#' | grep -nw sudo | sed 's/^/      /'
    fi
else
    echo "  Unchanged in this run (keeps sudo and SSH)."
fi

# ---- sudoers for the admin, health check --------------------------------------------------------------
echo ""
echo "--- sudo and the health check"
HC=/usr/local/sbin/ubuntu_health_check.sh
for home in "/home/$APP" "/home/$ADMIN"; do
    old="$home/ubuntu_health_check.sh"
    if [[ -f "$old" && ! -L "$old" ]]; then
        [[ -e "$HC" ]] || { install -o root -g root -m 755 -- "$old" "$HC" && echo "  Health check moved to $HC (root-owned)"; }
        backup_file "$old"; rm -f -- "$old"
        echo "  Removed $old (editable by its owner while allowed without a password)"
    fi
done
# Same as ubuntu_provision.sh step 14: password-free only what cannot become a root shell
if [[ -e "/etc/sudoers.d/$APP-timeout" || -e "/etc/sudoers.d/$APP-commands" || -e "/etc/sudoers.d/$ADMIN-commands" ]]; then
    backup_file "/etc/sudoers.d/$ADMIN-timeout" "/etc/sudoers.d/$ADMIN-commands"
    echo "Defaults timestamp_timeout=60" > "/etc/sudoers.d/$ADMIN-timeout"
    cmds="/usr/bin/apt-get update"
    echo "$ADMIN ALL=(ALL) NOPASSWD:$cmds" > "/etc/sudoers.d/$ADMIN-commands"
    chmod 440 "/etc/sudoers.d/$ADMIN-timeout" "/etc/sudoers.d/$ADMIN-commands"
    if ! visudo -c >/dev/null; then
        rm -f "/etc/sudoers.d/$ADMIN-timeout" "/etc/sudoers.d/$ADMIN-commands"
        [[ -d "$BACKUP_DIR/etc/sudoers.d" ]] && cp -a "$BACKUP_DIR/etc/sudoers.d/." /etc/sudoers.d/
        fail "visudo rejects the sudoers files - restored"
    fi
    echo "  /etc/sudoers.d/$ADMIN-commands: password-free only $cmds"
fi

# ---- sshd ----------------------------------------------------------------------------------------------
echo ""
echo "--- SSH"
mapfile -t HARDENED < <(find "$SSHD_DIR" -maxdepth 1 -type f -name '*-hardened.conf' | sort)
[[ ${#HARDENED[@]} -eq 1 ]] || fail "expected exactly one $SSHD_DIR/*-hardened.conf (found ${#HARDENED[@]}). Run 'sudo ./utils/update_server_config.sh ssh' first."
OLD_CONF="${HARDENED[0]}"
grep -qiE '^[[:space:]]*AllowUsers[[:space:]]' "$OLD_CONF" \
    || fail "$OLD_CONF has no AllowUsers line. Run 'sudo ./utils/update_server_config.sh ssh' first."
if awk '/^[[:space:]]*Include[[:space:]]/ { exit } 1' "$SSHD_MAIN" | grep -qiE '^[[:space:]]*AllowUsers[[:space:]]'; then
    fail "$SSHD_MAIN sets AllowUsers above its Include line, which overrides the drop-in. Run 'sudo ./utils/update_server_config.sh ssh' first."
fi
NEW_CONF="$SSHD_DIR/01-$ADMIN-hardened.conf"

FUSER=$(forgejo_ssh_user)
RRSYNC=""
[[ -n "$BACKUP" ]] && RRSYNC=$(find_rrsync)
[[ -n "$BACKUP" && -z "$RRSYNC" ]] && echo "  [!] rrsync not found: '$BACKUP' is NOT allowed to log in over SSH."

# New AllowUsers: what is there today, plus the admin, Forgejo's git account and the backup user; the web app
# user only while it still needs it; 'forgejo' only if that user really exists (Forgejo runs as 'git').
read -ra CUR < <(grep -iE '^[[:space:]]*AllowUsers[[:space:]]' "$OLD_CONF" | awk '{ for (i = 2; i <= NF; i++) printf "%s ", $i }')
ALLOW=()
add_allow() { local u; for u in "$@"; do [[ " ${ALLOW[*]-} " == *" $u "* ]] || ALLOW+=("$u"); done; }
for u in "${CUR[@]}"; do
    [[ "$u" == "forgejo" ]] && ! id forgejo >/dev/null 2>&1 && continue
    [[ "$u" == "$APP" && "$FINAL" == y && "$APP_SSH" != y ]] && continue
    add_allow "$u"
done
add_allow "$ADMIN"
[[ -n "$EMERGENCY" ]] && add_allow "$EMERGENCY"
[[ -n "$FUSER" ]] && add_allow "$FUSER"
[[ -n "$RRSYNC" ]] && add_allow "$BACKUP"
[[ "$FINAL" == n || "$APP_SSH" == y ]] && add_allow "$APP"
[[ "$RUNNER" == "root" ]] || add_allow "$RUNNER"     # never lock out the person running this

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
# One AllowUsers line; Forgejo's banner exception for the real git account
awk -v allow="AllowUsers ${ALLOW[*]}" -v fu="$FUSER" '
    /^[[:space:]]*[Aa]llow[Uu]sers[[:space:]]/ { if (!done) { print allow; done = 1 }; next }
    fu != "" && /^[[:space:]]*[Mm]atch[[:space:]]+[Uu]ser[[:space:]]+forgejo[[:space:]]*$/ { print "Match User " fu; next }
    { print }' "$OLD_CONF" > "$WORK/hardened.conf"
if [[ -n "$RRSYNC" ]]; then
    cat > "$WORK/readonly.conf" <<EOF
# Managed by ubuntu_provision.sh / utils/migrate_users.sh: '$BACKUP' may only use read-only rsync, whatever its
# authorized_keys say. It can read only what '$BACKUP' itself may read.
# Backup machines pull with e.g.:  rsync -a $BACKUP@<this server>:/var/backups/<site>/ <target>/
Match User $BACKUP
    ForceCommand $RRSYNC -ro /
    AllowTcpForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTTY no
    PermitTunnel no
EOF
fi
diff -u --label "$OLD_CONF" --label "$NEW_CONF" "$OLD_CONF" "$WORK/hardened.conf" | sed 's/^/    /'
READONLY_CONF="$SSHD_DIR/90-$BACKUP-readonly.conf"

backup_file "$OLD_CONF" "$NEW_CONF" "$READONLY_CONF"
restore_ssh() {
    rm -f -- "$NEW_CONF"
    [[ -n "$BACKUP" ]] && rm -f -- "$READONLY_CONF"
    cp -a "$BACKUP_DIR$SSHD_DIR/." "$SSHD_DIR/" 2>/dev/null
}
install -o root -g root -m 600 "$WORK/hardened.conf" "$NEW_CONF"
if [[ "$OLD_CONF" != "$NEW_CONF" ]]; then
    mv -- "$OLD_CONF" "$OLD_CONF.replaced-$TS"   # sshd only reads *.conf; its AllowUsers would still apply
    echo "  Renamed: $NEW_CONF (the old file is $OLD_CONF.replaced-$TS)"
fi
[[ -n "$RRSYNC" ]] && install -o root -g root -m 600 "$WORK/readonly.conf" "$READONLY_CONF"

if ! "$SSHD" -t 2>"$WORK/sshd.err"; then
    sed 's/^/    /' "$WORK/sshd.err"; restore_ssh
    fail "sshd -t rejects the new config - restored, sshd not reloaded"
fi
# Lockout check on the config sshd would use: the admin (and whoever runs this) must be allowed
for u in "$ADMIN" $([[ "$RUNNER" != root ]] && echo "$RUNNER"); do
    if ! "$SSHD" -T -C "user=$u,host=localhost,addr=127.0.0.1" 2>/dev/null | awk '$1 == "allowusers" { print $2 }' | grep -qxF -- "$u"; then
        restore_ssh
        fail "sshd would not let '$u' in (AllowUsers set elsewhere?) - restored, sshd not reloaded"
    fi
done
systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || echo "  [!] Could not reload sshd - run: sudo systemctl reload ssh"
echo "  AllowUsers ${ALLOW[*]}"
[[ -n "$RRSYNC" ]] && echo "  $READONLY_CONF: '$BACKUP' may only use read-only rsync"

# ---- small things tied to the old account --------------------------------------------------------------
echo ""
echo "--- Other settings"
if id www-data >/dev/null 2>&1 && ! in_group www-data "$APP"; then
    usermod -aG "$APP" www-data && echo "  www-data added to group $APP (static files, sockets)"
fi
for f in /etc/cron.allow /etc/at.allow; do       # the backup user is not added: backups run from systemd timers
    [[ -f "$f" ]] || continue
    for u in "$ADMIN" "$APP"; do
        grep -qxF -- "$u" "$f" || { backup_file "$f"; echo "$u" >> "$f"; echo "  $u added to $f"; }
    done
done
if [[ -f /etc/postfix/generic ]]; then
    FROM=$(awk -v h="root@$(hostname)" '$1 == h { print $2; exit }' /etc/postfix/generic)
    if [[ -n "$FROM" ]]; then
        for u in "$ADMIN" "$APP" $BACKUP $EMERGENCY; do
            grep -q "^$u@$(hostname)[[:space:]]" /etc/postfix/generic && continue
            backup_file /etc/postfix/generic
            echo "$u@$(hostname)    $FROM" >> /etc/postfix/generic
            echo "  Postfix: mail from $u@$(hostname) is sent as $FROM"
        done
        postmap /etc/postfix/generic 2>/dev/null && { systemctl reload postfix 2>/dev/null || true; }
    fi
fi
PE=/usr/local/bin/check-password-expiry.sh
if [[ -f "$PE" ]] && grep -q "^MONITORED_USER=\"$APP\"" "$PE"; then
    backup_file "$PE"
    sed -i "s|^MONITORED_USER=\"$APP\"|MONITORED_USER=\"$ADMIN\"|" "$PE"
    echo "  Monit password-expiry check now watches $ADMIN"
    systemctl reload monit 2>/dev/null || true
fi

# ---- backup user: read access to the web app folders ----------------------------------------------------
if [[ -n "$BACKUP" ]]; then
    if ! command -v setfacl >/dev/null 2>&1; then
        apt-get install -y -qq acl >/dev/null 2>&1 || echo "  [!] Could not install acl (setfacl)"
    fi
    if command -v setfacl >/dev/null 2>&1 && [[ -f "$REPO_DIR/usr/local/sbin/grant-backup-read" ]]; then
        backup_file /usr/local/sbin/grant-backup-read
        install -o root -g root -m 755 "$REPO_DIR/usr/local/sbin/grant-backup-read" /usr/local/sbin/grant-backup-read
        sed -i "s|%%USER_APP_USERNAME%%|$APP|g; s|%%USER_BACKUP_USERNAME%%|$BACKUP|g" /usr/local/sbin/grant-backup-read
        install -o root -g root -m 644 "$REPO_DIR/etc/systemd/system/grant-backup-read.service" \
            "$REPO_DIR/etc/systemd/system/grant-backup-read.timer" /etc/systemd/system/
        systemctl daemon-reload 2>/dev/null
        systemctl enable --now grant-backup-read.timer 2>/dev/null || echo "  [!] Could not enable grant-backup-read.timer"
        setfacl -m "u:$BACKUP:x" "/home/$APP"
        echo "  Installed grant-backup-read (+ hourly timer). For each web app folder, run once:"
        find "/home/$APP" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '      sudo grant-backup-read %p\n' | sort
    else
        echo "  [!] setfacl or $REPO_DIR/usr/local/sbin/grant-backup-read missing: the backup user cannot read the web apps yet"
    fi
fi

# ---- next steps ------------------------------------------------------------------------------------------
echo ""
echo "Done. Backups of changed files: ${BACKUP_DIR}$([[ -d "$BACKUP_DIR" ]] || echo " (nothing needed backing up)")"
if [[ "$FINAL" == n ]]; then
    echo ""
    echo "NEXT: '$APP' still has sudo and SSH."
    echo "  1. In a NEW window:  ssh $ADMIN@<this server>   then   sudo -v"
    echo "  2. As $ADMIN:  sudo $REPO_DIR/utils/migrate_users.sh --admin $ADMIN --app $APP --backup ${BACKUP:-none}$([[ "$APP_SSH" == y ]] && echo " --app-ssh")"
else
    echo "  '$APP' has no sudo$([[ "$APP_SSH" == y ]] || echo " and no SSH login") now. For a shell as $APP, log in as $ADMIN again and type:  app"
    report_app_shell "$APP" "$APP_SSH"
    echo "  Restarting its services needs the admin, or a rule like this in /etc/sudoers.d/$APP-services:"
    echo "      $APP ALL=(root) NOPASSWD: /usr/bin/systemctl restart <its unit>.service"
fi
if [[ -n "$RRSYNC" ]]; then
    echo "  Backup machines: add each one's key to /home/$BACKUP/.ssh/authorized_keys (owner $BACKUP, mode 600):"
    echo "      from=\"<backup machine IP>\",restrict ssh-ed25519 AAAA... <machine name>"
fi
