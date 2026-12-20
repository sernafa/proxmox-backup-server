#!/usr/bin/env bash
#
# Entrypoint for the Proxmox Backup Server container image.
#
# Replaces the systemd units the upstream package expects with direct
# supervision from this script:
#
#   proxmox-backup.service              -> proxmox-backup-api   (as root)
#   proxmox-backup-proxy.service        -> proxmox-backup-proxy (as user backup)
#   rsyslog.service                     -> rsyslogd, forwarded to stdout
#   proxmox-backup-daily-update.timer   -> maintenance.sh
#
set -Eeuo pipefail

CONFIG_DIR="/etc/proxmox-backup"
LIB_DIR="/var/lib/proxmox-backup"
RUN_DIR="/run/proxmox-backup"
LOG_DIR="/var/log/proxmox-backup"
PORT="8007"

# Environment knobs
: "${PASSWORD:=root}"       # root@pam password, applied on FIRST boot only
: "${PASSWORD_HASH:=}"      # optional: pre-hashed first-boot password (chpasswd -e)
: "${TZ:=UTC}"              # container timezone
: "${DATASTORE:=data}"      # default datastore created on first boot ('' disables)
: "${DEBUG:=false}"         # true: skip aborting on early startup failures

log()  { printf '[pbs] %s\n' "$*"; }
warn() { printf '[pbs] WARNING: %s\n' "$*" >&2; }
die()  { printf '[pbs] ERROR: %s\n' "$*" >&2; exit 1; }

is_true() { case "${1,,}" in 1|y|yes|true|on) return 0 ;; *) return 1 ;; esac }

# Graceful shutdown of every child we spawned.
shutdown() {
    local code="${1:-0}"
    trap - TERM INT
    log "Shutting down..."
    for pid in "${PROXY_PID:-}" "${API_PID:-}" "${MAINT_PID:-}" "${RSYSLOG_PID:-}"; do
        [ -n "$pid" ] || continue
        kill -TERM "$pid" 2>/dev/null || :
    done
    for pid in "${PROXY_PID:-}" "${API_PID:-}" "${MAINT_PID:-}" "${RSYSLOG_PID:-}"; do
        [ -n "$pid" ] || continue
        wait "$pid" 2>/dev/null || :
    done
    log "Stopped."
    exit "$code"
}
trap 'shutdown 0' TERM INT

# --- Sanity checks ---------------------------------------------------------

[ "$(id -u)" -eq 0 ] || die "the container must run as root"

LIBEXEC="$(find /usr/lib -maxdepth 2 -type d -name proxmox-backup | sort | head -n1)"
[ -n "$LIBEXEC" ] || die "cannot locate the proxmox-backup libexec directory"
for bin in proxmox-backup-api proxmox-backup-proxy proxmox-daily-update; do
    [ -x "$LIBEXEC/$bin" ] || die "missing executable: $LIBEXEC/$bin"
done
id backup >/dev/null 2>&1 || die "system user 'backup' is missing"

log "Proxmox Backup Server $(cat /etc/pbs-version 2>/dev/null || echo '?') starting..."
log "libexec: $LIBEXEC"

# --- root password ----------------------------------------------------------
# Applied only on the very first boot and persisted (as a hash) inside the
# configuration volume, so restarts and image upgrades never overwrite it.
# Afterwards it can be changed from the CLI or the PBS web UI:
#   docker exec -it pbs pbs-password 'newpassword'
# The supervision loop keeps the stored hash in sync with UI/API changes.
SHADOW_STORE="$CONFIG_DIR/.root-shadow"

if [ -s "$SHADOW_STORE" ]; then
    if printf 'root:%s\n' "$(cat "$SHADOW_STORE")" | chpasswd -e; then
        log "root password restored from configuration volume"
    else
        warn "could not restore the stored root password (corrupt $SHADOW_STORE?)"
    fi
else
    if [ -n "$PASSWORD_HASH" ]; then
        printf 'root:%s\n' "$PASSWORD_HASH" | chpasswd -e
        printf '%s\n' "$PASSWORD_HASH" > "$SHADOW_STORE"
        log "root password initialized from PASSWORD_HASH (first boot)"
    else
        printf 'root:%s\n' "$PASSWORD" | chpasswd
        awk -F: -v u=root '$1 == u { print $2 }' /etc/shadow > "$SHADOW_STORE"
        log "root password initialized from PASSWORD (first boot)"
    fi
    chmod 600 "$SHADOW_STORE"
fi

# --- timezone ----------------------------------------------------------------

zone="/usr/share/zoneinfo/${TZ}"
[ -e "$zone" ] || die "invalid TZ value: $TZ"
ln -snf "$zone" /etc/localtime
printf '%s\n' "$TZ" > /etc/timezone

# --- directories ---------------------------------------------------------------

# PBS expects /run to be a tmpfs so runtime state never survives a restart.
if ! awk '$2 == "/run" && $3 == "tmpfs" { found = 1 } END { exit !found }' /proc/mounts; then
    warn "/run is not a tmpfs; start the container with --tmpfs /run (or 'tmpfs: [/run]' in compose)"
fi

install -d -o backup -g backup -m 0700 "$CONFIG_DIR"
install -d -o backup -g backup -m 0755 "$LIB_DIR" "$LOG_DIR" "$RUN_DIR"

# On Docker Desktop (macOS/Windows), bind mounts accept chown but silently
# ignore it; PBS refuses to start unless the config dir belongs to 'backup'.
# Surface an explicit hint instead of letting the API die opaquely.
if [ "$(stat -c %u "$CONFIG_DIR" 2>/dev/null)" != "$(id -u backup)" ]; then
    warn "$CONFIG_DIR is not owned by the 'backup' user (owner: $(stat -c %u "$CONFIG_DIR" 2>/dev/null))"
    warn "if this is a Docker Desktop bind mount, use the named volumes from docker-compose.yml instead"
fi

# Clear runtime state left over by an unclean stop.
rm -f "$RUN_DIR"/*.pid "$RUN_DIR"/*.sock /dev/log 2>/dev/null || :

# --- syslog ---------------------------------------------------------------------
# The PBS daemons log through syslog; rsyslog forwards everything to the
# container stdout so `docker logs` shows it.

log "starting rsyslogd (log forwarding to stdout)"
rsyslogd -n -iNONE -f /etc/rsyslog.conf &
RSYSLOG_PID=$!

for _ in $(seq 1 50); do
    [ -S /dev/log ] && break
    sleep 0.1
done
if [ ! -S /dev/log ]; then
    warn "rsyslogd did not create /dev/log; logs may be lost"
fi

# Some PBS tools write to the journald sockets; point them at /dev/log too.
mkdir -p /run/systemd/journal
ln -sfn /dev/log /run/systemd/journal/syslog
ln -sfn /dev/log /run/systemd/journal/socket

# --- NFS client support -------------------------------------------------------
# nfs-common is preinstalled so datastores on remote NFS shares can be used.
# rpcbind/statd are required for NFSv3 mounts and file locking (NFSv4 mounts
# do not need them); start them best-effort.
if command -v rpcbind >/dev/null 2>&1; then
    rpcbind -w 2>/dev/null || warn "rpcbind did not start; NFSv3 mounts may be limited"
fi
if command -v rpc.statd >/dev/null 2>&1; then
    rpc.statd 2>/dev/null || warn "rpc.statd did not start; NFS file locking may fail"
fi

# --- Proxmox Backup API (core service) -------------------------------------------

log "starting proxmox-backup-api"
"$LIBEXEC/proxmox-backup-api" &
API_PID=$!

# The API creates a pid file (and, depending on version, a socket); either
# means it is up. Each glob is checked separately: a single combined `ls`
# would fail whenever one of the two globs matches nothing.
api_up() {
    ls "$RUN_DIR"/*.pid >/dev/null 2>&1 && return 0
    ls "$RUN_DIR"/*.sock >/dev/null 2>&1 && return 0
    return 1
}

api_ok=""
for _ in $(seq 1 60); do
    if api_up; then api_ok=1; break; fi
    kill -0 "$API_PID" 2>/dev/null || break
    sleep 1
done
if [ -z "$api_ok" ]; then
    warn "proxmox-backup-api did not come up; runtime state:"
    ls -la "$RUN_DIR" 2>/dev/null || :
    warn "check the logs above"
    is_true "$DEBUG" || shutdown 1
fi

# --- Proxmox Backup Proxy (web UI / REST API) -------------------------------------

log "starting proxmox-backup-proxy (web UI on https://0.0.0.0:$PORT)"
gosu backup "$LIBEXEC/proxmox-backup-proxy" &
PROXY_PID=$!

port_up() { ss -ltn 2>/dev/null | grep -q ":${PORT} "; }

proxy_ok=""
for _ in $(seq 1 120); do
    if port_up; then proxy_ok=1; break; fi
    kill -0 "$PROXY_PID" 2>/dev/null || break
    sleep 1
done
if [ -z "$proxy_ok" ]; then
    warn "nothing is listening on port $PORT yet; the healthcheck will report status"
fi

# --- Default datastore on first boot ------------------------------------------------

if [ -n "$DATASTORE" ] && [ ! -s "$CONFIG_DIR/datastore.cfg" ]; then
    log "creating default datastore '${DATASTORE}' at ${LIB_DIR}/${DATASTORE}"
    mkdir -p "$LIB_DIR/$DATASTORE"
    proxmox-backup-manager datastore create "$DATASTORE" "$LIB_DIR/$DATASTORE" \
        || warn "could not create datastore '${DATASTORE}'; create one from the web UI (Datastore -> Add)"
fi

# --- Daily maintenance ---------------------------------------------------------------

log "starting daily maintenance scheduler"
/usr/local/bin/maintenance.sh &
MAINT_PID=$!

# --- Ready -----------------------------------------------------------------------------

log "----------------------------------------------------------------"
log " Proxmox Backup Server is up: https://localhost:$PORT"
log " Login: user 'root@pam' with the configured PASSWORD"
log "----------------------------------------------------------------"

# --- Supervision loop -------------------------------------------------------------------

while :; do
    sleep 5

    if ! kill -0 "$API_PID" 2>/dev/null; then
        warn "proxmox-backup-api exited unexpectedly"
        shutdown 1
    fi

    if ! kill -0 "$PROXY_PID" 2>/dev/null; then
        warn "proxmox-backup-proxy exited unexpectedly"
        shutdown 1
    fi

    if ! kill -0 "$MAINT_PID" 2>/dev/null; then
        warn "maintenance scheduler died; restarting it"
        /usr/local/bin/maintenance.sh &
        MAINT_PID=$!
    fi

    # Keep the persisted root password hash in sync so password changes made
    # through the web UI or API survive container recreation.
    awk -F: -v u=root '$1 == u { print $2 }' /etc/shadow > "$SHADOW_STORE" 2>/dev/null || :
done
