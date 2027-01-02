# Howto: (Re)install Monit

## Background

Monit monitors services and sends alerts when something goes wrong. It watches
process state, port availability, file checksums, and resource usage. The web
UI is on the Unix socket `/run/monit.sock`, which only root and group sudo can
open (access via SSH port forward). It has no TCP port and no password.

For this, Monit itself has to be in group sudo. The script sets that up with the
systemd drop-in `/etc/systemd/system/monit.service.d/socket-group.conf`; see
[Why Monit is in group sudo](#why-monit-is-in-group-sudo).

Mail is routed through Postfix if installed, otherwise via a direct SMTP
connection.

---

## Conf file

A .conf file is optional. If none is provided, the script prompts for each option. \
If a .conf file is provided but options are missing, the script prompts for these options.

### With Postfix (recommended)

```bash
cat > /tmp/monit.conf << 'EOF'
INSTALL_DEFAULT=n
USER_CREATE_SUDO_USER=n
USER_USE_CURRENT_USERNAME=y
INSTALL_MONIT=y
MONIT_USE_POSTFIX=y
MONIT_ALERT_SENDER=monit@example.com
MONIT_ALERT_RECIPIENT=admin@example.com
EOF
```

### Without Postfix (direct SMTP)

```bash
cat > /tmp/monit.conf << 'EOF'
INSTALL_DEFAULT=n
USER_CREATE_SUDO_USER=n
USER_USE_CURRENT_USERNAME=y
INSTALL_MONIT=y
MONIT_USE_POSTFIX=n
MONIT_MAILSERVER_HOST=smtp.example.com
MONIT_MAILSERVER_PORT=587
MONIT_MAILSERVER_USERNAME=monit@example.com
MONIT_ALERT_SENDER=monit@example.com
MONIT_ALERT_RECIPIENT=admin@example.com
# Password will be prompted:
# MONIT_MAILSERVER_PASSWORD=
EOF
```

Run:

```bash
sudo bash ubuntu_provision.sh /tmp/monit.conf
```

You will be prompted for the mail password if you do not use Postfix, and for the final confirmation.

---

## Access the web UI

Use an SSH port forward to the socket, as a user in group sudo:

```bash
ssh -L 12812:/run/monit.sock user@yourserver
```

Then open: http://127.0.0.1:12812

---

## Why Monit is in group sudo

The socket belongs to group sudo, so that admins can open it. Ubuntu's
`monit.service` takes the `CAP_CHOWN` capability away from Monit, so although it
runs as root it can only give a file to a group it is in itself.

- Monit already runs as root, so the group adds little. The unit's
  `NoNewPrivileges` keeps it, and anything it starts, from using `sudo`.
- Giving `CAP_CHOWN` back would be broader: Monit could then change the owner of
  every file it can write to.
- Who can open the socket does not change: root and group sudo.

**Your own checks must start services with `systemctl`.** What Monit starts
directly inherits the group and could open the socket; what systemd starts does
not. To see what your checks start (`-R`, because `conf-enabled` holds links):

```bash
sudo grep -RnE '(start|stop|restart)( program)?[[:space:]]*=|exec|with path' /etc/monit/conf-enabled/ /etc/monit/conf.d/
```

---

## Verify

**Check service status:**

```bash
sudo systemctl status monit
sudo monit status
```

**Check the socket** (expected: `srw-rw---- 1 root sudo`):

```bash
ls -l /run/monit.sock
```

**Test the config:**

```bash
sudo monit -t
```

**Send a test alert:**

```bash
sudo monit reload
sudo monit summary
```

**Check which services are monitored:**

```bash
ls /etc/monit/conf-enabled/
```

**Check the Monit log:**

```bash
sudo tail -20 /var/log/monit.log
```

---

## Troubleshoot

**Config parse error:**
```bash
sudo monit -t
# Shows exact line and error
```

**Web UI does not open (`connection reset`, `channel ...: open failed`), or `monit status` cannot connect:**
```bash
ls -l /run/monit.sock
sudo grep 'HTTP server' /var/log/monit.log | tail -3
```
If the socket is missing and the log says `Could not change unix socket gid --
Operation not permitted`, Monit is not in group sudo (servers set up before
3 January 2027). From the root of this repository:
```bash
sudo install -D -m 644 etc/systemd/system/monit.service.d/socket-group.conf \
    /etc/systemd/system/monit.service.d/socket-group.conf
sudo systemctl daemon-reload
sudo systemctl restart monit      # not reload: that does not apply the group
ls -l /run/monit.sock
```
If the socket is there, check that your user is in group sudo (`id -nG`) and that
sshd allows the tunnel (`sudo sshd -T | grep -i streamlocal`: `local` or `yes`).

**Service showing as failed in Monit but running in systemd:**
Monit may be using the wrong PID file path. Check the conf-available file for
that service:
```bash
cat /etc/monit/conf-available/<service>
sudo monit reload
```

**Alert emails not arriving:**
```bash
sudo tail -20 /var/log/mail.log | grep monit
```

**Manually trigger a check:**
```bash
sudo monit check <service>
```

**Restart a service via Monit:**
```bash
sudo monit restart <service>
```
