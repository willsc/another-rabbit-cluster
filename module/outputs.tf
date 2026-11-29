output "test_login" {
  description = "SSM login command for the private smoke-test host."
  value       = "aws ssm start-session --region ${data.aws_region.current.region} --target ${aws_instance.monitoring.id}"
}
output "test_instance_id" {
  description = "EC2 instance ID of the smoke-test host."
  value       = aws_instance.monitoring.id
}
output "ui_tunnel" {
  description = "SSM port-forward command for the private management UI."
  value       = "aws ssm start-session --region ${data.aws_region.current.region} --target ${aws_instance.monitoring.id} --document-name AWS-StartPortForwardingSessionToRemoteHost --parameters 'host=ui.${local.domain},portNumber=${local.services.ui.port},localPortNumber=${var.tls_enabled ? 8443 : 8080}'"
}
output "ui_url" {
  description = "Private management URL using the selected transport."
  value       = "${var.tls_enabled ? "https" : "http"}://ui.${local.domain}${var.use_prefixed_ports ? format(":%d", local.services.ui.port) : ""}"
}
locals {
  amqp_endpoint = "${var.tls_enabled ? "amqps" : "amqp"}://amqp.${local.domain}:${local.services.amqp.port}"
}

output "amqp_endpoint" {
  description = "Private client URI using the selected transport."
  value       = local.amqp_endpoint
}
output "amqps_endpoint" {
  description = "Compatibility alias for amqp_endpoint. Returns amqp:// when TLS is disabled."
  value       = local.amqp_endpoint
}
output "admin_secret_arn" {
  description = "Secrets Manager ARN for the generated administrator credentials and public CA."
  value       = aws_secretsmanager_secret.material["admin"].arn
}
output "brokers" {
  description = "Broker map keyed by node name, including AZ, DNS address, EC2 and EBS IDs, and runtime secret ARN."
  value       = { for key, az in local.brokers : key => { az = az, instance_id = aws_instance.host[key].id, address = "${key}.${local.domain}", volume_id = aws_ebs_volume.data[key].id, secret_arn = aws_secretsmanager_secret.material[key].arn } }
}
output "signing_secret_arn" {
  description = "Secrets Manager ARN used by the leaf certificate renewal tool."
  value       = aws_secretsmanager_secret.material["authority"].arn
}
output "region" {
  description = "AWS region inherited from the caller provider."
  value       = data.aws_region.current.region
}
output "network" {
  description = "VPC and private routing information for clients and migration."
  value = {
    vpc_id                  = aws_vpc.cluster.id
    vpc_cidr                = var.vpc_cidr
    private_subnet_cidrs    = { for az, subnet in aws_subnet.private : az => subnet.cidr_block }
    private_route_table_ids = { for az, rt in aws_route_table.private : az => rt.id }
    source_peering_id       = one(aws_vpc_peering_connection.source[*].id)
  }
}

output "monitoring" {
  description = "Private monitoring host, persistent data disk, credentials and SSM tunnel commands."
  value = {
    instance_id        = aws_instance.monitoring.id
    volume_id          = aws_ebs_volume.monitoring.id
    grafana_secret_arn = aws_secretsmanager_secret.material["grafana"].arn
    grafana_url        = "http://127.0.0.1:${local.grafana_port}"
    prometheus_url     = "http://127.0.0.1:${local.prometheus_port}"
    broker_metrics     = { for broker in keys(local.brokers) : broker => "${var.tls_enabled ? "https" : "http"}://${broker}.${local.domain}:${local.metrics_port}/metrics" }
    tunnels = { for service, port in { grafana = local.grafana_port, prometheus = local.prometheus_port } :
      service => "aws ssm start-session --region ${data.aws_region.current.region} --target ${aws_instance.monitoring.id} --document-name AWS-StartPortForwardingSession --parameters 'portNumber=${port},localPortNumber=${port}'"
    }
  }
}
