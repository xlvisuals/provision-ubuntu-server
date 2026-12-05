#!/bin/bash
# forgejo_secrets.sh — move Forgejo's secrets out of app.ini into /etc/forgejo/secrets (one file each, root:git 640),
# so app.ini holds no secrets and can be kept in git. Forgejo reads them with *_URI = file:/etc/forgejo/secrets/<name>.
# Run once per server, as root.
#
# Usage: sudo ./forgejo_secrets.sh [--update-config] [--keep-current] [--new-secret-key | --keep-default-key]
#   (default)           writes the four files only; app.ini is not touched. Use this when app.ini comes from
#                       a repo that already has the *_URI keys (Ternary: install.sh installs it, then restart Forgejo)
#   --update-config     also rewrites /etc/forgejo/app.ini: removes the secrets, adds the *_URI keys, makes it
#                       root:git 640 in a 750 folder. Backup first, tested as 'git', put back if the test fails.
#                       Then restart Forgejo.
#   INTERNAL_TOKEN, JWT_SECRET, LFS_JWT_SECRET get NEW values: the old ones may be in copies of app.ini (git,
#                       backups). This only invalidates tokens Forgejo issued; nothing stored is lost.
#   --keep-current      copy those three from the current /etc/forgejo/app.ini instead
#   SECRET_KEY          copied from the current /etc/forgejo/app.ini: it encrypts stored data (2FA secrets, Actions
#                       secrets, webhook authorization headers), and a new value would make that data unreadable.
#                       If app.ini has none (a standard install often has none), Forgejo has been using its public
#                       built-in default. Then the database is checked: if nothing is encrypted with it, a new
#                       SECRET_KEY is generated. If something is, or the check cannot be done, the script stops
#                       (nothing written for secret_key, app.ini untouched) and you choose one of:
#   --new-secret-key    generate a new SECRET_KEY anyway: 2FA must be set up again, Actions secrets and webhook
#                       authorization headers entered again
#   --keep-default-key  keep the public built-in default (nothing changes)
#
# Existing non-empty files in /etc/forgejo/secrets are never overwritten (running this again changes nothing),
# except a secret_key holding the public built-in default: that is replaced when the check above allows it.
# Between installing the new app.ini and restarting Forgejo, git over SSH fails (new INTERNAL_TOKEN): restart right away.
set -uo pipefail

FORGEJO=/usr/local/bin/forgejo
CONF=/etc/forgejo/app.ini
DIR=/etc/forgejo/secrets
DEFAULT_SECRET_KEY='!#@FDEWREWR&*('     # Forgejo's built-in value when SECRET_KEY is not set
KEEP=n NEWKEY=n KEEPDEFAULT=n UPDATE=n
USAGE="Usage: sudo $0 [--update-config] [--keep-current] [--new-secret-key | --keep-default-key]"

fail() { echo "  Error: $*" >&2; exit 1; }
for a in "$@"; do
  case "$a" in
    --keep-current)   KEEP=y ;;
    --new-secret-key) NEWKEY=y ;;
    --keep-default-key) KEEPDEFAULT=y ;;
    --update-config)  UPDATE=y ;;
    *) echo "  $USAGE"; exit 1 ;;
  esac
done
[ "$NEWKEY" = y ] && [ "$KEEPDEFAULT" = y ] && fail "--new-secret-key and --keep-default-key exclude each other"
[ "$(id -u)" -eq 0 ] || fail "run with sudo"
[ -x "$FORGEJO" ] || fail "$FORGEJO not found (is Forgejo installed?)"
getent group git >/dev/null || fail "group 'git' does not exist"
[ -f "$CONF" ] || fail "$CONF not found"

# Current value of KEY in app.ini (any section; Forgejo's secret names are unique), without quotes
current() {
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$CONF" | tail -n 1 \
    | sed 's/[[:space:]]*$//; s/^`\(.*\)`$/\1/; s/^"\(.*\)"$/\1/'
}
# Value of KEY in [SECTION] of app.ini ('' = before the first section), without quotes
ini_get() {
  awk -v sec="${1:+[$1]}" -v key="$2" '
    /^[[:space:]]*\[/ { cur=$0; gsub(/[[:space:]]/, "", cur); next }
    cur == sec && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]*$/, ""); v=$0 }
    END { print v }' "$CONF" | sed 's/^`\(.*\)`$/\1/; s/^"\(.*\)"$/\1/'
}

# How many stored values are encrypted with SECRET_KEY (2FA secrets, Actions secrets, webhook authorization
# headers). Prints a number, or fails if the database cannot be read: the caller then refuses to guess.
encrypted_count() {
  local type name path out
  local sql="SELECT (SELECT count(*) FROM two_factor) + (SELECT count(*) FROM secret)
             + (SELECT count(*) FROM webhook WHERE header_authorization_encrypted IS NOT NULL AND header_authorization_encrypted <> '');"
  type=$(ini_get database DB_TYPE); name=$(ini_get database NAME)
  case "$type" in
    sqlite3)
      path=$(ini_get database PATH)
      [[ "$path" == /* ]] && [ -f "$path" ] && command -v sqlite3 >/dev/null || return 1
      out=$(sqlite3 -readonly -batch "$path" "$sql" 2>/dev/null) || return 1 ;;
    mysql)
      [ -n "$name" ] && command -v mysql >/dev/null || return 1
      out=$(mysql --batch --skip-column-names "$name" -e "$sql" 2>/dev/null) || return 1 ;;   # root via socket
    postgres)
      [ -n "$name" ] && command -v psql >/dev/null || return 1
      out=$(runuser -u postgres -- psql -X -tA -d "$name" -c "$sql" 2>/dev/null) || return 1 ;;
    *) return 1 ;;
  esac
  [[ "$out" =~ ^[0-9]+$ ]] || return 1
  echo "$out"
}
generate() { "$FORGEJO" generate secret "$1" 2>/dev/null | tr -d '\r\n'; }

install -d -o root -g git -m 750 "$DIR" || fail "cannot create $DIR"
umask 077
write() {   # write <file name> <value>
  local f="$DIR/$1" tmp
  [ -n "$2" ] || fail "empty value for $1 - nothing written for it"
  tmp=$(mktemp "$DIR/.$1.XXXXXX") || fail "cannot write in $DIR"
  printf '%s' "$2" > "$tmp" && chown root:git "$tmp" && chmod 640 "$tmp" && mv -f -- "$tmp" "$f" \
    || { rm -f -- "$tmp"; fail "cannot write $f"; }
}

echo "  Forgejo secrets -> $DIR"
for entry in internal_token:INTERNAL_TOKEN jwt_secret:JWT_SECRET lfs_jwt_secret:LFS_JWT_SECRET secret_key:SECRET_KEY; do
  file=${entry%%:*} key=${entry##*:}
  if [ -s "$DIR/$file" ]; then
    # A secret_key holding the public built-in default is handled like a missing one (unless --keep-default-key)
    if [ "$file" = secret_key ] && [ "$KEEPDEFAULT" != y ] && [ "$(cat "$DIR/$file")" = "$DEFAULT_SECRET_KEY" ]; then
      echo "  $file: holds the public built-in default - replacing it if that is safe"
    else
      echo "  $file: kept (already there)"
      continue
    fi
  fi
  if [ "$key" = SECRET_KEY ]; then
    if [ "$NEWKEY" = y ]; then
      write "$file" "$(generate SECRET_KEY)"
      echo "  $file: NEW value - everyone using 2FA on this Forgejo must set it up again"
    elif [ -n "$(current SECRET_KEY)" ]; then
      write "$file" "$(current SECRET_KEY)"
      echo "  $file: copied from $CONF (unchanged)"
    elif [ "$KEEPDEFAULT" = y ]; then
      write "$file" "$DEFAULT_SECRET_KEY"
      echo "  $file: WARNING - kept Forgejo's public built-in default (--keep-default-key). To replace it later:"
      echo "           delete the file and run this script again."
    elif ! n=$(encrypted_count); then
      fail "$CONF has no SECRET_KEY, so Forgejo has been using its public built-in default, and the database
         could not be checked for data encrypted with it (DB_TYPE '$(ini_get database DB_TYPE)'). Nothing was
         written for secret_key; the other files are in place. Run again with one of:
           --new-secret-key     new key: 2FA, Actions secrets and webhook authorization headers must be set again
           --keep-default-key   keep the public default (nothing changes)"
    elif [ "$n" -gt 0 ]; then
      fail "$CONF has no SECRET_KEY, so Forgejo has been using its public built-in default, and $n stored
         value(s) are encrypted with it (2FA, Actions secrets or webhook authorization headers). Nothing was
         written for secret_key; the other files are in place. Either:
           ask the 2FA users to turn 2FA off first, then run again with --new-secret-key (and set them up again), or
           run again with --keep-default-key to keep the public default (nothing changes)"
    else
      write "$file" "$(generate SECRET_KEY)"
      echo "  $file: NEW value ($CONF had none, and nothing in the database was encrypted with the built-in default)"
    fi
  elif [ "$KEEP" = y ]; then
    [ -n "$(current "$key")" ] || fail "$CONF has no $key to keep - run without --keep-current to generate one"
    write "$file" "$(current "$key")"
    echo "  $file: copied from $CONF"
  else
    write "$file" "$(generate "$key")"
    echo "  $file: NEW value"
  fi
done
ls -l "$DIR" | sed '1d; s/^/    /'
echo ""

if [ "$UPDATE" != y ]; then
  if grep -qE '^[[:space:]]*(INTERNAL_TOKEN|SECRET_KEY|JWT_SECRET|LFS_JWT_SECRET)_URI[[:space:]]*=' "$CONF" \
     && ! grep -qE '^[[:space:]]*(INTERNAL_TOKEN|SECRET_KEY|JWT_SECRET|LFS_JWT_SECRET)[[:space:]]*=' "$CONF"; then
    echo "  $CONF already uses the files. Restart Forgejo if a secret was new:  sudo systemctl restart forgejo"
  else
    echo "  $CONF was not changed: install one that uses the *_URI keys (Ternary: install.sh), or run this"
    echo "  script again with --update-config. Then right away:  sudo systemctl restart forgejo"
  fi
  exit 0
fi

# --- --update-config: rewrite app.ini to use the files -------------------------------------------------
BACKUP=/root/config-backup/forgejo_secrets_$(date +%Y%m%d_%H%M%S)
mkdir -p "$BACKUP" && chmod 700 /root/config-backup "$BACKUP" && cp -a "$CONF" "$BACKUP/app.ini" \
  || fail "cannot back up $CONF - nothing changed"
dir_state=$(stat -c '%U:%G %a' /etc/forgejo)
tmp=$(mktemp /etc/forgejo/.app.ini.XXXXXX) || fail "cannot write in /etc/forgejo - nothing changed"
# Drop every secret line and any old *_URI line for them; add the *_URI keys right after their section header,
# or as a new section at the end if the section is missing.
awk -v d="$DIR" '
  function add(sec) {
    if (sec == "[server]")   print "LFS_JWT_SECRET_URI = file:" d "/lfs_jwt_secret"
    if (sec == "[security]") { print "INTERNAL_TOKEN_URI = file:" d "/internal_token"; print "SECRET_KEY_URI = file:" d "/secret_key" }
    if (sec == "[oauth2]")   print "JWT_SECRET_URI = file:" d "/jwt_secret"
    seen[sec] = 1
  }
  /^[[:space:]]*(INTERNAL_TOKEN|SECRET_KEY|JWT_SECRET|LFS_JWT_SECRET)(_URI)?[[:space:]]*=/ { next }
  { print }
  /^[[:space:]]*\[/ { sec = $0; gsub(/[[:space:]]/, "", sec); add(sec) }
  END { n = split("[server] [security] [oauth2]", all, " ")
        for (i = 1; i <= n; i++) if (!(all[i] in seen)) { print ""; print all[i]; add(all[i]) } }
' "$CONF" > "$tmp" && chown root:git "$tmp" && chmod 640 "$tmp" && mv -f -- "$tmp" "$CONF" \
  || { rm -f -- "$tmp"; fail "cannot write $CONF - nothing changed"; }

# Test: Forgejo loads the new config and every secret file as its own user (Forgejo prints errors on stdout)
work=$(ini_get '' WORK_PATH)     # as the service: without WORK_PATH in app.ini, Forgejo's own default applies
if ! out=$(timeout 60 runuser -u git -- "$FORGEJO" --config "$CONF" ${work:+--work-path "$work"} \
             admin user list 2>&1); then
  cp -a "$BACKUP/app.ini" "$CONF"
  echo "$out" | grep -E '\[(F|E)\]|[Ee]rror' | tail -n 20 >&2
  fail "Forgejo cannot load the new config as 'git' - the previous $CONF is back. Nothing else changed."
fi
[ "$dir_state" = "root:git 750" ] || { chown root:git /etc/forgejo && chmod 750 /etc/forgejo; }
if cmp -s "$BACKUP/app.ini" "$CONF"; then
  rm -rf -- "$BACKUP"
  echo "  $CONF already used the files: unchanged. Restart Forgejo only if a secret above is NEW."
  exit 0
fi
echo "  $CONF now uses the files (root:git 640; /etc/forgejo root:git 750). Backup: $BACKUP/app.ini"
echo "  Restart Forgejo now:  sudo systemctl restart forgejo"
echo "  (until then, git over SSH fails: it reads the new INTERNAL_TOKEN, the running Forgejo has the old one)"
