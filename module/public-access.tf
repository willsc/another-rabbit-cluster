locals {
  public_enabled  = var.public_access != null
  public_tls      = local.public_enabled && var.tls_enabled
  public_hostname = local.public_enabled ? "${var.name}.${trimsuffix(var.public_access.zone_name, ".")}" : null
  public_scheme   = var.tls_enabled ? "https" : "http"
  # acm, self_signed or imported when the public listeners use TLS, otherwise null.
  public_certificate_source = local.public_tls ? var.public_access.certificate_source : null
  public_self_signed        = local.public_certificate_source == "self_signed"
  public_certificate_arn = local.public_certificate_source == null ? null : {
    acm         = one(aws_acm_certificate_validation.public[*].certificate_arn)
    self_signed = one(terraform_data.public_certificate[*].output.arn)
    imported    = var.public_access.certificate_arn
  }[local.public_certificate_source]
  public_listeners = !local.public_enabled ? {} : {
    amqp       = { port = local.services.amqp.port, backend = local.services.amqp.backend, role = "broker", health = "/ready", cidrs = var.public_access.amqp_cidrs }
    ui         = { port = local.services.ui.port, backend = local.services.ui.backend, role = "broker", health = "/ready", cidrs = var.public_access.management_cidrs }
    prometheus = { port = local.prometheus_port, backend = local.prometheus_port, role = "test", health = "/-/ready", cidrs = var.public_access.monitoring_cidrs }
    grafana    = { port = local.grafana_port, backend = local.grafana_port, role = "test", health = "/api/health", cidrs = var.public_access.monitoring_cidrs }
  }
  public_ingress = merge({}, [for key, svc in local.public_listeners : {
    for cidr in svc.cidrs : "${key}-${cidr}" => { port = svc.port, cidr = cidr }
  }]...)
  public_backend_ports = merge(
    { for key, svc in local.public_listeners : key => { role = svc.role, port = svc.backend } },
    local.public_enabled ? { ready = { role = "broker", port = 8080 } } : {}
  )
  public_targets = merge({}, [for key, svc in local.public_listeners : {
    for host in(svc.role == "test" ? toset(["test"]) : toset(keys(local.brokers))) : "${key}-${host}" => { service = key, host = host }
  }]...)
}

data "aws_route53_zone" "public" {
  count        = local.public_enabled ? 1 : 0
  name         = var.public_access.zone_name
  private_zone = false
}

resource "aws_acm_certificate" "public" {
  count             = local.public_certificate_source == "acm" ? 1 : 0
  domain_name       = local.public_hostname
  validation_method = "DNS"
  tags              = local.cluster_tags
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "public_validation" {
  count   = local.public_certificate_source == "acm" ? 1 : 0
  zone_id = data.aws_route53_zone.public[0].zone_id
  name    = one(aws_acm_certificate.public[0].domain_validation_options).resource_record_name
  type    = one(aws_acm_certificate.public[0].domain_validation_options).resource_record_type
  records = [one(aws_acm_certificate.public[0].domain_validation_options).resource_record_value]
  ttl     = 60
}

resource "aws_acm_certificate_validation" "public" {
  count                   = local.public_certificate_source == "acm" ? 1 : 0
  certificate_arn         = aws_acm_certificate.public[0].arn
  validation_record_fqdns = [aws_route53_record.public_validation[0].fqdn]
}

# The initializer issues the self-signed identity from the cluster CA, stores it in Secrets Manager
# and imports it into ACM. Terraform reads only the public secret, so state never holds the key.
data "aws_secretsmanager_secret_version" "public_certificate" {
  count      = local.public_self_signed ? 1 : 0
  secret_id  = aws_secretsmanager_secret.material["public-certificate"].arn
  depends_on = [terraform_data.initialize]
}

locals {
  public_issued = local.public_self_signed ? jsondecode(nonsensitive(data.aws_secretsmanager_secret_version.public_certificate[0].secret_string)) : null
}

# Tracks the imported certificate and deletes it from ACM once the listeners release it.
# create_before_destroy orders the deletion after listener updates when switching certificate_source.
resource "terraform_data" "public_certificate" {
  count = local.public_self_signed ? 1 : 0
  input = { arn = local.public_issued.certificate_arn }
  provisioner "local-exec" {
    when        = destroy
    on_failure  = continue
    command     = "python3 scripts/release-certificate.py"
    working_dir = path.module
    environment = { RMQ_CERTIFICATE_ARN = self.output.arn }
  }
  lifecycle {
    create_before_destroy = true
  }
}

# ACM renews only the certificates it issues. Alert before a self-signed or imported certificate expires.
resource "aws_cloudwatch_metric_alarm" "public_certificate" {
  count               = contains(["self_signed", "imported"], coalesce(local.public_certificate_source, "none")) ? 1 : 0
  tags                = local.cluster_tags
  alarm_name          = "${var.name}-public-CertificateDaysRemaining"
  namespace           = "AWS/CertificateManager"
  metric_name         = "DaysToExpiry"
  dimensions          = { CertificateArn = local.public_certificate_arn }
  statistic           = "Minimum"
  period              = 86400
  evaluation_periods  = 1
  threshold           = 30
  comparison_operator = "LessThanOrEqualToThreshold"
  treat_missing_data  = "missing"
  alarm_actions       = var.alarm_action_arns
  ok_actions          = var.alarm_action_arns
}

resource "aws_security_group" "public" {
  count       = local.public_enabled ? 1 : 0
  name_prefix = "${var.name}-public-"
  vpc_id      = aws_vpc.cluster.id
  tags        = local.cluster_tags
}

resource "aws_vpc_security_group_ingress_rule" "public_client" {
  for_each          = local.public_ingress
  security_group_id = aws_security_group.public[0].id
  cidr_ipv4         = each.value.cidr
  ip_protocol       = "tcp"
  from_port         = each.value.port
  to_port           = each.value.port
  tags              = local.cluster_tags
}

resource "aws_vpc_security_group_egress_rule" "public_to_host" {
  for_each                     = local.public_backend_ports
  security_group_id            = aws_security_group.public[0].id
  referenced_security_group_id = aws_security_group.role[each.value.role].id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
  tags                         = local.cluster_tags
}

resource "aws_vpc_security_group_ingress_rule" "from_public_lb" {
  for_each                     = local.public_backend_ports
  security_group_id            = aws_security_group.role[each.value.role].id
  referenced_security_group_id = aws_security_group.public[0].id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
  tags                         = local.cluster_tags
}

resource "aws_lb" "public" {
  count                            = local.public_enabled ? 1 : 0
  name                             = "${var.name}-public"
  internal                         = false
  load_balancer_type               = "network"
  subnets                          = [for subnet in aws_subnet.public : subnet.id]
  enable_cross_zone_load_balancing = true
  security_groups                  = [aws_security_group.public[0].id]
  tags                             = local.cluster_tags
  depends_on                       = [aws_route_table_association.public]
}

resource "aws_lb_target_group" "public" {
  for_each             = local.public_listeners
  port                 = each.value.backend
  protocol             = var.tls_enabled ? "TLS" : "TCP"
  vpc_id               = aws_vpc.cluster.id
  deregistration_delay = 120
  tags                 = merge(local.cluster_tags, { Name = "${var.name}-public-${each.key}" })
  lifecycle {
    create_before_destroy = true
  }
  health_check {
    protocol = each.value.role == "broker" ? "HTTP" : upper(local.public_scheme)
    port     = each.value.role == "broker" ? "8080" : "traffic-port"
    path     = each.value.health
    matcher  = "200"
  }
}

resource "aws_lb_listener" "public" {
  for_each          = local.public_listeners
  load_balancer_arn = aws_lb.public[0].arn
  port              = each.value.port
  protocol          = var.tls_enabled ? "TLS" : "TCP"
  certificate_arn   = local.public_certificate_arn
  ssl_policy        = var.tls_enabled ? "ELBSecurityPolicy-TLS13-1-2-2021-06" : null
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.public[each.key].arn
  }
  tags = local.cluster_tags
  lifecycle {
    precondition {
      condition     = local.public_certificate_source == "imported" ? split(":", var.public_access.certificate_arn)[3] == data.aws_region.current.region : true
      error_message = "public_access.certificate_arn must identify an ACM certificate in the deployment region."
    }
  }
}

resource "aws_lb_target_group_attachment" "public" {
  for_each         = local.public_targets
  target_group_arn = aws_lb_target_group.public[each.value.service].arn
  target_id        = each.value.host == "test" ? aws_instance.monitoring.id : aws_instance.host[each.value.host].id
}

resource "aws_route53_record" "public" {
  count   = local.public_enabled ? 1 : 0
  zone_id = data.aws_route53_zone.public[0].zone_id
  name    = local.public_hostname
  type    = "A"
  alias {
    name                   = aws_lb.public[0].dns_name
    zone_id                = aws_lb.public[0].zone_id
    evaluate_target_health = true
  }
}

output "public_endpoints" {
  description = "Internet-facing client and monitoring URLs, the public certificate in use, and credential references when public_access is configured."
  value = !local.public_enabled ? null : {
    hostname           = local.public_hostname
    certificate_source = local.public_certificate_source
    certificate_arn    = local.public_certificate_arn
    # Secrets used by renew-leaf.py public. Clients verify against the CA in the admin secret.
    certificate_secret_arns = !local.public_self_signed ? null : {
      private = aws_secretsmanager_secret.material["public-tls"].arn
      public  = aws_secretsmanager_secret.material["public-certificate"].arn
    }
    amqp_endpoint         = "${var.tls_enabled ? "amqps" : "amqp"}://${local.public_hostname}:${local.services.amqp.port}"
    ui_url                = "${local.public_scheme}://${local.public_hostname}:${local.services.ui.port}"
    prometheus_url        = "${local.public_scheme}://${local.public_hostname}:${local.prometheus_port}"
    grafana_url           = "${local.public_scheme}://${local.public_hostname}:${local.grafana_port}"
    broker_metrics        = { for broker in keys(local.brokers) : broker => "${local.public_scheme}://${local.public_hostname}:${local.prometheus_port}/brokers/${broker}/metrics" }
    prometheus_secret_arn = aws_secretsmanager_secret.material["prometheus"].arn
    grafana_secret_arn    = aws_secretsmanager_secret.material["grafana"].arn
  }
}
