#!/usr/bin/env bash
#
# container.sh — looking after a containerised service on its host.
#
# platforms: linux
#
#   sudo ./container.sh upgrade --compose /opt/app/compose.yml --service app --to 2.4.0 …
#   ./container.sh <action> --help        every option of that action
#
# Actions:
#   upgrade   move a compose service to a new version: snapshot its data first,
#             and roll back the image and the data if it does not come back
#             healthy
set -euo pipefail
shopt -s inherit_errexit

# ============================================================================
# container.sh upgrade
# ============================================================================

help_upgrade() {
cat <<'HELP_END'
container.sh upgrade — upgrade a containerised service to a new version, with a
consistent snapshot of its data taken first and an automatic rollback — of
the image AND the data — if it does not come back healthy, or the run is
interrupted. Run on the host.


  ./container.sh upgrade --compose /opt/app/compose.yml --service app --to 2.4.0 \
    --version-var APP_VERSION --env-file /etc/app/app.env \
    --data /data --health-url http://127.0.0.1:8080/healthz

  ./container.sh upgrade --app pocketbase --compose /opt/pb/compose.yml --service pocketbase \
    --to 0.29.0 --env-file /etc/pb/pb.env --credentials-file /etc/pb/pb.env --build

Why stop first: a database writing as it is copied — SQLite with a WAL, most
of all — does not give a copy you can roll back to. A short, deliberate
outage is the price of a snapshot that is actually consistent. And why the
data rolls back too: an application that migrates its data on start leaves
it unreadable to the old version, so putting the old image back alone does
not undo an upgrade.

The local snapshot is the rollback source; rollback never depends on a
download. --after-snapshot can ship a copy elsewhere, in the background,
without ever holding the upgrade up.

The compose file must take the version from a variable — image: app:${APP_VERSION}
or a build argument — which this sets for the new version and, on success,
writes into --env-file.

Options — every input is one; nothing is read from the environment:
  --compose <file>         the compose file (required)
  --service <name>         the service to upgrade (required)
  --to <version>           the version to upgrade to (required)
  --version-var <name>     the variable the compose file reads the version
                           from (default VERSION; pocketbase: PB_VERSION)
  --env-file <file>        KEY=VALUE file handed to compose; the current
                           version is read from it and the new one written to
                           it. Read as data, never run
  --from <version>         the current version, when no env file says
  --data <path>            the data directory INSIDE the container to
                           snapshot (required; pocketbase: /pb_data)
  --health-url <url>       must answer 2xx for the service to count as up
                           (required; pocketbase: <url>/api/health)
  --health-retries <n>     tries, 2s apart (default 30)
  --expect <name>          a file the snapshot must contain, or the upgrade
                           stops before starting (pocketbase: data.db)
  --min-snapshot-bytes <n> a smaller snapshot stops the upgrade (default 1;
                           pocketbase: 65536)
  --snapshots <dir>        where snapshots go (default /var/backups/<service>)
  --keep <n>               snapshots kept after a successful upgrade (3)
  --build                  rebuild the image (compose up --build)
  --after-snapshot <cmd>   run as `<cmd> <snapshot>` in the background, best
                           effort — an offsite copy, say
  --helper-image <image>   small image used to read and write the volume
                           (default alpine:3.20)
  --app <name>             defaults for a known application: pocketbase
  --url <url>              pocketbase: its base URL (default http://127.0.0.1:8090)
  --credentials-file <f>   pocketbase: PB_SUPERUSER_EMAIL / _PASSWORD lines;
                           the health check then also logs in, which proves
                           the database is readable, not just the port open
  --health-collection <c>  pocketbase: also read a record of this collection
  -h, --help               this text
HELP_END
}

action_upgrade() {

ts()  { date -u +%FT%TZ; }
# A log line must never stop the run: with the SSH session gone, the failed write
# ended the rollback before it did anything. From then on, write nowhere.
log() { echo "[upgrade $(ts)] $*" >&2 || exec 2>/dev/null; }
die() { echo "[upgrade $(ts)] ERROR: $*" >&2; exit 1; }
usage() { help_upgrade; }

COMPOSE="" SERVICE="" TARGET="" VVAR="" ENV_FILE="" CURRENT="" DATA="" HEALTH_URL="" RETRIES=30
EXPECT="" MIN_BYTES="" SNAP_DIR="" KEEP=3 BUILD=0 AFTER="" HELPER="alpine:3.20" APP="" URL="" CREDS="" COLLECTION=""
while [ $# -gt 0 ]; do
  case "$1" in --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}" ;; esac
  case "$1" in
    --build|-h|--help) ;;
    --*) [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value (try --help)" ;;
  esac
  case "$1" in
    --compose)            COMPOSE="$2"; shift 2 ;;
    --service)            SERVICE="$2"; shift 2 ;;
    --to)                 TARGET="$2"; shift 2 ;;
    --version-var)        VVAR="$2"; shift 2 ;;
    --env-file)           ENV_FILE="$2"; shift 2 ;;
    --from)               CURRENT="$2"; shift 2 ;;
    --data)               DATA="$2"; shift 2 ;;
    --health-url)         HEALTH_URL="$2"; shift 2 ;;
    --health-retries)     RETRIES="$2"; shift 2 ;;
    --expect)             EXPECT="$2"; shift 2 ;;
    --min-snapshot-bytes) MIN_BYTES="$2"; shift 2 ;;
    --snapshots)          SNAP_DIR="$2"; shift 2 ;;
    --keep)               KEEP="$2"; shift 2 ;;
    --build)              BUILD=1; shift ;;
    --after-snapshot)     AFTER="$2"; shift 2 ;;
    --helper-image)       HELPER="$2"; shift 2 ;;
    --app)                APP="$2"; shift 2 ;;
    --url)                URL="$2"; shift 2 ;;
    --credentials-file)   CREDS="$2"; shift 2 ;;
    --health-collection)  COLLECTION="$2"; shift 2 ;;
    -h|--help)            usage; exit 0 ;;
    *)                    die "unknown argument '$1' (try --help)" ;;
  esac
done

# --- application defaults -----------------------------------------------------------
case "$APP" in
  "") [ -z "$CREDS$COLLECTION$URL" ] || die "--url, --credentials-file and --health-collection need --app" ;;
  pocketbase)
    # PocketBase: an embedded SQLite under /pb_data that it migrates when a newer
    # binary starts — the case this script exists for.
    VVAR="${VVAR:-PB_VERSION}"; DATA="${DATA:-/pb_data}"; EXPECT="${EXPECT:-data.db}"
    MIN_BYTES="${MIN_BYTES:-65536}"; URL="${URL:-http://127.0.0.1:8090}"
    HEALTH_URL="${HEALTH_URL:-${URL%/}/api/health}"
    TARGET="${TARGET#v}"; CURRENT="${CURRENT#v}" ;;
  *) die "--app '$APP': known applications are pocketbase" ;;
esac
VVAR="${VVAR:-VERSION}"; MIN_BYTES="${MIN_BYTES:-1}"

[ -n "$COMPOSE" ] || die "--compose is required"
[ -f "$COMPOSE" ] || die "--compose: no such file $COMPOSE"
[ -n "$SERVICE" ] || die "--service is required"
# It names snapshot files and goes into the pruning pattern.
[[ "$SERVICE" =~ ^[A-Za-z0-9._-]+$ ]] || die "--service '$SERVICE' is not a compose service name"
[ -n "$TARGET" ]  || die "--to is required: the version to upgrade to"
[ -n "$DATA" ]    || die "--data is required: the data directory inside the container"
[ -n "$HEALTH_URL" ] || die "--health-url is required: how to tell the new version is up"
[[ "$VVAR" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "--version-var '$VVAR' is not a variable name"
[[ "$TARGET" =~ ^[A-Za-z0-9._+-]+$ ]] || die "--to '$TARGET' is not a version"
for n in RETRIES KEEP MIN_BYTES; do [[ "${!n}" =~ ^[0-9]+$ ]] || die "--${n,,} must be a number"; done
[ -z "$ENV_FILE" ] || [ -f "$ENV_FILE" ] || die "--env-file: no such file $ENV_FILE"
[ -z "$CREDS" ] || [ -r "$CREDS" ] || die "--credentials-file: cannot read $CREDS"
SNAP_DIR="${SNAP_DIR:-/var/backups/$SERVICE}"
command -v docker >/dev/null 2>&1 || die "docker not found"
command -v curl >/dev/null 2>&1 || die "curl not found"

# KEY=VALUE lines, as data. The script this came from `source`d its env file,
# which runs whatever the file contains. Values are read as compose reads them:
# a quoted value is what is inside the quotes, and an unquoted one ends at a
# " #" comment ("1.0 # pinned" once became the version, and broke the upgrade).
env_value() { # raw
  local v="${1%$'\r'}" q
  for q in '"' "'"; do
    # The first closing quote that leaves only a comment; else a value with
    # quotes of its own, up to the last one.
    if [[ "$v" =~ ^$q([^$q]*)$q([[:space:]]+#.*)?[[:space:]]*$ || "$v" =~ ^${q}(.*)${q}[[:space:]]*$ ]]; then
      printf '%s' "${BASH_REMATCH[1]}"; return
    fi
  done
  v="${v%%[[:space:]]#*}"
  printf '%s' "${v%"${v##*[![:space:]]}"}"
}
read_env() { # file key — the last assignment wins
  local line found=""
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?"$2"=(.*)$ ]] && found="$(env_value "${BASH_REMATCH[2]}")"
  done < "$1"
  printf '%s' "$found"
}
# The credentials file is not a compose env file: a password may hold " #", so
# only the surrounding quotes are dropped.
read_secret() { sed -n "s/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}$2=//p" "$1" | tail -1 | tr -d '\r' | sed "s/^[\"']//; s/[\"']$//"; }
ENVVARS=()
if [ -n "$ENV_FILE" ]; then
  # `|| [ -n "$line" ]`: read reports failure for a last line with no newline,
  # and that variable (a data volume, say) was silently dropped.
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    k="${BASH_REMATCH[2]}"; v="$(env_value "${BASH_REMATCH[3]}")"
    ENVVARS+=("$k=$v")
  done < "$ENV_FILE"
  [ -n "$CURRENT" ] || CURRENT="$(read_env "$ENV_FILE" "$VVAR")"
  [ "$APP" != pocketbase ] || CURRENT="${CURRENT#v}"
fi
[ -n "$CURRENT" ] || die "the current version is unknown: no $VVAR in --env-file, and no --from. It is the rollback target."

# It reaches compose, a file name and a shell in the helper container.
[[ "$CURRENT" =~ ^[A-Za-z0-9._+-]+$ ]] || die "the current version '$CURRENT' is not a version"

log "$SERVICE: current=$CURRENT target=$TARGET"
[ "$CURRENT" != "$TARGET" ] || { log "already on $TARGET — nothing to do"; exit 0; }

# compose, with the env file's variables and the given version.
compose() { # version args…
  local v="$1"; shift
  # Built first, and under names of their own: the env file may well define
  # COMPOSE, which would otherwise replace the compose file being run.
  local _cmd=(docker compose -f "$COMPOSE" "$@") _env=() _kv
  # Exported in a subshell, not passed through `env`: env's arguments are in
  # /proc/<pid>/cmdline for every local account (#97). Names bash keeps for
  # itself (UID in many compose env files) still go through env.
  (
    for _kv in "${ENVVARS[@]}" "$VVAR=$v"; do
      case "${_kv%%=*}" in
        UID|EUID|PPID|GROUPS|SECONDS|RANDOM|SRANDOM|LINENO|FUNCNAME|DIRSTACK|HISTCMD|SHELLOPTS|BASHOPTS|BASHPID|BASH|BASH_*|EPOCHSECONDS|EPOCHREALTIME|_cmd|_env|_kv)
          _env+=("$_kv") ;;
        *) export "${_kv?}" ;;
      esac
    done
    [ "${#_env[@]}" = 0 ] || exec env "${_env[@]}" "${_cmd[@]}"
    exec "${_cmd[@]}"
  )
}
up() { # version
  if [ "$BUILD" = 1 ]; then compose "$1" up -d --build "$SERVICE"; else compose "$1" up -d "$SERVICE"; fi
}

# --- health ----------------------------------------------------------------------
json_str() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"; s="${s//$'\t'/\\t}"
  printf '"%s"' "$s"
}
health_ok() {
  curl -fsS --max-time 5 -o /dev/null "$HEALTH_URL" 2>/dev/null || return 1
  [ "$APP" = pocketbase ] && [ -n "$CREDS" ] || return 0
  # A login reads the database, so it proves PocketBase migrated and can query,
  # not only that the port is open. The password goes to curl on stdin, never
  # its arguments, and is JSON-escaped: printf-built JSON broke on a quote.
  local email pw token
  email="$(read_secret "$CREDS" PB_SUPERUSER_EMAIL)"; pw="$(read_secret "$CREDS" PB_SUPERUSER_PASSWORD)"
  [ -n "$email" ] && [ -n "$pw" ] || { log "no PB_SUPERUSER_EMAIL/PASSWORD in $CREDS"; return 1; }
  token="$(printf '{"identity":%s,"password":%s}' "$(json_str "$email")" "$(json_str "$pw")" |
    curl -fsS --max-time 5 "${URL%/}/api/collections/_superusers/auth-with-password" \
      -H 'Content-Type: application/json' --data-binary @- 2>/dev/null |
    sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
  [ -n "$token" ] || return 1
  [ -n "$COLLECTION" ] || return 0
  curl -fsS --max-time 5 -o /dev/null "${URL%/}/api/collections/${COLLECTION}/records?perPage=1&skipTotal=true" \
    -H @<(printf 'Authorization: %s\n' "$token") 2>/dev/null
}
wait_healthy() {
  local i
  for i in $(seq 1 "$RETRIES"); do health_ok && return 0; sleep 2; done
  return 1
}

# --- storage ------------------------------------------------------------------------
# What backs the data directory, read from the RUNNING container before it is
# stopped: a named volume's name, or a bind mount's host path. Reading only the
# name would miss a bind mount and snapshot a stale — or new and EMPTY —
# volume, with every later step reporting success.
mount_source() { # ps flags: -q for the running container, -aq to include an exited one
  local id; id="$(compose "$CURRENT" ps "${1:--q}" "$SERVICE" 2>/dev/null | head -1)" || true
  [ -n "$id" ] || return 0
  docker inspect -f "{{ range .Mounts }}{{ if eq .Destination \"$DATA\" }}{{ if .Name }}{{ .Name }}{{ else }}{{ .Source }}{{ end }}{{ end }}{{ end }}" "$id" 2>/dev/null || true
}
VOL="$(mount_source)"
[ -n "$VOL" ] || die "cannot tell what backs $DATA in the running $SERVICE container — is it running, and is --data right? Nothing was changed."
log "$DATA is backed by: $VOL"
# After every start, the container must be on the SAME storage. A missing
# variable in the compose project (a bind path, say) silently falls back to a
# default volume, and the service starts on an EMPTY data directory that passes
# its health check — the data intact, and invisible.
# Returns 1 when there is no container to look at. An exited one still has its
# mounts, so it is asked for too: a new version that crashed on start was once
# reported as "moved storage", and left down with no rollback.
assert_same_storage() { # context
  local now; now="$(mount_source)"
  [ -n "$now" ] || now="$(mount_source -aq)"
  [ -n "$now" ] || return 1
  if [ "$now" != "$VOL" ]; then
    PHASE=""  # the data is untouched at $VOL; restoring would write to the wrong place
    die "$DATA moved during $1: was '$VOL', now '$now'. $SERVICE is running on the WRONG storage — usually a variable the compose file needs is missing. The data is intact at '$VOL'; stop this container before it takes writes."
  fi
}

# A version variable the compose file does not use would "upgrade" nothing and
# still report success, so prove it changes something before stopping anything.
# Naming the service also includes it when it sits behind a compose profile.
config_current="$(compose "$CURRENT" config "$SERVICE")" || die "compose cannot read $COMPOSE; nothing was changed."
config_target="$(compose "$TARGET" config "$SERVICE")" || die "compose cannot read $COMPOSE for $TARGET; nothing was changed."
[ "$config_current" != "$config_target" ] ||
  die "$COMPOSE is the same for $VVAR=$CURRENT and $VVAR=$TARGET — it does not use $VVAR (see --version-var). Nothing was changed."

# A snapshot is a full copy of the service's data. The live volume sits under
# /var/lib/docker, out of other local users' reach; a 0755 directory with 0644
# archives handed them a readable copy (LytronHQ/ops#104). A new directory is
# made 0700 and every archive of this service is kept 0600; an existing
# directory's mode is left alone, since --snapshots may name a shared one.
[ -d "$SNAP_DIR" ] || mkdir -p -m 0700 "$SNAP_DIR"
d='[0-9]'
SNAP_GLOB="$SERVICE-$d$d$d$d$d$d$d${d}T$d$d$d$d$d${d}Z-*.tar.gz"
SNAP="$SNAP_DIR/$SERVICE-$(date -u +%Y%m%dT%H%M%SZ)-$CURRENT.tar.gz"
in_helper() { # mode command — run in the helper image with the data at /data and snapshots at /backup
  docker run --rm -v "$VOL:/data$1" -v "$SNAP_DIR:/backup" "$HELPER" sh -c "$2"
}
# Once the script has stopped the service, every way out — an error, a signal, a
# dropped SSH session — puts it back: restarted while nothing has changed yet
# ("stopped"), rolled back once the new version may have touched the data
# ("upgrading").
PHASE="" PARTIAL=""  # PARTIAL: a snapshot not yet verified
on_exit() {
  local rc=$? phase="$PHASE"
  PHASE=""
  trap - EXIT
  trap '' HUP INT TERM PIPE  # the recovery itself must not be interrupted
  set +e
  [ -z "$PARTIAL" ] || rm -f "$PARTIAL"  # it would count towards --keep
  case "$phase" in
    stopped)   restart_current ;;
    upgrading) ( set -e; rollback ) ;;
  esac
  [ -z "$phase" ] || [ "$rc" != 0 ] || rc=1
  exit "$rc"
}
restart_current() {
  log "starting $SERVICE again on $CURRENT"
  up "$CURRENT" >/dev/null 2>&1 || log "could not start $SERVICE on $CURRENT — start it by hand"
}

# --- 1. stop, for a consistent snapshot ------------------------------------------
log "stopping $SERVICE for a consistent snapshot"
trap on_exit EXIT
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
PHASE=stopped
compose "$CURRENT" stop "$SERVICE" >/dev/null

# --- 2. snapshot --------------------------------------------------------------------
log "snapshotting $DATA -> $SNAP"
PARTIAL="$SNAP"
if ! in_helper :ro "umask 077; tar czf /backup/$(basename "$SNAP") -C /data ." >/dev/null; then
  die "the snapshot failed; nothing was upgraded."
fi
# Also from here: the helper image's shell or umask is not ours to rely on, and
# snapshots made before this change are tightened too.
find "$SNAP_DIR" -maxdepth 1 -type f -name "$SNAP_GLOB" -exec chmod 600 {} + \
  || log "could not make the snapshots in $SNAP_DIR private (chmod 600)"
# tar succeeds on an empty directory, so success is not evidence. Listed into a
# variable, not piped to grep -q: grep exits at the match, tar takes SIGPIPE,
# and pipefail fails a perfectly good snapshot whenever the file is not last.
SNAP_BYTES="$(stat -c %s "$SNAP" 2>/dev/null || echo 0)"
# Listed to the end even without --expect: rollback deletes the live data
# before unpacking this, so a truncated archive must be found now. In the helper:
# the archive is root's and 0600, unreadable to a user in the docker group.
# gzip -t first: it checks length and CRC, whatever the helper's tar notices.
list_snapshot() { local f; f="/backup/$(basename "$SNAP")"; in_helper :ro "gzip -t $f && tar tzf $f" 2>/dev/null; }
if ! listing="$(list_snapshot)"; then
  die "the snapshot cannot be read back; nothing was upgraded."
fi
if [ -n "$EXPECT" ]; then
  if ! grep -qE "(^|/)${EXPECT//./\\.}$" <<<"$listing"; then
    die "the snapshot has no $EXPECT ('$VOL' looks wrong or empty); nothing was upgraded."
  fi
fi
if [ "$SNAP_BYTES" -lt "$MIN_BYTES" ]; then
  die "the snapshot is implausibly small (${SNAP_BYTES}B from '$VOL', minimum $MIN_BYTES); nothing was upgraded."
fi
PARTIAL=""
log "snapshot done ($(du -h "$SNAP" | cut -f1))"

if [ -n "$AFTER" ]; then
  log "after-snapshot, in the background: $AFTER $SNAP"
  ( sh -c "$AFTER \"\$1\"" _ "$SNAP" >/dev/null 2>&1 && log "after-snapshot done" \
      || log "after-snapshot failed (the local snapshot is intact)" ) &
fi

rollback() {
  log "ROLLBACK to $CURRENT: restoring the previous image and the snapshot"
  compose "$TARGET" stop "$SERVICE" >/dev/null 2>&1 || true
  list_snapshot >/dev/null ||
    die "RESTORE NOT STARTED: the snapshot $SNAP cannot be read. The data was not touched; $SERVICE is stopped."
  in_helper "" "find /data -mindepth 1 -delete && tar xzf /backup/$(basename "$SNAP") -C /data" >/dev/null \
    || die "RESTORE FAILED. The snapshot is $SNAP; restore it by hand before starting $SERVICE."
  up "$CURRENT" >/dev/null || die "ROLLBACK could not start $CURRENT. Data restored from $SNAP."
  assert_same_storage "the rollback" || die "ROLLBACK started $CURRENT but no container exists. Data restored from $SNAP."
  wait_healthy || die "ROLLBACK started $CURRENT but it is not healthy. Data restored from $SNAP. MANUAL INTERVENTION NEEDED."
  log "rolled back: $CURRENT is healthy"
}

# --- 3. start the new version ---------------------------------------------------------
log "starting $SERVICE $TARGET"
PHASE=upgrading  # from here, leaving for any reason rolls back (on_exit)
if ! up "$TARGET" >/dev/null; then
  log "starting $TARGET failed"; exit 1
fi
assert_same_storage "the upgrade to $TARGET" || { log "$TARGET left no container"; exit 1; }

# --- 4. healthy? ---------------------------------------------------------------------
if ! wait_healthy; then
  log "$TARGET did not become healthy"; exit 1
fi
PHASE=""
trap - EXIT HUP INT TERM
log "$TARGET is healthy"

# --- 5. remember the new version --------------------------------------------------------
if [ -n "$ENV_FILE" ]; then
  if grep -qE "^[[:space:]]*(export[[:space:]]+)?$VVAR=" "$ENV_FILE"; then
    sed -i -E "s|^([[:space:]]*(export[[:space:]]+)?$VVAR=).*|\1$TARGET|" "$ENV_FILE"
  else
    # Without this, a file with no final newline gets the version glued onto
    # its last line — onto a secret, say.
    [ -z "$(tail -c1 "$ENV_FILE")" ] || echo >> "$ENV_FILE"
    echo "$VVAR=$TARGET" >> "$ENV_FILE"
  fi
  log "$VVAR=$TARGET written to $ENV_FILE"
fi

# --- 6. keep the last N snapshots ---------------------------------------------------------
find "$SNAP_DIR" -maxdepth 1 -name "$SNAP_GLOB" -printf '%T@ %p\n' | sort -rn | tail -n +$((KEEP + 1)) |
  cut -d' ' -f2- | while IFS= read -r old; do rm -f -- "$old"; done
log "upgraded $SERVICE: $CURRENT -> $TARGET (kept the last $KEEP snapshot(s) in $SNAP_DIR)"
}

# ============================================================================

subject_usage() { sed -n '3,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
case "${1:-}" in
  upgrade) shift; action_upgrade "$@" ;;
  -h|--help|help) subject_usage ;;
  "") subject_usage >&2; exit 1 ;;
  *) echo "container.sh: unknown action '$1'. Actions: upgrade" >&2; exit 1 ;;
esac
