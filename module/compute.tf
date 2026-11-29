data "aws_ssm_parameter" "ubuntu" {
  name = "/aws/service/canonical/ubuntu/server/26.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}

resource "aws_ebs_volume" "data" {
  for_each          = local.brokers
  availability_zone = each.value
  encrypted         = true
  type              = "gp3"
  size              = var.data_gib
  tags              = merge(local.cluster_tags, { Name = "${var.name}-${each.key}-data", RabbitMQBackup = var.name })
}

locals {
  private_ips = { for host, az in local.hosts : host => cidrhost(aws_subnet.private[az].cidr_block, host == "test" ? 50 : 20 + tonumber(trimprefix(host, "rmq-"))) }
  cluster_config = {
    domain      = local.domain
    region      = data.aws_region.current.region
    tls_enabled = var.tls_enabled
  }
  config = merge(
    { for host in keys(local.brokers) : host => merge(local.cluster_config, {
      host       = host
      node_count = var.node_count
      image      = var.rabbitmq_image
      source_ca  = var.migration_source_ca_pem
      log_group  = aws_cloudwatch_log_group.brokers.name
      volume     = aws_ebs_volume.data[host].id
      secret     = aws_secretsmanager_secret.material[host].arn
    }) },
    { test = merge(local.cluster_config, {
      host             = "test"
      volume           = aws_ebs_volume.monitoring.id
      secret           = aws_secretsmanager_secret.material["test"].arn
      client_amqp_port = local.services.amqp.port
      client_ui_port   = local.services.ui.port
      monitoring = merge({
        targets         = [for broker in keys(local.brokers) : "${broker}.${local.domain}:${local.metrics_port}"]
        prometheus_port = local.prometheus_port
        grafana_port    = local.grafana_port
        grafana_secret  = aws_secretsmanager_secret.material["grafana"].arn
      }, local.public_enabled ? { public_secret = aws_secretsmanager_secret.material["prometheus"].arn } : {})
    }) }
  )
  cloud_init = { for host, cfg in local.config : host => join("\n", ["#cloud-config", yamlencode({
    write_files = concat([
      { path = "/opt/rmq/node.json", permissions = "0644", content = jsonencode(cfg) },
      { path = "/opt/rmq/bootstrap.sh", permissions = "0755", content = file("${path.module}/scripts/bootstrap.sh") },
      { path = "/opt/rmq/mount-data.sh", permissions = "0755", content = file("${path.module}/scripts/mount-data.sh") },
      { path = "/etc/systemd/system/rmq-bootstrap.service", permissions = "0644", content = file("${path.module}/scripts/bootstrap.service") }
      ], host == "test" ? concat([
        { path = "/usr/local/bin/rmq-smoke", permissions = "0755", content = file("${path.module}/scripts/smoke.py") }
        ], [for name in ["compose.yaml", "configure.py", "alerts.yml", "rabbitmq.json"] : {
          path = "/opt/rmq/monitoring/${name}", permissions = "0644", content = file("${path.module}/monitoring/${name}")
        }], local.public_monitoring_files) : [for script in ["configure.py", "broker.sh", "ready.py", "metrics.py", "distribution.conf"] : {
        path = "/opt/rmq/${script}", permissions = endswith(script, ".sh") ? "0755" : "0644", content = file("${path.module}/scripts/${script}")
    }])
    runcmd = ["systemctl daemon-reload", "systemctl enable --now --no-block rmq-bootstrap.service"]
  })]) }
}

resource "aws_route53_record" "broker" {
  for_each = local.brokers
  zone_id  = aws_route53_zone.private.zone_id
  name     = "${each.key}.${local.domain}"
  type     = "A"
  ttl      = 30
  records  = [local.private_ips[each.key]]
}

resource "aws_instance" "host" {
  for_each                    = local.brokers
  ami                         = data.aws_ssm_parameter.ubuntu.value
  instance_type               = lookup(var.broker_instance_type_overrides, each.key, var.broker_instance_type)
  subnet_id                   = aws_subnet.private[each.value].id
  private_ip                  = local.private_ips[each.key]
  associate_public_ip_address = false
  vpc_security_group_ids      = [aws_security_group.role["broker"].id]
  iam_instance_profile        = aws_iam_instance_profile.host[each.key].name
  user_data_base64            = base64gzip(local.cloud_init[each.key])
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  root_block_device {
    volume_type = "gp3"
    volume_size = 24
    encrypted   = true
  }
  tags = merge(local.cluster_tags, { Name = "${var.name}-${each.key}" })

  # Routine changes are rolled manually. A distribution protocol change needs a coordinated restart.
  lifecycle {
    ignore_changes       = [ami, user_data_base64]
    replace_triggered_by = [aws_lb_target_group.service["amqp"].port]
    precondition {
      condition     = length(setsubtract(keys(var.broker_instance_type_overrides), keys(local.brokers))) == 0
      error_message = "Instance type overrides must name brokers present in this cluster."
    }
    precondition {
      condition     = length(base64gzip(local.cloud_init[each.key])) <= 21844
      error_message = "Compressed EC2 user data exceeds 16 KiB. Supply only the public CA chain required for migration."
    }
  }
  depends_on = [
    terraform_data.initialize, aws_route53_record.broker, aws_route_table_association.private,
    aws_route_table_association.public, aws_route.private_egress, aws_iam_role_policy.host, aws_vpc_security_group_egress_rule.host
  ]
}

resource "aws_volume_attachment" "data" {
  for_each                       = local.brokers
  device_name                    = "/dev/sdf"
  volume_id                      = aws_ebs_volume.data[each.key].id
  instance_id                    = aws_instance.host[each.key].id
  stop_instance_before_detaching = true
}
