#!/usr/bin/env bash
set -euo pipefail

log() {
    printf '%s %s %s\n' "$(date -u +%FT%TZ)" "${0##*/}" "$*" | tee -a /var/log/traceverity/ops.log
}

trap 'log "ERROR unexpected failure line=$LINENO"' ERR
port=${PIW_PORT:-8000}
failed=0
if ! systemctl is-active --quiet traceverity; then
    log "ERROR traceverity inactive"
    failed=1
fi

probe() {
    local url=$1 response
    shift
    if ! response=$(curl --fail --silent --show-error --noproxy '*' --max-time 10 \
        --retry 3 --retry-delay 2 --retry-connrefused "$@" "$url"); then
        log "ERROR request failed $url"
        failed=1
    elif ! jq -es 'length == 1 and (.[0] | .status == "ok" and
        .canonical_dataset.status == "ready" and .datasets.unavailable == 0)' \
        <<< "$response" >/dev/null; then
        log "ERROR dataset readiness failed $url"
        failed=1
    else
        log "OK ready $url"
    fi
}

probe "http://127.0.0.1:$port/api/health"
probe "https://127.0.0.1/api/health" --cacert /etc/traceverity/tls/server.crt
exit "$failed"
