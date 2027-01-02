#!/usr/bin/env bash
set -euo pipefail

dir=/var/lib/prometheus/node-exporter
group=/sys/fs/cgroup/system.slice/traceverity.service
current=0
working_set=0
limit=0
present=0

# The unit may exit between any two reads.
if [[ -d $group ]] && systemctl is-active --quiet traceverity.service &&
    read -r usage < "$group/memory.current" &&
    read -r maximum < "$group/memory.max" &&
    inactive=$(awk '$1=="inactive_file" {print $2}' "$group/memory.stat") &&
    [[ $usage =~ ^[0-9]+$ && $inactive =~ ^[0-9]+$ && $maximum =~ ^(max|[0-9]+)$ ]]; then
    current=$usage
    working_set=$((usage > inactive ? usage - inactive : 0))
    if [[ $maximum != max ]]; then
        limit=$maximum
    fi
    present=1
fi

tmp=$(mktemp "$dir/.traceverity.XXXXXXXX")
trap 'rm -f -- "$tmp"' EXIT
cat > "$tmp" <<EOF
traceverity_service_memory_current_bytes $current
traceverity_service_memory_working_set_bytes $working_set
traceverity_service_memory_max_bytes $limit
traceverity_service_cgroup_present $present
EOF
chmod 0644 "$tmp"
mv -fT -- "$tmp" "$dir/traceverity.prom"
