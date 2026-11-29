resource "aws_lb" "service" {
  tags                             = local.cluster_tags
  for_each                         = local.services
  name                             = "${var.name}-${each.key}"
  internal                         = true
  load_balancer_type               = "network"
  subnets                          = [for s in aws_subnet.private : s.id]
  security_groups                  = [aws_security_group.role[each.key].id]
  enable_cross_zone_load_balancing = true
}

resource "aws_lb_target_group" "service" {
  tags                 = local.cluster_tags
  for_each             = local.services
  name                 = var.tls_enabled ? "${var.name}-${each.key}" : "${var.name}-${each.key}-plain"
  port                 = each.value.backend
  protocol             = "TCP"
  vpc_id               = aws_vpc.cluster.id
  deregistration_delay = 120
  lifecycle {
    create_before_destroy = true
  }
  health_check {
    protocol            = "HTTP"
    port                = "8080"
    path                = "/ready"
    matcher             = "200"
    interval            = 30
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "tls_passthrough" {
  tags              = local.cluster_tags
  for_each          = local.services
  load_balancer_arn = aws_lb.service[each.key].arn
  protocol          = "TCP"
  port              = each.value.port
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.service[each.key].arn
  }
}

resource "aws_lb_target_group_attachment" "broker" {
  for_each         = merge([for svc in keys(local.services) : { for node in keys(local.brokers) : "${svc}-${node}" => { svc = svc, node = node } }]...)
  target_group_arn = aws_lb_target_group.service[each.value.svc].arn
  target_id        = aws_instance.host[each.value.node].id
}

resource "aws_route53_record" "service" {
  for_each = local.services
  zone_id  = aws_route53_zone.private.zone_id
  name     = "${each.key}.${local.domain}"
  type     = "A"
  alias {
    name                   = aws_lb.service[each.key].dns_name
    zone_id                = aws_lb.service[each.key].zone_id
    evaluate_target_health = true
  }
}
