# Ubuntu Server Provisioning

An interactive Bash provisioning script for **Ubuntu 24.04 LTS** and **Ubuntu 26.04 LTS** Server (minimized or standard) to 
quickly provision a hardened server and install any of the following services if desired: 

- Auditd<sup>*</sup> — kernel audit logging
- Fail2Ban<sup>*</sup> — bans IPs after failed logins
- Forgejo — self-hosted Git server
- Firewall<sup>*</sup> — UFW, deny by default
- Grafana — metrics dashboards
- IP Blocklists<sup>*</sup> — daily-updated bad-IP blocking
- CIS Level 1 hardening<sup>*</sup> — baseline security settings
- Kernel module blocklists<sup>*</sup> — blocks unused kernel modules
- LiveKit — self-hosted video calls (WebRTC + TURN)
- Monit<sup>*</sup> — service monitoring and alerts
- Mosquitto — MQTT message broker
- MySQL or MariaDB — relational database
- Nginx — web server and reverse proxy
- OpenSSH<sup>*</sup> — hardened remote login
- Postfix — relay-only outgoing mail
- PostgreSQL — relational database
- Suricata IDS<sup>*</sup> — network intrusion detection
- Valkey — Redis-compatible cache
- Wazuh Agent<sup>*</sup> — sends logs to a Wazuh server
- Wazuh Server (manager, indexer, dashboard; all-in-one) — security monitoring (SIEM)
- Webmin — web-based admin panel (not recommended, see [Notes](#notes))

Every component is optional — you choose what gets installed and configured at runtime via interactive prompts. The script is re-entrant, but best run on a fresh  install. 
The components marked * are recommended.

---

## What It Does

The script walks you through each step with a `y/n` prompt. If a `ubuntu_provision.conf` file is provided, those values are used automatically and the corresponding prompts are skipped (See Configuration File section below).

Provision configuration files allow the fast and automated setup of different server configurations, for example for development, testing, production.

---

## Users

The script works with three accounts, ideally with the same names on every server:

| Account | Example | Purpose | sudo | SSH login |
|---|---|---|---|---|
| Admin | `example-root` | Setup and maintenance | yes | yes (key only) |
| Web app user | `example` | Owns `/home/example/<app>`, runs the web apps and daemons (systemd units with `User=example`) | no | only with `USER_APP_ALLOW_SSH=y`; otherwise the admin types `app` |
| Backup user | `example-backup` | Runs the backup jobs and owns `/var/backups/<site>`; backup machines log in as it | no | read-only rsync only, enforced by sshd |
| Emergency admin (optional) | `client` | Someone else's fallback access if you are unavailable (e.g. the client's) | yes, with its own password | yes (key only); root gets an email at every login |

- **No passwords and no password ageing** for the web app and backup users. They have no password (`*`), so an "expired" password would only block their cron jobs and SSH key logins.
- **No login shell for the web app user** when it has no SSH login: a new one gets `/usr/sbin/nologin`. The apps, daemons and cron jobs don't need one. An existing user keeps its shell, because older deploy scripts may use `sudo -i` or `su -`; the script shows the command to remove it. The backup user and `git` do need their shell.
- **Working as the web app user:** the admin types `app`, an alias in the admin's `~/.bash_aliases` for `sudo -Hu example bash -c 'cd; exec bash -l'`. It works with and without a login shell. An `app` alias that is already there is left alone.
- **Backup user over SSH:** sshd forces `rrsync -ro /` for it (`/etc/ssh/sshd_config.d/90-<backup user>-readonly.conf`), whatever its `authorized_keys` say. A backup machine can read what the backup user can read, and nothing else; it can't change or delete anything. Add each backup machine's key as `from="<IP>",restrict ssh-ed25519 AAAA... <machine>`.
- **Reading the web apps:** run `sudo grant-backup-read /home/example/<app folder>` once per app. The backup user may then read exactly what the web app user's group may read: through ACLs, not group membership (the apps' files are often group-writable). Private files (no group read) stay private and are listed. No default ACLs are used, because they make Linux ignore the umask of whatever creates a file. Instead `grant-backup-read.timer` re-applies the rule to new files every hour.
- **Emergency admin:** its own password and SSH key, so it can be removed without touching your access. It is exempt from password ageing: an account that stays unused for years must not be locked when it is needed. Each SSH login emails root (`/usr/local/sbin/notify-login`, called by PAM for the accounts in `/etc/notify-login.conf`). Set it with `USER_EMERGENCY_USERNAME`, or `--emergency NAME` for `utils/migrate_users.sh`.
- **Service users stay as they are:** `git` (Forgejo), `grafana`, `mysql` and the others. Backup jobs for SQLite databases (Forgejo, Grafana) run as those users and write into a folder the backup user may read.

**Moving an existing server from one shared account** (e.g. `example` with sudo) to this model: use `utils/migrate_users.sh`. It changes only the users, sudo, SSH and the few settings tied to the old account; nothing is installed or reconfigured.

1. **Run it as the old account:** `sudo ./utils/migrate_users.sh --admin example-root --app example --backup example-backup` (add `--emergency client` for an emergency admin). It creates the admin (asks for its password; offers to let the old account's SSH keys log in as the admin) and the backup user, and updates sshd. `example` keeps sudo and SSH for this run, so you can't lock yourself out.
2. **Test the admin:** log in as `example-root` in a new window and run `sudo -v`.
3. **Run it again as `example-root`.**
   - `example` loses sudo, the `adm` group, its password and, unless `--app-ssh`, its SSH login.
   - The sudoers files once written for it are removed, and any other sudo rules it still has are listed.
   - The old `01-example-hardened.conf` drop-in is replaced by `01-example-root-hardened.conf`, with `AllowUsers` updated (Forgejo's `git` account included).
   - The health check moves to `/usr/local/sbin`.
   - This step only happens once the admin has sudo, a password and an SSH key sshd accepts.

Every file it changes is backed up to `/root/config-backup/migrate_users_<time>/`. Running `ubuntu_provision.sh` twice the same way (first as `example`, then as `example-root`) does the same, together with everything else the provisioner manages.

## Example Run

Below is a typical interactive session showing all prompts for a full installation. Values shown are examples — your defaults will vary based on detected system state and previously installed services.

```
Configure installation options:
Would you like to add a new sudo user? (y/n) : n
Use current user 'example-root'? (y/n) : y
Create a separate user that runs the web apps and daemons, without sudo? (y/n) [y]: y
  Web app user name [example]: example
  Allow SSH login for 'example'? (n = no login shell; the admin uses the alias 'app') (y/n) [n]: n
Create a backup user without sudo (backup machines log in with read-only rsync)? (y/n) [y]: y
  Backup user name [example-backup]: example-backup
Would you like to configure LVM disks? (y/n) : y
  LVM detected, but no free space remains in Volume Group. Skipping.
Would you like to configure swap space? (y/n) : y
  Active swap detected. No changes.
Would you like to tune the system? (y/n) : y
  Hour to run apt-get update (0-23) : 10
  Hour to run apt-get upgrade (0-23) : 11
Would you like to uninstall packages? (y/n) : y
Would you like to update packages? (y/n) : y
Would you like to install new packages? (y/n) : y
Would you like to configure ufw? (y/n) : y
Would you like to configure ssh? (y/n) : y
Would you like to install fonts? (y/n) : y
   Install Microsoft core fonts? (y/n) : y
Would you like to install weasyprint? (y/n) : y
Would you like to install imagemagick? (y/n) : y
Would you like to install or reinstall Python (3.13 3.14 3.15)? (y/n) : y
  Python version (3.13, 3.14, 3.15) : 3.15
Would you like to install PyPy 3.12? (y/n) : n
Would you like to install nginx? (y/n) : y
  nginx worker processes? : 2
  Build the Coraza WAF module for nginx? (compiles from source, takes several minutes; NOT activated, see README) (y/n) : n
Would you like a Let's Encrypt certificate with a placeholder nginx site and forced http->https? (y/n) : n
Would you like to install LiveKit (video calls; best on a dedicated server)? (y/n) : y
  LiveKit signalling domain, e.g. livekit.example.org (must point to this server) : livekit.example.com
  Serve TURN/TLS on port 443 for participants behind strict firewalls (shares 443 with nginx by SNI)? (y/n) : y
  TURN domain, e.g. turn.example.org (must point to this server) : turn.example.com
  Contact email for the Let's Encrypt certificates : admin@example.com
  Continuing means you accept the Let's Encrypt subscriber agreement (certbot --agree-tos).
  Use the Let's Encrypt STAGING server (test run, browsers will not trust the certificates)? (y/n) : n
  Public IPv4 address that participants connect to : 203.0.113.10
  First UDP port for media : 50000
  Last UDP port for media : 60000
  Maximum participants per room : 10
  Webhook URL for room events (https://..., or 'none') : https://cpd.example.com/api/v1/livekit/webhook
  IPv4 addresses/CIDRs allowed to call the server API /twirp/ (space-separated, or 'none') : none
Would you like to install valkey? (y/n) : y
Would you like to install MySQL? (y/n) : n
Would you like to install MariaDB? (y/n) : y
  MariaDB root password : ********
  InnoDB buffer pool chunk size (MB) : 128
  InnoDB buffer pool instances (1-64) : 1
  Max connections : 100
  InnoDB log buffer size (MB) : 64
  Binlog cache size (MB) : 16
  Join buffer size (KB) : 512
  Sort buffer size (KB) : 512
  Read buffer size (KB) : 128
  Read rnd buffer size (KB) : 1024
Would you like to install PostgreSQL 18? (y/n) : y
  PostgreSQL superuser (postgres) password : ********
  Max connections : 100
  Available memory: 3868MB, CPU cores: 2
  Suggested: shared_buffers=967MB, work_mem=9MB, effective_cache_size=2320MB
  Shared buffers (MB) : 837
  Work mem (MB) : 8
  Effective cache size (MB) : 2010
  Max worker processes (= cores) : 2
  Max parallel workers (= cores) : 2
  Max parallel workers per gather (= cores/2) : 1
  Effective IO concurrency (SSD=100+, HDD=1) : 100
Would you like to install Mosquitto? (y/n) : y
Would you like to install Postfix (relay-only SMTP)? (y/n) : y
  SMTP relay host (mailserver address) : mail.example.com
  SMTP relay port : 587
  SMTP relay username : example@example.com
  SMTP relay password : ********
  Mail domain (used in From address) : example.com
  From address (e.g. root@domain.com) : example@example.com
  Forward local root mail to (root alias) : example@example.com
Would you like to install Monit? (y/n) : y
  Send Monit alerts via Postfix? (y/n) : y
  Alert sender address : monit@example.com
  Alert recipient address : example@example.com
Would you like to install Webmin? (y/n) : n
Would you like to install Grafana? (y/n) : y
  Send Grafana alerts via Postfix? (y/n) : y
  From address : grafana@example.com
  From name : Grafana
Would you like to install Forgejo? (y/n) : y
  Port 3000 is in use by Grafana. Enter Forgejo port : 3030
  Enter Forgejo domain or ip : 172.16.71.131
  Send Forgejo mail via Postfix? (y/n) : y
  From address : forgejo@example.com
Would you like to disable TCP transmit offloading? (y/n) : n
Would you like to install Fail2Ban? (y/n) : y
Would you like to install auditd? (y/n) : y
Would you like to install IP blocklist? (y/n) : y
Would you like to install Suricata IDS? (y/n) : y
Would you like to install Wazuh Server (manager + indexer + dashboard on this host)? (y/n) : n
Would you like to install Wazuh Agent? (y/n) : y
  Enter IP or Hostname of Wazuh Manager : 172.16.71.2
Would you like to configure AppArmor? (y/n) : y
  AppArmor status: installed=y, enabled=y, mode=enforce
  Enable AppArmor? (y/n) : y
  Set profiles to enforce mode? (y/n) : y
Blacklist unused kernel modules using modulejail? (y/n): y
Would you like to apply CIS Level 1 hardening? (y/n) : y
Would you like to create and run the Health Check script? (y/n) : y
Configuration complete.
```

---

## Quick Start

To start, download the repository. If you have git available:
```
git clone https://github.com/xlvisuals/provision-ubuntu-server.git
cd provision-ubuntu-server
```

Or without git and unzip, e.g. on a fresh minimized Ubuntu Server installation:
```
wget https://github.com/xlvisuals/provision-ubuntu-server/archive/refs/heads/main.zip -O provision-ubuntu-server.zip
python3 -c "import zipfile; zipfile.ZipFile('provision-ubuntu-server.zip').extractall('.')"
cd provision-ubuntu-server-main
```

Then run ubuntu_provision.sh 

```bash
sudo bash ubuntu_provision.sh
```

Or with a configuration file to skip interactive prompts:

```bash
sudo bash ubuntu_provision.sh ubuntu_provision.conf
```

A timestamped log is written automatically to `/var/log/ubuntu_provision_<date>.log`.

> **After the script completes:** test SSH login in a *new* terminal window before closing the current session, then reboot to apply all changes.


### System Configuration (optional)

| Step | Description |
|---|---|
| Backup | Full config snapshot taken before prompting and again before applying changes, via `ubuntu_backup_config.sh` |
| Timezone | Set to UTC |
| Time synchronisation | chrony instead of `systemd-timesyncd`: it compares its time servers and ignores one that disagrees with the majority. `minsources 2`: the clock is never changed on the word of one server. See [Time synchronisation](#time-synchronisation). `CONFIGURE_TIME_SYNC` (default `y`, no question) |
| LVM | Optionally resize LVM root volume to a target size or 100% of the volume group |
| Swap | Creates a configurable swap file if none exists |
| User | Creates a new sudo user or configures an existing one; sets up SSH key access |
| Web app and backup users | Two users without sudo or password: one runs the web apps and daemons (nginx's `www-data` joins its group; SSH login only if asked for), one makes the backups and is the account backup machines log in as. See [Users](#users) |
| Uninstall | Removes unneeded packages (`modemmanager`, `snapd`, `bluetooth`, `apport`, etc.) |
| Updates | Full system upgrade via `apt-get full-upgrade` |
| UFW Firewall | Default deny inbound, allow outbound; opens ports 22, 80, 443 as appropriate |
| SSH Hardening | Key-only authentication, no root login, restricted `AllowUsers`, `MaxAuthTries 3`; the backup user may only run read-only rsync (`90-<backup user>-readonly.conf`) |
| Sudo | 60-minute `timestamp_timeout`; NOPASSWD only for `apt-get update`. Everything else asks for the password, including `systemctl` and `apt-get upgrade` (both can open a root shell: `systemctl edit` or its pager; dpkg's config-file question offers a shell) and the health check |
| Update Timers | Unattended-upgrades scheduled at prompted UTC hours (apt update runs twice daily, 12 hours apart) |
| File Limits | `nofile` and `nproc` raised via a drop-in in `limits.d` |
| Kernel Tuning | `sysctl` hardening — swap tuning, ICMP redirect blocking, IP spoofing prevention, kernel pointer/dmesg restrictions |
| Shared Memory | `/run/shm` mounted `nosuid,nodev,noexec` |
| TCP TX Offload | Optionally disables TCP transmit offloading on the primary interface via a systemd oneshot service |
| AppArmor | Optionally enables AppArmor, enforces available profiles, and sets installed services without profiles to complain mode |
| Ubuntu Pro | If not attached, disables Ubuntu Pro background services to reduce noise |
| Outbound limits | Limits where service users (nginx, the web app user, the backup user, Forgejo, Grafana, databases, Postfix, Wazuh agent) may connect: a starting `/etc/egress-limits.conf` is written from what is installed, loaded with `egress-limits` (nftables), at boot and refreshed daily. Start in `log` mode, then `enforce`. Controlled by `CONFIGURE_EGRESS`, `EGRESS_MODE`; see [Outbound limits](#outbound-limits) |
| CIS Level 1 Hardening | Applies CIS Level 1 server benchmark controls: password policy (complexity, max age, history, lockout), PAM hardening (`nullok` removal, `pam_faillock`), account inactivity lock, umask `027`, `su` restricted to wheel group, system account shell lockdown, cron/at access control, SSH drop-in (ciphers, MACs, KEX, banner, `HostbasedAuthentication no`), sudo logfile, core dump disabling, additional sysctl hardening (ASLR, syncookies, martian logging, ICMP redirect, IPv6), kernel module blacklist (cramfs, hfs, hfsplus, jffs2, udf, usb-storage), `/dev/shm` mount options, journald→rsyslog forwarding, session timeout (`TMOUT=900`), file integrity monitoring (AIDE, or Wazuh FIM if Wazuh is installed), and Postfix loopback-only binding. Controlled by `CONFIGURE_CIS_HARDENING`. |

### Software Installed (optional)

**Web Stack**

| Package        | Default Port | Notes                                                                                                    |
|----------------|---|----------------------------------------------------------------------------------------------------------|
| Nginx          | 80, 443 |                                                                                                          |
| Coraza WAF (nginx module) | — | Optional. Compiled from source, installed in detect-only mode and **not active** until enabled per site; see [Coraza WAF for nginx](#coraza-waf-for-nginx) |
| MySQL Server   | 3306 | Tunable InnoDB parameters; auto-calculated from RAM if left blank                                        |
| MariaDB Server | 3306 | Alternative to MySQL. Tunable InnoDB parameters; auto-calculated from RAM if left blank |
| PostgreSQL 18  | 5432 | Tunable memory and parallelism parameters; auto-calculated from RAM/CPU if left blank                    |
| Valkey         | 6379 | Redis-compatible cache                                                                                   |
| Mosquitto      | 1883 | MQTT broker                                                                                              |

**Mail**

| Package | Notes |
|---|---|
| Postfix | Relay-only — accepts local mail and forwards to an external SMTP provider. Monit, Grafana, and Forgejo can each be configured to route through Postfix instead of providing individual SMTP credentials |

**Management & Monitoring**

| Package | Default Port | Notes |
|---|---|---|
| Webmin | 10000 | Not recommended: little benefit, leaks memory and needs frequent restarts (Monit restarts it, at the cost of alert noise). Installed via official `webmin-setup-repo.sh` |
| Monit | none | Web interface on the Unix socket `/run/monit.sock`, for root and group sudo only |
| Grafana | 3000 | |
| Forgejo | 3000 (3030 if Grafana also installed) | Self-hosted Git |

**Video**

| Package | Default Port | Notes |
|---|---|---|
| LiveKit | 443 (via nginx), 7881/tcp, 50000-60000/udp, 3478/udp | WebRTC media server with built-in TURN, for a dedicated server. Binary from the GitHub release, installed only if its SHA-256 matches the release checksums. Let's Encrypt certificates, optional TURN/TLS on 443 via nginx SNI routing; see [LiveKit](#livekit) |

**Runtimes**

| Package | Notes |
|---|---|
| Python 3.13, 3.14 or 3.15 | One version per run, chosen at the prompt (`CPYTHON_VERSION`). From the Ubuntu archive when it has the version (3.14 is the system Python on 26.04), otherwise from the deadsnakes PPA. The system Python stays the default `python3`. New versions are added to `PYTHON_VERSIONS` in the script |
| PyPy | Installed to `/opt`, symlinked into `/usr/local/bin`; latest release fetched dynamically with hardcoded fallback. The Python version follows `PYPY_FALLBACK_VERSION` |
| Weasyprint | PDF generation |
| ImageMagick | Image processing |
| Fonts | Liberation, FreeFonts, Microsoft core fonts (EULA pre-accepted) |

**Security**

| Package | Notes                                                                                                              |
|---|--------------------------------------------------------------------------------------------------------------------|
| Fail2Ban | Bans IPs after repeated failed SSH attempts                                                                        |
| auditd | Kernel-level audit logging                                                                                         |
| Suricata IDS | Network intrusion detection; `community-id` enabled; rules updated via `suricata-update`                           |
| Wazuh Agent | SIEM agent; requires an existing Wazuh Manager; integrates Suricata and auditd logs                                |
| Wazuh Server | Optional all-in-one SIEM server (manager, indexer, filebeat, dashboard) via Wazuh's own installer; see [Wazuh Server](#wazuh-server) |
| UFW IP Blocklist | Daily cron job pulls and applies an IP blocklist via `ipsum`                                                       |
| modulejail | Shrink kernel-module attack surface by writing a modprobe.d blacklist for every kernel module not currently in use |

**Tools**

`vim` · `nano` · `ne` · `micro` · `tmux` · `btop` · `ncdu` · `nmap` · `lynis` · `iftop` · `iotop` · `sysstat` · `mc` · `speedtest-cli` · `jq` · `git` · `git-lfs` · `curl` · `wget` · `rsync` · `dnsutils` · `lsof` · `unzip` · `zip` · `p7zip-full` · `net-tools` · `debsums` · `iputils-ping` · `needrestart` · `smartmontools` (bare metal install only)


---

## Requirements

| Requirement | Detail |
|---|---|
| OS | Ubuntu 24.04 LTS or 26.04 LTS Server (minimized or standard) |
| Disk space | 8 GB (minimized install) · 12 GB (standard install) |
| Privileges | Must be run as root (`sudo`) |
| Network | Active internet connection |

---

## Files

| File | Description |
|------|-------------|
| `ubuntu_provision.sh` | Main provisioning script |
| `ubuntu_provision.conf` | Configuration file (passwords omitted — prompted at runtime) |
| `ubuntu_backup_config.sh` | Backs up all service configurations to a timestamped tarball |
| `ubuntu_clone_server.sh`, `ubuntu_clone_server.conf` | Clones a gunicorn/nginx web app, its MySQL schema and its cron jobs from another server over SSH; the `.conf` is a sample of its saved answers |
| `usr/local/sbin/held-package-updates`, `usr/local/sbin/upgrade-held-packages` | Mail the admin when a held package has an update; upgrade held packages and restore the hold (installed to `/usr/local/sbin`) |
| `usr/local/sbin/grant-backup-read`, `etc/systemd/system/grant-backup-read.{service,timer}` | Let the backup user read what the web app user's group can read in the web app folders, through ACLs; re-applied hourly. Installed when both a web app user and a backup user are set up; see [Users](#users) |
| `usr/local/sbin/reboot-required-check` | Exit 1 and say why when the server needs a reboot (flag, newer installed kernel, needrestart). Used by the Monit `reboot-required` check and `upgrade-held-packages` (installed to `/usr/local/sbin`) |
| `usr/local/sbin/notify-login` | Emails root when an account listed in `/etc/notify-login.conf` logs in over SSH (PAM `pam_exec`); installed for the emergency admin |
| `usr/local/sbin/egress-limits`, `etc/systemd/system/egress-limits{,-refresh}.service`, `egress-limits-refresh.timer` | Outbound limits per user from `/etc/egress-limits.conf` (nftables table `inet egress_limits`), loaded at boot, host names refreshed daily; see [Outbound limits](#outbound-limits) |
| `utils/migrate_users.sh` | Moves an existing server from one shared sudo account to the admin / web app user / backup user setup, in two runs that cannot lock you out; see [Users](#users) |
| `utils/forgejo_secrets.sh` | Moves Forgejo's secrets out of `app.ini` into `/etc/forgejo/secrets` (one file each, `root:git` 640), so `app.ini` can be kept in git; see [Forgejo secrets](#forgejo-secrets) |
| `utils/update_server_config.sh` | Safely re-applies the SSH hardening and the automatic-update settings on an existing server: backup, diff, test, rollback (see [Updating settings on existing servers](#updating-settings-on-existing-servers)) |
| `utils/wazuh_server_tune.sh` | Tunes a Wazuh server (indexer heap, shards, alert retention, read-only health user); called by the provisioning script, also usable on an existing server |
| `etc/` | Service configuration templates with `%%PLACEHOLDER%%` variables |

All files must sit in the same directory. The script uses its own location as the root for config templates and the backup script.

---

## Port Reference

| Service                | Port | Firewall status |
|------------------------|---|-----------------|
| SSH                    | 22 | **allowed**     |
| Nginx HTTP             | 80 | **allowed**         |
| Nginx HTTPS            | 443 | **allowed**         |
| MySQL                  | 3306 | blocked         |
| MariaDB                | 3306 | blocked         |
| PostgreSQL             | 5432 | blocked         |
| Valkey                 | 6379 | blocked         |
| Mosquitto              | 1883 | blocked         |
| Postfix                | 25 | blocked         |
| Grafana                | 3000 | blocked         |
| Forgejo (standalone)   | 3000 | blocked         |
| Forgejo (with Grafana) | 3030 | blocked         |
| Webmin                 | 10000 | blocked         |
| LiveKit signalling     | 443 (nginx → 127.0.0.1:7880) | **allowed** (7880 itself listens on 127.0.0.1 only) |
| LiveKit ICE/TCP        | 7881/tcp | **allowed**   |
| LiveKit media          | 50000-60000/udp (configurable) | **allowed** |
| LiveKit TURN/UDP       | 3478/udp | **allowed**   |
| LiveKit TURN/TLS       | 443 (nginx stream, SNI) → 5350 → 5349 | 443 **allowed**; 5349/5350/8443 local hops, blocked |
| Wazuh agents → manager | 1514, 1515 | blocked unless you answer yes to opening them (optionally restricted to one IP/CIDR) |
| Wazuh Manager API      | 55000 | blocked         |
| Wazuh Indexer          | 9200 | blocked (listens on 127.0.0.1 only) |
| Wazuh Dashboard        | 443 (5601 with nginx) | blocked; reach it through the SSH port forward |


---

## Configuration File

For automated or repeatable deployments, create `ubuntu_provision.conf` in the same directory as the script. Any variable set in the conf file will skip its interactive prompt. Variables left unset will still be prompted at runtime. Passwords are always prompted interactively and are never read from the conf file.

```bash
# ubuntu_provision.conf
# Passwords intentionally omitted - will be prompted

# Set to 'y' to skip confirmation question after configuration section
FORCE_APPLY=n

# Package versions
PG_VERSION=18
PYTHON_VERSIONS="3.13 3.14 3.15"
PYPY_FALLBACK_VERSION=pypy3.12-v8.0.1
FORGEJO_FALLBACK_VERSION=17.0.5
MODULEJAIL_FALLBACK_VERSION=1.6.3
FORGEJO_FALLBACK_PORT=3030

# INSTALL_DEFAULT sets the default for all INSTALL_ and CONFIGURE_ variables
# not explicitly set. With n, nothing else is asked either (hostname, extra users, pinned packages: unchanged).
# Useful for targeted re-runs, e.g. just updating Postfix:
# INSTALL_DEFAULT=n
# INSTALL_POSTFIX=y

# Users. Three accounts, the same names on every server:
#   admin (sudo)      setup and maintenance, e.g. example-root
#   web app user      owns the web app folders, runs the apps and daemons; no sudo, no password, e.g. example
#   backup user       makes the backups; backup machines log in as it, sshd allows it read-only rsync only;
#                     no sudo, no password, e.g. example-backup
# Defaults for the two others come from the admin name: 'example-root' -> 'example' and 'example-backup'.
USER_CREATE_SUDO_USER=y
USER_USE_CURRENT_USERNAME=n
USER_SUDO_USER_USERNAME=example-root
USER_CREATE_APP_USER=y
USER_APP_USERNAME=example
# n = no SSH login; no login shell for a new user; the admin uses the alias 'app'
USER_APP_ALLOW_SSH=n
USER_CREATE_BACKUP_USER=y
USER_BACKUP_USERNAME=example-backup
# Optional emergency admin for someone else (e.g. a client's fallback if you are unavailable): sudo with its own
# password and SSH key, never locked by password ageing, and root gets an email at each of its logins.
USER_CREATE_EMERGENCY_USER=n
#USER_EMERGENCY_USERNAME=client

# System
CONFIGURE_LVM=y
LVM_RESIZE_VOLUME=y
LVM_RESIZE_TARGET_GB=all
CONFIGURE_SWAP=y
SWAP_SIZE_GB=2
TUNE_SYSTEM=y
AUTO_UPDATE_DAILY_HOUR=22
AUTO_UPGRADE_DAILY_HOUR=23
DISABLE_TX_OFFLOAD=n
CONFIGURE_APPARMOR=y
APPARMOR_ENABLE=y
APPARMOR_ENFORCE=y
CONFIGURE_MODULEJAIL=y
CONFIGURE_CIS_HARDENING=y
CONFIGURE_EGRESS=y
EGRESS_MODE=log
CONFIGURE_TIME_SYNC=y
CREATE_HEALTHSCRIPT=y

# Packages
UNINSTALL_PACKAGES=y
UPDATE_PACKAGES=y
INSTALL_PACKAGES=y

# Services. MySQL and MariaDB are mutually exclusive. MySQL has precedence.
INSTALL_UFW=y
INSTALL_SSH=y
INSTALL_FONTS=y
INSTALL_WEASYPRINT=y
INSTALL_IMAGEMAGICK=y
INSTALL_CPYTHON=y
# One of PYTHON_VERSIONS in the script (3.13 3.14 3.15)
CPYTHON_VERSION=3.14
INSTALL_PYPY=y
INSTALL_NGINX=y
INSTALL_CORAZA=n
INSTALL_VALKEY=y
INSTALL_MYSQL=y
INSTALL_MARIADB=n
INSTALL_POSTGRESQL=y
INSTALL_MOSQUITTO=y
INSTALL_POSTFIX=y
INSTALL_MONIT=y
INSTALL_WEBMIN=n
INSTALL_GRAFANA=y
INSTALL_FORGEJO=y
INSTALL_FAIL2BAN=y
INSTALL_AUDITD=y
INSTALL_IPBLOCK=y
INSTALL_SURICATA=y
INSTALL_WAZUHAGENT=y

# Fonts tuning
INSTALL_MS_FONTS=y

# Let's Encrypt certificate + placeholder site (needs nginx)
#INSTALL_LETSENCRYPT=y
#LETSENCRYPT_DOMAIN=www.example.com
#LETSENCRYPT_EMAIL=admin@example.com
#LETSENCRYPT_STAGING=n
#LETSENCRYPT_DNS_OVERRIDE=n

# MySQL/MariaDB tuning - leave blank to use auto-calculated defaults based on available memory
MYSQL_BUFFER_POOL_MB=
MYSQL_BUFFER_POOL_INSTANCES=
MYSQL_BUFFER_POOL_CHUNK_MB=128
MYSQL_MAX_CONNECTIONS=100
MYSQL_LOG_BUFFER_MB=64
MYSQL_BINLOG_CACHE_MB=16
MYSQL_JOIN_BUFFER_KB=512
MYSQL_SORT_BUFFER_KB=512
MYSQL_READ_BUFFER_KB=128
MYSQL_READ_RND_BUFFER_KB=1024
# Ubuntu 26.04 / MySQL 8.4 only: add mysql_native_password=ON
#MYSQL_NATIVE_AUTH=n
# Additional schemas and users (passwords are always prompted, DB_DROP_EXISTING is never saved)
#CREATE_DB_USERS=y
#DB_EXTRA_COUNT=1
#DB_EXTRA_SCHEMA_1=myapp
#DB_EXTRA_USER_1=myapp
#DB_EXTRA_HOST_1=%
#DB_EXTRA_CHARSET_1=utf8mb4
# Passwords intentionally omitted - will always be prompted:
# MYSQL_PASSWORD=

# PostgreSQL tuning - leave blank to use auto-calculated defaults based on available memory
PG_MAX_CONNECTIONS=100
PG_SHARED_BUFFERS_MB=
PG_WORK_MEM_MB=
PG_EFFECTIVE_CACHE_MB=
PG_MAX_WORKER_PROCESSES=
PG_MAX_PARALLEL_WORKERS=
PG_MAX_PARALLEL_WORKERS_PG=
PG_EFFECTIVE_IO_CONCURRENCY=100
# Password intentionally omitted - will always be prompted:
# PG_PASS=

# Postfix relay-only SMTP
POSTFIX_RELAY_HOST=smtp.example.com
POSTFIX_RELAY_PORT=587
POSTFIX_RELAY_USERNAME=user@example.com
POSTFIX_DOMAIN=example.com
POSTFIX_FROM_ADDRESS=root@example.com
POSTFIX_ROOT_ALIAS=admin@example.com
# Password intentionally omitted - will always be prompted:
# POSTFIX_RELAY_PASSWORD=

# Monit
MONIT_USE_POSTFIX=y
MONIT_MAILSERVER_HOST=smtp.example.com
MONIT_MAILSERVER_PORT=587
MONIT_MAILSERVER_USERNAME=monit@example.com
MONIT_ALERT_SENDER=monit@example.com
MONIT_ALERT_RECIPIENT=admin@example.com
# Passwords intentionally omitted - will always be prompted:
# MONIT_MAILSERVER_PASSWORD=

# Grafana
GRAFANA_USE_POSTFIX=y
GRAFANA_SMTP_ENABLED=true
GRAFANA_SMTP_HOST=smtp.example.com
GRAFANA_SMTP_PORT=587
GRAFANA_SMTP_USER=grafana@example.com
GRAFANA_SMTP_FROM_ADDRESS=grafana@example.com
GRAFANA_SMTP_FROM_NAME=Grafana
GRAFANA_SMTP_EHLO_IDENTITY=example.com
GRAFANA_SMTP_STARTTLS_POLICY=MandatoryStartTLS
# Password intentionally omitted - will always be prompted:
# GRAFANA_SMTP_PASSWORD=

# Forgejo
FORGEJO_DOMAIN=example.com
FORGEJO_PORT=3030
FORGEJO_HTTP_ADDR=127.0.0.1
FORGEJO_USE_POSTFIX=y
FORGEJO_MAILER_ENABLED=true
FORGEJO_SMTP_ADDR=smtp.example.com
FORGEJO_SMTP_PORT=587
FORGEJO_SMTP_FROM=forgejo@example.com
FORGEJO_SMTP_USER=forgejo@example.com
# Password intentionally omitted - will always be prompted:
# FORGEJO_SMTP_PASSWORD=

# Wazuh agent
WAZUH_MANAGER=wazuh.example.com

# Wazuh Server (all optional; see the Wazuh Server section)
INSTALL_WAZUHMANAGER=n
# WAZUH_SERVER_VERSION=4.14
# WAZUH_DASHBOARD_PORT=443
# WAZUH_SERVER_HOLD_PACKAGES=y
# WAZUH_OPEN_AGENT_PORTS=n
# WAZUH_AGENT_ALLOW_FROM=10.0.0.0/24
# WAZUH_INDEXER_HEAP_MB=auto
# WAZUH_ALERTS_SHARDS=1
# WAZUH_ALERTS_RETENTION_DAYS=90
```

> **Note:** Keep the conf file out of public repositories — it contains usernames and hostnames. Passwords are always prompted interactively and never stored in the saved conf file. But if you add them manually they will be considered.


---

## Config Templates

Service configuration files live in `etc/` mirroring the target filesystem layout:

```
etc/
  mysql/mysql.conf.d/mysqld.cnf
  nginx/nginx.conf
  nginx/sites-available/default
  postgresql/postgresql.conf
  postgresql/pg_hba.conf
  postfix/main.cf
  valkey/valkey.conf
  grafana/grafana.ini
  forgejo/app.ini
  monit/monitrc
  monit/conf-available/
  monit/conf-available/password-expiry
  systemd/system/disable-offload.service
  systemd/system/valkey-server.service.d/override.conf
  systemd/system/monit.service.d/socket-group.conf
usr/
  local/bin/check-password-expiry.sh
```

Files containing `%%PLACEHOLDER%%` variables are copied to the target path after all services are installed and substituted with `sed`. Files without placeholders are copied as-is.

### Postfix (`etc/postfix/main.cf`)

| Placeholder | Value                                                     |
|---|-----------------------------------------------------------|
| `%%POSTFIX_RELAY_HOST%%` | SMTP relay hostname or ip                                 |
| `%%POSTFIX_RELAY_PORT%%` | SMTP relay port, e.g. 587                                 |
| `%%POSTFIX_RELAY_USERNAME%%` | Username for SMTP host                                    |
| `%%POSTFIX_RELAY_PASSWORD%%` | Password for POSTFIX_RELAY_USERNAME at POSTFIX_RELAY_HOST |
| `%%POSTFIX_DOMAIN%%` | Mail domain (also written to `/etc/mailname`)             |
| `%%POSTFIX_FROM_ADDRESS%%` | From address                                      |
| `%%POSTFIX_ROOT_ALIAS%%` | Forward local root mail to this address                   |

`sasl_passwd`, `sender_canonical_maps`, `header_check`, and `generic` are written directly by the script using `POSTFIX_FROM_ADDRESS` — no templates needed for these.

### Disable TCP TX Offload (`etc/systemd/system/disable-offload.service`)

| Placeholder | Value |
|---|---|
| `%%PRIMARY_INTERFACE%%` | Auto-detected primary network interface |
| `%%PRIMARY_INTERFACE_UNIT%%` | The same name, `systemd-escape`d for the device unit the service waits for (`BindsTo=`/`After=`) |

### PostgreSQL (`etc/postgresql/postgresql.conf`)

| Placeholder | Value |
|---|---|
| `%%PG_MAX_CONNECTIONS%%` | max_connections |
| `%%PG_SHARED_BUFFERS%%` | shared_buffers (e.g. `256MB`) |
| `%%PG_WORK_MEM%%` | work_mem |
| `%%PG_EFFECTIVE_CACHE_SIZE%%` | effective_cache_size |
| `%%PG_MAX_WORKER_PROCESSES%%` | max_worker_processes |
| `%%PG_MAX_PARALLEL_WORKERS%%` | max_parallel_workers |
| `%%PG_MAX_PARALLEL_WORKERS_PG%%` | max_parallel_workers_per_gather |
| `%%PG_EFFECTIVE_IO_CONCURRENCY%%` | effective_io_concurrency |

A `pg_hba.conf` template is also required at `etc/postgresql/pg_hba.conf`.

### Monit (`etc/monit/monitrc`)

| Placeholder | Value |
|---|---|
| `%%MONIT_HOST_NAME%%` | Automatically set from `hostname -f` |
| `%%MONIT_MAILSERVER_HOST%%` | Mail server hostname (`127.0.0.1` if via Postfix) |
| `%%MONIT_MAILSERVER_PORT%%` | Mail server port (`25` if via Postfix) |
| `%%MONIT_MAILSERVER_USERNAME%%` | Mail server username (line removed if via Postfix) |
| `%%MONIT_MAILSERVER_PASSWORD%%` | Mail server password (line removed if via Postfix) |
| `%%MONIT_ALERT_SENDER%%` | Alert sender address |
| `%%MONIT_ALERT_RECIPIENT%%` | Alert recipient address |

`monitrc` is set to `chmod 600` since it can contain the mail password. The web interface has no password and no TCP port: it is the Unix socket `/run/monit.sock`, which only root and group sudo can open. From your computer: `ssh -L 12812:/run/monit.sock <admin>@<server>`, then http://127.0.0.1:12812.

**Why Monit is in group sudo** (`etc/systemd/system/monit.service.d/socket-group.conf`): Ubuntu's `monit.service` takes the `CAP_CHOWN` capability away from Monit, so although it runs as root it can only give the socket to a group it belongs to. Without the drop-in, Monit logs `Could not change unix socket gid -- Operation not permitted` and keeps running without the web interface, `monit status` and `monit summary`.

- **Little is added:** Monit already runs as root, and the unit's `NoNewPrivileges` keeps it, and anything it starts, from using `sudo`.
- **The alternative is broader:** with `CAP_CHOWN` Monit could change the owner of every file it can write to.
- **Access is unchanged:** root and group sudo only, who are full admins anyway. No network port, and no password to store.
- **Rule for your own checks:** start services with `systemctl`. What Monit starts directly inherits the group and could open the socket; what systemd starts does not. Only short root-owned scripts (such as `reboot-required-check`) may be run directly.
- **Limit:** the socket does not tell Monit which admin used it, so its log cannot name them. Give each admin their own login.

Step 48 checks the socket after restarting Monit and warns when it is missing or has other permissions, because neither `monit -t` nor `systemctl status` shows this.

### Valkey (`etc/valkey/valkey.conf`)

| Placeholder | Value |
|---|---|
| `%%VALKEY_SAVE%%` | `VALKEY_SAVE`: `none` (default, never written to disk) or save points such as `3600 1 300 100 60 10000` |
| `%%VALKEY_MAXMEMORY%%` | `VALKEY_MAXMEMORY`, default `100mb` |
| `%%VALKEY_POLICY%%` | `VALKEY_POLICY`, what to drop when the memory is full, default `allkeys-lru` |

The three are not asked; set them in the conf file. The password is in its own file, `/etc/valkey/valkey-auth.conf`; Valkey does not start without it.

### Grafana (`etc/grafana/grafana.ini`)

| Placeholder | Value |
|---|---|
| `%%GRAFANA_RANDOM_SECRET%%` | Auto-generated random secret key |
| `%%GRAFANA_SMTP_ENABLED%%` | `true` or `false` |
| `%%GRAFANA_SMTP_HOST%%` | SMTP host (`localhost` if via Postfix) |
| `%%GRAFANA_SMTP_PORT%%` | SMTP port (`25` if via Postfix) |
| `%%GRAFANA_SMTP_USER%%` | SMTP username (empty if via Postfix) |
| `%%GRAFANA_SMTP_PASSWORD%%` | SMTP password (empty if via Postfix) |
| `%%GRAFANA_SMTP_FROM_ADDRESS%%` | From address |
| `%%GRAFANA_SMTP_FROM_NAME%%` | From name |
| `%%GRAFANA_SMTP_EHLO_IDENTITY%%` | EHLO identity (empty if via Postfix) |
| `%%GRAFANA_SMTP_STARTTLS_POLICY%%` | `NoConfig` if via Postfix, else `MandatoryStartTLS` |

### Password Expiry Check (`usr/local/bin/check-password-expiry.sh`)

| Placeholder | Value |
|---|---|
| `%%USER_SUDO_USER_USERNAME%%` | Sudo username — substituted at install time |

Called by Monit to alert when the sudo user's password is approaching expiry. Alerts at 30, 20, 10, and 5 days remaining. Exits 0 (OK) if the password is set to never expire.

### Forgejo (`etc/forgejo/app.ini`)

| Placeholder                  | Value                                               |
|------------------------------|-----------------------------------------------------|
| `%%FORGEJO_DOMAIN%%`         | Domain name or IP (defaults to server's primary IP) |
| `%%FORGEJO_HTTP_ADDR%%`      | Listen address (`FORGEJO_HTTP_ADDR`, prompted; default `127.0.0.1` = SSH tunnel or local reverse proxy only, `0.0.0.0` = all interfaces) |
| `%%FORGEJO_PORT%%`           | HTTP port (3000, or 3030 if Grafana also installed) |
| `%%FORGEJO_MAILER_ENABLED%%` | `true` or `false`                                   |
| `%%FORGEJO_SMTP_ADDR%%`      | SMTP host (empty if via Postfix)                    |
| `%%FORGEJO_SMTP_PORT%%`      | SMTP port (empty if via Postfix)                    |
| `%%FORGEJO_SMTP_FROM%%`      | From address                                        |
| `%%FORGEJO_SMTP_USER%%`      | SMTP username (empty if via Postfix)                |
| `%%FORGEJO_SMTP_PASSWORD%%`  | SMTP password (empty if via Postfix)                |
| `%%FORGEJO_DB_TYPE%%`        | sqlite3/mysql/postgres. Default is sqlite3          |
| `%%FORGEJO_DB_NAME%%`        | Database name (empty for sqlite3)                   |
| `%%FORGEJO_DB_USER%%`        | Database username (empty for sqlite3)               |
| `%%FORGEJO_DB_PASSWORD%%`    | Database password (empty for sqlite3)               |
| `%%FORGEJO_DB_HOST%%`        | Database host (empty for sqlite3)                   |
| `%%FORGEJO_SECRET_KEY%%`, `%%FORGEJO_INTERNAL_TOKEN%%` | Generated per install, a separate random value each |
| `%%FORGEJO_LFS_JWT_SECRET%%`, `%%FORGEJO_JWT_SECRET%%` | Generated per install: 32 random bytes as unpadded base64url, the format Forgejo requires |

The template turns off self-registration (`DISABLE_REGISTRATION = true`; the admin account is created by the script, further accounts by the admin), requires a login to see anything (`REQUIRE_SIGNIN_VIEW = true`), keeps e-mail addresses private by default and disables OpenID sign-in and sign-up. If a placeholder is still in `app.ini` after substitution, Forgejo is stopped instead of started.

---

## Clone Script

`ubuntu_clone_server.sh` runs on the **target** server and copies a web app from a **source** server over SSH (key login only, no passwords). Every part is optional. All questions and read-only checks come first, a summary is printed, and nothing changes until you confirm.

```bash
sudo ./ubuntu_clone_server.sh [ubuntu_clone_server.conf]
```

**Config files.** Like the provisioning script, it reads answers from a `.conf` file and writes them back:

| File | Written when |
|------|--------------|
| `clone_<timestamp>.conf` | You confirm the printed summary, before anything is changed |
| `clone_debug.conf` | The script stops for any reason other than Ctrl-C: a failed check (for example "Cannot connect to MySQL", "Target path in use", a login that does not work), a failed command, `kill` or a closed terminal. Run `sudo bash ubuntu_clone_server.sh clone_debug.conf` to continue with the same answers once the problem is fixed |
| `clone_aborted.conf` | You press Ctrl-C |

`ubuntu_clone_server.conf` is a documented sample with every variable. Anything missing from the file is asked interactively; passwords, the cron lines and the "overwrite existing files" confirmations are never saved and are always asked. Saved files are mode 600 and handed to the user who ran `sudo`. A config file is run as root, so the script refuses one that is not owned by root or the `sudo` user, or that is writable by group or others.

| Part | What it asks | What it does |
|------|--------------|--------------|
| SSH | Source IP, port, username, key file | Under `sudo` the script runs as root, so the key of the user who ran `sudo` (`~/.ssh/id_ed25519`, `id_ecdsa` or `id_rsa`) is offered as the default; `none` uses root's own keys. Passphrase-protected keys only work through an ssh-agent (`sudo --preserve-env=SSH_AUTH_SOCK`). An unknown host key is shown as a fingerprint and must be confirmed before it is trusted (kept in root's `known_hosts`) |
| Web app | Source domain, app path, gunicorn service file, nginx config (all prefilled from the domain), workers, target domain (default: the source domain), target path, then **each top-level subdirectory of the app path** (copy yes/no, default no, with its size) and whether the others are created empty | `rsync` of only the chosen subdirectories plus files directly in the app path (no `--delete`; `log/` contents, `*.sock`, `*.pid` never copied; a subdirectory that appears on the source later is not copied), virtualenv paths and symlinks rewritten, the source path, domain (`datatest.ternary.energy`) and name (`datatest_ternary_energy`) replaced by the target's in the text files of the copied directories (skipped for venv, `.git`, `node_modules`, `__pycache__`, `log`, binary files and files over 50 MB; skipped entirely when the target domain equals the source domain), files named after the old service renamed, optionally the virtualenv built here from `server/requirements.txt` (`requirements_project.txt` and `constraints.txt` if present) with the system `python3` or `--python 3.14` / `PYTHON_VERSION=3.14`, plus the `venv/bin/<service name>` link to `gunicorn` (only offered when the service's program is in a directory that is not copied and does not exist yet), converted service installed and enabled, converted nginx site installed |
| Let's Encrypt | Contact email, staging yes/no | The copied nginx config references a certificate that does not exist yet, so a temporary HTTP-only site is enabled first, `certbot certonly --nginx` issues the certificate, then the converted config replaces it. If nginx rejects the converted config the temporary site is restored |
| MySQL | The local MySQL root password if root cannot log in over the socket (the provisioning script sets one; asked up to 3 times, kept only in a mode-600 temp file, never saved), source schema/user/password, target schema/user/password | Dumps over SSH (password sent through a temporary option file, never on a command line), creates the schema with the source charset and a user with privileges on that schema only, imports. An existing target user's password is never changed |
| Cron | Source cron user, target cron user | Each line of the source crontab is shown with its converted version and needs a `y`; accepted lines are appended to the target user's crontab (existing crontab backed up, duplicates skipped) |

If nginx or MySQL/MariaDB is installed but not running, the script asks whether to enable it at boot and start it now (default yes) instead of aborting; answering no, or a service that will not start, still aborts before anything is cloned. A server that is running but refuses root's socket login, or one that is not installed, aborts with a message.

Replacements in service, nginx and cron text are literal and applied in one pass: source path, source domain, source service name (dots and dashes become `_`), and the `<first label>_gunicorn_app` upstream name.

If the service starts a program inside a directory you chose not to copy (typically `venv/`), that program must already exist on the target: the script checks this before changing anything and, if it is missing, stops and prints the commands to create the virtualenv (`python3 -m venv`, `pip install gunicorn gevent ...`). Such a pre-made directory is left untouched and does not trigger the "target path already contains files" confirmation.

Not done automatically: database settings inside the copied app (the script lists files that mention the source schema, user or password), DNS, firewall rules, and credentials embedded in cron jobs. Replaced files are backed up to `/root/clone_backup_<timestamp>/`.

---

## Backup Script

`ubuntu_backup_config.sh` captures a full snapshot of service configs, users, SSH keys, cron jobs, systemd overrides, APT sources and GPG keys, Let's Encrypt certificates, and the Grafana and Forgejo databases.

```bash
sudo ./ubuntu_backup_config.sh [identifier]
```

If no argument is supplied, the server's IP address is used as the identifier. Output is a timestamped tarball in the current directory:

```
ubuntu_config_<identifier>_<date>.tar.gz
```

The provisioning script calls this automatically twice:

1. **Before prompting** — baseline snapshot of the machine as found
2. **After prompting, before applying** — snapshot taken immediately after the operator confirms the printed configuration, before any changes are made

---

## Health Check

After provisioning, a custom health check script is generated at:

```
/usr/local/sbin/ubuntu_health_check.sh
```

Run it any time (as root) to get a colour-coded status report covering:

- SSH configuration
- Swap and disk usage
- Memory usage
- Reboot required: the reboot-required flag, a newer installed kernel than the running one (also after a reboot that booted the old kernel again, with a hint to check the GRUB default), removed modules of the running kernel, and pending kernel/microcode updates according to needrestart
- TCP transmit offloading status
- Failed systemd units
- Recent failed SSH logins
- Password expiry for root and every login account: sudo or not, the expiry date and days left, when an expired password locks the account, accounts without a password (SSH key only), accounts that must change their password at the next login, empty passwords, and account expiry dates
- Pending package updates
- Service status for all installed services (including whether the Coraza module still matches nginx, and its mode)
- Installed service versions: for each installed service, the package version and the date and time it was last installed or updated (from `/var/log/dpkg.log*`); Forgejo and LiveKit show their binary version and install time
- AppArmor profile status per service
- Recent AppArmor denials
- Port usage with UFW allow/block status
- **Smoke tests** — HTTP connectivity checks for Nginx, Grafana, Forgejo, Monit, and Webmin; database connection tests for MySQL/MariaDB (via a passwordless `healthcheck` user), PostgreSQL, and Valkey; and a Mosquitto pub/sub test
- **Wazuh Server** (only shown when a server component is installed) — see [Wazuh Server](#wazuh-server)

```bash
sudo ubuntu_health_check.sh
sudo ubuntu_health_check.sh --json    # the same checks as one JSON document, e.g. for a dashboard
```

`--json` needs `jq`, never prompts and never changes anything. The fields, the exit codes and how to feed a dashboard are in [howto/howto-healthscript.md](howto/howto-healthscript.md#json-output).

---

## Time synchronisation

Step 9c installs chrony where it is missing (24.04, and servers upgraded from it) and keeps Ubuntu's time servers:

| | Sources | Authenticated (NTS) |
|---|---|---|
| 24.04 | up to 8, from two pools | no |
| 26.04 | 5 | yes |

- **Outbound ports:** UDP 123, and TCP 4460 for NTS. UFW allows both; a provider's firewall may not. The script never switches to unauthenticated time by itself: it prints a warning.
- **Fewer than 3 sources configured** (your own `/etc/chrony`): `minsources 2` is not set, with a warning.
- **Skipped** in containers (the host sets the clock) and where `ntpsec`, `ntp`, `openntpd` or `ntpd-rs` is installed.
- **The health check** warns about timesyncd, fewer than 3 usable sources, and a source chrony rejects as wrong.

A conf file for only this step, other time servers, serving time to a local network and troubleshooting:
[howto/howto-time-servers.md](howto/howto-time-servers.md).

---

## Outbound limits

A compromised service — the web app, Grafana, Forgejo, a database — usually tries to download tools, open a shell to an outside machine, or send data out. `egress-limits` stops that for the service users: each may only connect to the hosts and ports listed for it in `/etc/egress-limits.conf`. The rules go into their own nftables table (`inet egress_limits`, separate from ufw, inbound rules untouched). They're loaded at boot before the network comes up, and refreshed daily because host names are looked up again.

```
mode log                                   # or: enforce

postfix     smtp.example.com      587      # mail relay
wazuh       wazuh.example.com     1514,1515
www-data    -                              # only this server
example     api.example.com       443      # the web app calls an API
grafana     db.internal           3306     # a data source on another host
```

- **Always allowed:** loopback (local MySQL/PostgreSQL/Valkey, DNS through 127.0.0.53), the server's own addresses, and replies on connections made *to* the server, so web, SSH and mail keep answering.
- **Everything else for a listed user** is rejected at once and logged as `egress-limits: … UID=<n>` (at most 10 lines a minute). In `log` mode it's only logged.
- **Never list `_chrony` or `systemd-timesync`:** only TCP destinations can be allowed, so listing them blocks the time itself (UDP 123).
- **Not limited:** users that aren't listed, e.g. root, `_apt` (updates), `systemd-timesync`/`_chrony`, `livekit` (media to clients), and `wazuh` on a Wazuh server.
- **Host names** are resolved when the rules are built. If a lookup fails later, the last known addresses are kept; a name that never resolved allows nothing.

**What the provisioner does** (step 49c, `CONFIGURE_EGRESS=y`):
- **Writes a starting config** from what is installed. Every service user that exists is listed. The mail relay comes from Postfix's `relayhost` and the Wazuh manager from `ossec.conf`; everything else gets only this server.
- **Keeps an existing `/etc/egress-limits.conf`** as it is.
- **Starts in `EGRESS_MODE`.** `log` is the default because it can't know what your web apps, nginx proxies or Grafana data sources connect to.

**Rolling out:**
1. Run in `log` mode for a while: `sudo egress-limits status`, or the health check's "Outbound limits" section, shows what would be blocked.
2. Add the legitimate destinations to `/etc/egress-limits.conf`.
3. Set `mode enforce`, then run `sudo egress-limits apply`.

**Things to watch:**
- **pip:** the web app user needs PyPI (`pypi.org,files.pythonhosted.org 443`, both on a shared CDN) unless packages are fetched by another user and installed offline. The Ternary setup's `install.sh` does that: fetched as `nobody`, installed with `PIP_NO_INDEX`.
- **Postfix without a relay** delivers to any mail server on port 25, which a host list can't express, so it's left unlimited.

```bash
sudo egress-limits status                          # loaded rules with counters, last blocked connections
sudo egress-limits check                           # build and test /etc/egress-limits.conf, change nothing
sudo egress-limits apply                           # load it (atomically)
journalctl -k -g 'egress-limits: ' --since today   # blocked connections; UID= is the user (getent passwd <n>)
```

## Notes

- **CIS Level 1 hardening:** applies a broad set of CIS benchmark controls in a single optional step (`CONFIGURE_CIS_HARDENING`). Controls are applied idempotently — safe to re-run. File integrity monitoring uses AIDE unless Wazuh is installed or selected, in which case Wazuh FIM is used instead (real-time via inotify, feeding into the Wazuh dashboard). A Monit check for sudo user password expiry is added when both Monit and a sudo user are configured — alerts are sent at 30, 20, 10, and 5 days remaining. Postfix is set to `inet_interfaces = loopback-only` regardless of the value in `main.cf` to satisfy the CIS "Disable Postfix Network Listening" control.
- **Let's Encrypt certificate and placeholder site (nginx):** if nginx is installed or being installed, the script can get a certificate for a domain you give (and a contact email). The domain must already resolve to this server; if it does not, you are asked whether to try anyway (behind NAT or a proxy), otherwise the step is skipped. The script writes a temporary HTTP-only site, runs `certbot certonly --nginx`, then replaces it with `/etc/nginx/sites-available/<domain>`: port 80 only redirects (301) to https, port 443 serves a placeholder page from `/var/www/<domain>`. It also opens 80/443 in UFW if UFW is active, enables `certbot.timer` and runs `certbot renew --dry-run`. An existing site file of that name that this script did not write is never overwritten, and if the certificate request fails the temporary site is removed again. `LETSENCRYPT_STAGING=y` uses the Let's Encrypt test server (browsers will not trust it). HSTS is not set.
- **mysql_native_password (Ubuntu 26.04 only):** MySQL 8.4 disables the `mysql_native_password` plugin. On 26.04 the script asks whether to enable it; if yes it writes `/etc/mysql/mysql.conf.d/zz-mysql-native-password.cnf` (`[mysqld]` / `mysql_native_password=ON`), restarts MySQL and checks the variable is `ON`; if the server does not come back the file is removed again. It is only applied to MySQL 8.4 (an unknown option stops MySQL 8.0 from starting; the plugin is gone in 9.0) and never to MariaDB. When active, the extra users below are created `IDENTIFIED WITH mysql_native_password`.
- **Additional databases and users (MySQL and MariaDB):** the script can create any number of schema/user pairs (schema, user, host - default `%`, character set - default `utf8mb4`, password - min. 8 characters, never saved to the `.conf`). For each pair it creates the user and schema, grants the user table/view/routine privileges on that schema plus the global `RELOAD`, and gives `root@localhost` `ALL PRIVILEGES ... WITH GRANT OPTION` on it. Existing schemas and users are kept unchanged unless you answer `y` to the drop question (default `n`, not saved to the `.conf`), in which case they are dropped and recreated. Reserved names (`mysql`, `sys`, `information_schema`, `performance_schema`, `test`, `root`, `healthcheck`, `debian-sys-maint`, `mysql.*`, `mariadb.sys`) are rejected, as are duplicate schemas or `user@host` pairs. An entry with a missing or invalid value is skipped, not guessed. With `bind-address = 127.0.0.1` a host of `%` is still only reachable from this machine (including SSH tunnels).
- **MySQL / MariaDB root logins:** root gets the same password for `localhost` and for `127.0.0.1`. `skip-name-resolve` is set in the shipped config, so a TCP login from `127.0.0.1` (an SSH tunnel to port 3306, MySQL Workbench) does not match `root@localhost`. Both accounts are loopback-only; every other `root@<host>` is removed. The `127.0.0.1` account is not changed if you later change root's password, so change both (`ALTER USER ... @'localhost'` and `@'127.0.0.1'`). IPv6 loopback (`::1`) is not added.
- **MySQL / MariaDB health check user:** a passwordless `healthcheck@localhost` user with SELECT-only access is created during installation. The health check script uses this user for connection tests — no root credentials are stored anywhere in the health check script.
- **curl and IPv6:** on Ubuntu 26.04, curl prefers IPv6 when connecting to `localhost`. The health check smoke tests use `curl -4` to force IPv4, ensuring consistent behaviour regardless of how `localhost` resolves on the system.
- **Idempotent-friendly:** the script detects already-installed services and prompts to `reinstall` rather than blindly overwriting. On re-runs, services that were skipped keep their config. A full run restarts every installed service at the end; a targeted run (`INSTALL_DEFAULT=n`) only the selected ones.
- **`INSTALL_DEFAULT`:** set this in the conf file to apply a default `y` or `n` to all `INSTALL_` and `CONFIGURE_` variables not explicitly set. Useful for targeted re-runs — e.g. `INSTALL_DEFAULT=n` with `INSTALL_POSTFIX=y` to update only Postfix. With `n` the script only asks for what the selected services still need (passwords, missing settings) and for the final confirmation:
  - The hostname is not changed, no users are created, and there is no question about Let's Encrypt or about reinstalling Python because `venv` or `pipx` is missing.
  - Packages excluded from unattended upgrades or pinned stay as they are. `EXCLUDE_UNATTENDED=n` / `PIN_PACKAGES=n` in the conf file clears them; `y` asks per service.
  - Only the selected services are restarted, plus Monit, which has to learn the checksums of reinstalled programs. The script lists the ones it left running.
  - No other packages are removed: `apt autoremove` and purging the configuration of removed packages only happen in a full run.
  - Exception: SSH, nginx, CIS hardening and egress-limits build their config from the user names. If one of them is selected, the web app, backup and emergency user questions are still asked unless the conf file answers them (`USER_CREATE_APP_USER`, `USER_CREATE_BACKUP_USER`, `USER_CREATE_EMERGENCY_USER` and the names), because a user left out can lose its access.
  - A question is also still asked when the conf file has its value but not the answer, e.g. `NEW_HOSTNAME` without `CHANGE_HOSTNAME`.
- **SSH lockout prevention:** if you choose to harden SSH, the script requires a valid public key before proceeding — it will abort rather than risk locking you out. Every SSH restart is preceded by `sshd -t`; if the config is rejected, sshd is not restarted and the script stops.
- **Reboot detection:** `/var/run/reboot-required` alone is not reliable. Only `update-notifier-common`'s kernel hook writes it, and that package is missing on minimized installs (the script now installs it with the recommended tools). The flag is also gone after any reboot, even one that booted the old kernel again. The health check, the Monit `reboot-required` check and `upgrade-held-packages` therefore also compare the running kernel (`uname -r`) with the newest installed kernel of the same flavour, and ask needrestart. Unattended-upgrades' automatic reboot still only looks at the flag, so `utils/update_server_config.sh` offers to install `update-notifier-common` when you turn automatic reboot on.
- **SSH settings:** besides key-only login, the hardened drop-in sets `ClientAliveInterval 300` with `ClientAliveCountMax 2` (dead sessions are dropped after about 10 minutes; `TCPKeepAlive no` is intended, the client-alive messages replace it), `KbdInteractiveAuthentication no` (the current name for `ChallengeResponseAuthentication`), `AllowAgentForwarding no` and `PermitTunnel no`. `AllowTcpForwarding local` and `AllowStreamLocalForwarding local` allow SSH tunnels to the server (`ssh -L`: MySQL, Forgejo, the Monit socket) but not from the server back out (`ssh -R`).
- **Config test and rollback:** before step 48 copies any config, `/etc/nginx`, `/etc/mysql` and `/etc/monit` are copied to `/root/config-backup/provision_<timestamp>/` (mode 700). Before the services are restarted, `nginx -t`, `mysqld --validate-config` and `monit -t` are run; a failing service gets its folder restored from that copy and is not restarted, so it keeps running on its previous config. MariaDB, Valkey and the other services have no reliable offline test and are restarted as before.
- **nginx catch-all site:** `etc/nginx/sites-available/default` replaces the package's default site. Requests whose Host / SNI is not one of the server's `server_name`s get no answer: port 80 closes the connection (`return 444`), port 443 refuses the TLS handshake (`ssl_reject_handshake`), so scanners never see `/var/www/html` or the certificate of your first TLS site. Its `[::]` listeners are removed when IPv6 is disabled. The health check expects these closed connections and tests each enabled Let's Encrypt site by its own name.
- **Valkey:** `valkey-server.service.d/override.conf` removes the packaged unit's write access to `/etc/valkey` (`ReadWriteDirectories=-/etc/valkey`, only needed for cluster mode), so a client with the password cannot use `CONFIG SET dir` / `CONFIG REWRITE` to change `valkey.conf` or `valkey-auth.conf`. Data, log and runtime folders stay writable.
- **Postfix:** configured as relay-only (`inet_interfaces = 127.0.0.1`). Does not accept external mail. Rewrites all outgoing sender addresses to `POSTFIX_FROM_ADDRESS` via `sender_canonical_maps`, `header_check`, and `generic`. SASL credentials are written to `sasl_passwd`, hashed with `postmap`, and the plaintext file is deleted immediately. `mydestination` is set to localhost only — the mail domain must not appear there or Postfix will try to deliver locally instead of relaying.
- **Monit / Grafana / Forgejo:** if Postfix is installed, each service is offered the option to route mail through it (`localhost:25`) instead of providing individual SMTP credentials.
- **AppArmor:** enabled and set to enforce mode for profiles that exist on disk (`mysqld`, `rsyslogd`, `mosquitto` on Ubuntu 26.04). Services without profiles (`nginx`, `postgresql`, `postfix`, `grafana`, `forgejo`) are set to complain mode automatically so `aa-logprof` can build profiles from real usage. Run `sudo aa-logprof` after normal use, then `sudo aa-enforce` to activate.
- **Ubuntu Pro:** if the server is not attached to Ubuntu Pro, background Pro services (`ubuntu-pro-esm-cache`, `ubuntu-pro-apt-news`) are disabled to prevent AppArmor noise and unnecessary resource use.
- **TCP TX offloading:** disabled via a systemd oneshot service on the primary interface. Resolves edge cases where high dashboard load in Grafana causes CPU spikes from software checksumming.
- **smartmontools:** only installed on bare metal (`systemd-detect-virt` returns `none`). Skipped silently on virtual machines.
- **Wazuh Agent:** requires a Wazuh Manager, either an existing one or the Wazuh Server installed by this script. The agent is configured to forward Suricata (`eve.json`) and auditd logs to the manager automatically.
- **Forgejo & Grafana:** if both are installed, Forgejo is shifted to port 3030 to avoid a conflict. On re-runs, the port is read from `/etc/forgejo/app.ini` if not set in the conf file.
- **PostgreSQL version** is pinned to 18 (configurable via `PG_VERSION` in the conf file or at the top of the script).
- **MySQL and PostgreSQL tuning** values are auto-calculated from available RAM and CPU at runtime if left blank in the conf file. `work_mem` is calculated as 25% of RAM divided by `max_connections`, floored at 4MB and capped at 16MB, since it is allocated per sort/hash operation and multiplies under concurrent load.
- **File limits:** `nofile` and `nproc` are set via a drop-in in `limits.d`. Note these only apply to PAM-authenticated sessions — systemd services use their own `LimitNOFILE` directives in their unit files.
- **Python venvs:** `setuptools` and `wheel` are not installed at the system level. Install them per-project inside a venv, e.g. `python3.15 -m venv /path/to/venv && pip install setuptools wheel`.
- **PyPy:** installed to `/opt` and symlinked into `/usr/local/bin`. The latest PyPy release for the Python version in `PYPY_FALLBACK_VERSION` (currently 3.12) is fetched dynamically at install time, with that version as the fallback if the fetch fails. To move to a new PyPy line, only `PYPY_FALLBACK_VERSION` needs changing (in the script, `ubuntu_provision.conf` and `utils/upgrade_pypy.sh`). Older .conf files with `INSTALL_PYPY311` still work.
- **Webmin:** not recommended. It adds little over SSH, leaks memory and needs frequent restarts; Monit takes care of that, but each restart is an alert. If you do install it, it comes from the official `webmin-setup-repo.sh` script, which handles GPG keys and repo configuration automatically.

## Updating settings on existing servers

`utils/update_server_config.sh` brings a server that was provisioned earlier up to today's settings without re-running the whole provisioning script. It asks for each section (or name them: `ssh`, `updates`), shows the current values, and pressing Enter keeps a value. Before anything is written it shows a diff and asks for confirmation. Every file it changes is first copied to `/root/config-backup/update_config_<time>/`, and a failed test puts the backup back.

```bash
sudo ./utils/update_server_config.sh --dry-run        # show what would change, change nothing
sudo ./utils/update_server_config.sh ssh              # SSH only
sudo ./utils/update_server_config.sh updates          # automatic updates only
sudo ./utils/update_server_config.sh ssh --rollback-minutes 10
```

Step-by-step guide: [howto/howto-upgrade-config.md](howto/howto-upgrade-config.md).

**SSH** rewrites the hardened drop-in (`/etc/ssh/sshd_config.d/01-<user>-hardened.conf`) with the settings from provisioning step 11, plus the CIS ciphers, MACs, KEX, `LogLevel` and login banner if you choose them (the default follows what the file has now). Directives the scripts do not manage (a `Port`, say) and `Match` blocks are kept. It refuses and changes nothing when the change could lock you out:

- AllowUsers would be empty, names a user that does not exist, or leaves out the admin user or the user running `sudo`
- the admin user is not in the `sudo` group, or has no public key that sshd would accept (checked with `ssh-keygen`, including the file permissions that `StrictModes` requires)
- the current config already fails `sshd -t`, there is more than one `*-hardened.conf`, or systemd cannot create the rollback timer

**Servers provisioned by older versions** have the hardened settings in `/etc/ssh/sshd_config` itself, above the `Include /etc/ssh/sshd_config.d/*.conf` line. sshd uses the first value it reads for each setting, so those lines would silently override the drop-in. The script lists them and asks to move them. If you agree, it comments them out in `sshd_config` with a `# [moved to 01-<user>-hardened.conf <time>]` tag; nothing is deleted, and `sshd_config` is backed up and rolled back with the drop-in. Their values carry over: the current `AllowUsers` (read from `sshd -T`, so every user allowed today stays allowed) and `UsePAM`. If `UsePAM` is `no` today, you are asked whether to switch to the current `yes`. The default is to keep `no`. Switching is refused when the admin account is expired or its password is past the inactivity period, because PAM would then refuse that login, and other users in that state are named. Obsolete `Protocol 2` and `ChallengeResponseAuthentication` lines are commented out as well. Lines below the `Include` are overridden by the drop-in and are left alone. If you decline, or `sshd_config` has no `Include` line, nothing is changed.

Once the new drop-in passes `sshd -t` and the effective config (`sshd -T`) still lets the admin in, sshd is reloaded. Existing sessions stay open. A systemd timer then restores the previous config after 5 minutes (`--rollback-minutes`, 2-30) unless you open a **new** terminal, log in, and type `yes` in the original one. If your session is cut off, the timer still restores the old config. Afterwards every managed setting is compared with what sshd actually uses (`sshd -T`). The script warns for each one that another file overrides, for example a `PasswordAuthentication yes` that sshd reads first.

**Automatic updates** sets:

- whether updates are installed automatically (`APT::Periodic::Update-Package-Lists` and `Unattended-Upgrade`)
- the hours of the `apt-get update` timer (twice a day, 12 hours apart) and the `apt-get upgrade` timer, in the same format as provisioning step 15 and `utils/set_update_daily_hour.sh`
- the timezone those hours are in
- automatic reboot when an upgrade needs one, and at what time
- needrestart's automatic mode

The apt values go to `/etc/apt/apt.conf.d/51unattended-upgrades-settings`, which is read after `20auto-upgrades` and `50unattended-upgrades`. After writing, the script checks that apt actually shows the new value: if a later file overrides it, the change is undone and that file is named. The timers are restarted and checked. If they don't come up, the previous schedule is restored. needrestart's setting goes to `/etc/needrestart/conf.d/50-update-server-config.conf` and is syntax-checked. Excluding or pinning packages is done by re-running the provisioning script (see below).

## Excluding services from upgrades

Servers that run round the clock cannot let the daily timer upgrade a database or web server in the middle of use. The script asks two questions, and for each one answered `y` it asks per service (Nginx, Valkey, MySQL/MariaDB, PostgreSQL, Grafana) that is installed or selected:

| Question | Variables | Daily unattended upgrade | Manual `apt update && apt upgrade` |
|---|---|---|---|
| Do you want to exclude packages from automatic (unattended) upgrades? | `EXCLUDE_UNATTENDED`, `EXCLUDE_UNATTENDED_NGINX`, `_VALKEY`, `_MYSQL`, `_MARIADB`, `_POSTGRESQL`, `_GRAFANA` | skipped | **upgraded** |
| Do you want to exclude packages from manual upgrades (pin)? | `PIN_PACKAGES`, `HOLD_NGINX`, `HOLD_VALKEY`, `HOLD_MYSQL`, `HOLD_MARIADB`, `HOLD_POSTGRESQL`, `HOLD_GRAFANA` | skipped | skipped (use `sudo upgrade-held-packages`) |

Pressing Enter keeps the current state, so a re-run does not silently change anything. Answering `n` for a service, or `n` to the overall question, takes it off the list or lifts its hold, and says so.

- Unattended exclusions go to `/etc/apt/apt.conf.d/52unattended-upgrades-provision` as `Unattended-Upgrade::Package-Blacklist` patterns (regexes matched at the start of the package name). They cover the server, client and modules/extensions: `nginx`, `libnginx-mod-`; `valkey`; `mysql-server`, `mysql-client`; `mariadb-server`, `mariadb-client`; `postgresql$`, `postgresql-[0-9]`, `postgresql-client-[0-9]`; `grafana`. Shared packages such as `mysql-common` and `postgresql-common` are left out. The file is checked with `apt-config` before it is installed, and is removed when nothing is excluded. Check the effect with `sudo unattended-upgrade --dry-run --debug 2>&1 | grep -i blacklist`.
- All packages that make up the service are held with `apt-mark hold` (server, client, nginx modules, PostgreSQL extensions), because a held server with an upgraded module breaks. Shared infrastructure such as `postgresql-common` is not held.
- **Excluded and held packages also miss security fixes.** To make sure that is never overlooked, `/usr/local/sbin/held-package-updates` runs after every `apt-get update` (a drop-in on `apt-daily.service`) and mails `HELD_UPDATE_MAIL_TO` when a held or excluded package has a newer version, listing each group with its upgrade command. Updates from a `-security` pocket are marked `[SECURITY]` and put in the subject. The mail is repeated every `HELD_UPDATE_REMINDER_DAYS` days (default 7; 0 = only for new versions) until the package is upgraded. It also covers the Wazuh packages the script holds. If sending fails it is retried on the next run; without a valid address nothing is sent and the log says so.
- To upgrade: warn the users, then `sudo upgrade-held-packages` (everything with an update, after a confirmation) or `sudo upgrade-held-packages nginx` (packages whose name contains `nginx`, with their companions). It lifts the hold, upgrades, and puts the hold back even when the upgrade fails.
- Preview the mail with `sudo held-package-updates --dry-run`. The health check lists the unattended-upgrades exclusion patterns with the installed packages they match, every pinned (held) package, the update status of each, and whether the notice mail is configured.
- Re-running the provisioning script on a server where a held package has an update available may print an apt error for that package: apt will not upgrade it while it is held. This is expected and does not stop the script.
- Configuration is in `/etc/held-package-updates.conf`; the notifier needs the `mail` command (installed with Postfix).

---

## LiveKit

Self-hosted WebRTC media server (SFU) with its own TURN server, for video calls from a web app. Install it on a
**dedicated server**: it opens a UDP port range to the internet and, with TURN/TLS, takes over port 443 routing.
Answer `y` to "LiveKit" (needs nginx) or set `INSTALL_LIVEKIT=y` and the `LIVEKIT_*` values in the .conf.

What step 48c does:

- Downloads `livekit-server` from the GitHub release and installs it **only** when the archive's SHA-256 is listed in
  the release's checksum file (latest version, or `LIVEKIT_FALLBACK_VERSION` when GitHub cannot be asked).
- Runs it as the unprivileged `livekit` user under a hardened systemd unit; config in `/etc/livekit/livekit.yaml`,
  API key and secret in `/etc/livekit/keys.yaml` (root:livekit 0640). The key is kept on re-runs; the secret is never
  printed or logged. `LIVEKIT_ROTATE_KEYS=y` makes a new pair (never saved to a .conf).
- Signalling and the server API listen on 127.0.0.1:7880 only. nginx serves `wss://LIVEKIT_DOMAIN` on 443 with a
  Let's Encrypt certificate (webroot, renewed by `certbot.timer`, nginx reloaded by a deploy hook).
- `/twirp/` (server API) is denied by nginx unless the caller is in `LIVEKIT_API_ALLOW_FROM` (`none` = nobody).
  Access tokens need no API call, so most web apps can leave this at `none`.
- `node_ip` is set to `LIVEKIT_NODE_IP`, so LiveKit makes no STUN lookup to a third-party server at start-up.
- Optional webhook (`LIVEKIT_WEBHOOK_URL`, https only) for room and participant events, signed with the API key.
- UFW: 80, 443, 7881/tcp, the media range and 3478/udp.
- Monit check and health-check entries.

**TURN/TLS on 443** (`LIVEKIT_TURN_TLS=y`): LiveKit always tells clients `turns:LIVEKIT_TURN_DOMAIN:443`. nginx's stream
module owns 443 and routes by SNI: the TURN domain goes to a TLS terminator on 127.0.0.1:5350 that forwards plain TURN to
LiveKit on 5349 with a PROXY header (so LiveKit sees the participant's address); every other name goes to the http block
on 127.0.0.1:8443, also with a PROXY header. Consequences:

- Every https site on this server must listen on `127.0.0.1:8443 ssl proxy_protocol` instead of 443. The default
  catch-all site and the Let's Encrypt placeholder site are rewritten automatically; any other site on 443 stops the setup.
- nginx.conf includes `/etc/nginx/main.d/*.conf` at the top level for the stream block.
- Another program on 443 (e.g. the Wazuh dashboard) stops the setup.

With `LIVEKIT_TURN_TLS=n`, nginx is left as a normal https server and only TURN/UDP is offered; participants on
networks that allow only TCP 443 then cannot connect media.

The web app needs `wss://LIVEKIT_DOMAIN`, the API key and the secret (`sudo cat /etc/livekit/keys.yaml`). See
[howto-livekit.md](howto/howto-livekit.md) for testing and operation, and
[howto-livekit-home-vm.md](howto/howto-livekit-home-vm.md) for a test install on a home VM.

## Wazuh Server

Optional (`INSTALL_WAZUHMANAGER`). Installs the all-in-one Wazuh server on this host — manager, indexer, filebeat and dashboard — using Wazuh's own installation assistant (`wazuh-install.sh -a` for the chosen release stream, e.g. `4.14`), then applies the lessons that matter on a small server.

**Safeguards**

- Refuses to install on a host with less than 7 GB RAM (Wazuh recommends 8 GB) or on Ubuntu 26.04 (Wazuh supports up to 24.04) unless you explicitly confirm (`WAZUH_SERVER_ALLOW_LOW_RAM=y`, `WAZUH_SERVER_ALLOW_UNSUPPORTED_OS=y`). An unattended run without that setting does not install.
- If the server is already installed, the installer is **not** run and nothing is purged — only the tuning below is offered.
- If nginx is on the same host, nginx is stopped while the installer starts the dashboard, the dashboard is moved to `WAZUH_DASHBOARD_PORT` (default 5601 in that case) and nginx is started again.
- The installer prints the generated `admin` password. It is masked in the provisioning log. The passwords stay in `/root/wazuh-install/wazuh-install-files.tar` (root only, mode 600); `/var/log/wazuh-install.log` is also set to 600.
- The server packages (`wazuh-indexer`, `wazuh-manager`, `filebeat`, `wazuh-dashboard`) are pinned with `apt-mark hold` (`WAZUH_SERVER_HOLD_PACKAGES`). Without this, Ubuntu's unattended upgrades can upgrade one component out of step with the others and take the dashboard down.
- UFW: ports 1514/1515 for remote agents are only opened if you ask, optionally restricted to one IP/CIDR. The API (55000), the indexer (9200, loopback only) and the dashboard stay closed; use the SSH port forward printed at the end of the run.
- A Wazuh Agent installed in the same run is pointed at 127.0.0.1 and pinned to the installed manager's version.

**Tuning** (`utils/wazuh_server_tune.sh`, every item opt-in)

| Setting | What it does |
|---|---|
| `WAZUH_INDEXER_HEAP_MB` | `auto` = half of RAM rounded to 512 MB (max 31744), or a number of MB. Edits `/etc/wazuh-indexer/jvm.options` (backup kept) and restarts the indexer. Refuses more than 60% of RAM. The package default of 2 GB is what causes `circuit_breaking_exception` and the dashboard error "[API version] Error: An internal server error occurred" on busy servers. |
| `WAZUH_ALERTS_SHARDS` | Primary shards for **new** daily `wazuh-alerts` indices (default template: 3). One shard per day is plenty for small servers; hundreds of tiny shards eat heap. Existing indices keep their shard count. |
| `WAZUH_ALERTS_RETENTION_DAYS` | Creates an ISM policy `wazuh-alerts-retention` that deletes `wazuh-alerts-*` indices after N days. It attaches to new indices only. Attaching it to existing indices (`WAZUH_RETENTION_APPLY_EXISTING=y`, or answering the question when run on a terminal) **deletes every index older than N days within minutes**; the script tells you how many that is first. |
| Health user | Creates the read-only indexer user `wazuh_health` (cluster/index monitoring only) and writes its credentials to `/etc/wazuh-health.conf` (root:root, mode 600) for the health check. |

The admin password for these API calls comes from the installer's archive on a fresh install. If it is not available (existing server, or you changed it with `wazuh-passwords-tool.sh`) the script asks for it on the terminal; pressing Enter skips the steps that need it. It is never defaulted, never put on a command line, and a failed login stops the API steps rather than trying anything else.

Run it by hand on an existing server:

```bash
sudo WAZUH_INDEXER_HEAP_MB=auto WAZUH_ALERTS_SHARDS=1 WAZUH_ALERTS_RETENTION_DAYS=90 \
     WAZUH_CREATE_HEALTH_USER=y ./utils/wazuh_server_tune.sh
```

**Health check**

`ubuntu_health_check.sh` gets a "Wazuh Server" section when any server component is installed:

- package versions and whether each is held against auto-upgrade
- indexer heap vs RAM, swap used by the indexer, `vm.max_map_count`
- `circuit_breaking_exception` count in the last 24 hours (the failure behind the dashboard "internal server error")
- indexer listening on loopback only, UFW state of the agent ports
- manager core daemons, enrolled/active/disconnected agents, age of the last written alert, filebeat → indexer login
- HTTP checks of the dashboard, indexer and manager API
- indexer data disk usage
- with the `wazuh_health` credentials: cluster status, shards against the per-node limit, JVM heap in use, breaker trips, alert index count/size/age, average shard size, whether retention is applied, and the shard count of the template for new indices

Without `/etc/wazuh-health.conf` the cluster checks are skipped (with a message), and a credentials file that is not `root:root` mode 600 is ignored.

**Upgrading** the server is manual because of the hold: `apt-mark unhold` the four packages, upgrade in the order indexer → manager and filebeat → dashboard (see Wazuh's upgrade guide), `apt-mark hold` them again, and only then upgrade agents (`utils/upgrade_wazuh_agent.sh`). Backups: `ubuntu_backup_config.sh` already includes the Wazuh configuration and certificates, not the indexed data.

---

## CIS Level 1 Hardening

Enable with `CONFIGURE_CIS_HARDENING=y`. All controls are applied idempotently — safe to re-run.

### What is applied

| Area | Control |
|---|---|
| Packages | Removes `ftp`, `telnet`, `tnftp` |
| PAM passwords | `pam_pwquality`: min 14 chars, 3 character classes, max 5 consecutive identical chars |
| PAM history | `pam_pwhistory`: remembers last 5 passwords |
| PAM lockout | `pam_faillock`: locks account after 5 failed attempts, unlocks after 15 minutes |
| Password ageing | Max 365 days, min 1 day, warn at 14 days — applied to all non-system accounts |
| Inactivity lock | Account locked 30 days after password expiry |
| Umask | `027` set in `login.defs`, `/etc/profile`, `/etc/bash.bashrc` |
| su restriction | `pam_wheel` restricts `su` to members of the `wheel` group |
| System accounts | All system accounts (UID < 1000) set to `/usr/sbin/nologin`, except `root` and service accounts that legitimately need a shell (Forgejo's, normally `git`) |
| Cron/at | Directories set to `700`, `crontab` to `600`. `/etc/cron.allow` and `/etc/at.allow` restrict scheduling to `root` and the sudo user |
| SSH | `LogLevel INFO`, warning banner, no host-based auth, no user environment (`ClientAliveInterval 300` is already part of the base SSH hardening). CIS cipher suite, MACs, and key exchange algorithms enforced |
| Sudo logging | `Defaults logfile="/var/log/sudo.log"` (skipped on Ubuntu 26.04 which uses `sudo-rs` and logs to journald) |
| Core dumps | Disabled via PAM limits, sysctl (`fs.suid_dumpable=0`), and systemd coredump config |
| sysctl | ASLR, TCP SYN cookies, martian packet logging, ICMP redirect hardening, IPv6 RA disabled |
| Kernel modules | `cramfs`, `freevxfs`, `hfs`, `hfsplus`, `jffs2`, `udf`, `usb-storage` blacklisted |
| /dev/shm | Mounted with `nodev,nosuid,noexec` |
| Journald | Forwarded to rsyslog |
| NTP | chrony, see [Time synchronisation](#time-synchronisation). Included in a targeted CIS run unless `CONFIGURE_TIME_SYNC=n` |
| Session timeout | `TMOUT=900` (15 minutes) set readonly in `/etc/profile.d/cis-timeout.sh` |
| File integrity | AIDE installed and initialised unless Wazuh is present (Wazuh FIM used instead) |
| Postfix | `inet_interfaces = loopback-only` if Postfix is installed |
| Password expiry alert | Monit check alerts at 30, 20, 10, and 5 days remaining (requires Monit and a sudo user) |
| Apport | Disabled and masked |

### CIS exceptions

Two intentional deviations from strict CIS Level 1:

- **Password complexity:** CIS requires all 4 character classes (`dcredit`, `ucredit`, `ocredit`, `lcredit = -1`). This script uses `minclass = 3` instead, in line with NIST SP 800-63B guidance that length matters more than forced complexity. The 14-character minimum is preserved.
- **`maxrepeat`:** set to `5` rather than the CIS default of `3`, to accommodate passphrase-style passwords with separator characters (e.g. `correct-horse-battery-staple`) which would otherwise be rejected due to repeated hyphens.

### PAM recovery

If PAM is misconfigured and authentication breaks, the fastest recovery is:

```bash
# From a root console (cloud provider web console / IPMI)
pam-auth-update --force
faillock --user YOUR_USERNAME --reset
passwd YOUR_USERNAME
```

See `howto/howto-pam-recovery.md` for full recovery procedures including GRUB single-user mode and chroot from a rescue image.

---

## Security Auditing with Lynis

Lynis is installed from the [CISOfy repository](https://packages.cisofy.com) to ensure the current release is used. The Ubuntu universe package lags significantly behind.

### Running an audit

```bash
# Full system audit
sudo lynis audit system

# Show the hardening index score
sudo lynis audit system | grep "Hardening index"

# Audit only a specific category
sudo lynis audit system --tests-category authentication
sudo lynis audit system --tests-category networking
sudo lynis audit system --tests-category storage
```

### Reports and logs

| File | Contents |
|---|---|
| `/var/log/lynis.log` | Full detailed audit log |
| `/var/log/lynis-report.dat` | Machine-readable report (key=value format) |

### Interpreting results

Lynis produces **Suggestions** and **Warnings**:

- **Warnings** (marked `[WARNING]`) are higher priority — address these first.
- **Suggestions** (marked `[suggestion]`) are improvements but not necessarily failures.
- The **Hardening Index** (0–100) gives an overall score. A freshly CIS-hardened server typically scores 75–85. Getting above 90 requires additional manual controls beyond what this script applies.

### Common findings after CIS hardening

Some Lynis findings are intentional and can be acknowledged:

| Finding | Reason acceptable |
|---|---|
| `AUTH-9282` — password complexity | Intentional exception — `minclass=3` chosen over strict 4-class requirement |
| `KRNL-5820` — kernel update available | Ubuntu kernel updates are handled by `unattended-upgrades` |
| `FIRE-4513` — no outbound firewall rules | UFW outbound is open by design; restrict further if your threat model requires it |
| `MAIL-8818` — Postfix listening | Only on loopback (`inet_interfaces = loopback-only`) — this is correct |

### Keeping Lynis current

Lynis is installed via direct `.deb` download rather than an apt repo. Use the upgrade script:

```bash
sudo ./utils/upgrade_lynis.sh
lynis show version
```

---

## Upgrading

### Automatic updates via apt

The following are installed from apt repositories and update automatically with `sudo apt-get update && sudo apt-get upgrade` (or via `unattended-upgrades` if enabled):

| Package | Repository |
|---|---|
| Ubuntu system packages (nginx, postfix, mysql, mariadb, postgresql, valkey, suricata, fail2ban, auditd, monit, etc.) | Ubuntu / Ubuntu PPA |
| PostgreSQL | [apt.postgresql.org](https://apt.postgresql.org) |
| Grafana | [apt.grafana.com](https://apt.grafana.com) |
| Webmin | Webmin apt repo (configured by `webmin-setup-repo.sh`) |
| Python (when not in the Ubuntu archive) | deadsnakes PPA (`ppa:deadsnakes/ppa`) |

### Manual updates

The following require manual upgrade steps. Check for new releases and follow the instructions below.

#### Wazuh Agent

The Wazuh Agent version must never exceed the manager version, or the agent may fail to connect or drop events silently.
Wazuh Agent is installed from the Wazuh apt repo but is **pinned with `apt-mark hold`** to prevent it auto-upgrading.

**Always upgrade the Wazuh Manager first, then upgrade agents to match.**

There is no way to query the manager version from the agent host — check it on the manager server before running the upgrade:

```bash
# On the manager server
/var/ossec/bin/wazuh-control info | grep VERSION
```

Then run the upgrade script on each agent:

```bash
# Prompts for the target version
sudo ./utils/upgrade_wazuh_agent.sh

# Or pass the version directly
sudo ./utils/upgrade_wazuh_agent.sh 4.14.7
```

The script unholds the package, installs the specified version, re-pins with `apt-mark hold`, restarts the service, and verifies the result.

#### Lynis

Lynis is installed by downloading the `.deb` directly from CISOfy rather than adding their apt repo. The CISOfy repo requires a GPG key that can fail to download or validate, which would cause every subsequent `apt-get update` call in the script — including those triggered internally by Grafana, PostgreSQL, and other package installs — to fail with a signature error and abort the run. Downloading the `.deb` directly avoids registering anything in `sources.list.d` and keeps Lynis completely isolated from the rest of the apt stack. Any leftover CISOfy repo files from earlier runs are removed at the start of section 8 before `apt-get update` runs.

```bash
# Upgrade to latest
sudo ./utils/upgrade_lynis.sh

# Or pin to a specific version
sudo ./utils/upgrade_lynis.sh 3.1.1
```

The script fetches the latest version from the CISOfy GitHub API, compares it to the installed version, and skips if already current. If the CISOfy download fails, it falls back to `apt-get install lynis` from Ubuntu universe and tells you whether the universe version matches the target or is older.

#### Forgejo

Forgejo is downloaded directly from [Codeberg](https://codeberg.org/forgejo/forgejo/releases). The script fetches the latest release at install time and falls back to `FORGEJO_FALLBACK_VERSION` if the API is unreachable.

Use the upgrade script in `utils/`:

```bash
# Upgrade to latest
sudo ./utils/upgrade_forgejo.sh

# Or pin to a specific version
sudo ./utils/upgrade_forgejo.sh 16.0.4
```

The script fetches the latest release from the Codeberg API, backs up the database (sqlite3, MySQL, or PostgreSQL — detected automatically from `/etc/forgejo/app.ini`), stops the service, replaces the binary, and restarts. Backups are written to `/var/backups/forgejo/`.

##### Forgejo secrets

`utils/forgejo_secrets.sh` moves Forgejo's four secrets (`INTERNAL_TOKEN`, `SECRET_KEY`, `JWT_SECRET`, `LFS_JWT_SECRET`) out of `/etc/forgejo/app.ini` into one file each in `/etc/forgejo/secrets` (`root:git` 640, folder 750). `app.ini` then refers to them with `*_URI = file:/etc/forgejo/secrets/<name>` and holds no secrets, so it can be kept in git. Run it once per server:

```bash
# Write the files and switch app.ini to them (backup, test as 'git', put back if the test fails)
sudo ./utils/forgejo_secrets.sh --update-config
sudo systemctl restart forgejo          # right away: until then git over SSH fails (new INTERNAL_TOKEN)

# Only write the files, when app.ini comes from a repo that already uses the *_URI keys
sudo ./utils/forgejo_secrets.sh
```

- `INTERNAL_TOKEN`, `JWT_SECRET` and `LFS_JWT_SECRET` get new values (old copies of `app.ini` may hold the old ones). That only invalidates tokens Forgejo issued. `--keep-current` copies them instead.
- `SECRET_KEY` encrypts stored data (2FA secrets, Actions secrets, webhook authorization headers), so it is copied from `app.ini`. Many installs have none; Forgejo then uses its public built-in default. The script checks the database (sqlite3, MySQL via root's socket, PostgreSQL via the `postgres` user): if nothing is encrypted with the default, it generates a new key. If something is, or the database cannot be checked, it stops without writing `secret_key` or touching `app.ini`; choose `--new-secret-key` (2FA must be set up again) or `--keep-default-key`.
- Existing secret files are never overwritten, except a `secret_key` that holds the built-in default. Running it again changes nothing.
- Forgejo refuses to start if a secret file is missing, empty or unreadable for `git`.
- Not covered: the database password (`[database] PASSWD`, MySQL/PostgreSQL only) and an SMTP password (`[mailer] PASSWD`, not set when mail goes through the local Postfix) stay in `app.ini`.
- New installs still get their secrets written into `app.ini` by the provisioning script; run this afterwards to move them.


#### PyPy

PyPy is downloaded from [downloads.python.org/pypy](https://downloads.python.org/pypy) and installed to `/opt/`. The symlinks `/usr/local/bin/pypy3`, `pypy3.12` (the Python version of the release), and `pypy` point to the active version. Moving from 3.11 to 3.12 leaves the `pypy3.11` symlink pointing at the old install; remove it with the old directory. Old versions in `/opt/` are left in place and must be removed manually.

```bash
# Upgrade to latest
sudo ./utils/upgrade_pypy.sh

# Or pin to a specific version
sudo ./utils/upgrade_pypy.sh pypy3.12-v8.0.1
```

#### Coraza WAF for nginx

`utils/install_coraza_nginx.sh` compiles [Coraza](https://github.com/corazawaf/coraza-nginx) (libcoraza + the coraza-nginx connector) as a dynamic module for the nginx package installed by this script, and installs the [OWASP Core Rule Set](https://coreruleset.org/) into `/etc/nginx/coraza/`. No Docker. It can also be run by the provisioning script: answer `y` to the Coraza prompt (or set `INSTALL_CORAZA=y` in the config file, which requires `INSTALL_NGINX=y`). This only builds and installs the module; **it does not activate the WAF**, so follow the steps below afterwards. It needs Go 1.25 or later to build; if the system Go is older it downloads the official (checksum-verified) release into a temporary directory and removes it afterwards.

```bash
sudo ./utils/install_coraza_nginx.sh          # install (or rebuild)
sudo ./utils/install_coraza_nginx.sh check    # does the module still match the installed nginx?
sudo ./utils/install_coraza_nginx.sh enforce  # start blocking (default after install is detect-only)
sudo ./utils/install_coraza_nginx.sh detect   # back to log-only
```

The module is loaded but inactive until a site enables it inside its `server { }` block:

```nginx
coraza on;
coraza_rules_file /etc/nginx/coraza/coraza-nginx.conf;
```

Recommended rollout: leave it in detect-only mode for a couple of weeks, review `/var/log/nginx/coraza_audit.json` (also monitored by the Wazuh agent), add exclusions for false positives to `/etc/nginx/coraza/before-crs.conf`, then run `enforce`. Files under `/etc/nginx/coraza/` other than `crs/rules/` are never overwritten on re-run. Use `coraza off;` in locations that serve static files.

**nginx on hold:** if nginx is held (see held packages), `sudo upgrade-held-packages nginx` rebuilds the Coraza module straight after the upgrade, so nginx is not left stopped until the delayed apt-hook rebuild.

**Upgrades:** a dynamic module only loads into the exact nginx version it was built for. An apt hook (`/etc/apt/apt.conf.d/99-coraza-nginx`) notices when nginx changes upstream version, or when nginx reports the module as "not binary compatible", and rebuilds the module a couple of minutes later (log: `/var/log/coraza-nginx-build.log`). If the rebuild fails, the running nginx keeps working but the next restart will fail, so include `install_coraza_nginx.sh check` in your monitoring. To update libcoraza, coraza-nginx or the CRS, change the `*_TAG` variables (or pass them as environment variables) and re-run the script.

#### Modulejail

Modulejail is a one-shot script that blacklists unused kernel modules by writing `/etc/modprobe.d/modulejail-blacklist.conf`. It does not run as a service. Re-run it after adding new services to pick up any newly loaded modules. A reboot is required for blacklist changes to take effect.

```bash
# Re-run at latest version
sudo ./utils/upgrade_modulejail.sh

# Or use a specific version
sudo ./utils/upgrade_modulejail.sh 1.6.1
```

The script preserves the whitelist at `/etc/modulejail/whitelist.conf` and backs up the existing blacklist before regenerating it.

---

## Limitations

- Does not configure network interfaces or disk partitions beyond LVM resizing and swap creation.
- Does not back up or restore MySQL/PostgreSQL databases — only service configuration files.
- Requires internet access at runtime to download packages and (for Forgejo and PyPy) fetch the latest release version.
- `/etc/security/limits.d/` changes only apply to PAM-authenticated sessions. Services managed by systemd use their own `LimitNOFILE` directives in their unit files or overrides.
- All blocked services are only accessible via localhost or through Nginx as a reverse proxy (not configured).

---

## License

MIT — use freely, modify as needed.
