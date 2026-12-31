# Howto: Time Servers (chrony)

## Background

The time sync step (9c) uses chrony instead of `systemd-timesyncd`. timesyncd
follows one server at a time and cannot tell when it is wrong. chrony compares
its servers and ignores one that disagrees with the majority.

The step:

- **Installs chrony** where it is missing (24.04, and servers upgraded from it). This removes `systemd-timesyncd`
- **Keeps the time servers** that are configured, normally Ubuntu's
- **Sets `minsources 2`** in `/etc/chrony/conf.d/50-minsources.conf`: the clock is never changed on the word of one server
- **Does nothing** in containers (the host sets the clock), or where `ntpsec`, `ntp`, `openntpd` or `ntpd-rs` is installed

| | Ubuntu's time servers | Authenticated (NTS) |
|---|---|---|
| 24.04 | up to 8, in `/etc/chrony/chrony.conf` | no |
| 26.04 | 5, in `/etc/chrony/sources.d/ubuntu-ntp-pools.sources` | yes |

These are fine for most servers: then the conf file below is all you need.

**Firewall:** chrony needs outbound UDP 123, and TCP 4460 for NTS. UFW allows
both, but the provider's firewall may not. Do not add `_chrony` to
`/etc/egress-limits.conf`: that would block the time (UDP 123).

---

## Conf file

```bash
cat > /tmp/time.conf << 'EOF'
INSTALL_DEFAULT=n
USER_CREATE_SUDO_USER=n
USER_USE_CURRENT_USERNAME=y
CONFIGURE_TIME_SYNC=y
EOF
```

Run:

```bash
sudo bash ubuntu_provision.sh /tmp/time.conf
```

Add `CREATE_HEALTHSCRIPT=y` if the health check on the server is from before
January 2027: older ones do not check the time servers.

---

## Verify

**Time servers:**

```bash
sudo chronyc -n sources
```

The second character of each line:

| | Meaning |
|---|---|
| `*` | selected |
| `+` `-` | usable |
| `x` | wrong: disagrees with the majority |
| `~` | varies too much |
| `?` | not reachable or not usable |

There should be one `*` and at least 3 usable servers, counting the `*`. This
can take a minute after a restart.

**Clock:**

```bash
chronyc tracking      # "System time" is the difference, "Leap status" should be Normal
timedatectl           # System clock synchronized: yes
```

**Authenticated or not** (`NTS` in the Mode column, `-` = not):

```bash
sudo chronyc -n authdata
```

**All of it, with the health check:**

```bash
sudo ubuntu_health_check.sh | grep -A 8 "Time synchronisation"
```

---

## Use other time servers

Put them in a file of your own in `/etc/chrony/sources.d/`. The name must end in
`.sources`. The script never changes these files.

- **Use at least 4**, from more than one operator. With 3, one that cannot be reached leaves two, and chrony cannot tell which of two is wrong.
- **NTS: none, or at least 4.** As soon as one server uses `nts`, chrony only uses the ordinary ones when they agree with the NTS ones. A single NTS server therefore decides alone, and if it cannot be reached the clock is not corrected.

### Add servers from the NTP pool

Not needed with Ubuntu's own servers: on 24.04, four of the eight already come
from the pool. This is for a server that has only a few of its own, for example
from the provider. Not on 26.04, where Ubuntu's servers use NTS and these do not.

```bash
sudo tee /etc/chrony/sources.d/pool.sources << 'EOF'
pool pool.ntp.org iburst maxsources 4
EOF
sudo chronyc reload sources
```

- **No country name** such as `nz.pool.ntp.org`: the pool already picks servers close by, and a small country zone has fewer to choose from.
- **One `pool` line is enough.** The four `server 0.` to `3.pool.ntp.org` lines on the pool's website are for `ntp.conf`. chrony's `pool` takes several servers from one name, and replaces one that stops answering or is wrong.

The Measurement Standards Laboratory (`pool.msltime.measurement.govt.nz`) only
answers inside New Zealand and asks for at most three machines per network. Let
the others get the time from those, see [Give the time to other machines](#give-the-time-to-other-machines).

### Authenticated servers only (24.04)

This replaces Ubuntu's ordinary servers. First check that TCP 4460 is open:

```bash
nc -zvw5 time.cloudflare.com 4460
```

```bash
sudo tee /etc/chrony/sources.d/nts.sources << 'EOF'
pool 1.ntp.ubuntu.com iburst maxsources 1 nts
pool 2.ntp.ubuntu.com iburst maxsources 1 nts
pool 3.ntp.ubuntu.com iburst maxsources 1 nts
pool 4.ntp.ubuntu.com iburst maxsources 1 nts
server time.cloudflare.com iburst nts
server nts.netnod.se iburst nts
EOF
sudo cp -a /etc/chrony/chrony.conf /root/chrony.conf.bak
sudo sed -i 's/^pool /#pool /' /etc/chrony/chrony.conf
sudo systemctl restart chrony
```

To undo it:

```bash
sudo rm /etc/chrony/sources.d/nts.sources
sudo cp -a /root/chrony.conf.bak /etc/chrony/chrony.conf
sudo systemctl restart chrony
```

### Apply changes

```bash
sudo chronyc reload sources        # after a change in sources.d
sudo systemctl restart chrony      # after a change in chrony.conf or conf.d
```

Then check with `sudo chronyc -n sources`. If you started with fewer than 3 time
servers, run the conf file above again: `minsources 2` is only set from 3 up.

---

## Give the time to other machines

By default chrony answers nobody. To let a local network use this server
(replace `192.168.1.0/24`, never open this to the internet):

```bash
echo "allow 192.168.1.0/24" | sudo tee /etc/chrony/conf.d/70-serve.conf
sudo systemctl restart chrony
sudo ufw allow from 192.168.1.0/24 to any port 123 proto udp comment 'NTP for the LAN'
```

On each other machine, in `/etc/chrony/sources.d/lan.sources`:

```
server 192.168.1.10 iburst
```

Keep at least 3 other servers there too: one local server is a single server
that can be wrong. Mind the NTS rule above on 26.04.

See who asks: `sudo chronyc clients`

---

## Troubleshoot

**All servers show `?`:**
Usually the provider's firewall. Compare NTS and ordinary time; neither command changes the clock:

```bash
sudo chronyd -Q -t 10 'server time.cloudflare.com iburst nts'     # TCP 4460 and UDP 123
sudo chronyd -Q -t 10 'server time.cloudflare.com iburst'         # UDP 123 only
```

"System clock wrong by ..." means it works. If only the second one does, open TCP 4460.

**NTS fails and the clock is far off:**
NTS uses certificates, which are not valid at the wrong time. Set the clock roughly by hand (UTC), then restart:

```bash
sudo date -u -s "2027-01-01 10:00"
sudo systemctl restart chrony
```

**The clock is off and only catches up slowly:**
After the start chrony never jumps, because databases and logs do not like that. To jump now:

```bash
sudo chronyc makestep
```

**A server shows `x`:**
chrony ignores it, nothing is broken. If it stays that way, take it out of its `.sources` file.

**`Only n time source(s) in /etc/chrony` from the script:**
Add servers, see [Use other time servers](#use-other-time-servers), and run the conf file again.

**Log:**

```bash
sudo journalctl -u chrony -n 50
```

**Go back to timesyncd:**

```bash
sudo apt-mark auto chrony && sudo apt install systemd-timesyncd
```
