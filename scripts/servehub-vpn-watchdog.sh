#!/usr/bin/env bash
set -Eeuo pipefail

VPN_INTERFACE="awg0"
VPN_GATEWAY="10.8.0.1"
VPN_URL="http://10.8.0.1:9100/metrics"
VPN_CONTAINER="amnezia-client"

FAIL_THRESHOLD=5
RESTART_COOLDOWN=300

# Skip the planned Edge backup downtime (Workload local time).
MAINTENANCE_START="02:45"
MAINTENANCE_END="05:00"

STATE_DIR="/run/servehub-vpn-watchdog"
FAIL_FILE="${STATE_DIR}/failures"
LAST_RESTART_FILE="${STATE_DIR}/last_restart"

log() {
    echo "[$(date --iso-8601=seconds)] $*"
}

install -d -m 0700 "$STATE_DIR"

exec 9>"${STATE_DIR}/lock"
flock -n 9 || exit 0

vpn_probe() {
    [[ -d "/sys/class/net/${VPN_INTERFACE}" ]] || return 1

    # Primary check: request the existing Edge Node Exporter through awg0.
    if curl \
        --silent \
        --fail \
        --connect-timeout 3 \
        --max-time 5 \
        --interface "$VPN_INTERFACE" \
        "$VPN_URL" \
        -o /dev/null 2>/dev/null; then
        return 0
    fi

    # Fallback: ICMP connectivity to the Edge VPN address.
    if command -v ping >/dev/null 2>&1 &&
       ping -I "$VPN_INTERFACE" -c 1 -W 2 \
           "$VPN_GATEWAY" >/dev/null 2>&1; then
        return 0
    fi

    return 1
}

# Do not treat the planned Edge backup downtime as a VPN failure.
CURRENT_TIME="$(date +%H:%M)"
if [[ "$CURRENT_TIME" > "$MAINTENANCE_START" || "$CURRENT_TIME" == "$MAINTENANCE_START" ]] &&
   [[ "$CURRENT_TIME" < "$MAINTENANCE_END" ]]; then
    printf '0\n' > "$FAIL_FILE"
    exit 0
fi

# A healthy connection resets the consecutive-failure counter.
if vpn_probe; then
    PREVIOUS_FAILURES=0
    if [[ -r "$FAIL_FILE" ]]; then
        read -r PREVIOUS_FAILURES < "$FAIL_FILE" || true
    fi

    if [[ "$PREVIOUS_FAILURES" =~ ^[0-9]+$ ]] &&
       (( PREVIOUS_FAILURES > 0 )); then
        log "VPN connection restored. Failure counter reset."
    fi

    printf '0\n' > "$FAIL_FILE"
    exit 0
fi

# Count consecutive failed checks.
FAILURES=0
if [[ -r "$FAIL_FILE" ]]; then
    read -r FAILURES < "$FAIL_FILE" || true
fi

[[ "$FAILURES" =~ ^[0-9]+$ ]] || FAILURES=0
FAILURES=$((FAILURES + 1))
printf '%s\n' "$FAILURES" > "$FAIL_FILE"

log "VPN probe failed: ${FAILURES}/${FAIL_THRESHOLD}"
if (( FAILURES < FAIL_THRESHOLD )); then
    exit 0
fi

# Prevent repeated restarts when the tunnel cannot be restored.
NOW="$(date +%s)"
LAST_RESTART=0
if [[ -r "$LAST_RESTART_FILE" ]]; then
    read -r LAST_RESTART < "$LAST_RESTART_FILE" || true
fi
[[ "$LAST_RESTART" =~ ^[0-9]+$ ]] || LAST_RESTART=0

if (( LAST_RESTART > 0 && NOW - LAST_RESTART < RESTART_COOLDOWN )); then
    log "Restart suppressed by cooldown."
    exit 0
fi

if ! docker inspect "$VPN_CONTAINER" >/dev/null 2>&1; then
    log "Container ${VPN_CONTAINER} not found. Cannot restart VPN."
    exit 1
fi

# Capture diagnostic state before restarting the client.
log "VPN interface state:"
ip -s link show dev "$VPN_INTERFACE" || true
ip route get "$VPN_GATEWAY" || true
if command -v awg >/dev/null 2>&1; then
    awg show "$VPN_INTERFACE" latest-handshakes || true
fi

printf '%s\n' "$NOW" > "$LAST_RESTART_FILE"
log "Restarting container ${VPN_CONTAINER}..."

if ! docker restart --time 10 "$VPN_CONTAINER" >/dev/null; then
    log "Docker restart failed."
    exit 1
fi

log "Container restarted. Waiting for VPN recovery..."

# Wait up to 60 seconds for the tunnel to become reachable again.
for ((attempt=1; attempt<=12; attempt++)); do
    sleep 5
    if vpn_probe; then
        printf '0\n' > "$FAIL_FILE"
        log "VPN successfully restored after restart."
        exit 0
    fi
done

log "VPN is still unavailable after 60 seconds. Will retry after cooldown."
exit 1
