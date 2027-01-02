#!/usr/bin/env bash
# Dedicated Ubuntu 24.04 VM, trusted checkout, system-wide uv on root's PATH.
# sudo --preserve-env=SSH_CONNECTION bash deploy/install.sh --allow-cidr <management IPv4 CIDR> [--basic-auth] [--bpic12 <file>] [--web-dist-src <dir>]
# At a local VM console only, add --local-console when using sudo.
set -euo pipefail
umask 022
die() { echo "install: $*" >&2; exit 1; }

[[ $EUID == 0 ]] || die "run as root"
repo=$(cd "$(dirname "$0")/.." && pwd)
dist=$repo/web/dist
source_file=
cidr=${UFW_ALLOW_CIDR:-}
local_console=false
basic_auth=false
auth_snippet=/etc/nginx/snippets/traceverity-auth-basic.conf
htpasswd=/etc/nginx/traceverity.htpasswd
while (($#)); do
    case "$1" in
        --local-console) local_console=true; shift; continue ;;
        --basic-auth) basic_auth=true; shift; continue ;;
    esac
    (($# >= 2)) || die "missing value for $1"
    case "$1" in
        --allow-cidr) cidr=$2 ;;
        --web-dist-src) dist=$2 ;;
        --bpic12) source_file=$2 ;;
        *) die "unknown option: $1" ;;
    esac
    shift 2
done
if [[ $basic_auth == true || -e $auth_snippet || -L $auth_snippet ]]; then
    basic_auth=true
    [[ -f $htpasswd && ! -L $htpasswd && -s $htpasswd ]] ||
        die "Basic Auth requires a non-empty regular file (no symlink): $htpasswd"
fi
[[ -f $dist/index.html && -d $dist/assets ]] ||
    die "Build web/dist on the host with npm run build and transfer it, or pass --web-dist-src DIR"
dist=$(realpath "$dist")
[[ $dist != /var/www/traceverity && -z $(find "$dist" ! -type d ! -type f -print -quit) ]] ||
    die "use a separate build directory containing only regular files and directories"
command -v uv >/dev/null || die "install uv on root's PATH first"
[[ -n $cidr ]] || die "set UFW_ALLOW_CIDR or --allow-cidr to the trusted management network"
if [[ -n ${SUDO_USER:-} && -z ${SSH_CONNECTION:-} && $local_console == false ]]; then
    die "missing SSH connection details: use sudo --preserve-env=SSH_CONNECTION or --local-console at the VM console"
fi
cidr=$(/usr/bin/python3 - "$cidr" "${SSH_CONNECTION:-}" <<'PY'
import ipaddress
import sys

network = ipaddress.IPv4Network(sys.argv[1])
if not network.prefixlen:
    sys.exit("refusing unrestricted access")
if sys.argv[2]:
    client, _, _, port = sys.argv[2].split()
    if ipaddress.ip_address(client) not in network or port != "22":
        sys.exit("current SSH connection would be blocked")
print(network if network.prefixlen < 32 else network.network_address)
PY
)
if [[ -n $source_file ]]; then
    source_file=$(realpath "$source_file")
    expected=5cd9cc16b9bcb20bd4aae45666a5d87479ddbf47e6371618b6ad217174cecdf3
    [[ $(sha256sum < "$source_file") == "$expected  -" ]] || die "BPIC12 SHA-256 mismatch"
fi

app=/opt/traceverity
data=/var/lib/traceverity
conf=/etc/traceverity
env_file=$conf/traceverity.env
install -d -o root -g root -m 0755 "$conf" "$conf/tls"
if [[ ! -e $env_file ]]; then
    install -o root -g root -m 0600 "$repo/.env.example" "$env_file"
fi
chown root:root "$env_file"
chmod 0600 "$env_file"
# Restrict values shared by systemd and the installer to plain assignments.
while IFS= read -r line || [[ -n $line ]]; do
    case "$line" in
        ''|'#'*) continue ;;
        PIW_PORT=*|PIW_DATABASE=*|PIW_REGISTRY_ROOT=*|PIW_UPLOAD_ROOT=*|PIW_WEB_DIST=*)
            [[ $line =~ ^PIW_[A-Z_]+=([a-zA-Z0-9_./-]+)$ ]] || die "invalid PIW setting"
            export "${line?}"
            ;;
    esac
done < "$env_file"
if [[ ! $PIW_PORT =~ ^[1-9][0-9]{3,4}$ ]] || ((PIW_PORT < 1024 || PIW_PORT > 65535)); then
    die "PIW_PORT must be 1024..65535"
fi
[[ $PIW_WEB_DIST == /var/www/traceverity ]] || die "PIW_WEB_DIST must match Nginx root"
[[ $PIW_DATABASE =~ ^/var/lib/traceverity/[a-zA-Z0-9_-]+/[a-zA-Z0-9_-]+\.duckdb$ ]] ||
    die "use /var/lib/traceverity/<directory>/<name>.duckdb"
core=$(dirname "$PIW_DATABASE")
for path in "$core" "$PIW_REGISTRY_ROOT" "$PIW_UPLOAD_ROOT"; do
    [[ $path != "$data/raw" && $path =~ ^/var/lib/traceverity/[a-zA-Z0-9_-]+$ && ! -L $path ]] || die "invalid data directory"
done
[[ $core != "$PIW_REGISTRY_ROOT" && $core != "$PIW_UPLOAD_ROOT" && $PIW_REGISTRY_ROOT != "$PIW_UPLOAD_ROOT" ]] ||
    die "use separate data directories"

apt-get update
apt-get install -y ufw
# Refuse existing unrelated rules instead of resetting the administrator's firewall.
rules=$(LC_ALL=C ufw show added)
while read -r rule; do
    [[ $rule == ufw\ * ]] || continue
    allowed=false
    for port in 22 80 443; do
        if [[ $rule == "ufw allow proto tcp from $cidr to any port $port" ||
              $rule == "ufw allow from $cidr to any port $port proto tcp" ]]; then
            allowed=true
        fi
    done
    "$allowed" || die "review existing UFW rules on this dedicated VM before installing"
done <<< "$rules"
ufw default deny incoming
for port in 22 80 443; do
    ufw allow proto tcp from "$cidr" to any port "$port"
done
ufw --force enable
apt-get install -y nginx openssl curl jq python3-venv logrotate sudo
if [[ $basic_auth == true ]]; then
    chown root:www-data "$htpasswd"
    chmod 0640 "$htpasswd"
    install -m 0644 "$repo/deploy/nginx/snippets/traceverity-auth-basic.conf" "$auth_snippet"
    # Reuse the access log format that omits the authenticated username.
    install -m 0644 "$repo/deploy/observability/nginx/traceverity-obs-format.conf" /etc/nginx/conf.d/
    install -m 0644 "$repo/deploy/observability/nginx/traceverity-obs-logging.conf" /etc/nginx/snippets/
fi

getent group traceverity >/dev/null || groupadd --system traceverity
id traceverity >/dev/null 2>&1 ||
    useradd --system --gid traceverity --home-dir "$data" --shell /usr/sbin/nologin traceverity
[[ $(id -gn traceverity) == traceverity && $(id -u traceverity) != 0 ]] || die "invalid service account"
[[ " $(id -Gn www-data) " != *" traceverity "* ]] || die "www-data must not have application group access"

install -d -o root -g traceverity -m 0750 "$app" "$data" /var/log/traceverity
install -d -o traceverity -g traceverity -m 0750 "$core" "$PIW_REGISTRY_ROOT" "$PIW_UPLOAD_ROOT"
install -d -o root -g root -m 0700 /var/backups/traceverity
touch /var/log/traceverity/ops.log
chown root:traceverity /var/log/traceverity/ops.log
chmod 0660 /var/log/traceverity/ops.log
install -m 0644 "$repo/deploy/logrotate/traceverity" /etc/logrotate.d/traceverity
install -d -m 0755 /usr/local/lib/traceverity/ops
install -m 0755 "$repo"/scripts/ops/*.sh /usr/local/lib/traceverity/ops/
install -m 0644 "$repo"/deploy/systemd/traceverity* /etc/systemd/system/

install -m 0644 "$repo/pyproject.toml" "$repo/uv.lock" "$app/"
install -d -m 0755 "$app/src"
cp -R "$repo/src/piw" "$app/src/"
(
    cd "$app"
    unset UV_PROJECT_ENVIRONMENT VIRTUAL_ENV
    uv sync --frozen --no-dev --python /usr/bin/python3 --no-python-downloads --link-mode copy
)
chown -R root:traceverity "$app"
chmod -R g+rX,g-w,o-rwx "$app"
chmod 0750 "$app"

install -d -o root -g root -m 0755 "$PIW_WEB_DIST"
cp -R "$dist/." "$PIW_WEB_DIST/"
chown -R root:root "$PIW_WEB_DIST"
find "$PIW_WEB_DIST" -type d -exec chmod 0755 {} +
find "$PIW_WEB_DIST" -type f -exec chmod 0644 {} +

if [[ -z $source_file ]]; then
    echo "WARNING: no --bpic12 supplied. Existing DB retained. Health requires a ready DB." >&2
elif [[ -e $PIW_DATABASE ]]; then
    echo "Existing canonical database retained"
else
    raw=$data/raw
    install -d -o root -g traceverity -m 0750 "$raw"
    install -o root -g traceverity -m 0640 "$source_file" "$raw/BPI_Challenge_2012.xes.gz"
    pending_db=$core/.bpic12-install.duckdb
    cleanup_import() {
        sudo -u traceverity rm -f -- "$pending_db" "$pending_db.wal"
    }
    cleanup_import
    trap cleanup_import EXIT
    sudo -u traceverity "$app/.venv/bin/piw-slice0" --source "$raw/BPI_Challenge_2012.xes.gz" \
        --database "$pending_db" --report "$core/bpic2012-core-report.json"
    [[ ! -e $pending_db.wal ]] || die "initial database still has a WAL"
    sudo -u traceverity mv -T -- "$pending_db" "$PIW_DATABASE"
    trap - EXIT
fi

cert=$conf/tls/server.crt
key=$conf/tls/server.key
if [[ ! -f $cert && ! -f $key ]]; then
    ip=$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if ($i=="src") print $(i+1)}')
    [[ -n $ip ]] || die "no IPv4 route for certificate SAN"
    openssl req -x509 -newkey rsa:3072 -nodes -days 365 -subj "/CN=traceverity" \
        -addext "subjectAltName=IP:127.0.0.1,IP:$ip,DNS:localhost" -keyout "$key" -out "$cert"
fi
chmod 0600 "$key"
chmod 0644 "$cert"
sed "s/__PIW_PORT__/$PIW_PORT/g" "$repo/deploy/nginx/snippets/traceverity-common.conf" \
    > /etc/nginx/snippets/traceverity-common.conf
install -m 0644 "$repo/deploy/nginx/traceverity-selfsigned.conf" /etc/nginx/sites-available/traceverity
if [[ $(readlink -f /etc/nginx/sites-enabled/default) == /etc/nginx/sites-available/default ]]; then
    unlink /etc/nginx/sites-enabled/default
fi
ln -sfn /etc/nginx/sites-available/traceverity /etc/nginx/sites-enabled/traceverity
nginx -t
logrotate -d /etc/logrotate.conf
systemctl daemon-reload
systemctl enable traceverity.service nginx.service
systemctl restart traceverity.service nginx.service
systemctl enable --now traceverity-{healthcheck,resource,backup}.timer
ufw status verbose
