#!/usr/bin/env bash
# Run as root from a trusted checkout after deploy/install.sh on the V3 VM.
set -euo pipefail
umask 022
die() { echo "observability: $*" >&2; exit 1; }

[[ $EUID == 0 ]] || die "run as root"
here=$(cd "$(dirname "$0")" && pwd)
bash "$here/verify.sh" --firewall

conf=/etc/traceverity
PIW_PORT=
while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == PIW_PORT=* ]] || continue
    PIW_PORT=${line#PIW_PORT=}
    if [[ ! $PIW_PORT =~ ^[1-9][0-9]{3,4}$ ]] || ((PIW_PORT < 1024 || PIW_PORT > 65535)); then
        die "PIW_PORT must be 1024..65535"
    fi
done < "$conf/traceverity.env"
[[ -n $PIW_PORT && -s $conf/tls/server.crt ]] || die "missing V3 port or TLS certificate"

secret=$conf/observability-grafana.env
[[ ! -L $secret ]] || die "invalid Grafana environment path"
if [[ ! -e $secret ]]; then
    (
        umask 077
        password=$(openssl rand -base64 24)
        set -C
        printf 'GF_SECURITY_ADMIN_PASSWORD=%s\n' "$password" > "$secret"
    )
fi
if [[ ! -f $secret ]] || ! grep -Eq '^GF_SECURITY_ADMIN_PASSWORD=[A-Za-z0-9+/]{32}$' "$secret"; then
    die "invalid Grafana admin environment"
fi
chown root:root "$secret"
chmod 0600 "$secret"

services=(prometheus-node-exporter prometheus-blackbox-exporter prometheus loki alloy grafana-server)
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=l
policy=/usr/sbin/policy-rc.d
work=$(mktemp -d /usr/sbin/.traceverity.XXXXXXXX)
cleanup() {
    if [[ $policy -ef $work/policy ]]; then
        unlink "$policy"
    fi
    rm -rf -- "$work"
}
trap cleanup EXIT

# Loki ships a unit in /etc that takes precedence over a runtime mask.
# Keep the startup conditions in place on failure until a retry configures loopback.
for service in "${services[@]}"; do
    if systemctl is-active --quiet "$service.service"; then
        systemctl stop "$service.service"
    fi
    guard=/etc/systemd/system/$service.service.d/traceverity-installing.conf
    install -d -m 0755 "$(dirname "$guard")"
    printf '[Unit]\nConditionPathExists=!%s\n' "$guard" > "$guard"
done
systemctl daemon-reload
if [[ ! -e $policy && ! -L $policy ]]; then
    printf '#!/bin/sh\nexit 101\n' > "$work/policy"
    chmod 0755 "$work/policy"
    ln "$work/policy" "$policy"
fi

apt-get update
apt-get install -y --no-install-recommends ca-certificates curl gpg jq
install -d -m 0755 /etc/apt/keyrings
curl -fsS https://apt.grafana.com/gpg.key | gpg --dearmor > "$work/grafana.gpg"
install -m 0644 "$work/grafana.gpg" /etc/apt/keyrings/grafana.gpg
echo 'deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main' \
    > /etc/apt/sources.list.d/grafana.list
apt-get update
apt-get install -y --no-install-recommends -o Dpkg::Options::=--force-confold \
    prometheus prometheus-node-exporter prometheus-blackbox-exporter \
    grafana 'loki=3.7.*' alloy=1.23.0-1
cleanup
trap - EXIT

[[ " $(id -Gn alloy) " != *" traceverity "* ]] || die "alloy cannot belong to traceverity"
install -d -o prometheus -g prometheus -m 0755 /var/lib/prometheus/node-exporter
install -d -o loki -g "$(id -gn loki)" -m 0700 /var/lib/loki
install -d -o alloy -g alloy -m 0750 /var/lib/alloy
install -m 0755 "$here/collect_service_metrics.sh" /usr/local/lib/traceverity/ops/
install -m 0644 "$here/systemd"/traceverity-obs-metrics.* /etc/systemd/system/
for service in "${services[@]}"; do
    dropin=$service.service.d/traceverity.conf
    install -Dm 0644 "$here/systemd/$dropin" "/etc/systemd/system/$dropin"
done

sed "s/__PIW_PORT__/$PIW_PORT/g" "$here/prometheus/prometheus.yml" > /etc/prometheus/prometheus.yml
install -m 0644 "$here/prometheus/alerts.yml" "$here/blackbox/blackbox.yml" /etc/prometheus/
install -m 0644 "$here/loki/loki-config.yml" /etc/loki/
install -m 0644 "$here/alloy/config.alloy" /etc/alloy/
install -m 0644 "$here/grafana/grafana.ini" /etc/grafana/
for file in provisioning/datasources/datasources.yml provisioning/dashboards/dashboards.yml \
    dashboards/traceverity-ops.json; do
    install -Dm 0644 "$here/grafana/$file" "/etc/grafana/$file"
done

install -m 0644 "$here/nginx/traceverity-obs-format.conf" /etc/nginx/conf.d/
install -m 0644 "$here/nginx/traceverity-obs-logging.conf" /etc/nginx/snippets/
sed "s/__PIW_PORT__/$PIW_PORT/g" "$here/../nginx/snippets/traceverity-common.conf" \
    > /etc/nginx/snippets/traceverity-common.conf
nginx -t
promtool check config /etc/prometheus/prometheus.yml
alloy validate /etc/alloy/config.alloy
loki -verify-config=true -config.file=/etc/loki/loki-config.yml

for service in "${services[@]}"; do
    unlink "/etc/systemd/system/$service.service.d/traceverity-installing.conf"
done
systemctl daemon-reload
systemctl reload nginx
systemctl start traceverity-obs-metrics.service
systemctl enable --now traceverity-obs-metrics.timer
for service in "${services[@]}"; do
    systemctl enable "$service.service"
    systemctl restart "$service.service"
done
