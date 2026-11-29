# Preserve the existing SSM host address in state when adopting the monitoring role.
moved {
  from = aws_instance.host["test"]
  to   = aws_instance.monitoring
}

resource "aws_ebs_volume" "monitoring" {
  availability_zone = local.hosts.test
  encrypted         = true
  type              = "gp3"
  size              = 40
  tags              = merge(local.cluster_tags, { Name = "${var.name}-monitoring-data", RabbitMQBackup = var.name })
}

resource "aws_instance" "monitoring" {
  ami                         = data.aws_ssm_parameter.ubuntu.value
  instance_type               = var.monitoring_instance_type
  subnet_id                   = aws_subnet.private[local.hosts.test].id
  private_ip                  = local.private_ips.test
  associate_public_ip_address = false
  vpc_security_group_ids      = [aws_security_group.role["test"].id]
  iam_instance_profile        = aws_iam_instance_profile.host["test"].name
  user_data_base64            = base64gzip(local.cloud_init.test)
  user_data_replace_on_change = true
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  root_block_device {
    volume_type = "gp3"
    volume_size = 24
    encrypted   = true
  }
  tags = merge(local.cluster_tags, { Name = "${var.name}-monitoring" })
  lifecycle {
    ignore_changes = [ami]
    precondition {
      condition     = length(base64gzip(local.cloud_init.test)) <= 21844
      error_message = "Compressed monitoring host user data exceeds the EC2 limit."
    }
  }
  depends_on = [
    terraform_data.initialize, aws_route_table_association.private, aws_route_table_association.public,
    aws_route.private_egress, aws_iam_role_policy.host, aws_vpc_security_group_egress_rule.host
  ]
}

resource "aws_volume_attachment" "monitoring" {
  device_name                    = "/dev/sdf"
  volume_id                      = aws_ebs_volume.monitoring.id
  instance_id                    = aws_instance.monitoring.id
  stop_instance_before_detaching = true
}

locals {
  public_monitoring_files = !local.public_enabled ? [] : [
    {
      path        = "/etc/systemd/system/rmq-bootstrap.service.d/public-monitoring.conf"
      permissions = "0644"
      content     = "[Service]\nExecStartPost=/opt/rmq/monitoring/public-bootstrap.sh\n"
    },
    {
      path        = "/opt/rmq/monitoring/public-bootstrap.sh"
      permissions = "0755"
      content     = file("${path.module}/monitoring/public-bootstrap.sh")
    },
    {
      path        = "/opt/rmq/monitoring/compose.override.yaml"
      permissions = "0644"
      content = yamlencode({ services = { grafana = { environment = {
        GF_SERVER_ROOT_URL = "${local.public_scheme}://${local.public_hostname}:${local.grafana_port}/"
      } } } })
    },
    {
      path        = "/opt/rmq/monitoring/public-nginx.conf"
      permissions = "0644"
      content = templatefile("${path.module}/monitoring/public-nginx.conf.tftpl", {
        bind_ip         = local.private_ips.test
        tls             = var.tls_enabled
        scheme          = local.public_scheme
        prometheus_port = local.prometheus_port
        grafana_port    = local.grafana_port
        domain          = local.domain
        brokers         = { for broker in keys(local.brokers) : broker => local.private_ips[broker] }
        metrics_port    = local.metrics_port
      })
    }
  ]
}
