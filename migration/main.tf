terraform {
  required_version = ">= 1.7, < 2.0"
}

variable "config_file" {
  type        = string
  description = "Path to the blue and green HTTPS endpoint profile. Supply passwords through the runner environment."
}

variable "plan_file" {
  type        = string
  description = "Path to the reviewed per-vhost JSON produced by migrate.py prepare."
}

variable "queue_baselines" {
  type        = map(number)
  default     = {}
  description = "Queues to move in this cutover. Each number is the frozen source count before the first transfer to an empty target."
  validation {
    condition     = alltrue([for n in values(var.queue_baselines) : n >= 0 && n == floor(n)])
    error_message = "Each baseline must be a non-negative integer."
  }
}

variable "transfer_timeout_seconds" {
  type    = number
  default = 1800
  validation {
    condition     = var.transfer_timeout_seconds >= 5 && var.transfer_timeout_seconds == floor(var.transfer_timeout_seconds)
    error_message = "Use a whole number of seconds of at least five."
  }
}

locals {
  profile = abspath(var.config_file)
  plan    = abspath(var.plan_file)
  queues  = toset([for q in jsondecode(file(local.plan)).definitions.queues : q.name])
  runner = {
    RMQ_TOOL    = abspath("${path.module}/migrate.py")
    RMQ_PROFILE = local.profile
    RMQ_PLAN    = local.plan
  }
}

resource "terraform_data" "topology" {
  triggers_replace = [filesha256(local.profile), filesha256(local.plan)]

  provisioner "local-exec" {
    command = "python3 \"$RMQ_TOOL\" --config \"$RMQ_PROFILE\" import \"$RMQ_PLAN\""
    environment = merge(local.runner, {
      RMQ_CONFIG_SHA256 = self.triggers_replace[0], RMQ_PLAN_SHA256 = self.triggers_replace[1]
    })
  }
}

resource "terraform_data" "backlog" {
  for_each         = var.queue_baselines
  triggers_replace = [terraform_data.topology.id, each.key, each.value]
  lifecycle {
    precondition {
      condition     = contains(local.queues, each.key)
      error_message = "Only queues in the reviewed topology can be moved."
    }
  }

  provisioner "local-exec" {
    command = "python3 \"$RMQ_TOOL\" --config \"$RMQ_PROFILE\" transfer \"$RMQ_QUEUE\" --plan \"$RMQ_PLAN\" --expected \"$RMQ_COUNT\" --timeout \"$RMQ_TIMEOUT\""
    environment = merge(local.runner, {
      RMQ_CONFIG_SHA256 = terraform_data.topology.triggers_replace[0], RMQ_PLAN_SHA256 = terraform_data.topology.triggers_replace[1]
      RMQ_QUEUE         = each.key, RMQ_COUNT = tostring(each.value), RMQ_TIMEOUT = tostring(var.transfer_timeout_seconds)
    })
  }
}
