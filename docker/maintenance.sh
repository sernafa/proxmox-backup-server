#!/usr/bin/env bash
#
# Emulates the upstream 'proxmox-backup-daily-update.timer' systemd unit:
# runs proxmox-daily-update once a day at 02:30 container-local time.
# The updater refreshes subscription status, MOTD and similar housekeeping.
#
set -u

RUN_AT="02:30"
LOG_DIR="/var/log/proxmox-backup"

log() { printf '[pbs-daily] %s\n' "$*"; }

LIBEXEC="$(find /usr/lib -maxdepth 2 -type d -name proxmox-backup | sort | head -n1)"
UPDATER="${LIBEXEC}/proxmox-daily-update"

if [ ! -x "$UPDATER" ]; then
    log "updater not found at $UPDATER; daily maintenance disabled"
    exit 1
fi

mkdir -p "$LOG_DIR"

# Seconds until the next RUN_AT, container-local time.
next_run_in() {
    local now target
    now="$(date +%s)"
    target="$(date -d "today ${RUN_AT}" +%s)"
    if [ "$target" -le "$now" ]; then
        target="$(date -d "tomorrow ${RUN_AT}" +%s)"
    fi
    printf '%s\n' "$((target - now))"
}

while :; do
    wait_secs="$(next_run_in)"
    log "next daily update in $((wait_secs / 3600))h $(((wait_secs % 3600) / 60))m"
    sleep "$wait_secs"

    log "running proxmox-daily-update"
    if ! "$UPDATER" >>"$LOG_DIR/daily-update.log" 2>&1; then
        log "daily update failed (see ${LOG_DIR}/daily-update.log)"
    fi
done
