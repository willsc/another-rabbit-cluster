terraform {
  required_version = ">= 1.10, < 2.0"
}

variable "config_file" {
  type = string
}

variable "plan_file" {
  type = string
}

variable "queue_baselines" {
  type    = map(number)
  default = {}
}

variable "transfer_timeout_seconds" {
  type    = number
  default = 1800
}

module "cutover" {
  source                   = "../../migration"
  config_file              = var.config_file
  plan_file                = var.plan_file
  queue_baselines          = var.queue_baselines
  transfer_timeout_seconds = var.transfer_timeout_seconds
}
