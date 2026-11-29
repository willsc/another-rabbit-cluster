resource "aws_cloudwatch_log_group" "brokers" {
  tags              = local.cluster_tags
  name              = "/rabbitmq/${var.name}"
  retention_in_days = 30
}

resource "aws_cloudwatch_metric_alarm" "lb" {
  tags                = local.cluster_tags
  for_each            = local.services
  alarm_name          = "${var.name}-${each.key}-unhealthy"
  namespace           = "AWS/NetworkELB"
  metric_name         = "UnHealthyHostCount"
  statistic           = "Maximum"
  period              = 60
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  evaluation_periods  = 2
  treat_missing_data  = "breaching"
  dimensions = {
    LoadBalancer = aws_lb.service[each.key].arn_suffix
    TargetGroup  = aws_lb_target_group.service[each.key].arn_suffix
  }
  alarm_actions = var.alarm_action_arns
  ok_actions    = var.alarm_action_arns
}

resource "aws_iam_role" "snapshots" {
  tags        = local.cluster_tags
  name_prefix = "${var.name}-snapshots-"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "dlm.amazonaws.com" } }]
  })
}
data "aws_partition" "current" {}
resource "aws_iam_role_policy_attachment" "snapshots" {
  role       = aws_iam_role.snapshots.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AWSDataLifecycleManagerServiceRole"
}

resource "aws_dlm_lifecycle_policy" "snapshots" {
  tags               = local.cluster_tags
  description        = "Daily encrypted RabbitMQ data volume snapshots"
  execution_role_arn = aws_iam_role.snapshots.arn
  state              = "ENABLED"
  policy_details {
    resource_types = ["VOLUME"]
    target_tags    = { RabbitMQBackup = var.name }
    schedule {
      name      = "daily"
      copy_tags = true
      create_rule {
        interval      = 24
        interval_unit = "HOURS"
        times         = ["03:00"]
      }
      retain_rule {
        count = 14
      }
    }
  }
  depends_on = [aws_iam_role_policy_attachment.snapshots]
}

locals {
  broker_alerts = merge([for key in keys(local.brokers) : {
    for metric, threshold in { CertificateDaysRemaining = 30, DataDiskFreeBytes = 10000000000 } :
    "${key}-${metric}" => { broker = key, metric = metric, threshold = threshold }
    if metric != "CertificateDaysRemaining" || var.tls_enabled
  }]...)
}

resource "aws_cloudwatch_metric_alarm" "broker" {
  tags                = local.cluster_tags
  for_each            = local.broker_alerts
  alarm_name          = "${var.name}-${each.key}"
  namespace           = "RabbitMQ/EC2"
  metric_name         = each.value.metric
  dimensions          = { Domain = local.domain, Broker = each.value.broker }
  statistic           = "Minimum"
  period              = 600
  evaluation_periods  = 2
  threshold           = each.value.threshold
  comparison_operator = "LessThanOrEqualToThreshold"
  treat_missing_data  = "breaching"
  alarm_actions       = var.alarm_action_arns
  ok_actions          = var.alarm_action_arns
}
