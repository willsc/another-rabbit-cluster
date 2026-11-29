data "aws_iam_policy_document" "ec2" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

locals {
  monitoring_secret_keys = local.public_enabled ? ["grafana", "prometheus"] : ["grafana"]
  # public-tls holds the self-signed public identity and key. public-certificate holds only its public half.
  public_certificate_secret_keys = local.public_self_signed ? ["public-tls", "public-certificate"] : []
}

resource "aws_secretsmanager_secret" "material" {
  tags                    = local.cluster_tags
  for_each                = setunion(keys(local.hosts), ["authority", "admin"], local.monitoring_secret_keys, local.public_certificate_secret_keys)
  name_prefix             = "${var.name}/${each.key}-"
  recovery_window_in_days = 30
}

# AWS stores the secret values. Terraform passes only resource identifiers.
resource "terraform_data" "initialize" {
  triggers_replace = merge({
    secrets = { for key, secret in aws_secretsmanager_secret.material : key => secret.arn }
    domain  = local.domain
  }, { for key, value in { public_hostname = local.public_hostname } : key => value if local.public_self_signed })
  provisioner "local-exec" {
    command     = "python3 scripts/initialize.py"
    working_dir = path.module
    environment = {
      RMQ_SECRET_ARNS     = jsonencode(self.triggers_replace.secrets)
      RMQ_DOMAIN          = local.domain
      RMQ_PUBLIC_HOSTNAME = local.public_self_signed ? local.public_hostname : ""
      RMQ_PUBLIC_TAGS     = jsonencode(merge(local.cluster_tags, { Name = "${var.name}-public" }))
      AWS_REGION          = data.aws_region.current.region
    }
  }
}

resource "aws_iam_role" "host" {
  tags               = local.cluster_tags
  for_each           = local.hosts
  name_prefix        = "${var.name}-${each.key}-"
  assume_role_policy = data.aws_iam_policy_document.ec2.json
}

resource "aws_iam_instance_profile" "host" {
  tags        = local.cluster_tags
  for_each    = local.hosts
  name_prefix = "${var.name}-${each.key}-"
  role        = aws_iam_role.host[each.key].name
}

resource "aws_iam_role_policy" "host" {
  for_each = local.hosts
  role     = aws_iam_role.host[each.key].id
  name     = "runtime"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      { Effect = "Allow", Resource = "*", Action = [
        "ssm:UpdateInstanceInformation", "ssmmessages:CreateControlChannel", "ssmmessages:CreateDataChannel",
        "ssmmessages:OpenControlChannel", "ssmmessages:OpenDataChannel"
      ] },
      {
        Effect = "Allow"
        Resource = concat([aws_secretsmanager_secret.material[each.key].arn], [
          for key in local.monitoring_secret_keys : aws_secretsmanager_secret.material[key].arn if each.key == "test"
        ])
        Action = "secretsmanager:GetSecretValue"
      }
      ], each.key == "test" ? [] : [
      { Effect = "Allow", Resource = "${aws_cloudwatch_log_group.brokers.arn}:*", Action = ["logs:CreateLogStream", "logs:PutLogEvents"] }
      ], each.key == "test" ? [] : [
      { Effect = "Allow", Resource = "*", Action = "cloudwatch:PutMetricData", Condition = { StringEquals = { "cloudwatch:namespace" = "RabbitMQ/EC2" } } }
    ])
  })
}
