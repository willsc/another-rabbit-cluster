locals {
  port_prefix = var.use_prefixed_ports ? "1" : ""
  amqp_port   = var.tls_enabled ? 5671 : 5672
  services = {
    amqp = { port = tonumber("${local.port_prefix}${local.amqp_port}"), backend = local.amqp_port, cidrs = var.amqps_client_cidrs }
    ui   = { port = tonumber("${local.port_prefix}${var.tls_enabled ? 443 : 80}"), backend = var.tls_enabled ? 15671 : 15672, cidrs = var.ui_client_cidrs }
  }
  metrics_port    = var.tls_enabled ? 15691 : 15692
  prometheus_port = tonumber("${local.port_prefix}9090")
  grafana_port    = tonumber("${local.port_prefix}3000")
  clients         = merge([for key, svc in local.services : { for cidr in svc.cidrs : "${key}-${cidr}" => { service = key, cidr = cidr } }]...)
}

resource "aws_security_group" "role" {
  tags        = local.cluster_tags
  for_each    = toset(["broker", "test", "ui", "amqp"])
  name_prefix = "${var.name}-${each.key}-"
  vpc_id      = aws_vpc.cluster.id
}

resource "aws_vpc_security_group_egress_rule" "host" {
  tags              = local.cluster_tags
  for_each          = { for pair in setproduct(["broker", "test"], [80, 443]) : "${pair[0]}-${pair[1]}" => pair }
  security_group_id = aws_security_group.role[each.value[0]].id
  ip_protocol       = "tcp"
  from_port         = each.value[1]
  to_port           = each.value[1]
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "test_amqps" {
  tags                         = local.cluster_tags
  security_group_id            = aws_security_group.role["test"].id
  referenced_security_group_id = aws_security_group.role["amqp"].id
  ip_protocol                  = "tcp"
  from_port                    = local.services.amqp.port
  to_port                      = local.services.amqp.port
}

resource "aws_vpc_security_group_egress_rule" "peer" {
  tags                         = local.cluster_tags
  for_each                     = toset(["4369", "25672"])
  security_group_id            = aws_security_group.role["broker"].id
  referenced_security_group_id = aws_security_group.role["broker"].id
  ip_protocol                  = "tcp"
  from_port                    = tonumber(each.key)
  to_port                      = tonumber(each.key)
}

resource "aws_vpc_security_group_egress_rule" "shovel" {
  tags              = local.cluster_tags
  for_each          = setunion(var.source_amqps_cidrs, var.source_network == null ? [] : [var.source_network.cidr])
  security_group_id = aws_security_group.role["broker"].id
  ip_protocol       = "tcp"
  from_port         = var.source_amqps_port
  to_port           = var.source_amqps_port
  cidr_ipv4         = each.key
}

resource "aws_vpc_security_group_ingress_rule" "test_to_lb" {
  tags                         = local.cluster_tags
  for_each                     = local.services
  security_group_id            = aws_security_group.role[each.key].id
  referenced_security_group_id = aws_security_group.role["test"].id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
}

resource "aws_vpc_security_group_ingress_rule" "clients" {
  tags              = local.cluster_tags
  for_each          = local.clients
  security_group_id = aws_security_group.role[each.value.service].id
  cidr_ipv4         = each.value.cidr
  ip_protocol       = "tcp"
  from_port         = local.services[each.value.service].port
  to_port           = local.services[each.value.service].port
}

locals {
  lb_ports = merge([for key, svc in local.services : { for port in [svc.backend, 8080] : "${key}-${port}" => { service = key, port = port } }]...)
}

resource "aws_vpc_security_group_ingress_rule" "from_lb" {
  tags                         = local.cluster_tags
  for_each                     = local.lb_ports
  security_group_id            = aws_security_group.role["broker"].id
  referenced_security_group_id = aws_security_group.role[each.value.service].id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
}

resource "aws_vpc_security_group_egress_rule" "to_broker" {
  tags                         = local.cluster_tags
  for_each                     = local.lb_ports
  security_group_id            = aws_security_group.role[each.value.service].id
  referenced_security_group_id = aws_security_group.role["broker"].id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
}

resource "aws_vpc_security_group_ingress_rule" "peer" {
  tags                         = local.cluster_tags
  for_each                     = toset(["4369", "25672"])
  security_group_id            = aws_security_group.role["broker"].id
  referenced_security_group_id = aws_security_group.role["broker"].id
  ip_protocol                  = "tcp"
  from_port                    = tonumber(each.key)
  to_port                      = tonumber(each.key)
}

# Standard UI traffic already uses the host HTTPS/HTTP egress rules.
resource "aws_vpc_security_group_egress_rule" "prefixed_ui" {
  count                        = var.use_prefixed_ports ? 1 : 0
  tags                         = local.cluster_tags
  security_group_id            = aws_security_group.role["test"].id
  referenced_security_group_id = aws_security_group.role["ui"].id
  ip_protocol                  = "tcp"
  from_port                    = local.services.ui.port
  to_port                      = local.services.ui.port
}

resource "aws_vpc_security_group_egress_rule" "scrape" {
  tags                         = local.cluster_tags
  security_group_id            = aws_security_group.role["test"].id
  referenced_security_group_id = aws_security_group.role["broker"].id
  ip_protocol                  = "tcp"
  from_port                    = local.metrics_port
  to_port                      = local.metrics_port
}

resource "aws_vpc_security_group_ingress_rule" "scrape" {
  tags                         = local.cluster_tags
  security_group_id            = aws_security_group.role["broker"].id
  referenced_security_group_id = aws_security_group.role["test"].id
  ip_protocol                  = "tcp"
  from_port                    = local.metrics_port
  to_port                      = local.metrics_port
}
