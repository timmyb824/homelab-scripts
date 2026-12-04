#!/usr/bin/env bash
set -uo pipefail

LOG=/tmp/pihole2_home_backup.log
PING_URL="https://healthchecks.timmybtech.com/ping/$HOME_TBRYANT_BACKUP_HEALTHCHECK_ID"

sudo rsync -a --delete \
  --exclude='.local/share/containers/storage/' \
  --exclude='.cache/' \
  /home/tbryant/ /mnt/bryantnas/pihole2_backups/home_tbryant/ >>"$LOG" 2>&1
status=$?
[ "$status" -eq 24 ] && status=0 # vanished files are fine on a live home dir

curl -fsS -m 10 --retry 5 -o /dev/null "${PING_URL}/${status}" || true
exit "$status"
