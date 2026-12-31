#!/bin/bash
# UBUNTU 24.04 and 26.04 SERVER HEALTH CHECK SCRIPT
# by Axel Busch + Claude
# 1 January 2027
# Standalone copy: keep in sync with the copy embedded in ubuntu_provision.sh (step 50)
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
