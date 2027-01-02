#!/usr/bin/env bash
set -euo pipefail

log() {
    printf '%s %s %s\n' "$(date -u +%FT%TZ)" "${0##*/}" "$*" | tee -a /var/log/traceverity/ops.log
}

umask 077
dest=/var/backups/traceverity
days=${BACKUP_RETENTION_DAYS:-14}
work=
pending=
cleanup() {
    local rc=$?
    if [[ -n $pending ]]; then rm -f -- "$pending"; fi
    if [[ -n $work ]]; then rm -rf -- "$work"; fi
    if ((rc != 0)); then log "ERROR backup or restore failed exit=$rc"; fi
}
trap cleanup EXIT
die() { log "ERROR $*"; exit 1; }
[[ $EUID == 0 && $days =~ ^[1-9][0-9]{0,4}$ ]] || die "root and positive retention days required"
exec 9>"$dest/.backup.lock"
flock -n 9 || die "another backup is running"
work=$(mktemp -d /tmp/traceverity.XXXXXXXX)
snapshot=$work/snapshot
restore=$work/restore
registry=$PIW_REGISTRY_ROOT/registry.json
mkdir -p "$snapshot/data/registry" "$restore"

# Never follow service-controlled symlinks while copying into the root-only archive.
if [[ -e $registry || -L $registry ]]; then
    cp -P -- "$registry" "$snapshot/data/registry/"
    saved=$snapshot/data/registry/registry.json
    [[ -f $saved && ! -L $saved ]] || die "invalid registry file"
    jq -es 'length == 1 and (.[0].datasets | type == "object")' "$saved" >/dev/null ||
        die "invalid registry JSON"
fi

check_wal() {
    local wal
    wal=$(find "$PIW_REGISTRY_ROOT" "$(dirname "$PIW_DATABASE")" -name '*.duckdb.wal' -print -quit)
    [[ -z $wal ]] || die "DuckDB WAL present, retry after checkpoint"
}
check_wal
[[ -f $PIW_DATABASE && ! -L $PIW_DATABASE ]] || die "missing canonical database"
cp -P -- "$PIW_DATABASE" "$snapshot/data/canonical.duckdb"
(
    cd "$PIW_REGISTRY_ROOT"
    find . -name '*.duckdb' -exec cp -P --parents -t "$snapshot/data/registry/" -- '{}' +
)
cp -RP -- "$PIW_UPLOAD_ROOT" "$snapshot/data/uploads"
cp /etc/traceverity/traceverity.env "$snapshot/"
special=$(find "$snapshot" ! -type f ! -type d -print -quit)
[[ -z $special ]] || die "snapshot contains symlinks or special files"
check_wal
if [[ -e $registry || -e $snapshot/data/registry/registry.json ]]; then
    cmp -s "$registry" "$snapshot/data/registry/registry.json" || die "registry changed during backup"
fi

(
    cd "$snapshot"
    find data traceverity.env -type f -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
)
archive=$dest/traceverity-$(date -u +%Y%m%dT%H%M%SZ).tar.gz
pending=$(mktemp "$dest/.pending.XXXXXXXX")
tar -czf "$pending" -C "$snapshot" .
tar -xzf "$pending" -C "$restore" --no-same-owner
cmp "$snapshot/SHA256SUMS" "$restore/SHA256SUMS"
(cd "$restore" && sha256sum --check --strict --quiet SHA256SUMS)

# DuckDB reads run without root privileges. Keep the environment and manifest private.
chgrp traceverity "$work" "$restore"
chmod 0710 "$work" "$restore"
chgrp -R traceverity "$restore/data"
chmod -R g+rX,g-w,o-rwx "$restore/data"
ready=$(runuser -u traceverity -- /opt/traceverity/.venv/bin/python -I - \
    "$PIW_DATABASE" "$PIW_REGISTRY_ROOT" "$restore/data" <<'PY'
from pathlib import Path
import sys

from piw.resolution import DatasetResolver

database, registry, restored = map(Path, sys.argv[1:])
restored_db = restored / "canonical.duckdb"
restored_registry = restored / "registry"
resolver = DatasetResolver(restored_db, restored_registry)
# Validate descriptors before items() can open a production DB via an absolute path.
for log_id in resolver.registry.log_ids():
    path = resolver.registry.get(log_id).database_path.resolve()
    if not path.is_relative_to(restored_registry):
        sys.exit("registry database escapes the restore directory")

original = DatasetResolver(database, registry).items()
items = resolver.items()
for item in items:
    path = item.database_path.resolve()
    if not path.is_relative_to(restored) or path.is_relative_to("/var/lib/traceverity"):
        sys.exit("unexpected restored database path")
if not items[0].is_ready or any(i.status == "unavailable" for i in items):
    sys.exit("restored database unavailable")
if [(i.log_id, i.status, i.dataset_id) for i in original] != [
    (i.log_id, i.status, i.dataset_id) for i in items
]:
    sys.exit("production and restored dataset readiness differ")
print(sum(i.is_ready for i in items))
PY
)
check_wal
mv -T -- "$pending" "$archive"
pending=
log "OK archive=${archive##*/} checksums verified, restored ready=$ready"
find "$dest" -maxdepth 1 -type f -name 'traceverity-*.tar.gz' -mmin "+$((days * 1440))" -delete
# Upload only after the local restore has passed.
if [[ -n ${BACKUP_S3_URI:-} ]]; then
    [[ $BACKUP_S3_URI == s3://?* ]] || die "expected an S3 URI"
    aws s3 cp "$archive" "${BACKUP_S3_URI%/}/" --sse AES256 --only-show-errors
    log "OK S3 upload"
fi
log "OK backup complete retention_days=$days"
