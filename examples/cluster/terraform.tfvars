region                   = "eu-west-1"
name                     = "rmq-prod"
node_count               = 3
multi_az                 = true
tls_enabled              = true
vpc_cidr                 = "10.84.0.0/16"
use_prefixed_ports       = false
broker_instance_type     = "m7i.large"
monitoring_instance_type = "t3.medium"
# Optional. Resize a specific broker, or omit for a uniform fleet.
# broker_instance_type_overrides = { rmq-2 = "m7i.xlarge" }

# Optional. Values must belong to the selected region. Retain AZ order after deployment.
# availability_zones = ["eu-west-1a", "eu-west-1b", "eu-west-1c"]
# ui_client_cidrs    = ["10.0.1.10/32"]
# amqps_client_cidrs = ["10.0.1.10/32"]
# alarm_action_arns  = ["arn:aws:sns:eu-west-1:123456789012:oncall"]
# Optional private migration path (same account and region, non-overlapping VPCs)
# source_network = { vpc_id = "vpc-0123456789abcdef0", cidr = "10.24.0.0/16" }
# For a privately issued source certificate use TF_VAR_migration_source_ca_pem
# or a migration_source_ca_pem PEM heredoc in this file.
