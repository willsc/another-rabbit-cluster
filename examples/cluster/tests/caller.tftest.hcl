mock_provider "aws" {
  alias = "target"
  mock_data "aws_region" {
    defaults = { region = "eu-central-1" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["eu-central-1a", "eu-central-1b", "eu-central-1c"] }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_data "aws_ssm_parameter" {
    defaults = { value = "ami-0123456789abcdef0" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
}

run "two_clusters_in_one_caller" {
  command   = plan
  providers = { aws.target = aws.target }
  module {
    source = "../../tests/fixtures/caller"
  }
  assert {
    condition = (
      module.cluster["blue"].region == "eu-central-1" && module.cluster["green"].region == "eu-central-1" &&
      module.cluster["blue"].amqps_endpoint == "amqps://amqp.blue.internal:5671" &&
      module.cluster["green"].ui_url == "https://ui.green.internal" &&
      length(distinct([for b in values(module.cluster["blue"].brokers) : b.az])) == 1 &&
      length(distinct([for b in values(module.cluster["green"].brokers) : b.az])) == 3 &&
      module.cluster["green"].network.vpc_cidr == "10.31.0.0/16"
    )
    error_message = "Each module instance must use the caller's region and its own endpoints, VPC and AZ layout."
  }
}

run "deployable_example" {
  command   = plan
  providers = { aws = aws.target }
  variables {
    region                   = "eu-central-1"
    availability_zones       = ["eu-central-1a"]
    multi_az                 = false
    tls_enabled              = false
    use_prefixed_ports       = true
    monitoring_instance_type = "m7i.large"
    broker_instance_type     = "r7i.large"
  }
  assert {
    condition = (
      output.region == "eu-central-1" && length(output.brokers) == 3 &&
      output.amqp_endpoint == "amqp://amqp.rmq-prod.internal:15672" && output.ui_url == "http://ui.rmq-prod.internal:180" &&
      output.monitoring.prometheus_url == "http://127.0.0.1:19090" &&
      alltrue([for b in values(output.brokers) : b.az == "eu-central-1a"])
    )
    error_message = "The example must forward its inputs, inherit module defaults and expose the connection and operations outputs."
  }
}

run "public_single_az_plaintext" {
  command   = plan
  providers = { aws = aws.target }
  variables {
    availability_zones = ["eu-central-1a"]
    multi_az           = false
    tls_enabled        = false
    public_access = {
      zone_name        = "example.com"
      monitoring_cidrs = ["192.0.2.8/32"]
    }
  }
  assert {
    condition = (
      output.public_endpoints.amqp_endpoint == "amqp://rmq-prod.example.com:5672" &&
      output.public_endpoints.ui_url == "http://rmq-prod.example.com:80" &&
      output.public_endpoints.prometheus_url == "http://rmq-prod.example.com:9090" &&
      output.public_endpoints.grafana_url == "http://rmq-prod.example.com:3000" &&
      length(output.public_endpoints.broker_metrics) == 3 &&
      output.ui_url == "http://ui.rmq-prod.internal"
    )
    error_message = "The cluster example must forward public access and expose the public endpoints while preserving its private endpoint outputs."
  }
}

run "example_forwards_public_certificate_choice" {
  command   = plan
  providers = { aws = aws.target }
  variables {
    availability_zones = ["eu-central-1a"]
    multi_az           = false
    public_access = {
      zone_name          = "example.com"
      certificate_source = "imported"
      certificate_arn    = "arn:aws:acm:eu-central-1:123456789012:certificate/11111111-2222-3333-4444-555555555555"
      amqp_cidrs         = ["192.0.2.8/32"]
    }
  }
  assert {
    condition = (
      output.public_endpoints.certificate_source == "imported" &&
      output.public_endpoints.certificate_arn == "arn:aws:acm:eu-central-1:123456789012:certificate/11111111-2222-3333-4444-555555555555" &&
      output.public_endpoints.amqp_endpoint == "amqps://rmq-prod.example.com:5671"
    )
    error_message = "The cluster example must forward the public certificate source and ARN to the module."
  }
}
