#!/bin/bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
cd /opt/rmq
host=$(python3 -c 'import json; print(json.load(open("node.json"))["host"])')
if [[ ! -e /opt/rmq/packages-ready ]]; then
  packages=(python3-boto3 jq docker.io)
  if ! command -v snap >/dev/null && ! systemctl cat amazon-ssm-agent.service >/dev/null 2>&1; then
    packages+=(snapd)
  fi
  if [[ "$host" == test ]]; then packages+=(python3-pika docker-compose-v2); fi
  apt-get -o Acquire::Retries=4 update
  apt-get -o Acquire::Retries=4 -o DPkg::Lock::Timeout=180 install -y "${packages[@]}"
  touch /opt/rmq/packages-ready
fi
if systemctl cat amazon-ssm-agent.service >/dev/null 2>&1; then
  systemctl enable --now amazon-ssm-agent.service
else
  snap list amazon-ssm-agent >/dev/null 2>&1 || snap install amazon-ssm-agent --classic
  snap start --enable amazon-ssm-agent
fi
volume=$(jq -r .volume node.json)
if [[ "$host" == test ]]; then
  /opt/rmq/mount-data.sh "$volume" /srv/rmq-monitoring
  install -d -o 65534 -g 65534 -m 0700 /srv/rmq-monitoring/prometheus
  install -d -o 472 -g 472 -m 0700 /srv/rmq-monitoring/grafana
  # Docker may restart these containers before cloud-init on a later boot.
  install -d /etc/systemd/system/docker.service.d
  cat >/etc/systemd/system/docker.service.d/rmq-monitoring.conf <<'UNIT'
[Unit]
RequiresMountsFor=/srv/rmq-monitoring
[Service]
ExecStartPre=/usr/bin/mountpoint -q /srv/rmq-monitoring
UNIT
  systemctl daemon-reload
  systemctl enable --now docker
  python3 /opt/rmq/monitoring/configure.py
  (cd /opt/rmq/monitoring && docker compose -p rmq-monitoring up -d)
  exit 0
fi
/opt/rmq/mount-data.sh "$volume" /srv/rabbitmq
chown 999:999 /srv/rabbitmq
chmod 0700 /srv/rabbitmq
python3 /opt/rmq/configure.py
systemctl enable --now docker
image=$(jq -r .image node.json)
docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image"

cat >/etc/systemd/system/rmq.service <<'UNIT'
[Unit]
Description=RabbitMQ broker
Requires=docker.service
After=docker.service network-online.target
RequiresMountsFor=/srv/rabbitmq
StartLimitIntervalSec=0

[Service]
ExecStartPre=/usr/bin/mountpoint -q /srv/rabbitmq
ExecStartPre=-/usr/bin/docker rm rabbitmq
ExecStart=/opt/rmq/broker.sh
ExecStop=/usr/bin/docker stop -t 120 rabbitmq
Restart=always
RestartSec=10
TimeoutStopSec=150

[Install]
WantedBy=multi-user.target
UNIT
cat >/etc/systemd/system/rmq-ready.service <<'UNIT'
[Unit]
Description=RabbitMQ load balancer readiness
After=network.target
[Service]
ExecStart=/usr/bin/python3 /opt/rmq/ready.py
Restart=always
RestartSec=5
NoNewPrivileges=true
ProtectSystem=strict
PrivateTmp=true
[Install]
WantedBy=multi-user.target
UNIT
cat >/etc/systemd/system/rmq-metrics.service <<'UNIT'
[Unit]
Description=Publish RabbitMQ host capacity and certificate expiry
RequiresMountsFor=/srv/rabbitmq
After=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /opt/rmq/metrics.py
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
UNIT
cat >/etc/systemd/system/rmq-metrics.timer <<'UNIT'
[Unit]
Description=Sample RabbitMQ host metrics
[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
RandomizedDelaySec=20
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl start rmq.service
systemctl restart rmq-ready.service
systemctl enable --now rmq-metrics.timer
