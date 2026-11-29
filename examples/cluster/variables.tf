# Optional inputs use the defaults defined by the child module.
variable "region" {
  type    = string
  default = "eu-west-1"
}

variable "name" {
  type    = string
  default = null
}

variable "node_count" {
  type    = number
  default = null
}

variable "tls_enabled" {
  type    = bool
  default = null
}

variable "multi_az" {
  type    = bool
  default = null
}

variable "availability_zones" {
  type    = list(string)
  default = null
}

variable "vpc_cidr" {
  type    = string
  default = null
}

variable "broker_instance_type" {
  type    = string
  default = null
}

variable "source_network" {
  type    = object({ vpc_id = string, cidr = string })
  default = null
}

variable "source_amqps_cidrs" {
  type    = set(string)
  default = null
}

variable "source_amqps_port" {
  type    = number
  default = null
}

variable "data_gib" {
  type    = number
  default = null
}

variable "amqps_client_cidrs" {
  type    = set(string)
  default = null
}

variable "ui_client_cidrs" {
  type    = set(string)
  default = null
}

variable "alarm_action_arns" {
  type    = list(string)
  default = null
}

variable "rabbitmq_image" {
  type    = string
  default = null
}

variable "migration_source_ca_pem" {
  type    = string
  default = null
}

variable "tags" {
  type    = map(string)
  default = null
}

variable "use_prefixed_ports" {
  type    = bool
  default = null
}

variable "monitoring_instance_type" {
  type    = string
  default = null
}

variable "broker_instance_type_overrides" {
  type    = map(string)
  default = null
}

variable "public_access" {
  type = object({
    zone_name          = string
    certificate_source = optional(string, "acm")
    certificate_arn    = optional(string)
    amqp_cidrs         = optional(set(string), [])
    management_cidrs   = optional(set(string), [])
    monitoring_cidrs   = optional(set(string), [])
  })
  default = null
}
