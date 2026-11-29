terraform {
  required_version = ">= 1.10, < 2.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = var.region
}

module "rabbitmq" {
  source = "../../module"
  tags   = var.tags

  name                           = var.name
  node_count                     = var.node_count
  tls_enabled                    = var.tls_enabled
  multi_az                       = var.multi_az
  availability_zones             = var.availability_zones
  vpc_cidr                       = var.vpc_cidr
  broker_instance_type           = var.broker_instance_type
  broker_instance_type_overrides = var.broker_instance_type_overrides
  monitoring_instance_type       = var.monitoring_instance_type
  use_prefixed_ports             = var.use_prefixed_ports
  source_network                 = var.source_network
  source_amqps_cidrs             = var.source_amqps_cidrs
  source_amqps_port              = var.source_amqps_port
  data_gib                       = var.data_gib
  amqps_client_cidrs             = var.amqps_client_cidrs
  ui_client_cidrs                = var.ui_client_cidrs
  public_access                  = var.public_access
  alarm_action_arns              = var.alarm_action_arns
  rabbitmq_image                 = var.rabbitmq_image
  migration_source_ca_pem        = var.migration_source_ca_pem
}
