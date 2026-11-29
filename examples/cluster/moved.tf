# Adopt resources if this caller uses the state of the earlier standalone root.
moved {
  from = aws_security_group.role
  to   = module.rabbitmq.aws_security_group.role
}

moved {
  from = aws_vpc_security_group_egress_rule.host
  to   = module.rabbitmq.aws_vpc_security_group_egress_rule.host
}

moved {
  from = aws_vpc_security_group_egress_rule.test_amqps
  to   = module.rabbitmq.aws_vpc_security_group_egress_rule.test_amqps
}

moved {
  from = aws_vpc_security_group_egress_rule.peer
  to   = module.rabbitmq.aws_vpc_security_group_egress_rule.peer
}

moved {
  from = aws_vpc_security_group_egress_rule.shovel
  to   = module.rabbitmq.aws_vpc_security_group_egress_rule.shovel
}

moved {
  from = aws_vpc_security_group_ingress_rule.test_to_lb
  to   = module.rabbitmq.aws_vpc_security_group_ingress_rule.test_to_lb
}

moved {
  from = aws_vpc_security_group_ingress_rule.clients
  to   = module.rabbitmq.aws_vpc_security_group_ingress_rule.clients
}

moved {
  from = aws_vpc_security_group_ingress_rule.from_lb
  to   = module.rabbitmq.aws_vpc_security_group_ingress_rule.from_lb
}

moved {
  from = aws_vpc_security_group_egress_rule.to_broker
  to   = module.rabbitmq.aws_vpc_security_group_egress_rule.to_broker
}

moved {
  from = aws_vpc_security_group_ingress_rule.peer
  to   = module.rabbitmq.aws_vpc_security_group_ingress_rule.peer
}

moved {
  from = aws_ebs_volume.data
  to   = module.rabbitmq.aws_ebs_volume.data
}

moved {
  from = aws_route53_record.broker
  to   = module.rabbitmq.aws_route53_record.broker
}

moved {
  from = aws_instance.host
  to   = module.rabbitmq.aws_instance.host
}

moved {
  from = aws_volume_attachment.data
  to   = module.rabbitmq.aws_volume_attachment.data
}

moved {
  from = aws_secretsmanager_secret.material
  to   = module.rabbitmq.aws_secretsmanager_secret.material
}

moved {
  from = terraform_data.initialize
  to   = module.rabbitmq.terraform_data.initialize
}

moved {
  from = aws_iam_role.host
  to   = module.rabbitmq.aws_iam_role.host
}

moved {
  from = aws_iam_instance_profile.host
  to   = module.rabbitmq.aws_iam_instance_profile.host
}

moved {
  from = aws_iam_role_policy.host
  to   = module.rabbitmq.aws_iam_role_policy.host
}

moved {
  from = aws_lb.service
  to   = module.rabbitmq.aws_lb.service
}

moved {
  from = aws_lb_target_group.service
  to   = module.rabbitmq.aws_lb_target_group.service
}

moved {
  from = aws_lb_listener.tls_passthrough
  to   = module.rabbitmq.aws_lb_listener.tls_passthrough
}

moved {
  from = aws_lb_target_group_attachment.broker
  to   = module.rabbitmq.aws_lb_target_group_attachment.broker
}

moved {
  from = aws_route53_record.service
  to   = module.rabbitmq.aws_route53_record.service
}

moved {
  from = aws_vpc.cluster
  to   = module.rabbitmq.aws_vpc.cluster
}

moved {
  from = aws_internet_gateway.egress
  to   = module.rabbitmq.aws_internet_gateway.egress
}

moved {
  from = aws_subnet.public
  to   = module.rabbitmq.aws_subnet.public
}

moved {
  from = aws_subnet.private
  to   = module.rabbitmq.aws_subnet.private
}

moved {
  from = aws_route_table.public
  to   = module.rabbitmq.aws_route_table.public
}

moved {
  from = aws_route_table_association.public
  to   = module.rabbitmq.aws_route_table_association.public
}

moved {
  from = aws_eip.nat
  to   = module.rabbitmq.aws_eip.nat
}

moved {
  from = aws_nat_gateway.egress
  to   = module.rabbitmq.aws_nat_gateway.egress
}

moved {
  from = aws_route_table.private
  to   = module.rabbitmq.aws_route_table.private
}

moved {
  from = aws_route.private_egress
  to   = module.rabbitmq.aws_route.private_egress
}

moved {
  from = aws_vpc_peering_connection.source
  to   = module.rabbitmq.aws_vpc_peering_connection.source
}

moved {
  from = aws_route.to_source
  to   = module.rabbitmq.aws_route.to_source
}

moved {
  from = aws_route_table_association.private
  to   = module.rabbitmq.aws_route_table_association.private
}

moved {
  from = aws_route53_zone.private
  to   = module.rabbitmq.aws_route53_zone.private
}

moved {
  from = aws_cloudwatch_log_group.brokers
  to   = module.rabbitmq.aws_cloudwatch_log_group.brokers
}

moved {
  from = aws_cloudwatch_metric_alarm.lb
  to   = module.rabbitmq.aws_cloudwatch_metric_alarm.lb
}

moved {
  from = aws_iam_role.snapshots
  to   = module.rabbitmq.aws_iam_role.snapshots
}

moved {
  from = aws_iam_role_policy_attachment.snapshots
  to   = module.rabbitmq.aws_iam_role_policy_attachment.snapshots
}

moved {
  from = aws_dlm_lifecycle_policy.snapshots
  to   = module.rabbitmq.aws_dlm_lifecycle_policy.snapshots
}

moved {
  from = aws_cloudwatch_metric_alarm.broker
  to   = module.rabbitmq.aws_cloudwatch_metric_alarm.broker
}
