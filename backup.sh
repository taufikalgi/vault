#!/bin/sh
# Nightly Vaultwarden backup: consistent SQLite snapshot + encrypted restic push to the backup host.
set -eu
umask 077

APP_DIR=${APP_DIR:-/opt/vaultwarden}
STAGE=${STAGE:-/var/backups/vaultwarden}
export RESTIC_REPOSITORY=${RESTIC_REPOSITORY:-sftp:vaultbackup-remote:/home/vaultbackup/restic}
export RESTIC_PASSWORD_FILE=${RESTIC_PASSWORD_FILE:-/root/.restic-vaultwarden.pass}

# Overlapping cron runs exit cleanly instead of racing.
exec 9>/var/lock/vaultwarden-backup.lock
flock -n 9 || exit 0

mkdir -p "$STAGE"
chmod 700 "$STAGE"
sqlite3 "$APP_DIR/data/db.sqlite3" ".backup '$STAGE/vaultwarden-db.sqlite3'"

restic backup "$APP_DIR" "$STAGE/vaultwarden-db.sqlite3" \
  --exclude 'db.sqlite3*' \
  --tag vaultwarden

restic forget --tag vaultwarden --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune
restic check
