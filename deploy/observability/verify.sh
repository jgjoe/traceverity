#!/usr/bin/env bash
set -euo pipefail
die() { echo "verify: $*" >&2; exit 1; }
[[ $EUID == 0 ]] || die "run as root"

firewall=$(LC_ALL=C ufw status verbose)
if ! grep -qx 'Status: active' <<< "$firewall" ||
    ! grep -q '^Default: deny (incoming)' <<< "$firewall"; then
    die "require active UFW with deny incoming"
fi
# Accept only the dedicated V3 VM's inbound TCP exceptions, including on a rerun.
awk '/(ALLOW|LIMIT) IN/ && $1 !~ /^(22|80|443)\/tcp$/ {exit 1}' <<< "$firewall" ||
    die "unexpected UFW incoming exception"
echo "UFW active, incoming denied except V3 ports"
if [[ ${1:-} == --firewall ]]; then
    exit 0
fi

for unit in prometheus prometheus-node-exporter prometheus-blackbox-exporter \
    loki alloy grafana-server traceverity-obs-metrics.timer; do
    systemctl is-active --quiet "$unit" || die "$unit inactive"
    systemctl is-enabled --quiet "$unit" || die "$unit disabled"
done
secret=/etc/traceverity/observability-grafana.env
[[ $(stat -c '%U:%G:%a' "$secret") == root:root:600 ]] || die "Grafana credential permissions"
[[ $(systemctl show -p User --value traceverity-obs-metrics.service) == prometheus ]] ||
    die "unexpected metrics user"
pid=$(systemctl show -p MainPID --value alloy)
groups=$(awk '/^Groups:/ {$1=""; print}' "/proc/$pid/status")
for group in adm systemd-journal; do
    [[ " $groups " == *" $(getent group "$group" | cut -d: -f3) "* ]] || die "Alloy lacks $group"
done
[[ " $groups " != *" $(getent group traceverity | cut -d: -f3) "* ]] || die "Alloy in app group"

get() {
    curl --noproxy '*' --max-time 5 -fsS "$@"
}
grafana() {
    # The credential never appears on the process command line.
    sed -n 's/^GF_SECURITY_ADMIN_PASSWORD=/user = "admin:/p' "$secret" |
        sed 's/$/"/' | get --config - "http://127.0.0.1:3000/api/$1"
}
prom=http://127.0.0.1:9090/api/v1
query() {
    get -G --data-urlencode "query=$1" "$prom/query" | jq -e "$2" >/dev/null
}

ready() {
    get http://127.0.0.1:3100/ready >/dev/null || return 1
    get http://127.0.0.1:12345/-/ready >/dev/null || return 1
    query 'probe_success{job=~"blackbox_http_internal|blackbox_https_nginx"}' \
        '(.data.result | length) == 2 and all(.data.result[]; .value[1] == "1")' || return 1
    query 'traceverity_service_cgroup_present == 1 and traceverity_service_memory_max_bytes > 0
        and traceverity_service_memory_current_bytes > 0 and traceverity_service_memory_working_set_bytes >= 0
        and node_vmstat_oom_kill and ignoring(name) node_systemd_service_restart_total{name="traceverity.service"}' \
        '.data.result | length == 1' || return 1
    get "$prom/rules" | jq -e '[.data.groups[].rules[] | select(.health=="ok") | .name] |
        contains(["TraceVerityHealthProbeDown","TraceVerityDiskUsageHigh","TraceVerityServiceMemoryOrOOM"])' \
        >/dev/null || return 1
    get http://127.0.0.1:3100/loki/api/v1/label/source/values |
        jq -e '.data | contains(["nginx_access","journal"])' >/dev/null || return 1
    grafana datasources | jq -e '[.[].uid] | contains(["tv-prometheus","tv-loki"])' >/dev/null || return 1
    grafana dashboards/uid/traceverity-ops |
        jq -e '.dashboard.uid == "traceverity-ops" and (.dashboard.panels | length > 0)' >/dev/null
}

# Allow for the first scrape, journal entries, and Loki's readiness delay.
deadline=$((SECONDS + 120))
until ready; do
    ((SECONDS < deadline)) || die "readiness, metrics, rules, logs or provisioning missing"
    sleep 5
done

listeners=$(ss -H -lnt)
for port in 9090 9100 9115 3100 9096 12345 3000; do
    addresses=$(awk -v port="$port" '$4 ~ (":" port "$") {print $4}' <<< "$listeners")
    [[ $addresses == "127.0.0.1:$port" ]] || die "missing or non-loopback TCP listener on $port"
done
echo "Loopback listeners, probes, memory, restarts, OOM counters, rules, logs and Grafana verified"
