#!/usr/bin/env bash
set -euo pipefail

log() {
    printf '%s %s %s\n' "$(date -u +%FT%TZ)" "${0##*/}" "$*" | tee -a /var/log/traceverity/ops.log
}

trap 'log "ERROR resource collection failed line=$LINENO"' ERR
export LC_ALL=C
failed=0

check() {
    local metric=$1 value=$2 limit=$3 direction=$4
    if [[ ! $value =~ ^[0-9]+$ || ! $limit =~ ^[0-9]+$ ]]; then
        log "ERROR invalid measurement or threshold for $metric"
        exit 2
    fi
    if { [[ $direction == max ]] && ((10#$value >= 10#$limit)); } ||
       { [[ $direction == min ]] && ((10#$value <= 10#$limit)); }; then
        log "WARN $metric=$value $direction=$limit"
        failed=1
    else
        log "OK $metric=$value $direction=$limit"
    fi
}

for path in /var/lib/traceverity /var/backups /var/log/traceverity; do
    disk=$(df -P "$path" | awk 'NR == 2 {sub(/%$/, "", $5); print $5}')
    inodes=$(df -Pi "$path" | awk 'NR == 2 {sub(/%$/, "", $5); print $5}')
    check "disk_percent[$path]" "$disk" "${DISK_MAX_PERCENT:-85}" max
    check "inode_percent[$path]" "$inodes" "${INODE_MAX_PERCENT:-85}" max
done
available=$(awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2}
    END {if (t && a != "") print int(100*a/t); else exit 1}' /proc/meminfo)
restarts=$(systemctl show -p NRestarts --value traceverity)
check memory_available_percent "$available" "${MEMORY_MIN_AVAILABLE_PERCENT:-10}" min
check restarts "$restarts" "${MAX_RESTARTS:-3}" max
exit "$failed"
