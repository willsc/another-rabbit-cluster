variable "name" {
  nullable    = false
  description = "Cluster DNS label and resource name prefix. Choose a unique value per deployment."
  type        = string
  default     = "rmq-prod"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,15}[a-z0-9]$", var.name))
    error_message = "Use a DNS label of 2 to 17 lowercase letters, numbers or hyphens."
  }
}

variable "node_count" {
  nullable    = false
  description = "Number of EC2 brokers, either three or five."
  type        = number
  default     = 3
  validation {
    condition     = contains([3, 5], var.node_count)
    error_message = "Choose three or five brokers."
  }
}

variable "tls_enabled" {
  type        = bool
  default     = true
  nullable    = false
  description = "Use TLS for RabbitMQ client, management and Erlang distribution connections. Changing this mode replaces the hosts and requires a maintenance window."
}

variable "multi_az" {
  nullable    = false
  description = "Spread brokers across three availability zones. False keeps all brokers in one zone."
  type        = bool
  default     = true
}

variable "availability_zones" {
  nullable    = false
  type        = list(string)
  default     = []
  description = "Optional ordered list of one AZ for single-AZ or three distinct AZs for multi-AZ. Keep placement stable after deployment."
}

variable "vpc_cidr" {
  nullable    = false
  description = "IPv4 /16 for the dedicated cluster VPC."
  type        = string
  default     = "10.84.0.0/16"
  validation {
    condition     = can(cidrnetmask(var.vpc_cidr)) && can(regex("/16$", var.vpc_cidr))
    error_message = "Supply a non-overlapping IPv4 /16 for the dedicated VPC."
  }
}

variable "use_prefixed_ports" {
  type        = bool
  nullable    = false
  default     = false
  description = "Prefix the external AMQP and UI listener ports and the local monitoring UI ports with the digit 1."
}

variable "monitoring_instance_type" {
  type        = string
  nullable    = false
  default     = "t3.medium"
  description = "x86-64 Nitro EC2 type for the private Prometheus, Grafana and smoke-test host."
  validation {
    condition     = length(trimspace(var.monitoring_instance_type)) > 0
    error_message = "Supply an EC2 instance type for the monitoring host."
  }
}

variable "broker_instance_type_overrides" {
  type        = map(string)
  nullable    = false
  default     = {}
  description = "Optional EC2 instance type by broker name, for example { rmq-2 = \"m7i.xlarge\" }. Other brokers use broker_instance_type."
  validation {
    condition     = alltrue([for size in values(var.broker_instance_type_overrides) : try(length(trimspace(size)) > 0, false)])
    error_message = "Each broker override must specify an EC2 instance type."
  }
}

variable "broker_instance_type" {
  nullable    = false
  description = "x86-64 Nitro EC2 instance type for broker hosts."
  type        = string
  default     = "m7i.large"
  validation {
    condition     = length(trimspace(var.broker_instance_type)) > 0
    error_message = "Supply a default EC2 instance type for brokers."
  }
}

variable "source_network" {
  description = "Optional same-account, same-region blue VPC for peering. Its owner manages return routes, DNS for the source endpoint and source ingress."
  type        = object({ vpc_id = string, cidr = string })
  default     = null
  validation {
    condition     = var.source_network == null ? true : can(cidrnetmask(var.source_network.cidr)) && can(regex("^vpc-[a-f0-9]+$", var.source_network.vpc_id))
    error_message = "Supply a source VPC ID and IPv4 CIDR."
  }
}

variable "source_amqps_cidrs" {
  nullable    = false
  type        = set(string)
  default     = []
  description = "Additional routed CIDRs of the source AMQPS endpoints. Same-account peering automatically includes source_network.cidr."
  validation {
    condition     = alltrue([for cidr in var.source_amqps_cidrs : can(cidrnetmask(cidr))])
    error_message = "Use IPv4 CIDRs for the source brokers."
  }
}

variable "source_amqps_port" {
  nullable    = false
  description = "AMQP listener port on the source cluster, typically 5671 for TLS or 5672 for plaintext."
  type        = number
  default     = 5671
  validation {
    condition     = var.source_amqps_port >= 1 && var.source_amqps_port <= 65535 && var.source_amqps_port == floor(var.source_amqps_port)
    error_message = "Set the TCP port of the source AMQPS listener."
  }
}

variable "data_gib" {
  nullable    = false
  description = "Size of the encrypted gp3 data volume per broker, in GiB."
  type        = number
  default     = 100
  validation {
    condition     = var.data_gib >= 20 && var.data_gib <= 16384 && var.data_gib == floor(var.data_gib)
    error_message = "Set the encrypted gp3 data disk size to 20 through 16384 GiB."
  }
}

variable "amqps_client_cidrs" {
  nullable    = false
  type        = set(string)
  default     = []
  description = "Additional routed IPv4 client CIDRs allowed on the selected AMQP listener, for example the VPN router private IP/32."
}

variable "ui_client_cidrs" {
  nullable    = false
  type        = set(string)
  default     = []
  description = "Additional routed IPv4 management clients allowed on the selected UI listener. SSM works with the default."
}

variable "alarm_action_arns" {
  nullable    = false
  type        = list(string)
  default     = []
  description = "SNS topic ARNs for alarm and recovery notifications."
}

variable "rabbitmq_image" {
  nullable    = false
  type        = string
  default     = "rabbitmq:4.4.1-management@sha256:61f90c401a5b5ed2486771973ea92ad66046471eacab9c9149f1a6e091c91677"
  description = "RabbitMQ management image with an immutable SHA-256 digest."
  validation {
    condition     = can(regex("^[a-zA-Z0-9./:_-]+@sha256:[a-f0-9]{64}$", var.rabbitmq_image))
    error_message = "Pin the management image by SHA-256 digest."
  }
}

variable "migration_source_ca_pem" {
  nullable    = false
  type        = string
  default     = ""
  description = "Optional public CA PEM bundle for the old AMQPS endpoint. Empty selects the container system trust store."
  validation {
    condition     = var.migration_source_ca_pem == "" || (startswith(trimspace(var.migration_source_ca_pem), "-----BEGIN CERTIFICATE-----") && endswith(trimspace(var.migration_source_ca_pem), "-----END CERTIFICATE-----") && !strcontains(var.migration_source_ca_pem, "PRIVATE KEY"))
    error_message = "Supply only PEM-encoded public CA certificates."
  }
}

variable "tags" {
  description = "Additional resource tags. Cluster identity and resource-specific names and backup tags take precedence."
  type        = map(string)
  default     = {}
  nullable    = false
}

variable "public_access" {
  description = <<-EOT
    Optional internet-facing endpoints at <name>.<zone_name> in an existing public Route 53 zone. Each listener accepts only its configured IPv4 CIDRs.
    With TLS, certificate_source selects the certificate the public NLB presents: "acm" requests an Amazon-issued certificate validated through the zone,
    "self_signed" issues one from the cluster's private CA, and "imported" uses certificate_arn, an existing ACM certificate in the deployment region
    from any CA, including a self-signed one. Certificate settings are ignored when tls_enabled is false.
  EOT
  type = object({
    zone_name          = string
    certificate_source = optional(string, "acm")
    certificate_arn    = optional(string)
    amqp_cidrs         = optional(set(string), [])
    management_cidrs   = optional(set(string), [])
    monitoring_cidrs   = optional(set(string), [])
  })
  default = null
  validation {
    condition = var.public_access == null ? true : (
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}\\.?$", var.public_access.zone_name)) &&
      alltrue([for cidr in setunion(var.public_access.amqp_cidrs, var.public_access.management_cidrs, var.public_access.monitoring_cidrs) : can(cidrnetmask(cidr))])
    )
    error_message = "Supply a lowercase public DNS zone name and valid IPv4 CIDRs for the internet listeners."
  }
  validation {
    condition     = var.public_access == null ? true : contains(["acm", "self_signed", "imported"], var.public_access.certificate_source)
    error_message = "Set public_access.certificate_source to \"acm\", \"self_signed\" or \"imported\"."
  }
  validation {
    condition     = var.public_access == null ? true : (var.public_access.certificate_source == "imported") == (var.public_access.certificate_arn != null)
    error_message = "Supply public_access.certificate_arn with certificate_source = \"imported\", and only then."
  }
  validation {
    condition = var.public_access == null ? true : (var.public_access.certificate_arn == null ? true :
    can(regex("^arn:aws[a-z-]*:acm:[a-z0-9-]+:[0-9]{12}:certificate/[A-Za-z0-9-]+$", var.public_access.certificate_arn)))
    error_message = "Supply an ACM certificate ARN for public_access.certificate_arn."
  }
}
