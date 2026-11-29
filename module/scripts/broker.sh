#!/bin/bash
set -euo pipefail
cd /opt/rmq
host=$(jq -r .host node.json)
domain=$(jq -r .domain node.json)
# On a fresh volume only the seed may bootstrap independently. Peers wait
# for its distribution listener. Existing nodes can recover without the seed.
if [[ "$host" != rmq-1 && ! -d "/srv/rabbitmq/mnesia/rabbit@$host.$domain" ]]; then
  timeout 3 bash -c 'exec 3<>/dev/tcp/"$1"/25672' _ "rmq-1.$domain" || exit 1
fi
exec docker run --rm --name rabbitmq --network host --user 999:999 \
  --hostname "$host.$domain" --cap-drop ALL --security-opt no-new-privileges \
  --ulimit nofile=65536:65536 --stop-timeout 120 --env-file config/runtime.env \
  --mount type=bind,src=/opt/rmq/config,dst=/etc/rabbitmq,readonly \
  --mount type=bind,src=/srv/rabbitmq,dst=/var/lib/rabbitmq \
  --log-driver=awslogs --log-opt "awslogs-region=$(jq -r .region node.json)" \
  --log-opt "awslogs-group=$(jq -r .log_group node.json)" --log-opt "awslogs-stream=$host" \
  --log-opt mode=non-blocking --log-opt max-buffer-size=16m "$(jq -r .image node.json)"
