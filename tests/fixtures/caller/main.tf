terraform {
  required_providers {
    aws = { source = "hashicorp/aws" }
  }
}

provider "aws" {
  alias  = "target"
  region = "eu-central-1"
}

module "cluster" {
  source    = "../../../module"
  providers = { aws = aws.target }
  for_each = {
    blue  = { cidr = "10.30.0.0/16", zones = ["eu-central-1a"] }
    green = { cidr = "10.31.0.0/16", zones = ["eu-central-1a", "eu-central-1b", "eu-central-1c"] }
  }

  name               = each.key
  vpc_cidr           = each.value.cidr
  availability_zones = each.value.zones
  multi_az           = length(each.value.zones) > 1
}
