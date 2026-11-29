output "test_login" {
  value = module.rabbitmq.test_login
}

output "test_instance_id" {
  value = module.rabbitmq.test_instance_id
}

output "ui_tunnel" {
  value = module.rabbitmq.ui_tunnel
}

output "ui_url" {
  value = module.rabbitmq.ui_url
}

output "amqp_endpoint" {
  value = module.rabbitmq.amqp_endpoint
}

output "amqps_endpoint" {
  value = module.rabbitmq.amqps_endpoint
}

output "admin_secret_arn" {
  value = module.rabbitmq.admin_secret_arn
}

output "brokers" {
  value = module.rabbitmq.brokers
}

output "signing_secret_arn" {
  value = module.rabbitmq.signing_secret_arn
}

output "region" {
  value = module.rabbitmq.region
}

output "network" {
  value = module.rabbitmq.network
}

output "monitoring" {
  value = module.rabbitmq.monitoring
}

output "public_endpoints" {
  value = module.rabbitmq.public_endpoints
}
