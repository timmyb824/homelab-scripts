#!/usr/bin/env bash
# netbox-upgrade.sh — upgrade NetBox in place using the release-archive method
# from https://netboxlabs.com/docs/netbox/installation/upgrading/
#
# Built for Proxmox community-script LXCs (NetBox at /opt/netbox as a plain
# directory), but also works on standard symlinked archive installs.
# On first run it converts /opt/netbox into the documented layout:
#   /opt/netbox-<version>/   real release dirs
#   /opt/netbox -> /opt/netbox-<version>   symlink
#
# Usage: netbox-upgrade.sh [-v VERSION] [-p PYTHON_BIN] [-y] [--skip-backup] [--force-major]
#   -v VERSION       target version (default: latest GitHub release)
#   -p PYTHON_BIN    python interpreter for upgrade.sh (default: auto-detect)
#   -y               don't prompt for confirmation
#   --skip-backup    skip the pg_dump database backup (not recommended)
#   --force-major    allow a major-version jump without being on the latest minor

set -Eeuo pipefail

NB_LINK=/opt/netbox
BACKUP_DIR=/root/netbox-backups
GH_API=https://api.github.com/repos/netbox-community/netbox
TARGET=""
PYTHON_BIN="${PYTHON:-}"
ASSUME_YES=0
SKIP_BACKUP=0
FORCE_MAJOR=0
SWITCHED=0
MIGRATING=0
DUMP=""

log()  { printf '\e[1;34m==>\e[0m %s\n' "$*"; }
warn() { printf '\e[1;33m[!]\e[0m %s\n' "$*" >&2; }
die()  { printf '\e[1;31m[x]\e[0m %s\n' "$*" >&2; exit 1; }
confirm() { (( ASSUME_YES )) && return 0; read -rp "$1 [y/N] " a; [[ ${a:-} =~ ^[Yy]$ ]]; }
usage() { sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

# true if $1 >= $2 (version compare)
ver_ge() { [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$2" ]]; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -v) TARGET="${2:?-v needs a version}"; TARGET="${TARGET#v}"; shift 2 ;;
    -p) PYTHON_BIN="${2:?-p needs a path}"; shift 2 ;;
    -y) ASSUME_YES=1; shift ;;
    --skip-backup) SKIP_BACKUP=1; shift ;;
    --force-major) FORCE_MAJOR=1; shift ;;
    -h|--help) usage 0 ;;
    *) warn "Unknown option: $1"; usage 1 ;;
  esac
done

[[ $EUID -eq 0 ]] || die "Run as root."
for c in curl tar sort runuser systemctl python3 gzip flock; do
  command -v "$c" >/dev/null || die "Missing required command: $c"
done

# Only one upgrade at a time (held until the process exits)
exec 9>/var/lock/netbox-upgrade.lock
flock -n 9 || die "Another NetBox upgrade is already running."

# ---------------------------------------------------------------- detect install
[[ -e $NB_LINK ]] || die "$NB_LINK not found."
[[ -d $NB_LINK/.git ]] && die "$NB_LINK is a git checkout — use the git upgrade method instead."

get_version() {
  local d=$1 v=""
  if [[ -f $d/netbox/release.yaml ]]; then
    v=$(sed -nE 's/^version:[[:space:]]*"?([0-9]+\.[0-9]+\.[0-9]+)"?.*/\1/p' "$d/netbox/release.yaml" | head -n1)
  fi
  if [[ -z $v && -f $d/netbox/netbox/settings.py ]]; then
    v=$(sed -nE "s/^VERSION = ['\"]([0-9]+\.[0-9]+\.[0-9]+).*/\1/p" "$d/netbox/netbox/settings.py" | head -n1)
  fi
  printf '%s' "$v"
}

OLDVER=$(get_version "$NB_LINK")
[[ -n $OLDVER ]] || die "Couldn't determine the installed NetBox version."

if [[ -L $NB_LINK ]]; then
  OLD_DIR=$(readlink -f "$NB_LINK"); CONVERT=0
else
  OLD_DIR=/opt/netbox-$OLDVER; CONVERT=1
  [[ -e $OLD_DIR ]] && die "$NB_LINK is a real dir but $OLD_DIR already exists — resolve manually."
fi
SRC=$NB_LINK   # read config from here until the switch

CONF=$SRC/netbox/netbox/configuration.py
[[ -f $CONF ]] || die "configuration.py not found at $CONF"

# ---------------------------------------------------------------- target version
gh_json() { curl -fsSL --connect-timeout 15 --max-time 60 -H 'Accept: application/vnd.github+json' "$GH_API/$1"; }

if [[ -z $TARGET ]]; then
  TARGET=$(gh_json releases/latest | python3 -c 'import sys,json;print(json.load(sys.stdin)["tag_name"].lstrip("v"))') \
    || die "Couldn't query GitHub for the latest release."
fi

# TARGET feeds rm -rf and tar paths below, so it must be a plain X.Y.Z
[[ $TARGET =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Invalid target version '$TARGET' (expected X.Y.Z)."

log "Installed: $OLDVER   Target: $TARGET"
[[ $OLDVER == "$TARGET" ]] && { log "Already on $TARGET. Nothing to do."; exit 0; }
ver_ge "$TARGET" "$OLDVER" || die "Target $TARGET is older than installed $OLDVER — downgrades aren't supported."

# Major-version rule: must be on the latest minor of the current major first
OLD_MAJ=${OLDVER%%.*}; NEW_MAJ=${TARGET%%.*}
if [[ $OLD_MAJ != "$NEW_MAJ" ]]; then
  LATEST_IN_MAJOR=$(gh_json 'releases?per_page=100' | python3 -c '
import sys, json
maj = sys.argv[1]
vs = [r["tag_name"].lstrip("v") for r in json.load(sys.stdin)
      if not r["prerelease"] and r["tag_name"].lstrip("v").split(".")[0] == maj]
vs.sort(key=lambda v: [int(x) for x in v.split(".")])
print(vs[-1] if vs else "")' "$OLD_MAJ") || LATEST_IN_MAJOR=""
  if (( ! FORCE_MAJOR )); then
    [[ -n $LATEST_IN_MAJOR ]] || die "Couldn't determine the latest $OLD_MAJ.x release; retry or pass --force-major."
    [[ ${OLDVER%.*} == "${LATEST_IN_MAJOR%.*}" ]] || die "Crossing major versions requires being on the latest $OLD_MAJ.x minor first.
    Run: $0 -v $LATEST_IN_MAJOR   then re-run for $TARGET."
  fi
fi

NEW_DIR=/opt/netbox-$TARGET

# ---------------------------------------------------------------- download & extract (services still running)
if [[ -e $NEW_DIR ]]; then
  confirm "$NEW_DIR already exists (previous attempt?). Delete and re-extract?" || die "Aborted."
  rm -rf "$NEW_DIR"
fi
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
log "Downloading NetBox v$TARGET..."
curl -fsSL --connect-timeout 15 --max-time 600 -o "$TMP/netbox.tar.gz" "https://github.com/netbox-community/netbox/archive/refs/tags/v$TARGET.tar.gz" \
  || die "Download failed — check the version number."
tar -xzf "$TMP/netbox.tar.gz" -C /opt
[[ -x $NEW_DIR/upgrade.sh ]] || die "Extracted release looks wrong: $NEW_DIR/upgrade.sh missing."

# ---------------------------------------------------------------- python check
REQ_PY=$(sed -nE 's/^requires-python[[:space:]]*=[[:space:]]*">=([0-9]+\.[0-9]+).*/\1/p' "$NEW_DIR/pyproject.toml" 2>/dev/null | head -n1 || true)
py_ver() { "$1" -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null; }

if [[ -z $PYTHON_BIN ]]; then
  for cand in python3 python3.14 python3.13 python3.12 python3.11 python3.10; do
    p=$(command -v "$cand" 2>/dev/null) || continue
    if [[ -z $REQ_PY ]] || ver_ge "$(py_ver "$p")" "$REQ_PY"; then PYTHON_BIN=$p; break; fi
  done
fi
[[ -n $PYTHON_BIN && -x $PYTHON_BIN ]] || die "No Python >= ${REQ_PY:-?} found for NetBox $TARGET (system has $(py_ver python3)).
    Debian 12 ships 3.11 — upgrade the LXC to Debian 13, install a newer Python and pass -p, or pick an older target with -v."
PYV=$(py_ver "$PYTHON_BIN")
[[ -n $REQ_PY ]] && ! ver_ge "$PYV" "$REQ_PY" && die "$PYTHON_BIN is $PYV; NetBox $TARGET needs >= $REQ_PY."
"$PYTHON_BIN" -c 'import venv, ensurepip' 2>/dev/null \
  || die "$PYTHON_BIN lacks venv/ensurepip — apt install python3-venv (or python${PYV}-venv)."

# ---------------------------------------------------------------- database info & checks
conf_val() { sed -nE "s/^[[:space:]]*['\"]$1['\"][[:space:]]*:[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$CONF" | head -n1; }
DB_NAME=$(conf_val NAME); DB_NAME=${DB_NAME:-netbox}
DB_USER=$(conf_val USER); DB_USER=${DB_USER:-netbox}

DB_HOST=$(conf_val HOST)
case ${DB_HOST:-localhost} in
  localhost|127.0.0.1|::1) PG_NUM=$(runuser -u postgres -- psql -tAc 'SHOW server_version_num' 2>/dev/null || true) ;;
  *) PG_NUM="" ;;
esac
if [[ -n $PG_NUM ]]; then
  PG_MAJ=$(( PG_NUM / 10000 ))
  if ver_ge "$TARGET" 4.7.0 && (( PG_MAJ < 15 )); then die "NetBox $TARGET needs PostgreSQL 15+; you have $PG_MAJ."; fi
  if ver_ge "$TARGET" 4.5.0 && (( PG_MAJ < 14 )); then die "NetBox $TARGET needs PostgreSQL 14+; you have $PG_MAJ."; fi
elif (( ! SKIP_BACKUP )); then
  die "Can't reach a local PostgreSQL for ${DB_HOST:-localhost} to back up. Back up the database yourself and re-run with --skip-backup."
else
  warn "No local PostgreSQL access (remote DB?). Skipping version check; backup skipped by request."
fi

if grep -qE "^[[:space:]]*PLUGINS[[:space:]]*=[[:space:]]*\[[[:space:]]*['\"]" "$CONF"; then
  warn "Plugins are configured — confirm each supports NetBox $TARGET before continuing."
fi

# ---------------------------------------------------------------- summary
cat <<EOF

  Current:      $OLDVER  ($OLD_DIR$( ((CONVERT)) && echo ' — will move from /opt/netbox'))
  Target:       $TARGET  ($NEW_DIR)
  Python:       $PYTHON_BIN ($PYV)${REQ_PY:+  [requires >= $REQ_PY]}
  Database:     $DB_NAME (user $DB_USER)${PG_MAJ:+  PostgreSQL $PG_MAJ}
  DB backup:    $( ((SKIP_BACKUP)) && echo skipped || echo "$BACKUP_DIR" )

  Read the release notes between $OLDVER and $TARGET for breaking changes:
  https://github.com/netbox-community/netbox/releases

EOF
confirm "Proceed with upgrade?" || { rm -rf "$NEW_DIR"; die "Aborted."; }

# ---------------------------------------------------------------- rollback on failure
rollback() {
  trap - ERR INT TERM
  warn "Upgrade failed — rolling back to $OLDVER."
  systemctl stop netbox netbox-rq 2>/dev/null || true
  if (( SWITCHED )); then ln -sfn "$OLD_DIR" "$NB_LINK"; fi
  if (( MIGRATING )); then
    # Old code must not run against a possibly-migrated schema: leave services stopped.
    warn "Migrations may have run; services are left STOPPED. Restore the DB, then start them:"
    [[ -n $DUMP ]] && warn "  runuser -u postgres -- dropdb $DB_NAME && runuser -u postgres -- createdb -O $DB_USER $DB_NAME
      gunzip -c $DUMP | runuser -u postgres -- psql -q $DB_NAME"
    warn "  systemctl start netbox netbox-rq netbox-housekeeping.timer"
    ver_ge "$TARGET" 4.7.0 && warn "  (4.7+ grant to revoke if desired: REVOKE CREATE ON DATABASE \"$DB_NAME\" FROM \"$DB_USER\")"
  else
    systemctl start netbox netbox-rq || true
    systemctl start netbox-housekeeping.timer 2>/dev/null || true
    warn "Code is back on $OLDVER; database was not touched."
  fi
  warn "Failed release left at $NEW_DIR for inspection."
}
trap rollback ERR
trap 'rollback; exit 1' INT TERM

# ---------------------------------------------------------------- stop, backup, switch
# Stop first so the dump can't miss writes made after the snapshot.
log "Stopping services..."
systemctl stop netbox-housekeeping.timer netbox-housekeeping.service 2>/dev/null || true
systemctl stop netbox netbox-rq

if (( ! SKIP_BACKUP )); then
  mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
  DUMP=$BACKUP_DIR/netbox-$OLDVER-$(date +%Y%m%d-%H%M%S).sql.gz
  log "Backing up database to $DUMP..."
  runuser -u postgres -- pg_dump "$DB_NAME" | gzip > "$DUMP"
  [[ -s $DUMP ]] || { warn "Database backup is empty."; false; }
fi

if (( CONVERT )); then
  log "Converting $NB_LINK into symlink layout ($OLD_DIR)..."
  mv "$NB_LINK" "$OLD_DIR"
fi
SWITCHED=1  # set once $OLD_DIR exists, before the link is (re)made, so rollback can always restore it
ln -sfn "$NEW_DIR" "$NB_LINK"

log "Copying configuration and data from $OLD_DIR..."
cp_if() { if [[ -e $1 ]]; then cp -pR "$1" "$2"; fi; }
cp_if "$OLD_DIR/local_requirements.txt"            "$NEW_DIR/"
cp -p "$OLD_DIR/netbox/netbox/configuration.py"    "$NEW_DIR/netbox/netbox/"
cp_if "$OLD_DIR/netbox/netbox/ldap_config.py"      "$NEW_DIR/netbox/netbox/"
cp_if "$OLD_DIR/gunicorn.py"                       "$NEW_DIR/"
cp_if "$OLD_DIR/netbox/media"                      "$NEW_DIR/netbox/"
cp_if "$OLD_DIR/netbox/scripts"                    "$NEW_DIR/netbox/"
cp_if "$OLD_DIR/netbox/reports"                    "$NEW_DIR/netbox/"

if [[ -f $NEW_DIR/netbox/netbox/ldap_config.py ]] && ! grep -qsi 'django-auth-ldap' "$NEW_DIR/local_requirements.txt"; then
  log "Adding django-auth-ldap to local_requirements.txt"
  echo django-auth-ldap >> "$NEW_DIR/local_requirements.txt"
fi

if id netbox >/dev/null 2>&1; then
  for d in media scripts reports; do
    [[ -d $NEW_DIR/netbox/$d ]] && chown -R netbox "$NEW_DIR/netbox/$d"
  done
fi

# 4.7+ needs the ltree extension; harmless if the user already owns the DB
MIGRATING=1
if ver_ge "$TARGET" 4.7.0 && [[ -n ${PG_NUM:-} ]]; then
  runuser -u postgres -- psql -qc "GRANT CREATE ON DATABASE \"$DB_NAME\" TO \"$DB_USER\";" || true
fi

log "Running upgrade.sh (rebuilds venv, migrates DB, collects static)..."
cd "$NEW_DIR"
PYTHON="$PYTHON_BIN" ./upgrade.sh

log "Restarting services..."
systemctl restart netbox netbox-rq
sleep 5
systemctl is-active --quiet netbox    || false
systemctl is-active --quiet netbox-rq || false
systemctl start netbox-housekeeping.timer 2>/dev/null || true
trap - ERR INT TERM

code=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8001/login/ || true)
if [[ $code == 200 ]]; then
  log "Gunicorn answering on :8001 (HTTP 200)."
  # Keep the community-script's version marker in sync so its update check is accurate
  for f in /opt/netbox_version.txt ~/.netbox; do [[ -f $f ]] && echo "$TARGET" > "$f"; done
else
  warn "Gunicorn health check returned '$code' — version markers NOT updated. Check: journalctl -u netbox -n 50"
fi

cat <<EOF

  NetBox upgraded $OLDVER -> $TARGET
  Previous release kept at $OLD_DIR (rollback: ln -sfn $OLD_DIR $NB_LINK + restore DB)
  ${DUMP:+DB backup: $DUMP}
  Clean up old /opt/netbox-* dirs once you're happy.

EOF
