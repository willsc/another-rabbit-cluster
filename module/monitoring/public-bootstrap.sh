#!/bin/bash
set -euo pipefail
cd /opt/rmq/monitoring
if ! command -v nginx >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o Acquire::Retries=4 update
  apt-get -o Acquire::Retries=4 -o DPkg::Lock::Timeout=180 install -y nginx
fi

# Install the password hash atomically. The cleartext travels only through the pipe.
umask 077
password_file=$(mktemp /etc/nginx/.rmq-password.XXXXXX)
trap 'rm -f "$password_file"' EXIT
printf 'prometheus:' > "$password_file"
python3 - <<'PY' | openssl passwd -6 -stdin >> "$password_file"
import boto3
import json
from pathlib import Path

node = json.loads(Path("/opt/rmq/node.json").read_text())
api = boto3.client("secretsmanager", region_name=node["region"])
secret = api.get_secret_value(SecretId=node["monitoring"]["public_secret"])
print(json.loads(secret["SecretString"])["password"])
PY
chgrp www-data "$password_file"
chmod 0640 "$password_file"
mv "$password_file" /etc/nginx/rmq-password

# The public NLB presents the public certificate to clients. This identity encrypts only the backend hop.
if jq -e '.tls_enabled' /opt/rmq/node.json >/dev/null && [[ ! -s /etc/nginx/rmq.crt || ! -s /etc/nginx/rmq.key ]]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=rmq-monitoring \
    -keyout /etc/nginx/rmq.key -out /etc/nginx/rmq.crt
fi
install -m 0644 public-nginx.conf /etc/nginx/conf.d/rmq-monitoring.conf
nginx -t
systemctl enable --now nginx
systemctl reload nginx
