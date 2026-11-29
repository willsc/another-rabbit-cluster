mock_provider "aws" {
  mock_data "aws_region" {
    defaults = { region = "eu-west-1" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["eu-west-1a", "eu-west-1b", "eu-west-1c"] }
  }
  mock_data "aws_ssm_parameter" {
    defaults = { value = "ami-0123456789abcdef0" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
}

run "three_multi" {
  command = plan
  variables { tags = { Team = "messaging", Cluster = "overridden", RabbitMQBackup = "overridden" } }
  assert {
    condition = (
      aws_vpc.cluster.tags["Team"] == "messaging" && aws_vpc.cluster.tags["Cluster"] == "rmq-prod" &&
      aws_ebs_volume.data["rmq-1"].tags["RabbitMQBackup"] == "rmq-prod"
    )
    error_message = "Module tags must preserve the cluster identity and snapshot selector."
  }
  assert {
    condition = (
      output.amqp_endpoint == "amqps://amqp.rmq-prod.internal:5671" && output.ui_url == "https://ui.rmq-prod.internal" &&
      alltrue([for _, cfg in local.config : cfg.tls_enabled]) &&
      output.public_endpoints == null && length(aws_lb.public) == 0 && length(aws_lb_listener.public) == 0 &&
      output.monitoring.broker_metrics["rmq-1"] == "https://rmq-1.rmq-prod.internal:15691/metrics" &&
      length(aws_vpc_security_group_ingress_rule.public_client) == 0 && length(local.public_monitoring_files) == 0 &&
      length(local.hosts) == 4 && length(toset(values(local.brokers))) == 3 &&
      length(aws_nat_gateway.egress) == 3 && length(aws_lb_target_group_attachment.broker) == 6 &&
      alltrue([for host in values(aws_instance.host) : host.associate_public_ip_address == false && host.root_block_device[0].encrypted]) &&
      alltrue([for lb in values(aws_lb.service) : lb.internal && lb.enable_cross_zone_load_balancing]) &&
      aws_lb_listener.tls_passthrough["ui"].port == 443 && aws_lb_listener.tls_passthrough["amqp"].port == 5671
    )
    error_message = "Default deployment must have one private broker per AZ, independent egress and both internal listeners."
  }
}
run "five_multi" {
  command = plan
  variables { node_count = 5 }
  assert {
    condition = (
      length(aws_ebs_volume.data) == 5 && length(aws_lb_target_group_attachment.broker) == 10 &&
      length([for az in values(local.brokers) : az if az == "eu-west-1a"]) == 2 &&
      length([for az in values(local.brokers) : az if az == "eu-west-1b"]) == 2 &&
      length([for az in values(local.brokers) : az if az == "eu-west-1c"]) == 1
    )
    error_message = "Five-node multi-AZ placement must maintain a three-node majority after any single AZ outage."
  }
}
run "three_single" {
  command = plan
  variables { multi_az = false }
  assert {
    condition     = length(toset(values(local.brokers))) == 1 && length(aws_instance.host) == 3 && length(aws_lb.service) == 2
    error_message = "Single AZ must support both load balancers and an SSM test host."
  }
}
run "five_single" {
  command = plan
  variables {
    multi_az           = false
    node_count         = 5
    availability_zones = ["eu-west-1b"]
  }
  assert {
    condition     = length(local.brokers) == 5 && toset(values(local.brokers)) == toset(["eu-west-1b"]) && length(aws_nat_gateway.egress) == 1
    error_message = "All five brokers and egress must use the chosen AZ."
  }
}
run "bad_size" {
  command = plan
  variables { node_count = 4 }
  expect_failures = [var.node_count]
}
run "bad_az_count" {
  command = plan
  variables { availability_zones = ["eu-west-1a", "eu-west-1b"] }
  expect_failures = [aws_vpc.cluster]
}

run "migration_peering" {
  command = plan
  variables {
    source_network          = { vpc_id = "vpc-0123456789abcdef0", cidr = "10.24.0.0/16" }
    migration_source_ca_pem = "-----BEGIN CERTIFICATE-----\nbW9jaw==\n-----END CERTIFICATE-----"
  }
  assert {
    condition = (
      length(aws_route.to_source) == 3 && length(aws_vpc_peering_connection.source) == 1 &&
      alltrue([for r in aws_route.to_source : r.destination_cidr_block == "10.24.0.0/16"]) &&
      length(aws_cloudwatch_metric_alarm.broker) == 6 && length(aws_dlm_lifecycle_policy.snapshots.policy_details) == 1
    )
    error_message = "Migration needs a route in every broker AZ and operational protection on green."
  }
}

run "plaintext_transport" {
  command = plan
  variables {
    tls_enabled        = false
    amqps_client_cidrs = ["10.20.0.0/16"]
    ui_client_cidrs    = ["10.21.0.0/16"]
  }
  assert {
    condition = (
      output.amqp_endpoint == "amqp://amqp.rmq-prod.internal:5672" &&
      output.amqps_endpoint == output.amqp_endpoint && output.ui_url == "http://ui.rmq-prod.internal" &&
      aws_lb_listener.tls_passthrough["amqp"].port == 5672 && aws_lb_listener.tls_passthrough["ui"].port == 80 &&
      aws_lb_target_group.service["amqp"].port == 5672 && aws_lb_target_group.service["ui"].port == 15672 &&
      aws_vpc_security_group_egress_rule.test_amqps.to_port == 5672 &&
      aws_vpc_security_group_ingress_rule.clients["amqp-10.20.0.0/16"].to_port == 5672 &&
      aws_vpc_security_group_ingress_rule.clients["ui-10.21.0.0/16"].to_port == 80 &&
      aws_vpc_security_group_ingress_rule.from_lb["ui-15672"].to_port == 15672 &&
      alltrue([for _, cfg in local.config : cfg.tls_enabled == false]) &&
      alltrue([for alarm in values(aws_cloudwatch_metric_alarm.broker) : alarm.metric_name == "DataDiskFreeBytes"])
    )
    error_message = "Plaintext mode must agree across bootstrap, network rules, endpoints, and monitoring."
  }
}

run "prefixed_tls_and_instance_sizing" {
  command = plan
  variables {
    use_prefixed_ports             = true
    broker_instance_type           = "r7i.large"
    broker_instance_type_overrides = { rmq-2 = "r7i.xlarge" }
    monitoring_instance_type       = "m7i.large"
    amqps_client_cidrs             = ["10.20.0.0/16"]
    ui_client_cidrs                = ["10.21.0.0/16"]
    source_amqps_cidrs             = ["10.22.0.0/16"]
    source_amqps_port              = 15671
  }
  assert {
    condition = (
      aws_instance.host["rmq-1"].instance_type == "r7i.large" &&
      aws_instance.host["rmq-2"].instance_type == "r7i.xlarge" &&
      aws_instance.host["rmq-3"].instance_type == "r7i.large" &&
      aws_instance.monitoring.instance_type == "m7i.large" &&
      !aws_instance.monitoring.associate_public_ip_address && aws_instance.monitoring.root_block_device[0].encrypted &&
      aws_ebs_volume.monitoring.encrypted && aws_ebs_volume.monitoring.tags["RabbitMQBackup"] == "rmq-prod"
    )
    error_message = "Broker defaults, individual overrides and monitoring host sizing must be independent."
  }
  assert {
    condition = (
      output.amqp_endpoint == "amqps://amqp.rmq-prod.internal:15671" && output.ui_url == "https://ui.rmq-prod.internal:1443" &&
      aws_lb_listener.tls_passthrough["amqp"].port == 15671 && aws_lb_target_group.service["amqp"].port == 5671 &&
      aws_lb_listener.tls_passthrough["ui"].port == 1443 && aws_lb_target_group.service["ui"].port == 15671 &&
      aws_vpc_security_group_ingress_rule.clients["amqp-10.20.0.0/16"].to_port == 15671 &&
      aws_vpc_security_group_ingress_rule.clients["ui-10.21.0.0/16"].to_port == 1443 &&
      aws_vpc_security_group_egress_rule.prefixed_ui[0].to_port == 1443 && aws_vpc_security_group_egress_rule.test_amqps.to_port == 15671 &&
      aws_vpc_security_group_egress_rule.shovel["10.22.0.0/16"].to_port == 15671 &&
      aws_vpc_security_group_ingress_rule.scrape.to_port == 15691 && aws_vpc_security_group_egress_rule.scrape.to_port == 15691 &&
      local.config.test.monitoring.targets == [for i in range(1, 4) : "rmq-${i}.rmq-prod.internal:15691"] &&
      local.config.test.client_amqp_port == 15671 && local.config.test.client_ui_port == 1443 &&
      output.monitoring.grafana_url == "http://127.0.0.1:13000" && output.monitoring.prometheus_url == "http://127.0.0.1:19090"
    )
    error_message = "TLS clients and migration must reach the mapped listener while monitoring scrapes individual brokers."
  }
}
run "prefixed_plaintext" {
  command = plan
  variables {
    tls_enabled        = false
    use_prefixed_ports = true
    node_count         = 5
    multi_az           = false
  }
  assert {
    condition = (
      output.amqp_endpoint == "amqp://amqp.rmq-prod.internal:15672" && output.ui_url == "http://ui.rmq-prod.internal:180" &&
      aws_lb_listener.tls_passthrough["amqp"].port == 15672 && aws_lb_target_group.service["amqp"].port == 5672 &&
      aws_lb_listener.tls_passthrough["ui"].port == 180 && aws_lb_target_group.service["ui"].port == 15672 &&
      length(local.config.test.monitoring.targets) == 5 && aws_vpc_security_group_ingress_rule.scrape.to_port == 15692 &&
      alltrue([for host in values(aws_instance.host) : host.instance_type == "m7i.large"]) && aws_instance.monitoring.instance_type == "t3.medium"
    )
    error_message = "Plaintext mode must forward prefixed ports and monitor all five brokers at the default sizes."
  }
}
run "unknown_broker_override" {
  command = plan
  variables { broker_instance_type_overrides = { rmq-4 = "m7i.large" } }
  expect_failures = [aws_instance.host]
}

run "internet_tls" {
  command = plan
  variables {
    node_count         = 5
    use_prefixed_ports = true
    public_access = {
      zone_name        = "example.com."
      amqp_cidrs       = ["198.51.100.0/24"]
      management_cidrs = ["203.0.113.8/32"]
      monitoring_cidrs = ["192.0.2.17/32"]
    }
  }
  assert {
    condition = (
      !aws_lb.public[0].internal && length(aws_subnet.public) == 3 && aws_lb.public[0].enable_cross_zone_load_balancing &&
      aws_route53_record.public[0].name == "rmq-prod.example.com" && aws_acm_certificate.public[0].domain_name == "rmq-prod.example.com" &&
      alltrue([for listener in values(aws_lb_listener.public) : listener.protocol == "TLS"]) &&
      alltrue([for group in values(aws_lb_target_group.public) : group.protocol == "TLS"]) &&
      aws_lb_listener.public["amqp"].port == 15671 && aws_lb_target_group.public["amqp"].port == 5671 &&
      aws_lb_listener.public["ui"].port == 1443 && aws_lb_target_group.public["ui"].port == 15671 &&
      aws_lb_target_group.public["ui"].health_check[0].port == "8080" &&
      aws_lb_target_group.public["prometheus"].health_check[0].protocol == "HTTPS" &&
      length(aws_lb_target_group_attachment.public) == 12 && !aws_instance.monitoring.associate_public_ip_address
    )
    error_message = "Public TLS must terminate at the public NLB, encrypt the backend hop and route RabbitMQ and monitoring to their private targets."
  }
  assert {
    condition = (
      length(aws_vpc_security_group_ingress_rule.public_client) == 4 &&
      aws_vpc_security_group_ingress_rule.public_client["amqp-198.51.100.0/24"].to_port == 15671 &&
      aws_vpc_security_group_ingress_rule.public_client["ui-203.0.113.8/32"].to_port == 1443 &&
      aws_vpc_security_group_ingress_rule.public_client["grafana-192.0.2.17/32"].to_port == 13000 &&
      aws_vpc_security_group_ingress_rule.public_client["prometheus-192.0.2.17/32"].to_port == 19090 &&
      output.public_endpoints.broker_metrics["rmq-5"] == "https://rmq-prod.example.com:19090/brokers/rmq-5/metrics" &&
      output.public_endpoints.grafana_url == "https://rmq-prod.example.com:13000" &&
      contains(keys(local.config.test.monitoring), "public_secret") && contains(keys(aws_secretsmanager_secret.material), "prometheus") &&
      alltrue([for lb in values(aws_lb.service) : lb.internal])
    )
    error_message = "Public entry points must use separate allowlists and provide all monitoring URLs alongside the private services."
  }
  assert {
    condition = (
      output.public_endpoints.certificate_source == "acm" && output.public_endpoints.hostname == "rmq-prod.example.com" &&
      length(aws_acm_certificate_validation.public) == 1 && length(aws_route53_record.public_validation) == 1 &&
      length(terraform_data.public_certificate) == 0 && length(aws_cloudwatch_metric_alarm.public_certificate) == 0 &&
      output.public_endpoints.certificate_secret_arns == null &&
      length(setintersection(keys(aws_secretsmanager_secret.material), ["public-tls", "public-certificate"])) == 0
    )
    error_message = "The default public certificate must remain an ACM-issued, DNS-validated certificate that ACM renews."
  }
}

run "internet_self_signed" {
  command = plan
  variables {
    public_access = {
      zone_name          = "example.com"
      certificate_source = "self_signed"
      amqp_cidrs         = ["198.51.100.0/24"]
    }
  }
  assert {
    condition = (
      length(terraform_data.public_certificate) == 1 && length(aws_acm_certificate.public) == 0 &&
      length(aws_acm_certificate_validation.public) == 0 && length(aws_route53_record.public_validation) == 0 &&
      length(data.aws_secretsmanager_secret_version.public_certificate) == 1 &&
      alltrue([for listener in values(aws_lb_listener.public) : listener.protocol == "TLS"]) &&
      aws_route53_record.public[0].name == "rmq-prod.example.com" &&
      terraform_data.initialize.triggers_replace.public_hostname == "rmq-prod.example.com"
    )
    error_message = "Self-signed public TLS must import a cluster-CA certificate instead of requesting and validating one in ACM."
  }
  assert {
    condition = (
      length(setintersection(keys(aws_secretsmanager_secret.material), ["public-tls", "public-certificate"])) == 2 &&
      length(setintersection(local.monitoring_secret_keys, ["public-tls", "public-certificate"])) == 0 &&
      output.public_endpoints.certificate_source == "self_signed" &&
      aws_cloudwatch_metric_alarm.public_certificate[0].threshold == 30 &&
      aws_cloudwatch_metric_alarm.public_certificate[0].namespace == "AWS/CertificateManager"
    )
    error_message = "The self-signed identity must stay out of host policies and alert before it expires."
  }
}

run "internet_imported" {
  command = plan
  variables {
    use_prefixed_ports = true
    public_access = {
      zone_name          = "example.com"
      certificate_source = "imported"
      certificate_arn    = "arn:aws:acm:eu-west-1:123456789012:certificate/11111111-2222-3333-4444-555555555555"
      management_cidrs   = ["203.0.113.8/32"]
    }
  }
  assert {
    condition = (
      alltrue([for listener in values(aws_lb_listener.public) : listener.certificate_arn == "arn:aws:acm:eu-west-1:123456789012:certificate/11111111-2222-3333-4444-555555555555"]) &&
      length(aws_acm_certificate.public) == 0 && length(terraform_data.public_certificate) == 0 &&
      length(aws_route53_record.public_validation) == 0 && length(data.aws_secretsmanager_secret_version.public_certificate) == 0 &&
      output.public_endpoints.certificate_arn == "arn:aws:acm:eu-west-1:123456789012:certificate/11111111-2222-3333-4444-555555555555" &&
      aws_cloudwatch_metric_alarm.public_certificate[0].dimensions.CertificateArn == output.public_endpoints.certificate_arn &&
      output.public_endpoints.ui_url == "https://rmq-prod.example.com:1443"
    )
    error_message = "An imported certificate must be presented by every public listener without requesting a new one."
  }
}

run "imported_certificate_in_other_region" {
  command = plan
  variables {
    public_access = {
      zone_name          = "example.com"
      certificate_source = "imported"
      certificate_arn    = "arn:aws:acm:us-east-1:123456789012:certificate/11111111-2222-3333-4444-555555555555"
    }
  }
  expect_failures = [aws_lb_listener.public]
}

run "imported_without_arn" {
  command = plan
  variables {
    public_access = { zone_name = "example.com", certificate_source = "imported" }
  }
  expect_failures = [var.public_access]
}

run "arn_without_imported_source" {
  command = plan
  variables {
    public_access = {
      zone_name       = "example.com"
      certificate_arn = "arn:aws:acm:eu-west-1:123456789012:certificate/11111111-2222-3333-4444-555555555555"
    }
  }
  expect_failures = [var.public_access]
}

run "unknown_certificate_source" {
  command = plan
  variables {
    public_access = { zone_name = "example.com", certificate_source = "letsencrypt" }
  }
  expect_failures = [var.public_access]
}

run "malformed_certificate_arn" {
  command = plan
  variables {
    public_access = { zone_name = "example.com", certificate_source = "imported", certificate_arn = "arn:aws:iam::123456789012:server-certificate/rmq" }
  }
  expect_failures = [var.public_access]
}

run "invalid_public_cidr" {
  command = plan
  variables {
    public_access = { zone_name = "example.com", monitoring_cidrs = ["203.0.113.999/32"] }
  }
  expect_failures = [var.public_access]
}

run "public_monitoring_only" {
  command = plan
  variables {
    tls_enabled = false
    multi_az    = false
    public_access = {
      zone_name          = "example.com"
      certificate_source = "self_signed"
      monitoring_cidrs   = ["192.0.2.12/32"]
    }
  }
  assert {
    condition = (
      toset(keys(aws_vpc_security_group_ingress_rule.public_client)) == toset(["grafana-192.0.2.12/32", "prometheus-192.0.2.12/32"]) &&
      length(aws_acm_certificate.public) == 0 && length(aws_acm_certificate_validation.public) == 0 &&
      length(terraform_data.public_certificate) == 0 && output.public_endpoints.certificate_source == null &&
      !contains(keys(aws_secretsmanager_secret.material), "public-tls") &&
      alltrue([for listener in values(aws_lb_listener.public) : listener.protocol == "TCP"]) &&
      aws_lb_target_group.public["prometheus"].health_check[0].protocol == "HTTP" &&
      local.public_backend_ports["grafana"].role == "test" && local.public_backend_ports["amqp"].role == "broker"
    )
    error_message = "Omitted allowlists must keep AMQP and management closed, and plaintext monitoring must reach the monitoring host."
  }
}
