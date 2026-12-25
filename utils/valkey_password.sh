#!/usr/bin/env bash
# Makes the Valkey password of a server and puts it in the env file of every site there. Run on the server, as root:
#   sudo bash valkey_password.sh reliance RELIANCE      (or: yoe YOE, nzcmm NZCMM, ternary TERNARY)
# Never replaces a password that exists, never prints one. Valkey and the apps only use it after their next restart.
[ $# = 2 ] && [ "$(id -u)" = 0 ] || { sed -n '2,4p' "$0"; exit 1; }
set -eu; umask 077
dir=/etc/$1; name=$2_VALKEY_PASSWORD; auth=/etc/valkey/valkey-auth.conf
stop() { echo "STOPPED, nothing changed: $*"; exit 1; }
[ -d "$dir" ] && [ -d /etc/valkey ] || stop "$dir or /etc/valkey does not exist"
value() { sed -n "s/^[[:space:]]*$name=//p" "$1" | tail -n 1 | tr -d "\"'\r"; }
if [ -e "$auth" ]; then
  pw=$(sed -n 's/^requirepass "\(.*\)"$/\1/p' "$auth"); [ -n "$pw" ] || stop "$auth exists, but has no line  requirepass \"...\""
else pw=$(openssl rand -hex 32); [ ${#pw} = 64 ] || stop "no password made"; fi
envs=()
for home in /home/xlvisuals/*/; do
  [ -d "$home/server" ] || continue
  d=$(basename "$home"); f=$dir/${d//./_}.env
  [ -f "$f" ] || { echo "NOTE: $d has no $f"; continue; }
  old=$(value "$f"); case "$old" in ''|*REPLACE*|"$pw") envs+=("$f") ;; *) stop "$f already has another $name" ;; esac
done
[ ${#envs[@]} -gt 0 ] || stop "no env files of sites found in $dir"
[ -e "$auth" ] || printf 'requirepass "%s"\n' "$pw" > "$auth"
chown root:valkey "$auth"; chmod 640 "$auth"
for f in "${envs[@]}"; do
  sed -i "/^[[:space:]]*$name=/d" "$f"
  [ -z "$(tail -c 1 "$f")" ] || echo >> "$f"
  printf '%s="%s"\n' "$name" "$pw" >> "$f"; chown root:root "$f"; chmod 600 "$f"
  [ "$(value "$f")" = "$pw" ] && echo "OK  $f"
done
echo "OK  $auth"
